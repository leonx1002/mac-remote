import Foundation
import WebRTC
import VideoToolbox
import CoreMedia
import CoreVideo

final class EncoderTelemetry {
    private let lock = NSLock()
    private var emaEncodeMs: Double = 0
    private var emaFrameBytes: Double = 0
    private var encodedTimestampsNs: [Int64] = []
    private var lastHardwareUsed: Bool = true
    private var lastCodecName: String = "H.264"

    func record(encodeMs: Double, hardwareUsed: Bool, codecName: String = "H.264", frameBytes: Int = 0) {
        let now = Int64(DispatchTime.now().uptimeNanoseconds)
        lock.lock()
        emaEncodeMs = emaEncodeMs == 0 ? encodeMs : (emaEncodeMs * 0.85 + encodeMs * 0.15)
        if frameBytes > 0 {
            emaFrameBytes = emaFrameBytes == 0 ? Double(frameBytes) : (emaFrameBytes * 0.82 + Double(frameBytes) * 0.18)
        }
        lastHardwareUsed = hardwareUsed
        lastCodecName = codecName
        encodedTimestampsNs.append(now)
        let cutoff = now - 1_000_000_000
        encodedTimestampsNs.removeAll { $0 < cutoff }
        lock.unlock()
    }

    func snapshot() -> (encodeTimeMs: Double, encodedFps: Double, hardwareAccelerated: Bool, codecName: String, avgFrameBytes: Int) {
        let now = Int64(DispatchTime.now().uptimeNanoseconds)
        lock.lock()
        defer { lock.unlock() }
        let cutoff = now - 1_000_000_000
        encodedTimestampsNs.removeAll { $0 < cutoff }
        return ((emaEncodeMs * 10).rounded() / 10, Double(encodedTimestampsNs.count), lastHardwareUsed, lastCodecName, Int(emaFrameBytes.rounded()))
    }
}

final class VideoToolboxEncoderFactory: NSObject, RTCVideoEncoderFactory {
    var hardwareEncodingEnabled: Bool = true
    var lowLatencyMode: Bool = true
    var telemetry: EncoderTelemetry
    private let activeLock = NSLock()
    private weak var activeEncoder: VideoToolboxH264Encoder?

    init(telemetry: EncoderTelemetry) {
        self.telemetry = telemetry
        super.init()
    }

    func requestKeyframe() {
        let enc = activeLock.withLock { activeEncoder }
        enc?.requestNextKeyframe()
    }

    func createEncoder(_ info: RTCVideoCodecInfo) -> (any RTCVideoEncoder)? {
        if info.name == kRTCVideoCodecH264Name {
            let enc = VideoToolboxH264Encoder(
                codecInfo: info,
                preferHardware: hardwareEncodingEnabled,
                lowLatencyMode: lowLatencyMode,
                telemetry: telemetry
            )
            activeLock.withLock { activeEncoder = enc }
            return enc
        }
        guard let fallback = RTCDefaultVideoEncoderFactory().createEncoder(info) else {
            return nil
        }
        return InstrumentedFallbackEncoder(inner: fallback, codecName: info.name, telemetry: telemetry)
    }

    func supportedCodecs() -> [RTCVideoCodecInfo] {
        var list = RTCVideoEncoderH264.supportedCodecs()
        for c in RTCDefaultVideoEncoderFactory.supportedCodecs() where c.name != kRTCVideoCodecH264Name {
            list.append(c)
        }
        return list
    }
}

/// Wraps non-H.264 WebRTC encoders (VP9, AV1, VP8) with telemetry and disables camera QP scaling
private final class InstrumentedFallbackEncoder: NSObject, RTCVideoEncoder {
    private let inner: any RTCVideoEncoder
    private let codecName: String
    private let telemetry: EncoderTelemetry
    private let timingLock = NSLock()
    private var startTimeByRtpTs: [UInt32: UInt64] = [:]

    init(inner: any RTCVideoEncoder, codecName: String, telemetry: EncoderTelemetry) {
        self.inner = inner
        self.codecName = codecName
        self.telemetry = telemetry
        super.init()
    }

    func setCallback(_ callback: RTCVideoEncoderCallback?) {
        inner.setCallback { [weak self] img, info in
            if let self {
                let endNs = DispatchTime.now().uptimeNanoseconds
                let startNs = self.timingLock.withLock { self.startTimeByRtpTs.removeValue(forKey: img.timeStamp) }
                if let startNs {
                    let ms = Double(endNs &- startNs) / 1_000_000.0
                    self.telemetry.record(encodeMs: ms, hardwareUsed: false, codecName: self.codecName, frameBytes: Int(img.buffer.count))
                }
            }
            return callback?(img, info) ?? false
        }
    }

    func startEncode(with settings: RTCVideoEncoderSettings, numberOfCores: Int32) -> Int {
        timingLock.withLock { startTimeByRtpTs.removeAll() }
        return inner.startEncode(with: settings, numberOfCores: numberOfCores)
    }

    func release() -> Int {
        timingLock.withLock { startTimeByRtpTs.removeAll() }
        return inner.release()
    }

    func encode(_ frame: RTCVideoFrame, codecSpecificInfo info: (any RTCCodecSpecificInfo)?, frameTypes: [NSNumber]) -> Int {
        let rtpTs = UInt32(bitPattern: frame.timeStamp)
        let nowNs = DispatchTime.now().uptimeNanoseconds
        timingLock.withLock {
            if startTimeByRtpTs.count > 64 { startTimeByRtpTs.removeAll() }
            startTimeByRtpTs[rtpTs] = nowNs
        }
        return inner.encode(frame, codecSpecificInfo: info, frameTypes: frameTypes)
    }

    func setBitrate(_ bitrateKbit: UInt32, framerate: UInt32) -> Int32 {
        inner.setBitrate(bitrateKbit, framerate: framerate)
    }

    func implementationName() -> String { inner.implementationName() }
    func scalingSettings() -> RTCVideoEncoderQpThresholds? { nil }
    var resolutionAlignment: Int { inner.resolutionAlignment }
    var applyAlignmentToAllSimulcastLayers: Bool { inner.applyAlignmentToAllSimulcastLayers }
    var supportsNativeHandle: Bool { inner.supportsNativeHandle }
}

/// Direct Apple VideoToolbox H.264 encoder tuned for remote desktop streaming:
/// - `EnableLowLatencyRateControl` + `MaxFrameDelayCount = 0` + `AllowFrameReordering = false`
/// - Zero-copy `CVPixelBuffer` path directly from `ScreenCaptureKit` with pooled I420 fallback
/// - Disabled camera-oriented QP quality scaling (`scalingSettings() -> nil`) so text stays sharp
private final class VideoToolboxH264Encoder: NSObject, RTCVideoEncoder {
    private let codecInfo: RTCVideoCodecInfo
    private let preferHardware: Bool
    private let lowLatencyMode: Bool
    private let telemetry: EncoderTelemetry

    private let lock = NSLock()
    private var callback: RTCVideoEncoderCallback?
    private var session: VTCompressionSession?
    private var pixelBufferPool: CVPixelBufferPool?
    private var width: Int32 = 0
    private var height: Int32 = 0
    private var targetBitrateBps: UInt32 = 16_000_000
    private var targetFps: UInt32 = 60
    private var codecMode: RTCVideoCodecMode = .realtimeVideo
    private var actualHardwareUsed: Bool = true
    private var lowLatencyRateControlActive: Bool = false
    private var pendingForceKeyframe: Bool = true

    init(codecInfo: RTCVideoCodecInfo, preferHardware: Bool, lowLatencyMode: Bool, telemetry: EncoderTelemetry) {
        self.codecInfo = codecInfo
        self.preferHardware = preferHardware
        self.lowLatencyMode = lowLatencyMode
        self.telemetry = telemetry
        super.init()
    }

    deinit {
        if let s = session {
            VTCompressionSessionInvalidate(s)
        }
    }

    func requestNextKeyframe() {
        lock.withLock { pendingForceKeyframe = true }
    }

    func setCallback(_ callback: RTCVideoEncoderCallback?) {
        lock.withLock { self.callback = callback }
    }

    func startEncode(with settings: RTCVideoEncoderSettings, numberOfCores: Int32) -> Int {
        let old: VTCompressionSession? = lock.withLock {
            width = max(2, Int32(settings.width))
            height = max(2, Int32(settings.height))
            targetBitrateBps = max(6_000_000, settings.startBitrate * 1000)
            targetFps = max(30, min(120, settings.maxFramerate))
            codecMode = settings.mode
            pendingForceKeyframe = true
            pixelBufferPool = nil
            let prev = session
            session = nil
            return prev
        }
        if let old {
            VTCompressionSessionInvalidate(old)
        }
        return createSession()
    }

    func release() -> Int {
        let old = lock.withLock { () -> VTCompressionSession? in
            let s = session
            session = nil
            pixelBufferPool = nil
            return s
        }
        if let old {
            VTCompressionSessionInvalidate(old)
        }
        return 0
    }

    func encode(_ frame: RTCVideoFrame, codecSpecificInfo info: (any RTCCodecSpecificInfo)?, frameTypes: [NSNumber]) -> Int {
        let frameW = max(2, Int32(frame.width))
        let frameH = max(2, Int32(frame.height))
        let needRecreate = lock.withLock { () -> Bool in
            if session == nil || frameW != width || frameH != height {
                width = frameW
                height = frameH
                pixelBufferPool = nil
                pendingForceKeyframe = true
                return true
            }
            return false
        }
        if needRecreate {
            let old = lock.withLock { () -> VTCompressionSession? in
                let s = session
                session = nil
                return s
            }
            if let old {
                VTCompressionSessionInvalidate(old)
            }
            let rc = createSession()
            if rc != 0 {
                return rc
            }
        }

        let active: VTCompressionSession? = lock.withLock { session }
        guard let active else {
            print("[VT] encode skipped: no active session")
            return -1
        }

        guard let pixelBuffer = extractOrConvertPixelBuffer(from: frame.buffer) else {
            print("[VT] encode skipped: extractOrConvertPixelBuffer nil")
            return -1
        }

        let forceRequested: Bool = lock.withLock {
            let f = pendingForceKeyframe
            pendingForceKeyframe = false
            return f
        }
        let forceKey = forceRequested || frameTypes.contains { $0.uintValue == RTCFrameType.videoFrameKey.rawValue }
        let props: CFDictionary? = forceKey ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary) : nil
        let pts = CMTime(value: frame.timeStampNs, timescale: 1_000_000_000)

        let startPtr = UnsafeMutablePointer<UInt64>.allocate(capacity: 4)
        startPtr[0] = DispatchTime.now().uptimeNanoseconds
        startPtr[1] = UInt64(UInt32(bitPattern: frame.timeStamp))
        startPtr[2] = forceKey ? 1 : 0
        startPtr[3] = UInt64(frame.rotation.rawValue)

        let st = VTCompressionSessionEncodeFrame(
            active,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: props,
            sourceFrameRefcon: startPtr,
            infoFlagsOut: nil
        )
        if st != noErr {
            print("[VT] VTCompressionSessionEncodeFrame failed: \(st)")
            startPtr.deallocate()
            if forceKey {
                lock.withLock { pendingForceKeyframe = true }
            }
            // Re-create session cleanly if hardware encoder session was reset (e.g., GPU switch/sleep)
            if st == kVTInvalidSessionErr {
                _ = release()
                _ = createSession()
            }
        }
        return Int(st)
    }

    func setBitrate(_ bitrateKbit: UInt32, framerate: UInt32) -> Int32 {
        lock.withLock {
            targetBitrateBps = max(1_000_000, min(65_000_000, bitrateKbit * 1000))
            targetFps = max(30, min(120, framerate))
            if let s = session {
                applyRateProperties(to: s, bps: targetBitrateBps, fps: targetFps)
            }
        }
        return 0
    }

    func implementationName() -> String {
        actualHardwareUsed ? "VideoToolbox-LowLatency-HW-H264" : "VideoToolbox-SW-H264"
    }

    // Returning nil keeps libwebrtc's camera QP scaler from degrading desktop text resolution
    func scalingSettings() -> RTCVideoEncoderQpThresholds? { nil }
    var resolutionAlignment: Int { 2 }
    var applyAlignmentToAllSimulcastLayers: Bool { false }
    var supportsNativeHandle: Bool { true }

    private func createSession() -> Int {
        let (w, h, fps, bps) = lock.withLock { (width, height, targetFps, targetBitrateBps) }
        var created: VTCompressionSession?
        var hwUsed = preferHardware

        let cb: VTCompressionOutputCallback = { refcon, srcRef, status, infoFlags, sb in
            guard let srcRef else { return }
            let ptr = srcRef.assumingMemoryBound(to: UInt64.self)
            let startNs = ptr[0]
            let rtpTs = UInt32(ptr[1])
            let rotRaw = Int(ptr[3])
            ptr.deallocate()
            guard let refcon else { return }
            let enc = Unmanaged<VideoToolboxH264Encoder>.fromOpaque(refcon).takeUnretainedValue()
            guard status == noErr, let sb else {
                // Only log real errors (non-drop failures); avoid keyframe retry storms when VBV drops an oversized frame
                if status != noErr {
                    print("[VT] outputCallback error status=\(status) infoFlags=\(infoFlags.rawValue)")
                }
                return
            }
            let rot = RTCVideoRotation(rawValue: rotRaw) ?? ._0
            enc.handleSample(sb, startNs: startNs, rtpTs: rtpTs, rotation: rot)
        }

        var specsToTry: [([CFString: Any], Bool, Bool)] = []
        if preferHardware {
            if #available(macOS 11.3, *) {
                specsToTry.append(([
                    kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
                    kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true
                ], true, true))
            }
            specsToTry.append(([kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true], true, false))
        }
        specsToTry.append(([kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: false], false, false))

        var lastStatus: OSStatus = -1
        var lowLatRCUsed = false
        for (spec, isHW, isLowLatRC) in specsToTry {
            var candidate: VTCompressionSession?
            lastStatus = VTCompressionSessionCreate(
                allocator: nil,
                width: w,
                height: h,
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: spec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: cb,
                refcon: Unmanaged.passUnretained(self).toOpaque(),
                compressionSessionOut: &candidate
            )
            if lastStatus == noErr, let candidate {
                created = candidate
                hwUsed = isHW
                lowLatRCUsed = isLowLatRC
                break
            }
        }

        guard lastStatus == noErr, let s = created else {
            print("[VT] createSession FAILED lastStatus=\(lastStatus) w=\(w) h=\(h)")
            return Int(lastStatus)
        }
        print("[VT] createSession OK hw=\(hwUsed) w=\(w) h=\(h) bps=\(bps) fps=\(fps) lowLat=\(lowLatencyMode)")

        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaximizePowerEfficiency, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowTemporalCompression, value: kCFBooleanTrue)

        if #available(macOS 11.0, *) {
            let speedPriority: CFBoolean = lowLatencyMode ? kCFBooleanTrue : kCFBooleanFalse
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: speedPriority)
        }

        let profileId = codecInfo.parameters["profile-level-id"]?.lowercased() ?? ""
        if profileId.hasPrefix("42") {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CAVLC)
        } else if profileId.hasPrefix("64") {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
        } else {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Main_AutoLevel)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
        }

        applyRateProperties(to: s, bps: bps, fps: fps, lowLatRC: lowLatRCUsed)
        VTCompressionSessionPrepareToEncodeFrames(s)

        lock.withLock {
            session = s
            actualHardwareUsed = hwUsed
            lowLatencyRateControlActive = lowLatRCUsed
        }
        return 0
    }

    private func applyRateProperties(to s: VTCompressionSession, bps: UInt32, fps: UInt32, lowLatRC: Bool? = nil) {
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bps))
        let isLowLatRC = lowLatRC ?? lowLatencyRateControlActive
        if !isLowLatRC {
            // Sunshine-style short-window burst cap (~1.45x target) to avoid Wi-Fi UDP queue bloat on keyframes
            let byteLimitPerSec = Int(max(650_000, Double(bps) * 1.45 / 8.0))
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: [byteLimitPerSec, 1] as CFArray)
        }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 5))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 5.0))
    }

    private func extractOrConvertPixelBuffer(from buffer: any RTCVideoFrameBuffer) -> CVPixelBuffer? {
        if let cvBuf = buffer as? RTCCVPixelBuffer {
            return cvBuf.pixelBuffer
        }
        let i420 = buffer.toI420()
        let w = Int(i420.width)
        let h = Int(i420.height)
        guard w > 0, h > 0 else { return nil }

        var pool = lock.withLock { pixelBufferPool }
        if pool == nil {
            let poolAttrs: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: 3]
            let pbAttrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey: w,
                kCVPixelBufferHeightKey: h,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
            ]
            var createdPool: CVPixelBufferPool?
            if CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, pbAttrs as CFDictionary, &createdPool) == kCVReturnSuccess {
                pool = createdPool
                lock.withLock { pixelBufferPool = createdPool }
            }
        }

        var pbOut: CVPixelBuffer?
        if let pool {
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOut)
        } else {
            let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
            CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &pbOut)
        }
        guard let pb = pbOut else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        if let yDst = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) {
            let yDstStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let ySrc = i420.dataY
            let ySrcStride = Int(i420.strideY)
            for row in 0..<h {
                memcpy(yDst.advanced(by: row * yDstStride), ySrc.advanced(by: row * ySrcStride), w)
            }
        }
        if let uvDst = CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self) {
            let uvDstStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            let uSrc = i420.dataU
            let vSrc = i420.dataV
            let uStride = Int(i420.strideU)
            let vStride = Int(i420.strideV)
            let halfH = h / 2
            let halfW = w / 2
            for row in 0..<halfH {
                let dRow = uvDst.advanced(by: row * uvDstStride)
                let uRow = uSrc.advanced(by: row * uStride)
                let vRow = vSrc.advanced(by: row * vStride)
                for col in 0..<halfW {
                    dRow[col * 2] = uRow[col]
                    dRow[col * 2 + 1] = vRow[col]
                }
            }
        }
        return pb
    }

    private func handleSample(_ sb: CMSampleBuffer, startNs: UInt64, rtpTs: UInt32, rotation: RTCVideoRotation) {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let ms = Double(nowNs &- startNs) / 1_000_000.0
        let (hwUsed, mode) = lock.withLock { (actualHardwareUsed, codecMode) }

        guard let cb = lock.withLock({ callback }) else {
            telemetry.record(encodeMs: ms, hardwareUsed: hwUsed)
            return
        }

        var isKey = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[AnyHashable: Any]],
           let first = arr.first, let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKey = !notSync
        }

        let out = NSMutableData()
        let startCode: [UInt8] = [0, 0, 0, 1]
        if isKey, let fd = CMSampleBufferGetFormatDescription(sb) {
            var paramCount = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &paramCount, nalUnitHeaderLengthOut: nil)
            for idx in 0..<paramCount {
                var p: UnsafePointer<UInt8>?
                var len = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: idx, parameterSetPointerOut: &p, parameterSetSizeOut: &len, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                   let p, len > 0 {
                    out.append(startCode, length: 4)
                    out.append(p, length: len)
                }
            }
        }

        guard let bb = CMSampleBufferGetDataBuffer(sb) else { return }
        var total = 0
        var ptr: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &total, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
              let ptr else { return }

        var off = 0
        while off + 4 <= total {
            var nLenBE: UInt32 = 0
            memcpy(&nLenBE, ptr.advanced(by: off), 4)
            let nLen = Int(CFSwapInt32BigToHost(nLenBE))
            off += 4
            guard nLen > 0, off + nLen <= total else { break }
            out.append(startCode, length: 4)
            out.append(ptr.advanced(by: off), length: nLen)
            off += nLen
        }
        guard out.length > 0 else { return }
        telemetry.record(encodeMs: ms, hardwareUsed: hwUsed, frameBytes: out.length)

        let (encW, encH) = lock.withLock { (width, height) }
        let img = RTCEncodedImage()
        img.buffer = out as Data
        img.encodedWidth = encW
        img.encodedHeight = encH
        img.timeStamp = rtpTs
        img.frameType = isKey ? .videoFrameKey : .videoFrameDelta
        img.rotation = rotation
        img.contentType = (mode == .screensharing) ? .screenshare : .unspecified
        img.qp = NSNumber(value: 25)

        let spec = RTCCodecSpecificInfoH264()
        spec.packetizationMode = .nonInterleaved
        _ = cb(img, spec)
    }
}
