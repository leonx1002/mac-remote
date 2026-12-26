import Foundation
import AppKit
import WebRTC
import CoreVideo

struct ClientCapabilitiesPayload: Codable {
    let maxWidth: Int?
    let maxHeight: Int?
    let dpr: Double?
    let refreshRateHz: Int?
    let supportsHevc: Bool?
    let supportsH264: Bool?
    let supportsPointerLock: Bool?
    let touchCapable: Bool?
}

struct StreamConfigPayload: Codable, Equatable {
    var resolution: String // auto, 720p, 1080p, 1440p, 4k
    var fps: String        // "auto", "30", "60", "90", "120"
    var bitrateMode: String // auto, manual
    var manualBitrateKbps: Int
    var streamingMode: String // low-latency, balanced, high-quality
    var profile: String?      // remote-work, gaming, high-quality
    var codec: String // auto, h264, hevc
    var hardwareEncoding: Bool
    var hideRemoteCursor: Bool?

    static let `default` = StreamConfigPayload(
        resolution: "auto",
        fps: "auto",
        bitrateMode: "auto",
        manualBitrateKbps: 15000,
        streamingMode: "low-latency",
        profile: "remote-work",
        codec: "h264",
        hardwareEncoding: true
    )

    // Tolerate number or string for fps sent from JSON
    enum CodingKeys: String, CodingKey {
        case resolution, fps, bitrateMode, manualBitrateKbps, streamingMode, profile, codec, hardwareEncoding, hideRemoteCursor
    }

    init(
        resolution: String,
        fps: String,
        bitrateMode: String,
        manualBitrateKbps: Int,
        streamingMode: String,
        profile: String? = "remote-work",
        codec: String,
        hardwareEncoding: Bool,
        hideRemoteCursor: Bool? = false
    ) {
        self.resolution = resolution
        self.fps = fps
        self.bitrateMode = bitrateMode
        self.manualBitrateKbps = manualBitrateKbps
        self.streamingMode = streamingMode
        self.profile = profile
        self.codec = codec
        self.hardwareEncoding = hardwareEncoding
        self.hideRemoteCursor = hideRemoteCursor
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        resolution = try c.decodeIfPresent(String.self, forKey: .resolution) ?? "auto"
        if let s = try? c.decode(String.self, forKey: .fps) {
            fps = s
        } else if let n = try? c.decode(Int.self, forKey: .fps) {
            fps = String(n)
        } else {
            fps = "auto"
        }
        bitrateMode = try c.decodeIfPresent(String.self, forKey: .bitrateMode) ?? "auto"
        manualBitrateKbps = try c.decodeIfPresent(Int.self, forKey: .manualBitrateKbps) ?? 15000
        streamingMode = try c.decodeIfPresent(String.self, forKey: .streamingMode) ?? "low-latency"
        profile = try c.decodeIfPresent(String.self, forKey: .profile) ?? "remote-work"
        codec = try c.decodeIfPresent(String.self, forKey: .codec) ?? "h264"
        hardwareEncoding = try c.decodeIfPresent(Bool.self, forKey: .hardwareEncoding) ?? true
        hideRemoteCursor = try c.decodeIfPresent(Bool.self, forKey: .hideRemoteCursor) ?? false
    }
}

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
    private var currentConfig: StreamConfigPayload = .default
    private var currentClientCaps: ClientCapabilitiesPayload?
    private var adaptiveScaleFactor: Double = 1.0
    private var adaptiveBitrateKbps: Int = 15000
    private var lastAdaptiveCheck = Date.distantPast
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
                let profile = self.computeCaptureProfile()
                do {
                    try await self.capturer.start(profile: profile)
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
        applyBitrateParametersToAllPeers()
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

    // MARK: - Stream Config & Adaptive Bitrate
    private func applyStreamConfig(_ config: StreamConfigPayload, clientCaps: ClientCapabilitiesPayload?) {
        sessionLock.lock()
        self.currentConfig = config
        if let caps = clientCaps {
            self.currentClientCaps = caps
        }
        encoderFactory.hardwareEncodingEnabled = config.hardwareEncoding
        encoderFactory.lowLatencyMode = (config.streamingMode == "low-latency")
        adaptiveScaleFactor = 1.0
        adaptiveBitrateKbps = recommendedBitrateKbps(for: config)
        let running = captureStarted
        sessionLock.unlock()

        let profile = computeCaptureProfile()
        inputInjector.setDisplayID(profile.displayID)
        if running {
            Task { [weak self] in
                await self?.capturer.reconfigure(profile: profile)
            }
        }
        applyBitrateParametersToAllPeers()
    }

    private func computeCaptureProfile() -> CaptureProfile {
        sessionLock.lock()
        let cfg = currentConfig
        let caps = currentClientCaps
        let scale = adaptiveScaleFactor
        sessionLock.unlock()

        let displays = SystemCapabilities.queryDisplays()
        let main = displays.first(where: { $0.isMain }) ?? displays.first
        let dispW = main?.width ?? 1920
        let dispH = main?.height ?? 1080
        let dispHz = max(30, main?.refreshRateHz ?? 60)

        let aspect = Double(dispW) / Double(max(1, dispH))
        let targetMaxHeight: Int
        switch cfg.resolution {
        case "720p": targetMaxHeight = 720
        case "1080p": targetMaxHeight = 1080
        case "1440p": targetMaxHeight = 1440
        case "4k": targetMaxHeight = 2160
        default:
            if cfg.profile == "high-quality" {
                let clientH = Int(Double(caps?.maxHeight ?? 1440) * min(2.0, caps?.dpr ?? 1.0))
                targetMaxHeight = min(dispH, max(1080, min(1440, clientH)))
            } else {
                // Keep encode <= ~8-9ms (<= 8192 macroblocks Level 4.0) on Intel QuickSync for locked 60+ FPS
                targetMaxHeight = min(dispH, 1080)
            }
        }

        let clampedH = min(dispH, Int(Double(targetMaxHeight) * scale))
        let targetH = ScreenCapturer.even(max(480, clampedH))
        let targetW = ScreenCapturer.even(min(dispW, Int((Double(targetH) * aspect).rounded())))

        let requestedFps: Int
        if let explicit = Int(cfg.fps) {
            requestedFps = explicit
        } else {
            requestedFps = min(dispHz, caps?.refreshRateHz ?? 60)
        }
        let targetFps = max(15, min(dispHz, requestedFps))

        let qDepth = (cfg.profile == "gaming" || cfg.streamingMode == "low-latency") ? 1 : 2
        return CaptureProfile(
            displayID: main?.id ?? CGMainDisplayID(),
            width: targetW,
            height: targetH,
            fps: targetFps,
            showsCursor: !(cfg.hideRemoteCursor ?? false),
            queueDepth: qDepth
        )
    }

    private func recommendedBitrateKbps(for config: StreamConfigPayload) -> Int {
        if config.bitrateMode == "manual" {
            return max(1000, min(60_000, config.manualBitrateKbps))
        }
        let base: Int
        switch config.resolution {
        case "720p": base = 5_500
        case "1080p": base = 8_500
        case "1440p": base = 14_500
        case "4k": base = 24_000
        default: base = (config.profile == "gaming" ? 8_500 : config.profile == "high-quality" ? 14_500 : 10_000)
        }
        switch config.streamingMode {
        case "low-latency": return Int(Double(base) * 0.92)
        case "high-quality": return Int(Double(base) * 1.35)
        default: return base
        }
    }

    private func applyBitrateParametersToAllPeers() {
        sessionLock.lock()
        let cfg = currentConfig
        let bitrateBps = adaptiveBitrateKbps * 1000
        let activePeers = Array(peers.values)
        sessionLock.unlock()

        let profile = computeCaptureProfile()
        let maintainResolution = (cfg.profile == "remote-work" || cfg.profile == "high-quality" || cfg.streamingMode == "high-quality")
        for peer in activePeers {
            peer.applyEncodingParameters(
                maxBitrateBps: bitrateBps,
                minBitrateBps: max(800_000, min(2_000_000, bitrateBps / 6)),
                maxFramerate: profile.fps,
                maintainResolution: maintainResolution
            )
        }
    }

    // MARK: - Stats & ABR Loop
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
        sessionLock.lock()
        let activePeers = Array(peers.values)
        let cfg = currentConfig
        let scale = adaptiveScaleFactor
        let targetKbps = adaptiveBitrateKbps
        sessionLock.unlock()

        guard !activePeers.isEmpty else { return }

        let encSnap = encoderTelemetry.snapshot()
        let capProfile = capturer.activeProfile()
        let capFps = capturer.captureFps
        let cpuPct = SystemCapabilities.currentCpuUsagePct()

        for peer in activePeers {
            peer.updateEncodeHints(encodeMs: encSnap.encodeTimeMs, captureFps: capFps)
            let payload: [String: Any] = [
                "type": "host_stats",
                "captureFps": (capFps * 10).rounded() / 10,
                "encodedFps": encSnap.encodedFps,
                "encodeTimeMs": encSnap.encodeTimeMs,
                "targetBitrateKbps": targetKbps,
                "width": capProfile.width,
                "height": capProfile.height,
                "codec": encSnap.codecName,
                "hardwareAccelerated": encSnap.hardwareAccelerated,
                "cpuUsagePct": cpuPct,
                "droppedCaptureFrames": capturer.droppedFrames,
                "activeResolutionLabel": "\(capProfile.width)x\(capProfile.height)",
                "adaptiveScaleFactor": scale
            ]
            peer.sendControlJSON(payload)

            // Collect RTCP stats for adaptive bitrate / resolution tuning
            peer.collectNetworkStats { [weak self] rttMs, packetsLostDelta, availableOutBps in
                guard let self else { return }
                guard cfg.bitrateMode == "auto" else { return }
                let now = Date()
                self.sessionLock.lock()
                guard now.timeIntervalSince(self.lastAdaptiveCheck) >= 2.0 else {
                    self.sessionLock.unlock()
                    return
                }
                self.lastAdaptiveCheck = now
                let maxCeiling = self.recommendedBitrateKbps(for: cfg)
                var nextKbps = self.adaptiveBitrateKbps
                var nextScale = self.adaptiveScaleFactor

                if packetsLostDelta > 4 || rttMs > 85 {
                    nextKbps = max(2_000, Int(Double(nextKbps) * 0.78))
                    if nextKbps < 3_500 && packetsLostDelta > 8 {
                        nextScale = max(0.75, nextScale - 0.15)
                    }
                } else if packetsLostDelta == 0 && rttMs < 45 {
                    nextKbps = min(maxCeiling, max(nextKbps, Int(Double(nextKbps) * 1.15)))
                    if nextScale < 1.0 {
                        nextScale = min(1.0, nextScale + 0.15)
                    }
                } else if let bwe = availableOutBps, bwe > 0 {
                    let bweKbps = Int(bwe / 1000)
                    if bweKbps > nextKbps {
                        nextKbps = min(maxCeiling, bweKbps)
                    }
                }

                let scaleChanged = abs(nextScale - self.adaptiveScaleFactor) >= 0.08
                self.adaptiveBitrateKbps = nextKbps
                self.adaptiveScaleFactor = nextScale
                self.sessionLock.unlock()

                self.applyBitrateParametersToAllPeers()
                if scaleChanged {
                    let nextProfile = self.computeCaptureProfile()
                    Task { [weak self] in
                        await self?.capturer.reconfigure(profile: nextProfile)
                    }
                }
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

    func applyEncodingParameters(maxBitrateBps: Int, minBitrateBps: Int, maxFramerate: Int, maintainResolution: Bool = false) {
        guard let sender = videoSender else { return }
        let params = sender.parameters
        params.degradationPreference = NSNumber(value: (maintainResolution ? RTCDegradationPreference.maintainResolution : RTCDegradationPreference.maintainFramerate).rawValue)
        for enc in params.encodings {
            enc.maxBitrateBps = NSNumber(value: maxBitrateBps)
            enc.minBitrateBps = NSNumber(value: minBitrateBps)
            enc.maxFramerate = NSNumber(value: maxFramerate)
            enc.networkPriority = .high
            enc.bitratePriority = 4.0
        }
        sender.parameters = params
        peerConnection?.setBweMinBitrateBps(NSNumber(value: minBitrateBps), currentBitrateBps: NSNumber(value: max(minBitrateBps, min(maxBitrateBps, 8_000_000))), maxBitrateBps: NSNumber(value: maxBitrateBps))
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

    func collectNetworkStats(completion: @escaping (_ rttMs: Double, _ packetsLostDelta: Int64, _ availableOutBps: Double?) -> Void) {
        guard let pc = peerConnection else { return }
        pc.statistics { [weak self] report in
            guard let self else { return }
            var rttMs: Double = 0
            var totalLost: Int64 = 0
            var availableOutBps: Double?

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

            completion(rttMs, delta, availableOutBps)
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

        default:
            break
        }
    }
}
