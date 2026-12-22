import Foundation
import WebRTC
import VideoToolbox
import CoreMedia
import CoreVideo

final class EncoderTelemetry {
    private let lock = NSLock()
    private var emaEncodeMs: Double = 0
    private var encodedTimestampsNs: [Int64] = []
    private var lastHardwareUsed: Bool = true

    func record(encodeMs: Double, hardwareUsed: Bool) {
        let now = Int64(DispatchTime.now().uptimeNanoseconds)
        lock.lock()
        emaEncodeMs = emaEncodeMs == 0 ? encodeMs : (emaEncodeMs * 0.85 + encodeMs * 0.15)
        lastHardwareUsed = hardwareUsed
        encodedTimestampsNs.append(now)
        let cutoff = now - 1_000_000_000
        encodedTimestampsNs.removeAll { $0 < cutoff }
        lock.unlock()
    }

    func snapshot() -> (encodeTimeMs: Double, encodedFps: Double, hardwareAccelerated: Bool) {
        let now = Int64(DispatchTime.now().uptimeNanoseconds)
        lock.lock()
        defer { lock.unlock() }
        let cutoff = now - 1_000_000_000
        encodedTimestampsNs.removeAll { $0 < cutoff }
        return ((emaEncodeMs * 10).rounded() / 10, Double(encodedTimestampsNs.count), lastHardwareUsed)
    }
}

final class VideoToolboxEncoderFactory: NSObject, RTCVideoEncoderFactory {
    var hardwareEncodingEnabled: Bool = true
    var lowLatencyMode: Bool = true
    var telemetry: EncoderTelemetry

    init(telemetry: EncoderTelemetry) {
        self.telemetry = telemetry
        super.init()
    }

    func createEncoder(_ info: RTCVideoCodecInfo) -> (any RTCVideoEncoder)? {
        if info.name == kRTCVideoCodecH264Name {
            if hardwareEncodingEnabled {
                return InstrumentedVideoToolboxH264Encoder(codecInfo: info, telemetry: telemetry)
            }
            return SoftwareH264EncoderFallback(codecInfo: info, telemetry: telemetry)
        }
        return RTCDefaultVideoEncoderFactory().createEncoder(info)
    }

    func supportedCodecs() -> [RTCVideoCodecInfo] {
        var list = RTCVideoEncoderH264.supportedCodecs()
        for c in RTCDefaultVideoEncoderFactory.supportedCodecs() where c.name != kRTCVideoCodecH264Name {
            list.append(c)
        }
        return list
    }
}

/// Wraps WebRTC's native Apple VideoToolbox H.264 encoder (`RTCVideoEncoderH264`)
/// with per-frame encode latency and FPS instrumentation while preserving zero-copy `CVPixelBuffer` handling.
final class InstrumentedVideoToolboxH264Encoder: NSObject, RTCVideoEncoder {
    private let inner: RTCVideoEncoderH264
    private let telemetry: EncoderTelemetry
    private let timingLock = NSLock()
    private var startTimeByRtpTs: [UInt32: UInt64] = [:]

    init(codecInfo: RTCVideoCodecInfo, telemetry: EncoderTelemetry) {
        self.inner = RTCVideoEncoderH264(codecInfo: codecInfo)
        self.telemetry = telemetry
        super.init()
    }

    func setCallback(_ callback: RTCVideoEncoderCallback?) {
        inner.setCallback { [weak self] encodedImage, codecSpecificInfo in
            if let self {
                let endNs = DispatchTime.now().uptimeNanoseconds
                let startNs = self.timingLock.withLock { self.startTimeByRtpTs.removeValue(forKey: encodedImage.timeStamp) }
                if let startNs {
                    let ms = Double(endNs &- startNs) / 1_000_000.0
                    self.telemetry.record(encodeMs: ms, hardwareUsed: true)
                }
            }
            return callback?(encodedImage, codecSpecificInfo) ?? false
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
            if startTimeByRtpTs.count > 64 {
                startTimeByRtpTs.removeAll()
            }
            startTimeByRtpTs[rtpTs] = nowNs
        }
        return inner.encode(frame, codecSpecificInfo: info, frameTypes: frameTypes)
    }

    func setBitrate(_ bitrateKbit: UInt32, framerate: UInt32) -> Int32 {
        inner.setBitrate(bitrateKbit, framerate: framerate)
    }

    func implementationName() -> String {
        inner.implementationName()
    }

    func scalingSettings() -> RTCVideoEncoderQpThresholds? {
        nil
    }

    var resolutionAlignment: Int { inner.resolutionAlignment }
    var applyAlignmentToAllSimulcastLayers: Bool { inner.applyAlignmentToAllSimulcastLayers }
    var supportsNativeHandle: Bool { inner.supportsNativeHandle }
}

/// Optional software-preferred VideoToolbox/fallback wrapper when user explicitly disables hardware encoding.
private final class SoftwareH264EncoderFallback: NSObject, RTCVideoEncoder {
    private let codecInfo: RTCVideoCodecInfo
    private let telemetry: EncoderTelemetry
    private var callback: RTCVideoEncoderCallback?
    private var session: VTCompressionSession?
    private var width: Int32 = 0
    private var height: Int32 = 0
    private var targetBitrateBps: UInt32 = 10_000_000
    private var targetFps: UInt32 = 60
    private let lock = NSLock()

    init(codecInfo: RTCVideoCodecInfo, telemetry: EncoderTelemetry) {
        self.codecInfo = codecInfo
        self.telemetry = telemetry
        super.init()
    }

    deinit {
        if let s = session {
            VTCompressionSessionInvalidate(s)
        }
    }

    func setCallback(_ callback: RTCVideoEncoderCallback?) {
        lock.withLock { self.callback = callback }
    }

    func startEncode(with settings: RTCVideoEncoderSettings, numberOfCores: Int32) -> Int {
        lock.lock()
        width = Int32(settings.width)
        height = Int32(settings.height)
        targetBitrateBps = max(800_000, settings.startBitrate * 1000)
        targetFps = max(15, settings.maxFramerate)
        let old = session
        session = nil
        lock.unlock()
        if let old { VTCompressionSessionInvalidate(old) }
        return createSession()
    }

    func release() -> Int {
        let old = lock.withLock { () -> VTCompressionSession? in
            let s = session
            session = nil
            return s
        }
        if let old { VTCompressionSessionInvalidate(old) }
        return 0
    }

    func encode(_ frame: RTCVideoFrame, codecSpecificInfo info: (any RTCCodecSpecificInfo)?, frameTypes: [NSNumber]) -> Int {
        let active: VTCompressionSession? = lock.withLock { session }
        guard let active, let cvBuf = frame.buffer as? RTCCVPixelBuffer else { return -1 }
        let startPtr = UnsafeMutablePointer<UInt64>.allocate(capacity: 2)
        startPtr[0] = DispatchTime.now().uptimeNanoseconds
        startPtr[1] = UInt64(UInt32(bitPattern: frame.timeStamp))
        let forceKey = frameTypes.contains { $0.uintValue == RTCFrameType.videoFrameKey.rawValue }
        let props: CFDictionary? = forceKey ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary) : nil
        let pts = CMTime(value: frame.timeStampNs, timescale: 1_000_000_000)
        let st = VTCompressionSessionEncodeFrame(active, imageBuffer: cvBuf.pixelBuffer, presentationTimeStamp: pts, duration: .invalid, frameProperties: props, sourceFrameRefcon: startPtr, infoFlagsOut: nil)
        if st != noErr { startPtr.deallocate() }
        return Int(st)
    }

    func setBitrate(_ bitrateKbit: UInt32, framerate: UInt32) -> Int32 {
        lock.withLock {
            targetBitrateBps = max(500_000, bitrateKbit * 1000)
            targetFps = max(15, min(120, framerate))
            if let s = session {
                VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: targetBitrateBps))
                VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: targetFps))
            }
        }
        return 0
    }

    func implementationName() -> String { "VideoToolbox-Software-H264" }
    func scalingSettings() -> RTCVideoEncoderQpThresholds? { nil }
    var resolutionAlignment: Int { 2 }
    var applyAlignmentToAllSimulcastLayers: Bool { false }
    var supportsNativeHandle: Bool { true }

    private func createSession() -> Int {
        let (w, h, fps, bps) = lock.withLock { (width, height, targetFps, targetBitrateBps) }
        var created: VTCompressionSession?
        let spec: [CFString: Any] = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: false]
        let cb: VTCompressionOutputCallback = { refcon, srcRef, status, _, sb in
            guard let srcRef else { return }
            let ptr = srcRef.assumingMemoryBound(to: UInt64.self)
            let startNs = ptr[0]
            let rtpTs = UInt32(ptr[1])
            ptr.deallocate()
            guard status == noErr, let sb, let refcon else { return }
            let enc = Unmanaged<SoftwareH264EncoderFallback>.fromOpaque(refcon).takeUnretainedValue()
            enc.handleSample(sb, startNs: startNs, rtpTs: rtpTs)
        }
        let st = VTCompressionSessionCreate(allocator: nil, width: max(2, w), height: max(2, h), codecType: kCMVideoCodecType_H264, encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: cb, refcon: Unmanaged.passUnretained(self).toOpaque(), compressionSessionOut: &created)
        guard st == noErr, let s = created else { return Int(st) }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        lock.withLock { session = s }
        return 0
    }

    private func handleSample(_ sb: CMSampleBuffer, startNs: UInt64, rtpTs: UInt32) {
        let ms = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
        telemetry.record(encodeMs: ms, hardwareUsed: false)
        guard let cb = lock.withLock({ callback }) else { return }
        var isKey = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[AnyHashable: Any]],
           let first = arr.first, let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKey = !notSync
        }
        let out = NSMutableData()
        let sc: [UInt8] = [0, 0, 0, 1]
        if isKey, let fd = CMSampleBufferGetFormatDescription(sb) {
            for idx in 0..<2 {
                var p: UnsafePointer<UInt8>?; var len = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: idx, parameterSetPointerOut: &p, parameterSetSizeOut: &len, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let p, len > 0 {
                    out.append(sc, length: 4); out.append(p, length: len)
                }
            }
        }
        guard let bb = CMSampleBufferGetDataBuffer(sb) else { return }
        var total = 0; var ptr: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &total, dataPointerOut: &ptr) == kCMBlockBufferNoErr, let ptr else { return }
        var off = 0
        while off + 4 <= total {
            var nLenBE: UInt32 = 0; memcpy(&nLenBE, ptr.advanced(by: off), 4)
            let nLen = Int(CFSwapInt32BigToHost(nLenBE)); off += 4
            guard nLen > 0, off + nLen <= total else { break }
            out.append(sc, length: 4); out.append(ptr.advanced(by: off), length: nLen); off += nLen
        }
        guard out.length > 0 else { return }
        let img = RTCEncodedImage()
        img.buffer = out as Data; img.encodedWidth = width; img.encodedHeight = height
        img.timeStamp = rtpTs; img.frameType = isKey ? .videoFrameKey : .videoFrameDelta
        img.contentType = .screenshare
        let spec = RTCCodecSpecificInfoH264(); spec.packetizationMode = .nonInterleaved
        _ = cb(img, spec)
    }
}
