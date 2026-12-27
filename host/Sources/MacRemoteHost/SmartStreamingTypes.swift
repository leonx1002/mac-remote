import Foundation

enum SmartStreamingProtocol {
    static let version = 2
    static let smartFeatureFlag = "smart-streaming-v1"
    static let gpuUpscaleFeatureFlag = "gpu-upscale-v1"

    static var supportedFeatures: [String] {
        [smartFeatureFlag, gpuUpscaleFeatureFlag]
    }
}

struct SmartStreamingOptions: Codable, Equatable {
    var enabled: Bool
    var autoResolution: Bool
    var autoFps: Bool
    var autoBitrate: Bool
    var contentAware: Bool

    static let `default` = SmartStreamingOptions(
        enabled: true,
        autoResolution: true,
        autoFps: true,
        autoBitrate: true,
        contentAware: true
    )

    static let manual = SmartStreamingOptions(
        enabled: false,
        autoResolution: false,
        autoFps: false,
        autoBitrate: false,
        contentAware: false
    )

    enum CodingKeys: String, CodingKey {
        case enabled, autoResolution, autoFps, autoBitrate, contentAware
    }

    init(
        enabled: Bool = true,
        autoResolution: Bool = true,
        autoFps: Bool = true,
        autoBitrate: Bool = true,
        contentAware: Bool = true
    ) {
        self.enabled = enabled
        self.autoResolution = autoResolution
        self.autoFps = autoFps
        self.autoBitrate = autoBitrate
        self.contentAware = contentAware
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        autoResolution = try c.decodeIfPresent(Bool.self, forKey: .autoResolution) ?? true
        autoFps = try c.decodeIfPresent(Bool.self, forKey: .autoFps) ?? true
        autoBitrate = try c.decodeIfPresent(Bool.self, forKey: .autoBitrate) ?? true
        contentAware = try c.decodeIfPresent(Bool.self, forKey: .contentAware) ?? true
    }
}

struct ClientCapabilitiesPayload: Codable {
    let maxWidth: Int?
    let maxHeight: Int?
    let dpr: Double?
    let refreshRateHz: Int?
    let supportsHevc: Bool?
    let supportsH264: Bool?
    let supportsPointerLock: Bool?
    let touchCapable: Bool?
    let protocolVersion: Int?
    let features: [String]?
    let gpuUpscaleSupported: Bool?
    let gpuHardwareAccelerated: Bool?

    var supportsSmartStreaming: Bool {
        if let f = features, f.contains(SmartStreamingProtocol.smartFeatureFlag) {
            return true
        }
        return (protocolVersion ?? 1) >= SmartStreamingProtocol.version
    }

    var safeMaxTargetHeight: Int {
        // Compute landscape-oriented height fit so rotated phones/headless windows don't degrade crisp 1080p UI text
        let longSideCss = max(maxWidth ?? 1920, maxHeight ?? 1080)
        let shortSideCss = min(maxWidth ?? 1920, maxHeight ?? 1080)
        let safeDpr = min(2.0, max(1.0, dpr ?? 1.0))
        let landscapeHeightPx = Int((Double(max(shortSideCss, Int(Double(longSideCss) / 1.6))) * safeDpr).rounded())
        return max(1080, min(2160, landscapeHeightPx))
    }

    var safeRefreshRateHz: Int {
        max(24, min(120, refreshRateHz ?? 60))
    }
}

struct StreamConfigPayload: Codable, Equatable {
    var resolution: String // auto, 720p, 1080p, 1440p, 4k
    var fps: String        // "auto", "30", "60", "90", "120"
    var bitrateMode: String // auto, manual
    var manualBitrateKbps: Int
    var streamingMode: String // low-latency, balanced, high-quality
    var profile: String?      // smart, remote-work, gaming, high-quality
    var codec: String // auto, h264, h264-baseline, vp9, av1, vp8, hevc
    var hardwareEncoding: Bool
    var hideRemoteCursor: Bool?
    var smartStreaming: SmartStreamingOptions?

    static let `default` = StreamConfigPayload(
        resolution: "auto",
        fps: "auto",
        bitrateMode: "auto",
        manualBitrateKbps: 14_000,
        streamingMode: "low-latency",
        profile: "smart",
        codec: "h264",
        hardwareEncoding: true,
        hideRemoteCursor: false,
        smartStreaming: .default
    )

    enum CodingKeys: String, CodingKey {
        case resolution, fps, bitrateMode, manualBitrateKbps, streamingMode, profile, codec, hardwareEncoding, hideRemoteCursor, smartStreaming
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
        hideRemoteCursor: Bool? = false,
        smartStreaming: SmartStreamingOptions? = nil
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
        self.smartStreaming = smartStreaming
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
        manualBitrateKbps = try c.decodeIfPresent(Int.self, forKey: .manualBitrateKbps) ?? 14_000
        streamingMode = try c.decodeIfPresent(String.self, forKey: .streamingMode) ?? "low-latency"
        profile = try c.decodeIfPresent(String.self, forKey: .profile) ?? "remote-work"
        codec = try c.decodeIfPresent(String.self, forKey: .codec) ?? "h264"
        hardwareEncoding = try c.decodeIfPresent(Bool.self, forKey: .hardwareEncoding) ?? true
        hideRemoteCursor = try c.decodeIfPresent(Bool.self, forKey: .hideRemoteCursor) ?? false
        smartStreaming = try c.decodeIfPresent(SmartStreamingOptions.self, forKey: .smartStreaming)
    }

    /// Enforces safe server-side bounds on all user-supplied stream parameters.
    func validated(clientSupportsSmart: Bool = true) -> StreamConfigPayload {
        let allowedResolutions: Set<String> = ["auto", "720p", "1080p", "1440p", "4k"]
        let allowedFpsStrings: Set<String> = ["auto", "24", "30", "60", "90", "120"]
        let allowedModes: Set<String> = ["low-latency", "balanced", "high-quality"]
        let allowedProfiles: Set<String> = ["smart", "remote-work", "gaming", "high-quality"]
        let allowedCodecs: Set<String> = ["auto", "h264", "h264-baseline", "vp9", "av1", "vp8", "hevc"]

        let safeRes = allowedResolutions.contains(resolution) ? resolution : "auto"
        let safeFps: String
        if allowedFpsStrings.contains(fps) {
            safeFps = fps
        } else if let n = Int(fps) {
            let clamped = max(24, min(120, n))
            safeFps = String(clamped)
        } else {
            safeFps = "auto"
        }

        let safeBitrateMode = (bitrateMode == "manual" || bitrateMode == "auto") ? bitrateMode : "auto"
        let safeManualBitrate = max(1_000, min(50_000, manualBitrateKbps))
        let safeMode = allowedModes.contains(streamingMode) ? streamingMode : "low-latency"
        let safeProfile = (profile.flatMap { allowedProfiles.contains($0) ? $0 : nil }) ?? "remote-work"
        let safeCodec = allowedCodecs.contains(codec.lowercased()) ? codec.lowercased() : "h264"

        let resolvedSmart: SmartStreamingOptions
        if !clientSupportsSmart {
            resolvedSmart = .manual
        } else if let explicit = smartStreaming {
            resolvedSmart = explicit
        } else if safeProfile == "smart" {
            resolvedSmart = .default
        } else {
            resolvedSmart = .manual
        }

        return StreamConfigPayload(
            resolution: safeRes,
            fps: safeFps,
            bitrateMode: safeBitrateMode,
            manualBitrateKbps: safeManualBitrate,
            streamingMode: safeMode,
            profile: safeProfile,
            codec: safeCodec,
            hardwareEncoding: hardwareEncoding,
            hideRemoteCursor: hideRemoteCursor ?? false,
            smartStreaming: resolvedSmart
        )
    }

    var maxUserHeightCeiling: Int {
        switch resolution {
        case "720p": return 720
        case "1080p": return 1080
        case "1440p": return 1440
        case "4k": return 2160
        default: return 1440
        }
    }

    var maxUserFpsCeiling: Int? {
        if let n = Int(fps) {
            return max(24, min(120, n))
        }
        return nil
    }
}

struct ClientTelemetryPayload: Codable {
    let protocolVersion: Int?
    let timestampMs: Double?
    let fps: Double?
    let decodeTimeMs: Double?
    let framesDropped: Int?
    let rttMs: Double?
    let jitterMs: Double?
    let jitterBufferDelayMs: Double?
    let packetLossPct: Double?
    let measuredBitrateKbps: Double?
    let availableDownlinkKbps: Double?
}

struct SanitizedClientTelemetry: Equatable {
    let fps: Double
    let decodeTimeMs: Double
    let framesDroppedTotal: Int
    let rttMs: Double?
    let jitterMs: Double
    let jitterBufferDelayMs: Double
    let packetLossPct: Double?
    let measuredBitrateKbps: Double
    let availableDownlinkKbps: Double?

    /// Validates incoming client WebRTC telemetry and discards corrupted or impossible values.
    static func sanitize(_ raw: ClientTelemetryPayload) -> SanitizedClientTelemetry? {
        func finiteInRange(_ v: Double?, min: Double, max: Double) -> Double? {
            guard let v, v.isFinite, v >= min, v <= max else { return nil }
            return v
        }

        // Core values must be plausible; reject tampered/NaN/out-of-range payloads cleanly
        if let f = raw.fps, (!f.isFinite || f < 0 || f > 240) { return nil }
        if let d = raw.decodeTimeMs, (!d.isFinite || d < 0 || d > 2_500) { return nil }
        if let r = raw.rttMs, (!r.isFinite || r < 0 || r > 15_000) { return nil }
        if let j = raw.jitterMs, (!j.isFinite || j < 0 || j > 5_000) { return nil }
        if let jb = raw.jitterBufferDelayMs, (!jb.isFinite || jb < 0 || jb > 5_000) { return nil }
        if let l = raw.packetLossPct, (!l.isFinite || l < 0 || l > 100) { return nil }
        if let br = raw.measuredBitrateKbps, (!br.isFinite || br < 0 || br > 300_000) { return nil }
        if let dl = raw.availableDownlinkKbps, (!dl.isFinite || dl < 0 || dl > 500_000) { return nil }
        if let drops = raw.framesDropped, drops < 0 || drops > 10_000_000 { return nil }

        return SanitizedClientTelemetry(
            fps: finiteInRange(raw.fps, min: 0, max: 240) ?? 0,
            decodeTimeMs: finiteInRange(raw.decodeTimeMs, min: 0, max: 2_500) ?? 0,
            framesDroppedTotal: max(0, raw.framesDropped ?? 0),
            rttMs: finiteInRange(raw.rttMs, min: 0, max: 15_000),
            jitterMs: finiteInRange(raw.jitterMs, min: 0, max: 5_000) ?? 0,
            jitterBufferDelayMs: finiteInRange(raw.jitterBufferDelayMs, min: 0, max: 5_000) ?? 0,
            packetLossPct: finiteInRange(raw.packetLossPct, min: 0, max: 100),
            measuredBitrateKbps: finiteInRange(raw.measuredBitrateKbps, min: 0, max: 300_000) ?? 0,
            availableDownlinkKbps: finiteInRange(raw.availableDownlinkKbps, min: 0, max: 500_000)
        )
    }
}

enum ContentScene: String, Codable, Equatable {
    case staticScreen = "static"
    case desktopOffice = "desktop"
    case gamingMotion = "gaming"

    var label: String {
        switch self {
        case .staticScreen: return "Statisch"
        case .desktopOffice: return "Desktop / Office"
        case .gamingMotion: return "Gaming / Bewegung"
        }
    }
}

enum NetworkConditionGrade: Int, Comparable, Codable, Equatable {
    case veryPoor = 0
    case poor = 1
    case fair = 2
    case good = 3
    case veryGood = 4

    var label: String {
        switch self {
        case .veryGood: return "Sehr gut"
        case .good: return "Gut"
        case .fair: return "Mittel"
        case .poor: return "Schwach"
        case .veryPoor: return "Sehr schwach"
        }
    }

    static func < (lhs: NetworkConditionGrade, rhs: NetworkConditionGrade) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

enum SmartQualityTier: Int, CaseIterable, Comparable, Equatable {
    case tier0_540p24 = 0
    case tier1_720p30 = 1
    case tier2_1080p30 = 2
    case tier3_1080p60 = 3
    case tier4_1440p60 = 4

    var targetHeight: Int {
        switch self {
        case .tier0_540p24: return 540
        case .tier1_720p30: return 720
        case .tier2_1080p30: return 1080
        case .tier3_1080p60: return 1080
        case .tier4_1440p60: return 1440
        }
    }

    var targetFps: Int {
        switch self {
        case .tier0_540p24: return 24
        case .tier1_720p30: return 30
        case .tier2_1080p30: return 30
        case .tier3_1080p60: return 60
        case .tier4_1440p60: return 60
        }
    }

    var minBitrateKbps: Int {
        switch self {
        case .tier0_540p24: return 900
        case .tier1_720p30: return 1_800
        case .tier2_1080p30: return 3_200
        case .tier3_1080p60: return 5_500
        case .tier4_1440p60: return 9_500
        }
    }

    var nominalBitrateKbps: Int {
        switch self {
        case .tier0_540p24: return 1_600
        case .tier1_720p30: return 3_200
        case .tier2_1080p30: return 5_500
        case .tier3_1080p60: return 9_500
        case .tier4_1440p60: return 16_000
        }
    }

    var maxBitrateKbps: Int {
        switch self {
        case .tier0_540p24: return 2_600
        case .tier1_720p30: return 4_800
        case .tier2_1080p30: return 8_500
        case .tier3_1080p60: return 15_000
        case .tier4_1440p60: return 26_000
        }
    }

    var label: String {
        switch self {
        case .tier0_540p24: return "Sehr schwach (540p24)"
        case .tier1_720p30: return "Schwach (720p30)"
        case .tier2_1080p30: return "Mittel (1080p30)"
        case .tier3_1080p60: return "Gut (1080p60)"
        case .tier4_1440p60: return "Sehr gut (1440p60)"
        }
    }

    static func < (lhs: SmartQualityTier, rhs: SmartQualityTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

struct SmartStreamingStatusSnapshot: Equatable {
    let enabled: Bool
    let active: Bool
    let qualityTierLabel: String
    let networkGradeLabel: String
    let sceneLabel: String
    let targetBitrateKbps: Int
    let measuredBandwidthKbps: Int
    let targetWidth: Int
    let targetHeight: Int
    let targetFps: Int
    let adaptationCount: Int
    let lastAdjustmentSummary: String
    let lastAdjustmentReason: String
    let protocolVersion: Int

    func toDictionary() -> [String: Any] {
        [
            "enabled": enabled,
            "active": active,
            "qualityTierLabel": qualityTierLabel,
            "networkGradeLabel": networkGradeLabel,
            "sceneLabel": sceneLabel,
            "targetBitrateKbps": targetBitrateKbps,
            "measuredBandwidthKbps": measuredBandwidthKbps,
            "targetWidth": targetWidth,
            "targetHeight": targetHeight,
            "targetFps": targetFps,
            "adaptationCount": adaptationCount,
            "lastAdjustmentSummary": lastAdjustmentSummary,
            "lastAdjustmentReason": lastAdjustmentReason,
            "protocolVersion": protocolVersion
        ]
    }
}
