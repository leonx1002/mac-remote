import Foundation
import AppKit
import WebRTC
import CoreVideo

struct ActiveClientSessionInfo: Identifiable {
    let id: String
    let deviceName: String
    let deviceType: String
    let clientIP: String
    let connectedAt: Date
    var state: String
}

protocol WebRTCManagerObserver: AnyObject {
    func webRTCManagerDidUpdateSessions(_ sessions: [ActiveClientSessionInfo])
    func webRTCManagerDidRequestApproval(sessionId: String, deviceName: String, clientIP: String)
    func webRTCManagerDidReportCaptureError(_ message: String)
}

final class WebRTCManager: NSObject, ScreenCapturerDelegate {
    weak var observer: WebRTCManagerObserver?

    private let configStore: ConfigStore
    private let capturer: ScreenCapturer
    private let inputInjector: InputInjector
    private let encoderTelemetry = EncoderTelemetry()
    private let encoderFactory: VideoToolboxEncoderFactory
    private let factory: RTCPeerConnectionFactory
    private let videoSource: RTCVideoSource
    private let videoTrack: RTCVideoTrack

    private let sessionLock = NSLock()
    private var peers: [String: PeerSession] = [:]
    private var pendingApprovals: [String: (deviceName: String, clientIP: String, config: StreamConfigPayload, caps: ClientCapabilitiesPayload?, sendSignal: ([String: Any]) -> Void)] = [:]
    private var appNapActivity: NSObjectProtocol?
    private var statsTimer: DispatchSourceTimer?
    private let smartController = SmartStreamingController()
    private var currentConfig: StreamConfigPayload = .default
    private var currentClientCaps: ClientCapabilitiesPayload?
    private var latestDecision: SmartControlDecision?
    private var latestClientTelemetry: SanitizedClientTelemetry?
    private var activeDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var lastSmartStepNs: Int64 = 0
    private var captureStarted = false
    private lazy var videoCapturer = RTCVideoCapturer(delegate: videoSource)

    init(configStore: ConfigStore, useSyntheticSource: Bool) {
        self.configStore = configStore
        self.capturer = ScreenCapturer(useSyntheticSource: useSyntheticSource)
        self.inputInjector = InputInjector()
        self.encoderFactory = VideoToolboxEncoderFactory(telemetry: encoderTelemetry)

        RTCInitializeSSL()
        self.factory = RTCPeerConnectionFactory(
            encoderFactory: self.encoderFactory,
            decoderFactory: RTCDefaultVideoDecoderFactory()
        )
        // Use real-time video mode (forScreenCast: false) so WebRTC does not enforce a 1.5s screenshare jitter buffer or throttle FPS
        self.videoSource = self.factory.videoSource(forScreenCast: false)
        self.videoTrack = self.factory.videoTrack(with: self.videoSource, trackId: "mac-screen-video")

        super.init()
        self.capturer.delegate = self
    }

    deinit {
        disconnectAll(reason: "Host beendet")
        RTCCleanupSSL()
    }

    func startSession(
        sessionId: String,
        deviceName: String,
        deviceType: String,
        clientIP: String,
        bypassManualApproval: Bool = false,
        config: StreamConfigPayload,
        clientCapabilities: ClientCapabilitiesPayload?,
        sendSignal: @escaping ([String: Any]) -> Void
    ) {
        if configStore.config.requireManualApproval && !bypassManualApproval {
            sessionLock.lock()
            pendingApprovals[sessionId] = (deviceName, clientIP, config, clientCapabilities, sendSignal)
            sessionLock.unlock()
            sendSignal(["type": "awaiting_approval", "message": "Warte auf Bestätigung auf dem Mac…"])
            observer?.webRTCManagerDidRequestApproval(sessionId: sessionId, deviceName: deviceName, clientIP: clientIP)
            return
        }

        beginNegotiation(
            sessionId: sessionId,
            deviceName: deviceName,
            deviceType: deviceType,
            clientIP: clientIP,
            config: config,
            clientCapabilities: clientCapabilities,
            sendSignal: sendSignal
        )
    }

    func approvePending(sessionId: String, approved: Bool) {
        sessionLock.lock()
        guard let pending = pendingApprovals.removeValue(forKey: sessionId) else {
            sessionLock.unlock()
            return
        }
        sessionLock.unlock()

        if !approved {
            pending.sendSignal(["type": "approval_denied", "message": "Verbindungsanfrage auf dem Mac abgelehnt."])
            return
        }

        beginNegotiation(
            sessionId: sessionId,
            deviceName: pending.deviceName,
            deviceType: "remote",
            clientIP: pending.clientIP,
            config: pending.config,
            clientCapabilities: pending.caps,
            sendSignal: pending.sendSignal
        )
    }

    private func beginNegotiation(
        sessionId: String,
        deviceName: String,
        deviceType: String,
        clientIP: String,
        config: StreamConfigPayload,
        clientCapabilities: ClientCapabilitiesPayload?,
        sendSignal: @escaping ([String: Any]) -> Void
    ) {
        applyStreamConfig(config, clientCaps: clientCapabilities)

        let rtcConfig = RTCConfiguration()
        rtcConfig.sdpSemantics = .unifiedPlan
        rtcConfig.bundlePolicy = .maxBundle
        rtcConfig.rtcpMuxPolicy = .require
        rtcConfig.continualGatheringPolicy = .gatherContinually
        rtcConfig.iceServers = configStore.config.iceServers.map { s in
            if let u = s.username, let c = s.credential, !u.isEmpty {
                return RTCIceServer(urlStrings: s.urls, username: u, credential: c)
            }
            return RTCIceServer(urlStrings: s.urls)
        }

        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let session = PeerSession(
            id: sessionId,
            deviceName: deviceName,
            deviceType: deviceType,
            clientIP: clientIP,
            inputInjector: inputInjector,
            capturer: capturer,
            encoderFactory: encoderFactory,
            sendSignal: sendSignal,
            onConfigUpdate: { [weak self] nextConfig in
                self?.applyStreamConfig(nextConfig, clientCaps: nil)
            },
            onClientTelemetry: { [weak self] telemetry in
                self?.sessionLock.withLock {
                    self?.latestClientTelemetry = telemetry
                }
            },
            onRejectedTelemetry: { [weak self] in
                self?.smartController.recordRejectedTelemetry()
            },
            onNetworkEvent: { [weak self] reason in
                let nowSec = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000.0
                self?.smartController.notifyReconnectOrNetworkShift(now: nowSec, reason: reason)
            },
            onClosed: { [weak self] sid in
                self?.removeSession(sid)
            }
        )

        guard let pc = factory.peerConnection(with: rtcConfig, constraints: constraints, delegate: session) else {
            sendSignal(["type": "error", "message": "PeerConnection konnte nicht erstellt werden."])
            return
        }
        session.attachPeerConnection(pc, videoTrack: videoTrack, preferredCodec: config.codec)

        sessionLock.lock()
        peers[sessionId] = session
        let shouldStartCapture = !captureStarted
        captureStarted = true
        if appNapActivity == nil {
            appNapActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .latencyCritical],
                reason: "Active Mac Remote streaming session"
            )
        }
        sessionLock.unlock()

        startStatsLoopIfNeeded()
        notifyObservers()

        if shouldStartCapture {
            Task { [weak self] in
                guard let self else { return }
                let profile = self.activeCaptureProfile()
                do {
                    try await self.capturer.start(profile: profile)
                    self.smartController.markDecisionAppliedSucceeded()
                } catch {
                    self.sessionLock.withLock {
                        self.captureStarted = false
                    }
                    self.observer?.webRTCManagerDidReportCaptureError(error.localizedDescription)
                    sendSignal(["type": "error", "message": "Bildschirmaufnahme fehlgeschlagen (Berechtigung prüfen): \(error.localizedDescription)"])
                }
            }
        }

        // Negotiate user's chosen codec (default: H.264 High CABAC with zero B-frames for sub-10ms HW encode)
        session.createAndSendOffer(preferredCodec: config.codec)
        applyLatestDecisionToPeers()
    }

    func handleAnswer(sessionId: String, sdp: String) {
        sessionLock.lock()
        let peer = peers[sessionId]
        sessionLock.unlock()
        peer?.setRemoteAnswer(sdp: sdp)
    }

    func handleIceCandidate(sessionId: String, candidate: String, sdpMid: String?, sdpMLineIndex: Int32) {
        sessionLock.lock()
        let peer = peers[sessionId]
        sessionLock.unlock()
        peer?.addIceCandidate(candidate: candidate, sdpMid: sdpMid, sdpMLineIndex: sdpMLineIndex)
    }

    func updateConfig(sessionId: String, config: StreamConfigPayload) {
        applyStreamConfig(config, clientCaps: nil)
    }

    func removeSession(_ sessionId: String) {
        sessionLock.lock()
        pendingApprovals.removeValue(forKey: sessionId)
        let removed = peers.removeValue(forKey: sessionId)
        let remaining = peers.count
        sessionLock.unlock()

        removed?.close()
        inputInjector.releaseAll()

        if remaining == 0 {
            stopIdleResources()
        }
        notifyObservers()
    }

    func disconnectAll(reason: String = "Alle Sitzungen auf dem Mac beendet.") {
        sessionLock.lock()
        let allPeers = Array(peers.values)
        let allPending = Array(pendingApprovals.values)
        peers.removeAll()
        pendingApprovals.removeAll()
        sessionLock.unlock()

        for p in allPending {
            p.sendSignal(["type": "session_terminated", "reason": reason])
        }
        for peer in allPeers {
            peer.sendSignal(["type": "session_terminated", "reason": reason])
            peer.close()
        }
        inputInjector.releaseAll()
        stopIdleResources()
        notifyObservers()
    }

    func activeSessions() -> [ActiveClientSessionInfo] {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return peers.values.map {
            ActiveClientSessionInfo(
                id: $0.id,
                deviceName: $0.deviceName,
                deviceType: $0.deviceType,
                clientIP: $0.clientIP,
                connectedAt: $0.connectedAt,
                state: $0.stateLabel
            )
        }
    }

    // MARK: - Smart Streaming Config & Adaptive Control
    private func currentHostDisplayBounds() -> HostDisplayBounds {
        let displays = SystemCapabilities.queryDisplays()
        let main = displays.first(where: { $0.isMain }) ?? displays.first
        let bounds = HostDisplayBounds(
            displayId: main?.id ?? CGMainDisplayID(),
            width: main?.width ?? 1920,
            height: main?.height ?? 1080,
            refreshRateHz: max(30, main?.refreshRateHz ?? 60)
        )
        sessionLock.withLock { activeDisplayID = bounds.displayId }
        return bounds
    }

    private func activeCaptureProfile() -> CaptureProfile {
        let (cfg, dec, dispId) = sessionLock.withLock { (currentConfig, latestDecision, activeDisplayID) }
        let fallback = currentHostDisplayBounds()
        let targetDispId = dispId != 0 ? dispId : fallback.displayId
        return CaptureProfile(
            displayID: targetDispId,
            width: dec?.targetWidth ?? min(1920, fallback.width),
            height: dec?.targetHeight ?? min(1080, fallback.height),
            fps: dec?.targetFps ?? min(60, fallback.refreshRateHz),
            showsCursor: !(cfg.hideRemoteCursor ?? false),
            queueDepth: dec?.queueDepth ?? 1
        )
    }

    private func applyStreamConfig(_ config: StreamConfigPayload, clientCaps: ClientCapabilitiesPayload?) {
        let bounds = currentHostDisplayBounds()
        let supportsSmart = sessionLock.withLock { () -> Bool in
            if let caps = clientCaps {
                self.currentClientCaps = caps
            }
            return self.currentClientCaps?.supportsSmartStreaming ?? true
        }
        let validated = config.validated(clientSupportsSmart: supportsSmart)
        let decision = smartController.updateEnvironment(config: validated, clientCaps: clientCaps, hostBounds: bounds)

        let running = sessionLock.withLock { () -> Bool in
            self.currentConfig = validated
            self.latestDecision = decision
            return captureStarted
        }

        encoderFactory.hardwareEncodingEnabled = validated.hardwareEncoding
        encoderFactory.lowLatencyMode = decision.lowLatencyEncoder
        inputInjector.setDisplayID(bounds.displayId)
        capturer.setIdleKeepaliveFps(decision.idleKeepaliveFps)

        if running {
            let profile = CaptureProfile(
                displayID: bounds.displayId,
                width: decision.targetWidth,
                height: decision.targetHeight,
                fps: decision.targetFps,
                showsCursor: !(validated.hideRemoteCursor ?? false),
                queueDepth: decision.queueDepth
            )
            Task { [weak self] in
                guard let self else { return }
                let ok = await self.capturer.reconfigure(profile: profile)
                if ok {
                    self.smartController.markDecisionAppliedSucceeded()
                } else {
                    let nowSec = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000.0
                    let fallback = self.smartController.recordApplyFailure(now: nowSec, detail: "Capture-Konfiguration")
                    self.applyDecisionToRuntime(fallback)
                }
            }
        }
        applyLatestDecisionToPeers()
    }

    private func applyLatestDecisionToPeers() {
        let (dec, activePeers) = sessionLock.withLock { (latestDecision, Array(peers.values)) }
        guard let dec else { return }
        for peer in activePeers {
            peer.applyEncodingParameters(
                targetBitrateBps: dec.targetBitrateKbps * 1000,
                minBitrateBps: dec.minBitrateKbps * 1000,
                maxFramerate: dec.targetFps,
                maintainResolution: dec.maintainResolution
            )
        }
    }

    private func applyDecisionToRuntime(_ decision: SmartControlDecision) {
        let (cfg, dispId, running) = sessionLock.withLock { () -> (StreamConfigPayload, CGDirectDisplayID, Bool) in
            latestDecision = decision
            return (currentConfig, activeDisplayID, captureStarted)
        }
        encoderFactory.lowLatencyMode = decision.lowLatencyEncoder
        if decision.keepaliveChanged {
            capturer.setIdleKeepaliveFps(decision.idleKeepaliveFps)
        }
        if decision.encoderParametersChanged || decision.captureGeometryChanged {
            applyLatestDecisionToPeers()
        }
        if running && decision.captureGeometryChanged {
            let profile = CaptureProfile(
                displayID: dispId != 0 ? dispId : CGMainDisplayID(),
                width: decision.targetWidth,
                height: decision.targetHeight,
                fps: decision.targetFps,
                showsCursor: !(cfg.hideRemoteCursor ?? false),
                queueDepth: decision.queueDepth
            )
            Task { [weak self] in
                guard let self else { return }
                let ok = await self.capturer.reconfigure(profile: profile)
                if ok {
                    self.smartController.markDecisionAppliedSucceeded()
                } else {
                    let nowSec = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000.0
                    let fallback = self.smartController.recordApplyFailure(now: nowSec, detail: "Auflösung/FPS")
                    self.sessionLock.withLock { self.latestDecision = fallback }
                    self.applyLatestDecisionToPeers()
                }
            }
        } else {
            smartController.markDecisionAppliedSucceeded()
        }
    }

    // MARK: - Stats & Smart Streaming Closed-Loop
    private func startStatsLoopIfNeeded() {
        sessionLock.lock()
        if statsTimer != nil {
            sessionLock.unlock()
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
        statsTimer = timer
        sessionLock.unlock()

        timer.setEventHandler { [weak self] in
            self?.tickStatsAndAdapt()
        }
        timer.resume()
    }

    private func tickStatsAndAdapt() {
        let (activePeers, clientTelemetry, currentTargetKbps) = sessionLock.withLock {
            (Array(peers.values), latestClientTelemetry, latestDecision?.targetBitrateKbps ?? 9_500)
        }
        guard !activePeers.isEmpty else { return }

        let encSnap = encoderTelemetry.snapshot()
        let capSnap = capturer.telemetrySnapshot()
        let capProfile = capturer.activeProfile()
        let cpuPct = SystemCapabilities.currentCpuUsagePct()
        let smartSnap = smartController.statusSnapshot()
        let scaleFactor = Double(capProfile.height) / Double(max(1, currentHostDisplayBounds().height))

        let primaryPeerId = activePeers.first?.id
        for peer in activePeers {
            peer.updateEncodeHints(encodeMs: encSnap.encodeTimeMs, captureFps: capSnap.captureFps)
            let payload: [String: Any] = [
                "type": "host_stats",
                "captureFps": (capSnap.captureFps * 10).rounded() / 10,
                "encodedFps": encSnap.encodedFps,
                "encodeTimeMs": encSnap.encodeTimeMs,
                "targetBitrateKbps": currentTargetKbps,
                "width": capProfile.width,
                "height": capProfile.height,
                "codec": encSnap.codecName,
                "hardwareAccelerated": encSnap.hardwareAccelerated,
                "cpuUsagePct": cpuPct,
                "droppedCaptureFrames": capSnap.droppedFrames,
                "activeResolutionLabel": "\(capProfile.width)x\(capProfile.height)",
                "adaptiveScaleFactor": (scaleFactor * 100).rounded() / 100,
                "smartStreaming": smartSnap.toDictionary()
            ]
            peer.sendControlJSON(payload)

            guard peer.id == primaryPeerId else { continue }
            peer.collectNetworkStats { [weak self] rttMs, packetsLostDelta, availableOutBps, activeIceType in
                guard let self else { return }
                let nowNs = Int64(DispatchTime.now().uptimeNanoseconds)
                let shouldRunStep = self.sessionLock.withLock { () -> Bool in
                    guard nowNs &- self.lastSmartStepNs >= 950_000_000 else { return false }
                    self.lastSmartStepNs = nowNs
                    return true
                }
                guard shouldRunStep else { return }

                let nowSec = Double(nowNs) / 1_000_000_000.0
                let latestCap = self.capturer.telemetrySnapshot()
                let latestEnc = self.encoderTelemetry.snapshot()
                let input = SmartControlInput(
                    now: nowSec,
                    rttMs: rttMs,
                    hostPacketsLostDelta: packetsLostDelta,
                    hostAvailableOutBps: availableOutBps,
                    encoderTimeMs: latestEnc.encodeTimeMs,
                    encoderCpuPct: SystemCapabilities.currentCpuUsagePct(),
                    captureFps: latestCap.captureFps,
                    realActivityFps: latestCap.realActivityFps,
                    dirtyCoverage: latestCap.dirtyCoverage,
                    avgEncodedFrameBytes: latestEnc.avgFrameBytes,
                    secondsSinceLastInput: self.inputInjector.secondsSinceLastInput(),
                    activeIceType: activeIceType,
                    clientTelemetry: clientTelemetry
                )
                let decision = self.smartController.step(input: input)
                self.applyDecisionToRuntime(decision)
            }
        }
    }

    private func stopIdleResources() {
        sessionLock.lock()
        let timer = statsTimer
        statsTimer = nil
        let activity = appNapActivity
        appNapActivity = nil
        let wasCapturing = captureStarted
        captureStarted = false
        sessionLock.unlock()

        timer?.cancel()
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
        }
        if wasCapturing {
            Task { [weak self] in
                await self?.capturer.stop()
            }
        }
    }

    private func notifyObservers() {
        let list = activeSessions()
        DispatchQueue.main.async { [weak self] in
            self?.observer?.webRTCManagerDidUpdateSessions(list)
        }
    }

    // MARK: - ScreenCapturerDelegate
    func screenCapturer(_ capturer: ScreenCapturer, didCapture pixelBuffer: CVPixelBuffer, timestampNs: Int64) {
        let rtcBuffer = RTCCVPixelBuffer(pixelBuffer: pixelBuffer)
        let frame = RTCVideoFrame(buffer: rtcBuffer, rotation: ._0, timeStampNs: timestampNs)
        videoSource.capturer(videoCapturer, didCapture: frame)
    }

    func screenCapturer(_ capturer: ScreenCapturer, didFail error: Error) {
        observer?.webRTCManagerDidReportCaptureError(error.localizedDescription)
    }

    func screenCapturerDidDropFrame(_ capturer: ScreenCapturer) {}
}

// MARK: - Per-Client PeerSession
private final class PeerSession: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    let id: String
    let deviceName: String
    let deviceType: String
    let clientIP: String
    let connectedAt = Date()
    private(set) var stateLabel: String = "Verbinde…"

    private let inputInjector: InputInjector
    private let capturer: ScreenCapturer
    private let encoderFactory: VideoToolboxEncoderFactory
    let sendSignal: ([String: Any]) -> Void
    private let onConfigUpdate: (StreamConfigPayload) -> Void
    private let onClientTelemetry: (SanitizedClientTelemetry) -> Void
    private let onRejectedTelemetry: () -> Void
    private let onNetworkEvent: (String) -> Void
    private let onClosed: (String) -> Void

    private var peerConnection: RTCPeerConnection?
    private var videoSender: RTCRtpSender?
    private var inputChannel: RTCDataChannel?
    private var controlChannel: RTCDataChannel?

    private var lastPacketsLost: Int64 = 0
    private var latestEncodeMs: Double = 0
    private var latestCaptureFps: Double = 0
    private let statsLock = NSLock()

    init(
        id: String,
        deviceName: String,
        deviceType: String,
        clientIP: String,
        inputInjector: InputInjector,
        capturer: ScreenCapturer,
        encoderFactory: VideoToolboxEncoderFactory,
        sendSignal: @escaping ([String: Any]) -> Void,
        onConfigUpdate: @escaping (StreamConfigPayload) -> Void,
        onClientTelemetry: @escaping (SanitizedClientTelemetry) -> Void,
        onRejectedTelemetry: @escaping () -> Void,
        onNetworkEvent: @escaping (String) -> Void,
        onClosed: @escaping (String) -> Void
    ) {
        self.id = id
        self.deviceName = deviceName
        self.deviceType = deviceType
        self.clientIP = clientIP
        self.inputInjector = inputInjector
        self.capturer = capturer
        self.encoderFactory = encoderFactory
        self.sendSignal = sendSignal
        self.onConfigUpdate = onConfigUpdate
        self.onClientTelemetry = onClientTelemetry
        self.onRejectedTelemetry = onRejectedTelemetry
        self.onNetworkEvent = onNetworkEvent
        self.onClosed = onClosed
        super.init()
    }

    func attachPeerConnection(_ pc: RTCPeerConnection, videoTrack: RTCVideoTrack, preferredCodec: String) {
        self.peerConnection = pc

        let initParams = RTCRtpTransceiverInit()
        initParams.direction = .sendOnly
        initParams.streamIds = ["mac-remote-stream"]
        let enc = RTCRtpEncodingParameters()
        enc.isActive = true
        enc.maxBitrateBps = NSNumber(value: 14_000_000)
        enc.minBitrateBps = NSNumber(value: 1_000_000)
        enc.maxFramerate = NSNumber(value: 60)
        enc.networkPriority = .high
        enc.bitratePriority = 4.0
        initParams.sendEncodings = [enc]
        if let transceiver = pc.addTransceiver(with: videoTrack, init: initParams) {
            self.videoSender = transceiver.sender
        }

        // Unordered unreliable DataChannel for low-latency pointer/scroll/ping
        let inputCfg = RTCDataChannelConfiguration()
        inputCfg.isOrdered = false
        inputCfg.maxRetransmits = 0
        if let ch = pc.dataChannel(forLabel: "input", configuration: inputCfg) {
            ch.delegate = self
            self.inputChannel = ch
        }

        // Ordered reliable DataChannel for keyboard/config/stats
        let ctrlCfg = RTCDataChannelConfiguration()
        ctrlCfg.isOrdered = true
        if let ch = pc.dataChannel(forLabel: "control", configuration: ctrlCfg) {
            ch.delegate = self
            self.controlChannel = ch
        }
    }

    func createAndSendOffer(preferredCodec: String) {
        guard let pc = peerConnection else { return }
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        pc.offer(for: constraints) { [weak self, weak pc] sdp, error in
            guard let self, let pc, let sdp else {
                self?.sendSignal(["type": "error", "message": "SDP Offer fehlgeschlagen: \(error?.localizedDescription ?? "unbekannt")"])
                return
            }
            let tunedSdp = Self.preferCodecInSdp(sdp.sdp, preferredCodec: preferredCodec)
            let localDesc = RTCSessionDescription(type: .offer, sdp: tunedSdp)
            pc.setLocalDescription(localDesc) { [weak self] setErr in
                if let setErr {
                    self?.sendSignal(["type": "error", "message": "setLocalDescription fehlgeschlagen: \(setErr.localizedDescription)"])
                    return
                }
                self?.sendSignal(["type": "offer", "sdp": tunedSdp])
            }
        }
    }

    func setRemoteAnswer(sdp: String) {
        let desc = RTCSessionDescription(type: .answer, sdp: sdp)
        peerConnection?.setRemoteDescription(desc) { [weak self] err in
            if let err {
                self?.sendSignal(["type": "error", "message": "setRemoteDescription fehlgeschlagen: \(err.localizedDescription)"])
            } else {
                // Re-emit latest frame immediately in case the desktop is currently static
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120)) {
                    self?.capturer.resendLastFrameIfNeeded()
                }
            }
        }
    }

    func addIceCandidate(candidate: String, sdpMid: String?, sdpMLineIndex: Int32) {
        let ice = RTCIceCandidate(sdp: candidate, sdpMLineIndex: sdpMLineIndex, sdpMid: sdpMid)
        peerConnection?.add(ice) { _ in }
    }

    func applyEncodingParameters(targetBitrateBps: Int, minBitrateBps: Int, maxFramerate: Int, maintainResolution: Bool = false) {
        guard let sender = videoSender else { return }
        let safeMax = max(800_000, min(50_000_000, targetBitrateBps))
        let safeMin = max(500_000, min(safeMax, minBitrateBps))
        let params = sender.parameters
        params.degradationPreference = NSNumber(value: (maintainResolution ? RTCDegradationPreference.maintainResolution : RTCDegradationPreference.maintainFramerate).rawValue)
        for enc in params.encodings {
            enc.maxBitrateBps = NSNumber(value: safeMax)
            enc.minBitrateBps = NSNumber(value: safeMin)
            enc.maxFramerate = NSNumber(value: maxFramerate)
            enc.networkPriority = .high
            enc.bitratePriority = 4.0
        }
        sender.parameters = params
        peerConnection?.setBweMinBitrateBps(
            NSNumber(value: safeMin),
            currentBitrateBps: NSNumber(value: safeMax),
            maxBitrateBps: NSNumber(value: safeMax)
        )
    }

    func updateEncodeHints(encodeMs: Double, captureFps: Double) {
        statsLock.lock()
        latestEncodeMs = encodeMs
        latestCaptureFps = captureFps
        statsLock.unlock()
    }

    func sendControlJSON(_ dict: [String: Any]) {
        guard let ch = controlChannel, ch.readyState == .open else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        ch.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    func collectNetworkStats(completion: @escaping (_ rttMs: Double, _ packetsLostDelta: Int64, _ availableOutBps: Double?, _ activeIceType: String) -> Void) {
        guard let pc = peerConnection else { return }
        pc.statistics { [weak self] report in
            guard let self else { return }
            var rttMs: Double = 0
            var totalLost: Int64 = 0
            var availableOutBps: Double?
            var candidateTypes: [String: String] = [:]
            var activeIceType = ""

            for stat in report.statistics.values {
                if stat.type == "remote-candidate" || stat.type == "local-candidate",
                   let cType = stat.values["candidateType"] as? String {
                    candidateTypes[stat.id] = cType
                }
            }

            for stat in report.statistics.values {
                if stat.type == "candidate-pair",
                   (stat.values["state"] as? String) == "succeeded",
                   (stat.values["nominated"] as? NSNumber)?.boolValue == true {
                    if let rttSec = (stat.values["currentRoundTripTime"] as? NSNumber)?.doubleValue {
                        rttMs = rttSec * 1000.0
                    }
                    if let bwe = (stat.values["availableOutgoingBitrate"] as? NSNumber)?.doubleValue {
                        availableOutBps = bwe
                    }
                    if let remId = stat.values["remoteCandidateId"] as? String,
                       let remType = candidateTypes[remId] {
                        activeIceType = remType
                    } else if let locId = stat.values["localCandidateId"] as? String,
                              let locType = candidateTypes[locId] {
                        activeIceType = locType
                    }
                } else if stat.type == "remote-inbound-rtp",
                          (stat.values["kind"] as? String) == "video" {
                    if let lost = (stat.values["packetsLost"] as? NSNumber)?.int64Value {
                        totalLost = max(totalLost, lost)
                    }
                    if rttMs == 0, let rttSec = (stat.values["roundTripTime"] as? NSNumber)?.doubleValue {
                        rttMs = rttSec * 1000.0
                    }
                }
            }

            self.statsLock.lock()
            let delta = max(0, totalLost - self.lastPacketsLost)
            self.lastPacketsLost = totalLost
            self.statsLock.unlock()

            completion(rttMs, delta, availableOutBps, activeIceType)
        }
    }

    func close() {
        inputChannel?.delegate = nil
        controlChannel?.delegate = nil
        inputChannel?.close()
        controlChannel?.close()
        peerConnection?.delegate = nil
        peerConnection?.close()
        peerConnection = nil
    }

    private static func preferCodecInSdp(_ sdp: String, preferredCodec: String) -> String {
        var lines = sdp.components(separatedBy: "\r\n")
        var h264Pts: [String] = []
        var baselinePts: [String] = []
        var highMainPts: [String] = []
        var vp9Pts: [String] = []
        var av1Pts: [String] = []
        var vp8Pts: [String] = []
        var rtxMap: [String: String] = [:]

        for line in lines {
            if line.hasPrefix("a=rtpmap:") {
                let pt = line.dropFirst("a=rtpmap:".count).split(separator: " ").first.map(String.init)
                guard let pt else { continue }
                if line.contains("H264/90000") {
                    h264Pts.append(pt)
                } else if line.contains("VP9/90000") {
                    vp9Pts.append(pt)
                } else if line.contains("AV1/90000") {
                    av1Pts.append(pt)
                } else if line.contains("VP8/90000") {
                    vp8Pts.append(pt)
                }
            } else if line.hasPrefix("a=fmtp:"), line.contains("apt=") {
                let parts = line.dropFirst("a=fmtp:".count).split(separator: " ")
                if let rtxPt = parts.first,
                   let aptPart = parts.dropFirst().first(where: { $0.hasPrefix("apt=") }) {
                    let apt = String(aptPart.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                    rtxMap[apt] = String(rtxPt)
                }
            }
        }

        for line in lines where line.hasPrefix("a=fmtp:") {
            let pt = String(line.dropFirst("a=fmtp:".count).split(separator: " ").first ?? "")
            guard h264Pts.contains(pt) else { continue }
            if line.contains("profile-level-id=42") {
                baselinePts.append(pt)
            } else {
                highMainPts.append(pt)
            }
        }

        let orderedH264High = highMainPts + baselinePts
        let orderedH264Base = baselinePts + highMainPts
        let allVideoCodecs: [String]
        switch preferredCodec.lowercased() {
        case "vp9":
            allVideoCodecs = vp9Pts + orderedH264High + av1Pts + vp8Pts
        case "av1":
            allVideoCodecs = av1Pts + vp9Pts + orderedH264High + vp8Pts
        case "vp8":
            allVideoCodecs = vp8Pts + orderedH264High + vp9Pts + av1Pts
        case "h264-baseline":
            allVideoCodecs = orderedH264Base + vp9Pts + vp8Pts + av1Pts
        default: // "auto", "h264"
            allVideoCodecs = orderedH264High + vp9Pts + av1Pts + vp8Pts
        }

        let allKnownVideo = Set(h264Pts + vp9Pts + av1Pts + vp8Pts)
        for i in lines.indices {
            if lines[i].hasPrefix("a=fmtp:") {
                let pt = String(lines[i].dropFirst("a=fmtp:".count).split(separator: " ").first ?? "")
                if allKnownVideo.contains(pt) && !lines[i].contains("x-google-start-bitrate") {
                    lines[i] += ";x-google-min-bitrate=1200;x-google-start-bitrate=7500;x-google-max-bitrate=30000"
                }
            } else if lines[i].hasPrefix("m=video ") {
                let comps = lines[i].split(separator: " ").map(String.init)
                guard comps.count > 3 else { continue }
                let header = comps[0...2]
                let allPts = Array(comps[3...])
                var prioritized: [String] = []
                for pt in allVideoCodecs where allPts.contains(pt) && !prioritized.contains(pt) {
                    prioritized.append(pt)
                    if let rtx = rtxMap[pt], allPts.contains(rtx), !prioritized.contains(rtx) {
                        prioritized.append(rtx)
                    }
                }
                for pt in allPts where !prioritized.contains(pt) {
                    prioritized.append(pt)
                }
                lines[i] = (Array(header) + prioritized).joined(separator: " ")
            }
        }
        return lines.joined(separator: "\r\n")
    }

    // MARK: - RTCPeerConnectionDelegate
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        dataChannel.delegate = self
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        switch newState {
        case .connected, .completed:
            stateLabel = "Verbunden"
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80)) { [weak self] in
                self?.encoderFactory.requestKeyframe()
                self?.capturer.resendLastFrameIfNeeded()
            }
        case .disconnected:
            stateLabel = "Unterbrochen"
            inputInjector.releaseAll()
            onNetworkEvent("Verbindung kurz unterbrochen")
        case .failed, .closed:
            stateLabel = "Getrennt"
            inputInjector.releaseAll()
            onClosed(id)
        default:
            break
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        sendSignal([
            "type": "ice_candidate",
            "candidate": candidate.sdp,
            "sdpMid": candidate.sdpMid ?? NSNull(),
            "sdpMLineIndex": candidate.sdpMLineIndex
        ])
    }

    // MARK: - RTCDataChannelDelegate
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.readyState == .open && dataChannel.label == "control" {
            encoderFactory.requestKeyframe()
            capturer.resendLastFrameIfNeeded()
        }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        if buffer.isBinary {
            let bytes = [UInt8](buffer.data)
            if bytes.first == 0x05, bytes.count >= 9 {
                // Binary PING -> immediate PONG with encodeMs & captureFps
                statsLock.lock()
                let enc10 = UInt16(min(65535, max(0, (latestEncodeMs * 10).rounded())))
                let fps10 = UInt16(min(65535, max(0, (latestCaptureFps * 10).rounded())))
                statsLock.unlock()

                var reply = Data(count: 13)
                reply[0] = 0x85
                reply[1..<9] = buffer.data[1..<9]
                reply[9] = UInt8(enc10 & 0xff)
                reply[10] = UInt8((enc10 >> 8) & 0xff)
                reply[11] = UInt8(fps10 & 0xff)
                reply[12] = UInt8((fps10 >> 8) & 0xff)
                dataChannel.sendData(RTCDataBuffer(data: reply, isBinary: true))
                return
            }
            inputInjector.handleBinaryPacket(buffer.data)
            return
        }

        guard let obj = try? JSONSerialization.jsonObject(with: buffer.data) as? [String: Any],
              let type = obj["type"] as? String else { return }

        switch type {
        case "key":
            let action = obj["action"] as? String ?? "down"
            let vk = (obj["macKeyCode"] as? NSNumber)?.uint16Value ?? 0
            let mods = obj["modifiers"] as? [String: Any]
            let shift = (mods?["shift"] as? Bool) ?? false
            let ctrl = (mods?["ctrl"] as? Bool) ?? false
            let alt = (mods?["alt"] as? Bool) ?? false
            let meta = (mods?["meta"] as? Bool) ?? false
            inputInjector.keyEvent(keyCode: vk, down: action == "down", shift: shift, ctrl: ctrl, alt: alt, meta: meta)

        case "text":
            if let text = obj["text"] as? String {
                inputInjector.injectUnicodeText(text)
            }

        case "release_all_keys":
            inputInjector.releaseAll()

        case "request_keyframe":
            encoderFactory.requestKeyframe()
            capturer.resendLastFrameIfNeeded()

        case "clipboard_set":
            if let text = obj["text"] as? String {
                DispatchQueue.main.async {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            }

        case "clipboard_get":
            DispatchQueue.main.async { [weak self] in
                let text = NSPasteboard.general.string(forType: .string) ?? ""
                self?.sendControlJSON(["type": "clipboard_value", "text": text])
            }

        case "update_config":
            if let cfgObj = obj["config"],
               let cfgData = try? JSONSerialization.data(withJSONObject: cfgObj),
               let parsed = try? JSONDecoder().decode(StreamConfigPayload.self, from: cfgData) {
                onConfigUpdate(parsed)
            }

        case "client_telemetry":
            if let teleObj = obj["telemetry"],
               let teleData = try? JSONSerialization.data(withJSONObject: teleObj),
               let raw = try? JSONDecoder().decode(ClientTelemetryPayload.self, from: teleData),
               let sanitized = SanitizedClientTelemetry.sanitize(raw) {
                onClientTelemetry(sanitized)
            } else {
                onRejectedTelemetry()
            }

        default:
            break
        }
    }
}
