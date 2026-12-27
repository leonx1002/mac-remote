import Foundation

struct SmartControlInput {
    let now: TimeInterval
    let rttMs: Double
    let hostPacketsLostDelta: Int64
    let hostAvailableOutBps: Double?
    let encoderTimeMs: Double
    let encoderCpuPct: Double
    let captureFps: Double
    let realActivityFps: Double
    let dirtyCoverage: Double
    let avgEncodedFrameBytes: Int
    let secondsSinceLastInput: TimeInterval
    let activeIceType: String
    let clientTelemetry: SanitizedClientTelemetry?
}

struct SmartControlDecision: Equatable {
    let active: Bool
    let tier: SmartQualityTier
    let targetWidth: Int
    let targetHeight: Int
    let targetFps: Int
    let idleKeepaliveFps: Int?
    let targetBitrateKbps: Int
    let minBitrateKbps: Int
    let lowLatencyEncoder: Bool
    let maintainResolution: Bool
    let queueDepth: Int
    let networkGrade: NetworkConditionGrade
    let scene: ContentScene
    let measuredBandwidthKbps: Int
    let reason: String
    let adjustmentSummary: String?
    let encoderParametersChanged: Bool
    let captureGeometryChanged: Bool
    let keepaliveChanged: Bool
}

struct HostDisplayBounds: Equatable {
    let displayId: UInt32
    let width: Int
    let height: Int
    let refreshRateHz: Int
}

/// Thread-safe closed-loop adaptive streaming controller shared across capture, VideoToolbox, and WebRTC peers.
final class SmartStreamingController {
    private let lock = NSLock()

    // Configuration & Hardware Bounds
    private var hasInitializedEnv = false
    private var config: StreamConfigPayload = .default
    private var clientCaps: ClientCapabilitiesPayload?
    private var clientSupportsSmart: Bool = true
    private var hostBounds = HostDisplayBounds(displayId: 0, width: 1920, height: 1080, refreshRateHz: 60)

    // Current Controller State
    private var currentTier: SmartQualityTier = .tier3_1080p60
    private var currentScene: ContentScene = .desktopOffice
    private var currentNetworkGrade: NetworkConditionGrade = .good
    private var currentTargetBitrateKbps: Int = 9_500
    private var currentDecision: SmartControlDecision?
    private var lastWorkingDecision: SmartControlDecision?

    // Telemetry Tracking & EMAs
    private var hasEmaSeed = false
    private var emaRttMs: Double = 15
    private var emaJitterMs: Double = 3
    private var emaLossPct: Double = 0
    private var emaBandwidthKbps: Double = 15_000
    private var emaEncodeMs: Double = 6
    private var emaDecodeMs: Double = 5
    private var emaCpuPct: Double = 20
    private var emaClientFpsRatio: Double = 1.0
    private var emaClientDroppedPerSec: Double = 0
    private var prevClientDroppedTotal: Int?
    private var lastClientTelemetryAt: TimeInterval = 0
    private var lastIceType: String = ""

    // Volatility & Anti-Oscillation Windows
    private var bwWindow: [Double] = []
    private var rttWindow: [Double] = []
    private var downgradeTimestamps: [TimeInterval] = []
    private var lowActivitySince: TimeInterval?
    private var degradedSince: TimeInterval?
    private var healthySince: TimeInterval?
    private var lastDowngradeAt: TimeInterval = -.infinity
    private var upgradeCooldownUntil: TimeInterval = 0
    private var smartStartedAt: TimeInterval?
    private var encoderMaxSafeTier: SmartQualityTier = .tier4_1440p60
    private var encoderCooldownUntil: TimeInterval = 0
    private var decoderMaxSafeTier: SmartQualityTier = .tier4_1440p60
    private var decoderCooldownUntil: TimeInterval = 0
    private var stabilizeUntil: TimeInterval = 0

    // Telemetry Status Counters
    private(set) var adaptationCount: Int = 0
    private var lastAdjustmentSummary: String = "Initialisiert (1080p60)"
    private var lastAdjustmentReason: String = "Verbindungsstart"
    private var lastLoggedBitrateKbps: Int = 9_500
    private(set) var invalidTelemetryCount: Int = 0

    func updateEnvironment(
        config: StreamConfigPayload,
        clientCaps: ClientCapabilitiesPayload?,
        hostBounds: HostDisplayBounds
    ) -> SmartControlDecision {
        lock.lock()
        defer { lock.unlock() }

        if let caps = clientCaps {
            self.clientCaps = caps
            self.clientSupportsSmart = caps.supportsSmartStreaming
        }
        self.hostBounds = hostBounds
        let validated = config.validated(clientSupportsSmart: self.clientSupportsSmart)
        let prevSmart = self.config.smartStreaming?.enabled ?? false
        self.config = validated

        let smartActive = (validated.smartStreaming?.enabled ?? false) && self.clientSupportsSmart
        let maxCap = maxAllowedTierLocked()
        if smartActive && (!hasInitializedEnv || !prevSmart) {
            // Fresh Smart Streaming activation starts on a responsive baseline probe tier
            currentTier = min(.tier3_1080p60, maxCap)
            currentTargetBitrateKbps = clampBitrate(
                currentTier.nominalBitrateKbps,
                minVal: currentTier.minBitrateKbps,
                maxVal: currentTier.maxBitrateKbps
            )
            healthySince = nil
            degradedSince = nil
            lastAdjustmentReason = "Smart Streaming aktiviert"
        } else if smartActive {
            currentTier = min(currentTier, maxCap)
        } else {
            currentTargetBitrateKbps = manualBitrateKbpsLocked(for: validated)
            lastAdjustmentReason = "Manueller Modus"
        }
        hasInitializedEnv = true

        let decision = buildDecisionLocked(
            now: 0,
            tier: currentTier,
            scene: smartActive ? currentScene : manualSceneLocked(for: validated),
            grade: currentNetworkGrade,
            bitrateKbps: currentTargetBitrateKbps,
            idleKeepaliveFps: nil,
            reason: lastAdjustmentReason,
            summary: nil
        )
        currentDecision = decision
        if lastWorkingDecision == nil {
            lastWorkingDecision = decision
        }
        return decision
    }

    func notifyReconnectOrNetworkShift(now: TimeInterval, reason: String = "Netzwerkwechsel / Reconnect") {
        lock.lock()
        defer { lock.unlock() }
        hasEmaSeed = false
        bwWindow.removeAll()
        rttWindow.removeAll()
        healthySince = nil
        degradedSince = nil
        smartStartedAt = nil
        prevClientDroppedTotal = nil
        stabilizeUntil = now + 3.0
        upgradeCooldownUntil = max(upgradeCooldownUntil, now + 8.0)

        let smartActive = (config.smartStreaming?.enabled ?? false) && clientSupportsSmart
        if smartActive && currentTier > .tier3_1080p60 {
            currentTier = .tier3_1080p60
            currentTargetBitrateKbps = clampBitrate(
                currentTier.nominalBitrateKbps,
                minVal: currentTier.minBitrateKbps,
                maxVal: currentTier.maxBitrateKbps
            )
        }
        lastAdjustmentReason = reason
        let rebuilt = buildDecisionLocked(
            now: now,
            tier: currentTier,
            scene: currentScene,
            grade: currentNetworkGrade,
            bitrateKbps: currentTargetBitrateKbps,
            idleKeepaliveFps: nil,
            reason: reason,
            summary: nil
        )
        currentDecision = rebuilt
    }

    func recordRejectedTelemetry() {
        lock.lock()
        invalidTelemetryCount += 1
        lock.unlock()
    }

    /// Reverts safely to last known working decision if capture or VideoToolbox reconfiguration fails.
    func recordApplyFailure(now: TimeInterval, detail: String) -> SmartControlDecision {
        lock.lock()
        defer { lock.unlock() }
        if currentTier > .tier0_540p24 {
            let failedTier = currentTier
            let fallbackTier = SmartQualityTier(rawValue: max(0, failedTier.rawValue - 1)) ?? .tier1_720p30
            encoderMaxSafeTier = min(encoderMaxSafeTier, fallbackTier)
            encoderCooldownUntil = max(encoderCooldownUntil, now + 45.0)
            currentTier = fallbackTier
        }
        if let safe = lastWorkingDecision {
            let restored = SmartControlDecision(
                active: safe.active,
                tier: currentTier,
                targetWidth: safe.targetWidth,
                targetHeight: safe.targetHeight,
                targetFps: safe.targetFps,
                idleKeepaliveFps: safe.idleKeepaliveFps,
                targetBitrateKbps: safe.targetBitrateKbps,
                minBitrateKbps: safe.minBitrateKbps,
                lowLatencyEncoder: safe.lowLatencyEncoder,
                maintainResolution: safe.maintainResolution,
                queueDepth: safe.queueDepth,
                networkGrade: safe.networkGrade,
                scene: safe.scene,
                measuredBandwidthKbps: safe.measuredBandwidthKbps,
                reason: "Fallback (\(detail))",
                adjustmentSummary: "\(safe.targetHeight)p@\(safe.targetFps) Fallback",
                encoderParametersChanged: true,
                captureGeometryChanged: true,
                keepaliveChanged: true
            )
            currentDecision = restored
            return restored
        }
        return buildDecisionLocked(
            now: now,
            tier: .tier1_720p30,
            scene: .desktopOffice,
            grade: .fair,
            bitrateKbps: 3_200,
            idleKeepaliveFps: nil,
            reason: "Sicherer Fallback",
            summary: "720p@30 Fallback"
        )
    }

    func markDecisionAppliedSucceeded() {
        lock.lock()
        lastWorkingDecision = currentDecision
        lock.unlock()
    }

    func statusSnapshot() -> SmartStreamingStatusSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let dec = currentDecision ?? buildDecisionLocked(
            now: 0,
            tier: currentTier,
            scene: currentScene,
            grade: currentNetworkGrade,
            bitrateKbps: currentTargetBitrateKbps,
            idleKeepaliveFps: nil,
            reason: lastAdjustmentReason,
            summary: nil
        )
        let opts = config.smartStreaming ?? .manual
        return SmartStreamingStatusSnapshot(
            enabled: opts.enabled && clientSupportsSmart,
            active: dec.active,
            qualityTierLabel: dec.active ? dec.tier.label : "Manuell (\(dec.targetHeight)p@\(dec.targetFps))",
            networkGradeLabel: dec.networkGrade.label,
            sceneLabel: dec.scene.label,
            targetBitrateKbps: dec.targetBitrateKbps,
            measuredBandwidthKbps: dec.measuredBandwidthKbps,
            targetWidth: dec.targetWidth,
            targetHeight: dec.targetHeight,
            targetFps: dec.targetFps,
            adaptationCount: adaptationCount,
            lastAdjustmentSummary: lastAdjustmentSummary,
            lastAdjustmentReason: lastAdjustmentReason,
            protocolVersion: SmartStreamingProtocol.version
        )
    }

    func step(input: SmartControlInput) -> SmartControlDecision {
        lock.lock()
        defer { lock.unlock() }

        let now = input.now

        // Detect network path transitions (e.g., LAN <-> Wi-Fi <-> TURN)
        if !lastIceType.isEmpty && !input.activeIceType.isEmpty && input.activeIceType != lastIceType {
            hasEmaSeed = false
            bwWindow.removeAll()
            rttWindow.removeAll()
            stabilizeUntil = now + 3.0
            upgradeCooldownUntil = max(upgradeCooldownUntil, now + 8.0)
            lastAdjustmentReason = "Pfadwechsel (\(input.activeIceType))"
        }
        if !input.activeIceType.isEmpty {
            lastIceType = input.activeIceType
        }

        // Update normalized client drop delta
        var instDroppedDelta = 0
        if let ct = input.clientTelemetry {
            lastClientTelemetryAt = now
            if let prev = prevClientDroppedTotal {
                instDroppedDelta = max(0, ct.framesDroppedTotal - prev)
            }
            prevClientDroppedTotal = ct.framesDroppedTotal
        }

        if smartStartedAt == nil {
            smartStartedAt = now
        }
        let inStartupWarmup = (now - (smartStartedAt ?? now)) < 3.0

        // Estimate instantaneous network signals from fused host + client stats
        let effectiveRtt = resolveRttMs(hostRtt: input.rttMs, clientTelemetry: input.clientTelemetry)
        let instJitter = input.clientTelemetry?.jitterMs ?? emaJitterMs
        let instLossPct = resolvePacketLossPct(
            hostPacketsLostDelta: input.hostPacketsLostDelta,
            currentBitrateKbps: currentTargetBitrateKbps,
            clientTelemetry: input.clientTelemetry
        )
        let measuredClientKbps = input.clientTelemetry?.measuredBitrateKbps ?? 0
        let rawInstBwKbps = resolveAvailableBandwidthKbps(
            hostAvailableOutBps: input.hostAvailableOutBps,
            clientTelemetry: input.clientTelemetry,
            lossPct: instLossPct,
            fallbackBitrateKbps: currentTargetBitrateKbps
        )
        // WebRTC TWCC BWE only probes ~2x current send rate when stream is app-limited (clean/idle desktop).
        // Avoid misreading low BWE as congestion when latency, jitter, and packet loss are pristine.
        let appLimitedCleanLink = instLossPct < 0.25 && emaLossPct < 0.35
            && effectiveRtt < 35.0 && instJitter < 10.0
            && measuredClientKbps < max(2_200.0, Double(currentTargetBitrateKbps) * 0.40)
        let instBwKbps = appLimitedCleanLink
            ? max(rawInstBwKbps, Double(currentTargetBitrateKbps))
            : rawInstBwKbps
        let instDecodeMs = input.clientTelemetry?.decodeTimeMs ?? 0

        let activeExpectedFps = Double(currentDecision?.idleKeepaliveFps ?? currentDecision?.targetFps ?? currentTier.targetFps)
        let instClientFpsRatio: Double
        if let ct = input.clientTelemetry, ct.fps > 0, activeExpectedFps > 0 {
            instClientFpsRatio = min(1.2, max(0.1, ct.fps / activeExpectedFps))
        } else {
            instClientFpsRatio = 1.0
        }

        if hasEmaSeed && effectiveRtt > max(70.0, emaRttMs * 3.0) && instBwKbps < emaBandwidthKbps * 0.6 {
            // Sudden network shift (e.g. switching Wi-Fi networks): re-seed quickly instead of lagging behind
            hasEmaSeed = false
            stabilizeUntil = max(stabilizeUntil, now + 2.5)
        }

        if !hasEmaSeed {
            hasEmaSeed = true
            emaRttMs = effectiveRtt
            emaJitterMs = instJitter
            emaLossPct = instLossPct
            emaBandwidthKbps = instBwKbps
            emaEncodeMs = max(0, input.encoderTimeMs)
            emaDecodeMs = max(0, instDecodeMs)
            emaCpuPct = max(0, input.encoderCpuPct)
            emaClientFpsRatio = instClientFpsRatio
            emaClientDroppedPerSec = Double(instDroppedDelta)
        } else {
            emaRttMs = ema(emaRttMs, effectiveRtt, alpha: 0.30)
            emaJitterMs = ema(emaJitterMs, instJitter, alpha: 0.25)
            emaLossPct = ema(emaLossPct, instLossPct, alpha: 0.38)
            emaBandwidthKbps = ema(emaBandwidthKbps, instBwKbps, alpha: 0.28)
            if input.encoderTimeMs > 0 {
                emaEncodeMs = ema(emaEncodeMs, input.encoderTimeMs, alpha: 0.30)
            }
            if input.clientTelemetry != nil {
                emaDecodeMs = ema(emaDecodeMs, instDecodeMs, alpha: 0.32)
                emaClientFpsRatio = ema(emaClientFpsRatio, instClientFpsRatio, alpha: 0.30)
                emaClientDroppedPerSec = ema(emaClientDroppedPerSec, Double(instDroppedDelta), alpha: 0.35)
            }
            emaCpuPct = ema(emaCpuPct, input.encoderCpuPct, alpha: 0.25)
        }

        appendSliding(&bwWindow, instBwKbps, maxLen: 8)
        appendSliding(&rttWindow, effectiveRtt, maxLen: 8)

        let grade = classifyNetworkGrade(rtt: emaRttMs, jitter: emaJitterMs, loss: emaLossPct, bwKbps: emaBandwidthKbps)
        currentNetworkGrade = grade

        let opts = config.smartStreaming ?? .manual
        let smartActive = opts.enabled && clientSupportsSmart

        // Legacy / Manual Mode path (replaces old duplicate ABR when bitrateMode == "auto")
        if !smartActive {
            return stepManualOrLegacyLocked(
                input: input,
                instLossPct: instLossPct,
                grade: grade,
                measuredBwKbps: Int(emaBandwidthKbps.rounded())
            )
        }

        // Release hardware/decoder cooldown ceilings once timer expires
        if now >= encoderCooldownUntil {
            encoderMaxSafeTier = .tier4_1440p60
        }
        if now >= decoderCooldownUntil {
            decoderMaxSafeTier = .tier4_1440p60
        }

        // 1. Lightweight Content Scene Classification (zero pixel buffer copies)
        let scene = classifySceneLocked(input: input, contentAware: opts.contentAware)
        currentScene = scene

        // 2. Assess Bottlenecks & Hysteresis State
        let maxCapTier = min(maxAllowedTierLocked(), min(encoderMaxSafeTier, decoderMaxSafeTier))
        if currentTier > maxCapTier {
            currentTier = maxCapTier
        }

        let currentTargetFps = currentDecision?.targetFps ?? currentTier.targetFps
        let frameBudgetMs = 1000.0 / Double(max(24, currentTargetFps))
        let volatility = computeNormalizedVolatility(bwWindow)
        let recentClientTelemetryFresh = (now - lastClientTelemetryAt) <= 4.0 && prevClientDroppedTotal != nil
        let isStaticIdle = (scene == .staticScreen) && opts.contentAware

        let emergencyLoss = emaLossPct >= 3.5 || instLossPct >= 6.0
        let severeRtt = emaRttMs >= 165
        let severeJitter = emaJitterMs >= 40
        let severeBwShortage = !inStartupWarmup && !appLimitedCleanLink && (emaBandwidthKbps < Double(currentTier.minBitrateKbps) * 0.90)

        let encoderOverloaded = (emaEncodeMs > frameBudgetMs * 0.92 && input.encoderTimeMs > frameBudgetMs * 0.75)
            || (emaCpuPct > 88.0 && emaEncodeMs > frameBudgetMs * 0.70)
        let decoderOverloaded = recentClientTelemetryFresh && !isStaticIdle && (
            emaDecodeMs > max(18.0, frameBudgetMs * 0.96)
                || (emaClientFpsRatio < 0.70 && emaClientDroppedPerSec >= 3.0 && input.captureFps >= Double(currentTargetFps) * 0.85)
        )

        let moderateLoss = emaLossPct >= 1.2
        let moderateRtt = emaRttMs >= 85
        let moderateJitter = emaJitterMs >= 24
        let moderateBwShortage = !inStartupWarmup && !appLimitedCleanLink && (emaBandwidthKbps < Double(currentTier.minBitrateKbps) * 1.12)

        let needUrgentDowngrade = emergencyLoss || severeRtt || severeJitter || severeBwShortage
            || (emaEncodeMs > frameBudgetMs * 1.18) || (emaDecodeMs > frameBudgetMs * 1.25 && recentClientTelemetryFresh)
        let needModerateDowngrade = moderateLoss || moderateRtt || moderateJitter || moderateBwShortage
            || encoderOverloaded || decoderOverloaded

        var nextTier = currentTier
        var changeReason: String?
        var adjustmentSummary: String?

        if needUrgentDowngrade || needModerateDowngrade {
            healthySince = nil
            if degradedSince == nil {
                degradedSince = now
            }
            let dwellNeeded = needUrgentDowngrade ? 1.5 : 2.5
            let dwellElapsed = now - (degradedSince ?? now)
            let sinceLastDowngrade = now - lastDowngradeAt

            if dwellElapsed >= dwellNeeded && sinceLastDowngrade >= dwellNeeded {
                if currentTier > .tier0_540p24 {
                    let stepRaw: Int
                    if (emergencyLoss || severeRtt || severeBwShortage) && currentTier.rawValue >= 2 && emaBandwidthKbps < Double(SmartQualityTier.tier1_720p30.maxBitrateKbps) * 0.75 {
                        stepRaw = max(0, currentTier.rawValue - 2)
                    } else {
                        stepRaw = max(0, currentTier.rawValue - 1)
                    }
                    let candidate = SmartQualityTier(rawValue: stepRaw) ?? .tier0_540p24
                    if candidate < currentTier {
                        nextTier = candidate
                        lastDowngradeAt = now
                        degradedSince = now
                        downgradeTimestamps.append(now)
                        downgradeTimestamps.removeAll { now - $0 > 45.0 }
                        upgradeCooldownUntil = max(upgradeCooldownUntil, now + (downgradeTimestamps.count >= 2 ? 22.0 : 14.0))

                        if encoderOverloaded {
                            encoderMaxSafeTier = min(encoderMaxSafeTier, nextTier)
                            encoderCooldownUntil = now + 45.0
                            changeReason = "Host-Encoder ausgelastet (\(Int(emaEncodeMs.rounded())) ms)"
                        } else if decoderOverloaded {
                            decoderMaxSafeTier = min(decoderMaxSafeTier, nextTier)
                            decoderCooldownUntil = now + 45.0
                            changeReason = "Client-Decoder langsam (\(Int(emaDecodeMs.rounded())) ms)"
                        } else if emergencyLoss || moderateLoss {
                            changeReason = String(format: "Paketverlust %.1f%%", emaLossPct)
                        } else if severeBwShortage || moderateBwShortage {
                            changeReason = "Bandbreite \(Int((emaBandwidthKbps / 1000).rounded())) Mbps"
                        } else if severeJitter || moderateJitter {
                            changeReason = "Hoher Jitter (\(Int(emaJitterMs.rounded())) ms)"
                        } else {
                            changeReason = "Hohe Latenz (\(Int(emaRttMs.rounded())) ms)"
                        }
                    }
                }
            }
        } else {
            degradedSince = nil
            // Evaluate Controlled Upgrade with Hysteresis & Oscillation Guard
            if currentTier < maxCapTier, let upCandidate = SmartQualityTier(rawValue: currentTier.rawValue + 1) {
                let nextBudgetMs = 1000.0 / Double(max(24, upCandidate.targetFps))
                let encoderHeadroom = emaEncodeMs < nextBudgetMs * 0.68 && emaCpuPct < 80.0
                let decoderHeadroom = !recentClientTelemetryFresh || (emaDecodeMs < nextBudgetMs * 0.72 && emaClientFpsRatio >= 0.88)
                let bwMargin = volatility > 0.25 ? 1.32 : 1.15
                let bwHeadroom = emaBandwidthKbps >= Double(upCandidate.nominalBitrateKbps) * bwMargin
                    && instBwKbps >= Double(upCandidate.nominalBitrateKbps) * (volatility > 0.25 ? 1.15 : 1.0)
                let netHeadroom = emaLossPct < 0.4 && emaRttMs < 48.0 && emaJitterMs < 14.0

                if encoderHeadroom && decoderHeadroom && bwHeadroom && netHeadroom {
                    if healthySince == nil {
                        healthySince = now
                    }
                    let extraOscillationPenalty = downgradeTimestamps.count >= 2 ? 6.0 : 0.0
                    let requiredDwell = (volatility > 0.25 ? 10.0 : 6.0) + extraOscillationPenalty
                    if now >= upgradeCooldownUntil && now >= stabilizeUntil,
                       let hs = healthySince, (now - hs) >= requiredDwell {
                        nextTier = upCandidate
                        healthySince = now
                        changeReason = "Stabile Reserven (\(grade.label))"
                    }
                } else {
                    healthySince = nil
                }
            } else {
                healthySince = nil
            }
        }

        // Apply tier update cleanly honoring granular smart toggles
        let tierChanged = (nextTier != currentTier)
        currentTier = nextTier

        // 3. Static Screen Keepalive Optimization
        let idleKeepaliveFps: Int? = isStaticIdle ? 18 : nil
        let sceneChanged = (currentDecision?.scene != scene) || (currentDecision?.idleKeepaliveFps != idleKeepaliveFps)

        // 4. Target Bitrate Calculation (continuous ramp within bounds)
        let targetBitrateKbps: Int
        if opts.autoBitrate {
            targetBitrateKbps = computeSmartBitrateKbpsLocked(
                tier: currentTier,
                scene: scene,
                volatility: volatility,
                emergencyLoss: emergencyLoss,
                encoderOverloaded: encoderOverloaded,
                isStaticIdle: isStaticIdle
            )
        } else {
            targetBitrateKbps = manualBitrateKbpsLocked(for: config)
        }
        currentTargetBitrateKbps = targetBitrateKbps

        let resolvedGeo = resolveTargetGeometryLocked(for: currentTier, opts: opts)
        let prev = currentDecision

        let significantBitrateJump = abs(targetBitrateKbps - lastLoggedBitrateKbps) >= max(800, Int(Double(lastLoggedBitrateKbps) * 0.20))
        if tierChanged || (prev != nil && (resolvedGeo.height != prev?.targetHeight || resolvedGeo.fps != prev?.targetFps)) {
            let summary = "\(resolvedGeo.height)p@\(resolvedGeo.fps) • \(formatBitrateLabel(targetBitrateKbps))"
            adjustmentSummary = summary
            lastAdjustmentSummary = summary
            lastAdjustmentReason = changeReason ?? (tierChanged ? "Qualitätsstufe" : "Grenzwert")
            lastLoggedBitrateKbps = targetBitrateKbps
            adaptationCount += 1
        } else if sceneChanged && prev != nil {
            let reason = scene == .staticScreen
                ? "Statischer Bildschirm (Spar-Keepalive)"
                : scene == .gamingMotion
                    ? "Bewegung / Gaming erkannt"
                    : "Desktop / Text erkannt"
            let summary = "\(scene.label) • \(resolvedGeo.height)p@\(idleKeepaliveFps ?? resolvedGeo.fps)"
            adjustmentSummary = summary
            lastAdjustmentSummary = summary
            lastAdjustmentReason = reason
            adaptationCount += 1
        } else if significantBitrateJump && prev != nil {
            let summary = "Bitrate \(formatBitrateLabel(targetBitrateKbps))"
            adjustmentSummary = summary
            lastAdjustmentSummary = summary
            lastAdjustmentReason = targetBitrateKbps < lastLoggedBitrateKbps
                ? (emergencyLoss ? String(format: "Paketverlust %.1f%%", emaLossPct) : "Bandbreitenanpassung")
                : "Bandbreite stabil"
            lastLoggedBitrateKbps = targetBitrateKbps
            adaptationCount += 1
        }

        let decision = buildDecisionLocked(
            now: now,
            tier: currentTier,
            scene: scene,
            grade: grade,
            bitrateKbps: targetBitrateKbps,
            idleKeepaliveFps: idleKeepaliveFps,
            reason: lastAdjustmentReason,
            summary: adjustmentSummary
        )
        currentDecision = decision
        return decision
    }

    // MARK: - Helpers
    private func stepManualOrLegacyLocked(
        input: SmartControlInput,
        instLossPct: Double,
        grade: NetworkConditionGrade,
        measuredBwKbps: Int
    ) -> SmartControlDecision {
        var nextKbps = currentTargetBitrateKbps
        if config.bitrateMode == "auto" {
            let maxCeiling = manualBitrateKbpsLocked(for: config)
            if instLossPct > 2.5 || emaRttMs > 85 {
                nextKbps = max(2_000, Int(Double(nextKbps) * 0.80))
            } else if instLossPct < 0.2 && emaRttMs < 45 {
                nextKbps = min(maxCeiling, max(nextKbps, Int(Double(nextKbps) * 1.12)))
            }
            nextKbps = clampBitrate(nextKbps, minVal: 1_500, maxVal: maxCeiling)
        } else {
            nextKbps = manualBitrateKbpsLocked(for: config)
        }
        currentTargetBitrateKbps = nextKbps

        let scene = manualSceneLocked(for: config)
        currentScene = scene
        let tier = manualReferenceTierLocked(for: config)
        currentTier = tier

        let decision = buildDecisionLocked(
            now: input.now,
            tier: tier,
            scene: scene,
            grade: grade,
            bitrateKbps: nextKbps,
            idleKeepaliveFps: nil,
            reason: "Manuell (\(config.profile ?? "remote-work"))",
            summary: nil
        )
        currentDecision = decision
        return decision
    }

    private func classifySceneLocked(input: SmartControlInput, contentAware: Bool) -> ContentScene {
        guard contentAware else {
            return manualSceneLocked(for: config)
        }

        // Exit static immediately on ANY real screen activity or user input
        let hasActiveVisualUpdate = input.realActivityFps > 2.5 || input.dirtyCoverage >= 0.03
        let hasRecentInput = input.secondsSinceLastInput < 2.2
        if hasActiveVisualUpdate || hasRecentInput {
            lowActivitySince = nil
        } else {
            if lowActivitySince == nil {
                lowActivitySince = input.now
            }
            if let since = lowActivitySince, (input.now - since) >= 2.2 {
                return .staticScreen
            }
        }

        let highMotion = (input.realActivityFps >= 36.0 && input.dirtyCoverage >= 0.28)
            || (input.realActivityFps >= 45.0 && input.avgEncodedFrameBytes > 24_000)
        if highMotion {
            return .gamingMotion
        }
        return .desktopOffice
    }

    private func computeSmartBitrateKbpsLocked(
        tier: SmartQualityTier,
        scene: ContentScene,
        volatility: Double,
        emergencyLoss: Bool,
        encoderOverloaded: Bool,
        isStaticIdle: Bool
    ) -> Int {
        var desired = Double(tier.nominalBitrateKbps)
        if scene == .gamingMotion {
            desired *= 1.15
        } else if isStaticIdle {
            desired *= 0.65
        }

        let headroomFactor: Double
        if emergencyLoss {
            headroomFactor = 0.62
        } else if volatility > 0.25 || emaJitterMs > 20 {
            headroomFactor = 0.72
        } else if emaLossPct > 0.8 || emaRttMs > 75 {
            headroomFactor = 0.78
        } else {
            headroomFactor = 0.86
        }

        let networkCap = emaBandwidthKbps * headroomFactor
        if networkCap > 0 {
            desired = min(desired, networkCap)
        }
        if encoderOverloaded {
            desired *= 0.84
        }

        // User-defined maximum bitrate ceiling if user picked explicit resolution cap
        let userCapMax = manualMaxBitrateCeilingLocked(for: config)
        let boundedDesired = clampBitrate(Int(desired.rounded()), minVal: tier.minBitrateKbps, maxVal: min(tier.maxBitrateKbps, userCapMax))

        // Smooth slew-rate limiter (no abrupt jumps)
        let prev = max(500, currentTargetBitrateKbps)
        let maxStepUp = max(prev + 250, Int(Double(prev) * 1.12))
        let maxStepDown = max(500, Int(Double(prev) * (emergencyLoss ? 0.65 : 0.76)))
        return clampBitrate(boundedDesired, minVal: maxStepDown, maxVal: maxStepUp)
    }

    private func resolveTargetGeometryLocked(for tier: SmartQualityTier, opts: SmartStreamingOptions) -> (width: Int, height: Int, fps: Int) {
        let dispW = max(640, hostBounds.width)
        let dispH = max(480, hostBounds.height)
        let dispHz = max(24, hostBounds.refreshRateHz)
        let aspect = Double(dispW) / Double(max(1, dispH))

        let clientMaxH = clientCaps?.safeMaxTargetHeight ?? 1440
        let clientMaxHz = clientCaps?.safeRefreshRateHz ?? dispHz
        let userMaxH = config.resolution == "auto" ? 1440 : config.maxUserHeightCeiling
        let userMaxFps = config.maxUserFpsCeiling ?? dispHz

        let smartActive = opts.enabled && clientSupportsSmart

        let chosenHeight: Int
        if !smartActive || !opts.autoResolution {
            if config.resolution == "auto" {
                chosenHeight = (config.profile == "high-quality") ? min(dispH, min(clientMaxH, 1440)) : min(dispH, 1080)
            } else {
                chosenHeight = min(dispH, config.maxUserHeightCeiling)
            }
        } else {
            chosenHeight = min(tier.targetHeight, min(userMaxH, min(dispH, clientMaxH)))
        }

        let targetH = max(480, chosenHeight) & ~1
        let targetW = max(640, min(dispW, Int((Double(targetH) * aspect).rounded()))) & ~1

        let chosenFps: Int
        if !smartActive || !opts.autoFps {
            chosenFps = max(24, min(dispHz, config.maxUserFpsCeiling ?? min(dispHz, clientMaxHz)))
        } else {
            chosenFps = max(24, min(tier.targetFps, min(userMaxFps, min(dispHz, clientMaxHz))))
        }

        return (targetW, targetH, chosenFps)
    }

    private func maxAllowedTierLocked() -> SmartQualityTier {
        let userMaxH = config.resolution == "auto" ? 1440 : config.maxUserHeightCeiling
        let clientMaxH = clientCaps?.safeMaxTargetHeight ?? 1440
        let maxH = min(userMaxH, min(hostBounds.height, clientMaxH))
        let maxFps = min(config.maxUserFpsCeiling ?? 120, min(hostBounds.refreshRateHz, clientCaps?.safeRefreshRateHz ?? 60))

        if maxH >= 1440 && maxFps >= 60 { return .tier4_1440p60 }
        // Keep 60 FPS tier available even when resolution is capped at 720p (geometry resolver clamps height safely)
        if maxFps >= 60 { return .tier3_1080p60 }
        if maxH >= 1080 { return .tier2_1080p30 }
        if maxH >= 720 { return .tier1_720p30 }
        return .tier0_540p24
    }

    private func manualSceneLocked(for cfg: StreamConfigPayload) -> ContentScene {
        cfg.profile == "gaming" ? .gamingMotion : .desktopOffice
    }

    private func manualReferenceTierLocked(for cfg: StreamConfigPayload) -> SmartQualityTier {
        let maxH = cfg.resolution == "auto" ? (cfg.profile == "high-quality" ? 1440 : 1080) : cfg.maxUserHeightCeiling
        let maxFps = cfg.maxUserFpsCeiling ?? 60
        if maxH >= 1440 && maxFps >= 60 { return .tier4_1440p60 }
        if maxH >= 1080 && maxFps >= 60 { return .tier3_1080p60 }
        if maxH >= 1080 { return .tier2_1080p30 }
        if maxH >= 720 { return .tier1_720p30 }
        return .tier0_540p24
    }

    private func manualMaxBitrateCeilingLocked(for cfg: StreamConfigPayload) -> Int {
        switch cfg.resolution {
        case "720p": return 8_000
        case "1080p": return 16_000
        case "1440p": return 26_000
        case "4k": return 40_000
        default: return 26_000
        }
    }

    private func manualBitrateKbpsLocked(for cfg: StreamConfigPayload) -> Int {
        if cfg.bitrateMode == "manual" {
            return clampBitrate(cfg.manualBitrateKbps, minVal: 1_000, maxVal: 50_000)
        }
        let base: Int
        switch cfg.resolution {
        case "720p": base = 5_500
        case "1080p": base = 8_500
        case "1440p": base = 14_500
        case "4k": base = 24_000
        default: base = (cfg.profile == "gaming" ? 8_500 : cfg.profile == "high-quality" ? 14_500 : 10_000)
        }
        switch cfg.streamingMode {
        case "low-latency": return Int(Double(base) * 0.92)
        case "high-quality": return Int(Double(base) * 1.35)
        default: return base
        }
    }

    private func buildDecisionLocked(
        now: TimeInterval,
        tier: SmartQualityTier,
        scene: ContentScene,
        grade: NetworkConditionGrade,
        bitrateKbps: Int,
        idleKeepaliveFps: Int?,
        reason: String,
        summary: String?
    ) -> SmartControlDecision {
        let opts = config.smartStreaming ?? .manual
        let smartActive = opts.enabled && clientSupportsSmart
        let geo = resolveTargetGeometryLocked(for: tier, opts: opts)

        let lowLatency: Bool
        let maintainRes: Bool
        let qDepth: Int
        if smartActive {
            switch scene {
            case .gamingMotion:
                lowLatency = true
                maintainRes = false
                qDepth = 1
            case .staticScreen:
                lowLatency = false
                maintainRes = true
                qDepth = 2
            case .desktopOffice:
                lowLatency = true
                maintainRes = true
                qDepth = 1
            }
        } else {
            lowLatency = (config.streamingMode == "low-latency")
            maintainRes = (config.profile == "remote-work" || config.profile == "high-quality" || config.streamingMode == "high-quality")
            qDepth = (config.profile == "gaming" || config.streamingMode == "low-latency") ? 1 : 2
        }

        let prev = currentDecision
        let geoChanged = prev == nil || prev?.targetWidth != geo.width || prev?.targetHeight != geo.height || prev?.targetFps != geo.fps || prev?.queueDepth != qDepth
        let encChanged = prev == nil || abs((prev?.targetBitrateKbps ?? 0) - bitrateKbps) >= 250 || prev?.targetFps != geo.fps || prev?.maintainResolution != maintainRes || prev?.lowLatencyEncoder != lowLatency
        let keepChanged = prev == nil || prev?.idleKeepaliveFps != idleKeepaliveFps

        let minBpsKbps = max(650, min(2_000, bitrateKbps / 5))
        return SmartControlDecision(
            active: smartActive,
            tier: tier,
            targetWidth: geo.width,
            targetHeight: geo.height,
            targetFps: geo.fps,
            idleKeepaliveFps: idleKeepaliveFps,
            targetBitrateKbps: bitrateKbps,
            minBitrateKbps: minBpsKbps,
            lowLatencyEncoder: lowLatency,
            maintainResolution: maintainRes,
            queueDepth: qDepth,
            networkGrade: grade,
            scene: scene,
            measuredBandwidthKbps: max(0, Int(emaBandwidthKbps.rounded())),
            reason: reason,
            adjustmentSummary: summary,
            encoderParametersChanged: encChanged,
            captureGeometryChanged: geoChanged,
            keepaliveChanged: keepChanged
        )
    }

    private func resolveRttMs(hostRtt: Double, clientTelemetry: SanitizedClientTelemetry?) -> Double {
        let validHost = (hostRtt.isFinite && hostRtt > 0) ? hostRtt : nil
        let validClient = clientTelemetry?.rttMs
        switch (validHost, validClient) {
        case (.some(let h), .some(let c)): return max(0, (h + c) * 0.5)
        case (.some(let h), .none): return h
        case (.none, .some(let c)): return c
        case (.none, .none): return emaRttMs
        }
    }

    private func resolvePacketLossPct(
        hostPacketsLostDelta: Int64,
        currentBitrateKbps: Int,
        clientTelemetry: SanitizedClientTelemetry?
    ) -> Double {
        let packetsPerSec = max(20.0, Double(max(800, currentBitrateKbps)) * 1000.0 / 8.0 / 1100.0)
        let hostPct = min(100.0, (Double(max(0, hostPacketsLostDelta)) / packetsPerSec) * 100.0)
        if let cLoss = clientTelemetry?.packetLossPct {
            return max(hostPct, cLoss)
        }
        return hostPct
    }

    private func resolveAvailableBandwidthKbps(
        hostAvailableOutBps: Double?,
        clientTelemetry: SanitizedClientTelemetry?,
        lossPct: Double,
        fallbackBitrateKbps: Int
    ) -> Double {
        var candidates: [Double] = []
        if let outBps = hostAvailableOutBps, outBps.isFinite, outBps > 100_000 {
            candidates.append(outBps / 1000.0)
        }
        if let dl = clientTelemetry?.availableDownlinkKbps, dl.isFinite, dl > 100 {
            candidates.append(dl)
        }
        if let measured = clientTelemetry?.measuredBitrateKbps, measured > 300 {
            // Only treat measured throughput as ceiling if loss or BWE gap indicates link saturation
            if candidates.isEmpty || lossPct >= 1.0 {
                candidates.append(lossPct >= 1.5 ? measured * 0.85 : measured * 1.15)
            }
        }
        guard let minCandidate = candidates.min() else {
            return Double(fallbackBitrateKbps)
        }
        return max(400.0, min(120_000.0, minCandidate))
    }

    private func classifyNetworkGrade(rtt: Double, jitter: Double, loss: Double, bwKbps: Double) -> NetworkConditionGrade {
        if loss >= 4.0 || rtt >= 180 || bwKbps < 1_600 {
            return .veryPoor
        }
        if loss >= 1.5 || rtt >= 100 || jitter >= 32 || bwKbps < 3_500 {
            return .poor
        }
        if loss >= 0.5 || rtt >= 60 || jitter >= 16 || bwKbps < 6_500 {
            return .fair
        }
        if rtt < 28 && loss < 0.15 && jitter < 10 && bwKbps >= 14_000 {
            return .veryGood
        }
        return .good
    }

    private func ema(_ prev: Double, _ sample: Double, alpha: Double) -> Double {
        prev * (1.0 - alpha) + sample * alpha
    }

    private func appendSliding(_ arr: inout [Double], _ val: Double, maxLen: Int) {
        arr.append(val)
        if arr.count > maxLen {
            arr.removeFirst(arr.count - maxLen)
        }
    }

    private func computeNormalizedVolatility(_ arr: [Double]) -> Double {
        guard arr.count >= 4 else { return 0 }
        let mean = arr.reduce(0, +) / Double(arr.count)
        guard mean > 1 else { return 0 }
        let variance = arr.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(arr.count)
        return sqrt(variance) / mean
    }

    private func clampBitrate(_ val: Int, minVal: Int, maxVal: Int) -> Int {
        let low = min(minVal, maxVal)
        let high = max(minVal, maxVal)
        return max(low, min(high, val))
    }

    private func formatBitrateLabel(_ kbps: Int) -> String {
        kbps >= 1000
            ? String(format: "%.1f Mbps", Double(kbps) / 1000.0)
            : "\(kbps) kbps"
    }
}
