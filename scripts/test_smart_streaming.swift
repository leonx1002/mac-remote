import Foundation

func check(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("[FAIL] \(msg)\n", stderr)
        exit(1)
    }
}

func makeBounds(_ w: Int = 2560, _ h: Int = 1440, _ hz: Int = 60) -> HostDisplayBounds {
    HostDisplayBounds(displayId: 1, width: w, height: h, refreshRateHz: hz)
}

func makeClientCaps(maxW: Int = 2560, maxH: Int = 1440, dpr: Double = 2.0, hz: Int = 60, smart: Bool = true) -> ClientCapabilitiesPayload {
    ClientCapabilitiesPayload(
        maxWidth: maxW,
        maxHeight: maxH,
        dpr: dpr,
        refreshRateHz: hz,
        supportsHevc: false,
        supportsH264: true,
        supportsPointerLock: true,
        touchCapable: false,
        protocolVersion: smart ? 2 : 1,
        features: smart ? ["smart-streaming-v1", "gpu-upscale-v1"] : nil,
        gpuUpscaleSupported: true,
        gpuHardwareAccelerated: true
    )
}

func telemetry(
    fps: Double = 60,
    decodeMs: Double = 5.0,
    drops: Int = 0,
    rttMs: Double = 12.0,
    jitterMs: Double = 2.0,
    lossPct: Double = 0.0,
    bwKbps: Double = 18_000
) -> SanitizedClientTelemetry? {
    SanitizedClientTelemetry.sanitize(ClientTelemetryPayload(
        protocolVersion: 2,
        timestampMs: 1000,
        fps: fps,
        decodeTimeMs: decodeMs,
        framesDropped: drops,
        rttMs: rttMs,
        jitterMs: jitterMs,
        jitterBufferDelayMs: jitterMs * 2,
        packetLossPct: lossPct,
        measuredBitrateKbps: min(bwKbps, 12_000),
        availableDownlinkKbps: bwKbps
    ))
}

func stepRange(
    _ ctrl: SmartStreamingController,
    startSec: TimeInterval,
    count: Int,
    dt: TimeInterval = 1.0,
    build: (Int, TimeInterval) -> SmartControlInput
) -> SmartControlDecision {
    var last: SmartControlDecision!
    for i in 0..<count {
        let t = startSec + Double(i) * dt
        last = ctrl.step(input: build(i, t))
    }
    return last
}

@main
struct SmartStreamingSimRunner {
    static func main() {
        // 1. Very good network conditions -> controlled upgrade 1080p60 -> 1440p60 & respects user caps
        do {
            let ctrl = SmartStreamingController()
            _ = ctrl.updateEnvironment(config: .default, clientCaps: makeClientCaps(), hostBounds: makeBounds(2560, 1440, 60))
            let dec = stepRange(ctrl, startSec: 1, count: 10) { _, t in
                SmartControlInput(
                    now: t, rttMs: 10, hostPacketsLostDelta: 0, hostAvailableOutBps: 30_000_000,
                    encoderTimeMs: 7.0, encoderCpuPct: 28, captureFps: 60, realActivityFps: 30,
                    dirtyCoverage: 0.25, avgEncodedFrameBytes: 18_000, secondsSinceLastInput: 0.2,
                    activeIceType: "host", clientTelemetry: telemetry(rttMs: 10, bwKbps: 28_000)
                )
            }
            check(dec.active, "Scenario 1: Smart Streaming active")
            check(dec.tier == .tier4_1440p60, "Scenario 1: Upgraded to tier4_1440p60 under very good conditions (got \(dec.tier))")
            check(dec.targetHeight == 1440 && dec.targetFps == 60, "Scenario 1: 1440p60 target achieved")
            check(dec.networkGrade == .veryGood, "Scenario 1: Network grade Sehr gut")

            // Enforce user upper cap (e.g. 720p + 30 FPS ceiling must NEVER be exceeded)
            var cappedCfg = StreamConfigPayload.default
            cappedCfg.resolution = "720p"
            cappedCfg.fps = "30"
            let cappedDec = ctrl.updateEnvironment(config: cappedCfg, clientCaps: makeClientCaps(), hostBounds: makeBounds(2560, 1440, 120))
            check(cappedDec.targetHeight <= 720 && cappedDec.targetFps <= 30, "Scenario 1b: User max resolution/FPS ceilings strictly enforced")
            print("[SIM 1] Very good network & user cap enforcement PASSED.")
        }

        // 2. Fluctuating Wi-Fi bandwidth -> anti-oscillation guard prevents ping-ponging
        do {
            let ctrl = SmartStreamingController()
            _ = ctrl.updateEnvironment(config: .default, clientCaps: makeClientCaps(), hostBounds: makeBounds())
            var tiersSeen: [SmartQualityTier] = []
            for i in 0..<24 {
                let swingLow = (i % 4 < 2)
                let bw = swingLow ? 2_200.0 : 22_000.0
                let rtt = swingLow ? 110.0 : 14.0
                let loss = swingLow ? 2.5 : 0.0
                let dec = ctrl.step(input: SmartControlInput(
                    now: Double(i + 1), rttMs: rtt, hostPacketsLostDelta: swingLow ? 8 : 0,
                    hostAvailableOutBps: bw * 1000, encoderTimeMs: 7.5, encoderCpuPct: 30,
                    captureFps: 60, realActivityFps: 24, dirtyCoverage: 0.2,
                    avgEncodedFrameBytes: 12_000, secondsSinceLastInput: 0.5, activeIceType: "srflx",
                    clientTelemetry: telemetry(fps: 45, rttMs: rtt, jitterMs: 26, lossPct: loss, bwKbps: bw)
                ))
                tiersSeen.append(dec.tier)
            }
            var flips = 0
            for idx in 1..<tiersSeen.count where tiersSeen[idx] != tiersSeen[idx - 1] {
                flips += 1
            }
            check(flips <= 4, "Scenario 2: Volatility hysteresis prevented rapid tier oscillation (flips=\(flips))")
            print("[SIM 2] Fluctuating bandwidth anti-oscillation PASSED (flips=\(flips)).")
        }

        // 3. High packet loss -> rapid safe downgrade & bitrate drop
        do {
            let ctrl = SmartStreamingController()
            _ = ctrl.updateEnvironment(config: .default, clientCaps: makeClientCaps(), hostBounds: makeBounds())
            let dec = stepRange(ctrl, startSec: 1, count: 6) { _, t in
                SmartControlInput(
                    now: t, rttMs: 40, hostPacketsLostDelta: 35, hostAvailableOutBps: 5_000_000,
                    encoderTimeMs: 8.0, encoderCpuPct: 30, captureFps: 60, realActivityFps: 25,
                    dirtyCoverage: 0.2, avgEncodedFrameBytes: 12_000, secondsSinceLastInput: 0.3,
                    activeIceType: "srflx", clientTelemetry: telemetry(fps: 40, drops: 12, rttMs: 42, lossPct: 6.5, bwKbps: 3_000)
                )
            }
            check(dec.tier <= .tier2_1080p30 && dec.targetBitrateKbps < 6_000, "Scenario 3: Stepped down cleanly on high packet loss")
            print("[SIM 3] High packet loss stabilization PASSED (tier=\(dec.tier), bitrate=\(dec.targetBitrateKbps)kbps).")
        }

        // 4. High jitter -> lowers FPS / stabilizes instead of chasing high FPS
        do {
            let ctrl = SmartStreamingController()
            _ = ctrl.updateEnvironment(config: .default, clientCaps: makeClientCaps(), hostBounds: makeBounds())
            let dec = stepRange(ctrl, startSec: 1, count: 7) { _, t in
                SmartControlInput(
                    now: t, rttMs: 45, hostPacketsLostDelta: 1, hostAvailableOutBps: 7_500_000,
                    encoderTimeMs: 7.5, encoderCpuPct: 30, captureFps: 60, realActivityFps: 25,
                    dirtyCoverage: 0.2, avgEncodedFrameBytes: 14_000, secondsSinceLastInput: 0.4,
                    activeIceType: "srflx", clientTelemetry: telemetry(fps: 48, rttMs: 48, jitterMs: 48, lossPct: 0.5, bwKbps: 7_500)
                )
            }
            check(dec.tier <= .tier2_1080p30 && dec.targetFps <= 30, "Scenario 4: Reduced FPS cleanly under severe jitter")
            print("[SIM 4] High jitter stabilization PASSED (tier=\(dec.tier), fps=\(dec.targetFps)).")
        }

        // 5. High RTT -> drops tier cleanly
        do {
            let ctrl = SmartStreamingController()
            _ = ctrl.updateEnvironment(config: .default, clientCaps: makeClientCaps(), hostBounds: makeBounds())
            let dec = stepRange(ctrl, startSec: 1, count: 7) { _, t in
                SmartControlInput(
                    now: t, rttMs: 195, hostPacketsLostDelta: 0, hostAvailableOutBps: 4_500_000,
                    encoderTimeMs: 8.0, encoderCpuPct: 30, captureFps: 60, realActivityFps: 25,
                    dirtyCoverage: 0.2, avgEncodedFrameBytes: 10_000, secondsSinceLastInput: 0.4,
                    activeIceType: "relay", clientTelemetry: telemetry(fps: 35, rttMs: 195, jitterMs: 15, lossPct: 0.4, bwKbps: 4_500)
                )
            }
            check(dec.tier <= .tier1_720p30 && dec.networkGrade == .veryPoor, "Scenario 5: Stepped down cleanly on high RTT (got \(dec.tier))")
            print("[SIM 5] High RTT adaptation PASSED (tier=\(dec.tier)).")
        }

        // 6. Overloaded host encoder -> downgrades & holds cooldown ceiling even if network is great
        do {
            let ctrl = SmartStreamingController()
            _ = ctrl.updateEnvironment(config: .default, clientCaps: makeClientCaps(), hostBounds: makeBounds())
            let overloaded = stepRange(ctrl, startSec: 1, count: 5) { _, t in
                SmartControlInput(
                    now: t, rttMs: 5, hostPacketsLostDelta: 0, hostAvailableOutBps: 40_000_000,
                    encoderTimeMs: 19.5, encoderCpuPct: 92, captureFps: 60, realActivityFps: 40,
                    dirtyCoverage: 0.4, avgEncodedFrameBytes: 22_000, secondsSinceLastInput: 0.2,
                    activeIceType: "host", clientTelemetry: telemetry(rttMs: 5, bwKbps: 40_000)
                )
            }
            check(overloaded.tier < .tier3_1080p60, "Scenario 6: Downgraded tier on overloaded encoder (got \(overloaded.tier))")
            // Even when encode drops briefly afterwards, encoder ceiling holds for cooldown window
            let afterRecover = stepRange(ctrl, startSec: 10, count: 10) { _, t in
                SmartControlInput(
                    now: t, rttMs: 5, hostPacketsLostDelta: 0, hostAvailableOutBps: 40_000_000,
                    encoderTimeMs: 7.0, encoderCpuPct: 35, captureFps: 30, realActivityFps: 20,
                    dirtyCoverage: 0.2, avgEncodedFrameBytes: 12_000, secondsSinceLastInput: 0.2,
                    activeIceType: "host", clientTelemetry: telemetry(fps: 30, rttMs: 5, bwKbps: 40_000)
                )
            }
            check(afterRecover.tier <= overloaded.tier, "Scenario 6b: Encoder ceiling held during 45s cooldown")
            print("[SIM 6] Overloaded encoder cooldown PASSED.")
        }

        // 7. Slow client decoder -> detects slow client decode / frame drops and reduces resolution/FPS
        do {
            let ctrl = SmartStreamingController()
            _ = ctrl.updateEnvironment(config: .default, clientCaps: makeClientCaps(), hostBounds: makeBounds())
            let slowDec = stepRange(ctrl, startSec: 1, count: 6) { i, t in
                SmartControlInput(
                    now: t, rttMs: 6, hostPacketsLostDelta: 0, hostAvailableOutBps: 30_000_000,
                    encoderTimeMs: 7.0, encoderCpuPct: 25, captureFps: 60, realActivityFps: 35,
                    dirtyCoverage: 0.3, avgEncodedFrameBytes: 15_000, secondsSinceLastInput: 0.2,
                    activeIceType: "host", clientTelemetry: telemetry(fps: 34, decodeMs: 24.0, drops: (i + 1) * 6, rttMs: 6, bwKbps: 30_000)
                )
            }
            check(slowDec.tier < .tier3_1080p60, "Scenario 7: Slow decoder reduced tier (got \(slowDec.tier))")
            print("[SIM 7] Slow decoder adaptation PASSED (tier=\(slowDec.tier)).")
        }

        // 8. Static screen -> reduces encoding via idleKeepaliveFps and snaps right back on motion/input
        do {
            let ctrl = SmartStreamingController()
            _ = ctrl.updateEnvironment(config: .default, clientCaps: makeClientCaps(), hostBounds: makeBounds())
            let idleDec = stepRange(ctrl, startSec: 1, count: 5) { _, t in
                SmartControlInput(
                    now: t, rttMs: 5, hostPacketsLostDelta: 0, hostAvailableOutBps: 25_000_000,
                    encoderTimeMs: 5.0, encoderCpuPct: 12, captureFps: 60, realActivityFps: 0.0,
                    dirtyCoverage: 0.0, avgEncodedFrameBytes: 4_000, secondsSinceLastInput: t + 2.0,
                    activeIceType: "host", clientTelemetry: telemetry(fps: 60, decodeMs: 3.0, rttMs: 5, bwKbps: 25_000)
                )
            }
            check(idleDec.scene == .staticScreen, "Scenario 8: Classified static screen cleanly")
            check(idleDec.idleKeepaliveFps == 18, "Scenario 8: Reduced idle keepalive rate to 18 FPS")

            // Immediate wake-up on motion/input with zero delay
            let wakeDec = ctrl.step(input: SmartControlInput(
                now: 10, rttMs: 5, hostPacketsLostDelta: 0, hostAvailableOutBps: 25_000_000,
                encoderTimeMs: 6.5, encoderCpuPct: 22, captureFps: 60, realActivityFps: 35,
                dirtyCoverage: 0.25, avgEncodedFrameBytes: 18_000, secondsSinceLastInput: 0.05,
                activeIceType: "host", clientTelemetry: telemetry(fps: 60, rttMs: 5, bwKbps: 25_000)
            ))
            check(wakeDec.scene != .staticScreen && wakeDec.idleKeepaliveFps == nil, "Scenario 8b: Instant wakeup back to full FPS on motion")
            print("[SIM 8] Static screen keepalive & instant wakeup PASSED.")
        }

        // 9. Rapid high motion / gaming -> Gaming scene, maintainFramerate, queueDepth 1
        do {
            let ctrl = SmartStreamingController()
            _ = ctrl.updateEnvironment(config: .default, clientCaps: makeClientCaps(), hostBounds: makeBounds())
            let gameDec = ctrl.step(input: SmartControlInput(
                now: 2, rttMs: 12, hostPacketsLostDelta: 0, hostAvailableOutBps: 22_000_000,
                encoderTimeMs: 7.5, encoderCpuPct: 35, captureFps: 60, realActivityFps: 58,
                dirtyCoverage: 0.72, avgEncodedFrameBytes: 34_000, secondsSinceLastInput: 0.02,
                activeIceType: "host", clientTelemetry: telemetry(fps: 60, rttMs: 12, bwKbps: 22_000)
            ))
            check(gameDec.scene == .gamingMotion, "Scenario 9: Rapid motion classified as Gaming / Bewegung")
            check(!gameDec.maintainResolution && gameDec.queueDepth == 1 && gameDec.lowLatencyEncoder, "Scenario 9: Gaming prioritizes FPS and lowest queue depth")
            print("[SIM 9] Fast motion / gaming optimization PASSED.")
        }

        // 10 & 11. Wi-Fi switch, ICE path shift, Reconnect & Capture Apply Failure fallback
        do {
            let ctrl = SmartStreamingController()
            _ = ctrl.updateEnvironment(config: .default, clientCaps: makeClientCaps(), hostBounds: makeBounds())
            _ = stepRange(ctrl, startSec: 1, count: 8) { _, t in
                SmartControlInput(
                    now: t, rttMs: 8, hostPacketsLostDelta: 0, hostAvailableOutBps: 25_000_000,
                    encoderTimeMs: 6.5, encoderCpuPct: 22, captureFps: 60, realActivityFps: 25,
                    dirtyCoverage: 0.2, avgEncodedFrameBytes: 12_000, secondsSinceLastInput: 0.5,
                    activeIceType: "host", clientTelemetry: telemetry(rttMs: 8, bwKbps: 25_000)
                )
            }
            ctrl.markDecisionAppliedSucceeded()

            // Switch from LAN ("host") to congested mobile hotspot ("relay")
            let shifted = ctrl.step(input: SmartControlInput(
                now: 12, rttMs: 130, hostPacketsLostDelta: 10, hostAvailableOutBps: 2_800_000,
                encoderTimeMs: 7.0, encoderCpuPct: 25, captureFps: 60, realActivityFps: 20,
                dirtyCoverage: 0.15, avgEncodedFrameBytes: 9_000, secondsSinceLastInput: 0.5,
                activeIceType: "relay", clientTelemetry: telemetry(fps: 30, rttMs: 135, jitterMs: 28, lossPct: 2.2, bwKbps: 2_600)
            ))
            check(shifted.tier <= .tier2_1080p30 || ctrl.statusSnapshot().lastAdjustmentReason.contains("Pfadwechsel"), "Scenario 10: Network switch resets EMA immediately without lagging")

            ctrl.notifyReconnectOrNetworkShift(now: 15)
            let snapAfterReconnect = ctrl.statusSnapshot()
            check(snapAfterReconnect.targetHeight <= 1080, "Scenario 11: Reconnect stabilizes gracefully at <= 1080p")

            let fallback = ctrl.recordApplyFailure(now: 16, detail: "Test-Fehler")
            check(fallback.reason.contains("Fallback"), "Scenario 11b: Failure cleanly triggered fallback to last working config")
            print("[SIM 10 & 11] Wi-Fi/path transition, reconnect, and fallback PASSED.")
        }

        // 12. Legacy client without Smart Streaming + corrupt telemetry sanitization rejection
        do {
            let ctrl = SmartStreamingController()
            let legacyDec = ctrl.updateEnvironment(
                config: .default,
                clientCaps: makeClientCaps(smart: false),
                hostBounds: makeBounds()
            )
            check(!legacyDec.active, "Scenario 12: Smart Streaming stays disabled for legacy v1 client")
            check(!ctrl.statusSnapshot().enabled && !ctrl.statusSnapshot().active, "Scenario 12b: Status reflects disabled for legacy client")

            let invalid1 = SanitizedClientTelemetry.sanitize(ClientTelemetryPayload(
                protocolVersion: 2, timestampMs: 1, fps: 9999, decodeTimeMs: 4,
                framesDropped: 0, rttMs: 10, jitterMs: 2, jitterBufferDelayMs: 4,
                packetLossPct: 0, measuredBitrateKbps: 5000, availableDownlinkKbps: 5000
            ))
            let invalid2 = SanitizedClientTelemetry.sanitize(ClientTelemetryPayload(
                protocolVersion: 2, timestampMs: 1, fps: .nan, decodeTimeMs: -10,
                framesDropped: 0, rttMs: 10, jitterMs: 2, jitterBufferDelayMs: 4,
                packetLossPct: 200, measuredBitrateKbps: 5000, availableDownlinkKbps: 5000
            ))
            check(invalid1 == nil && invalid2 == nil, "Scenario 12c: Corrupt/out-of-bounds telemetry rejected cleanly")
            print("[SIM 12] Legacy client fallback & telemetry sanitization PASSED.")
        }

        print("[SIM] ALL 12 SMART STREAMING SIMULATION SCENARIOS PASSED!")
    }
}
