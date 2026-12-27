import Foundation
import ScreenCaptureKit
import CoreVideo
import CoreMedia
import CoreGraphics

protocol ScreenCapturerDelegate: AnyObject {
    func screenCapturer(_ capturer: ScreenCapturer, didCapture pixelBuffer: CVPixelBuffer, timestampNs: Int64)
    func screenCapturer(_ capturer: ScreenCapturer, didFail error: Error)
    func screenCapturerDidDropFrame(_ capturer: ScreenCapturer)
}

struct CaptureProfile: Equatable {
    var displayID: CGDirectDisplayID
    var width: Int
    var height: Int
    var fps: Int
    var showsCursor: Bool
    var queueDepth: Int = 2
}

final class ScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate {
    weak var delegate: ScreenCapturerDelegate?

    private let videoQueue = DispatchQueue(label: "com.macremote.capture.video", qos: .userInteractive)
    private let stateLock = NSLock()
    private var stream: SCStream?
    private var isRunning = false
    private var useSyntheticSource: Bool
    private var syntheticTimer: DispatchSourceTimer?
    private var keepaliveTimer: DispatchSourceTimer?
    private var syntheticFrameIndex: Int64 = 0

    private var currentProfile: CaptureProfile
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastRealFrameNs: Int64 = 0
    private var lastDeliveredNs: Int64 = 0
    private var startupBoostUntilNs: Int64 = 0
    private var frameTimestampsNs: [Int64] = []
    private var realFrameTimestampsNs: [Int64] = []
    private var lastDirtyCoverage: Double = 1.0
    private var idleKeepaliveFps: Int?
    private(set) var captureFps: Double = 0
    private(set) var realActivityFps: Double = 0
    private(set) var droppedFrames: Int = 0

    init(useSyntheticSource: Bool = false) {
        self.useSyntheticSource = useSyntheticSource
        let displays = SystemCapabilities.queryDisplays()
        let main = displays.first(where: { $0.isMain }) ?? displays.first
        let w = Self.even(min(1920, main?.width ?? 1920))
        let h = Self.even(min(1080, main?.height ?? 1080))
        self.currentProfile = CaptureProfile(
            displayID: main?.id ?? CGMainDisplayID(),
            width: w,
            height: h,
            fps: min(60, main?.refreshRateHz ?? 60),
            showsCursor: true
        )
        super.init()
    }

    func activeProfile() -> CaptureProfile {
        stateLock.lock()
        defer { stateLock.unlock() }
        return currentProfile
    }

    func start(profile: CaptureProfile) async throws {
        let target = stateLock.withLock { () -> CaptureProfile in
            currentProfile = CaptureProfile(
                displayID: profile.displayID,
                width: Self.even(max(320, profile.width)),
                height: Self.even(max(240, profile.height)),
                fps: max(15, min(120, profile.fps)),
                showsCursor: profile.showsCursor,
                queueDepth: max(1, min(4, profile.queueDepth))
            )
            return currentProfile
        }

        if useSyntheticSource {
            startSyntheticStream(profile: target)
            return
        }

        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = shareable.displays.first(where: { $0.displayID == target.displayID }) ?? shareable.displays.first else {
            throw NSError(domain: "MacRemoteCapture", code: 404, userInfo: [NSLocalizedDescriptionKey: "Kein aktives Display gefunden."])
        }

        let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
        let config = makeStreamConfig(for: target)

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        try await scStream.startCapture()

        let now = Int64(DispatchTime.now().uptimeNanoseconds)
        stateLock.withLock {
            self.stream = scStream
            self.isRunning = true
            self.startupBoostUntilNs = now &+ 2_500_000_000
        }
        startKeepaliveLoop()
    }

    @discardableResult
    func reconfigure(profile: CaptureProfile) async -> Bool {
        let normalized = CaptureProfile(
            displayID: profile.displayID,
            width: Self.even(max(320, profile.width)),
            height: Self.even(max(240, profile.height)),
            fps: max(15, min(120, profile.fps)),
            showsCursor: profile.showsCursor,
            queueDepth: max(1, min(4, profile.queueDepth))
        )

        let state = stateLock.withLock { () -> (same: Bool, oldDisplay: CGDirectDisplayID, stream: SCStream?, synthetic: Bool, running: Bool) in
            if currentProfile == normalized && isRunning {
                return (true, currentProfile.displayID, stream, useSyntheticSource, isRunning)
            }
            let old = currentProfile.displayID
            currentProfile = normalized
            return (false, old, stream, useSyntheticSource, isRunning)
        }
        if state.same { return true }

        if state.synthetic {
            if state.running {
                startSyntheticStream(profile: normalized)
            }
            return true
        }

        if state.oldDisplay != normalized.displayID || state.stream == nil {
            await stop()
            do {
                try await start(profile: normalized)
                return true
            } catch {
                print("[Capture] restart on display change failed: \(error.localizedDescription)")
                return false
            }
        }

        if let s = state.stream {
            do {
                try await s.updateConfiguration(makeStreamConfig(for: normalized))
                startKeepaliveLoop()
                return true
            } catch {
                print("[Capture] updateConfiguration failed: \(error.localizedDescription)")
                return false
            }
        }
        return false
    }

    func setIdleKeepaliveFps(_ fps: Int?) {
        let clamped = fps.map { max(10, min(60, $0)) }
        let changed = stateLock.withLock { () -> Bool in
            if idleKeepaliveFps == clamped { return false }
            idleKeepaliveFps = clamped
            return isRunning && !useSyntheticSource
        }
        if changed {
            startKeepaliveLoop()
        }
    }

    func telemetrySnapshot() -> (captureFps: Double, realActivityFps: Double, dirtyCoverage: Double, droppedFrames: Int) {
        let now = Int64(DispatchTime.now().uptimeNanoseconds)
        return stateLock.withLock {
            let cutoff = now - 1_000_000_000
            realFrameTimestampsNs.removeAll { $0 < cutoff }
            realActivityFps = Double(realFrameTimestampsNs.count)
            // Decay stale dirty coverage cleanly when no new frames arrived in >1s
            let coverage = (now - lastRealFrameNs) > 1_200_000_000 ? 0.0 : lastDirtyCoverage
            return (captureFps, realActivityFps, coverage, droppedFrames)
        }
    }

    func stop() async {
        let (scStream, sTimer, kTimer) = stateLock.withLock { () -> (SCStream?, DispatchSourceTimer?, DispatchSourceTimer?) in
            let s = stream
            stream = nil
            isRunning = false
            let st = syntheticTimer
            syntheticTimer = nil
            let kt = keepaliveTimer
            keepaliveTimer = nil
            lastPixelBuffer = nil
            return (s, st, kt)
        }

        sTimer?.cancel()
        kTimer?.cancel()
        if let scStream {
            try? await scStream.stopCapture()
        }
    }

    /// Re-emits the latest captured frame and activates a short 150ms burst window so newly connected WebRTC peers on idle desktops receive steady frames immediately.
    func resendLastFrameIfNeeded() {
        videoQueue.async { [weak self] in
            guard let self else { return }
            let rawNow = Int64(DispatchTime.now().uptimeNanoseconds)
            let result = self.stateLock.withLock { () -> (CVPixelBuffer?, Int64) in
                guard self.isRunning else { return (nil, 0) }
                let ts = max(rawNow, self.lastDeliveredNs &+ 1_000_000)
                self.startupBoostUntilNs = max(self.startupBoostUntilNs, ts &+ 2_000_000_000)
                self.lastDeliveredNs = ts
                return (self.lastPixelBuffer, ts)
            }
            if let pb = result.0 {
                self.delegate?.screenCapturer(self, didCapture: pb, timestampNs: result.1)
            }
        }
    }

    /// Continuously maintains target FPS frame pacing by re-emitting the latest IOSurface `CVPixelBuffer` (zero-copy)
    /// whenever ScreenCaptureKit pauses on a static desktop, preventing WebRTC VBV resets and 2fps->60fps motion stutters.
    private func startKeepaliveLoop() {
        let (targetFps, throttledIdle) = stateLock.withLock { () -> (Int, Bool) in
            let baseFps = max(24, min(120, currentProfile.fps))
            if let idle = idleKeepaliveFps, idle < baseFps {
                return (max(10, idle), true)
            }
            return (baseFps, false)
        }
        let pollIntervalMs = max(4, min(25, (1000 / targetFps) / 2))

        let timer = DispatchSource.makeTimerSource(queue: videoQueue)
        timer.schedule(deadline: .now() + .milliseconds(pollIntervalMs), repeating: .milliseconds(pollIntervalMs))
        let prev = stateLock.withLock { () -> DispatchSourceTimer? in
            let old = keepaliveTimer
            keepaliveTimer = timer
            return old
        }
        prev?.cancel()

        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let rawNow = Int64(DispatchTime.now().uptimeNanoseconds)
            let result: (CVPixelBuffer?, Int64) = self.stateLock.withLock {
                guard self.isRunning, let pb = self.lastPixelBuffer else { return (nil, 0) }
                let sinceDeliveredNs = rawNow &- self.lastDeliveredNs
                let effectiveFps = self.idleKeepaliveFps ?? max(24, min(120, self.currentProfile.fps))
                let effIntervalNs = Int64(1_000_000_000 / max(10, effectiveFps))
                let thresholdNs = Int64(Double(effIntervalNs) * (throttledIdle ? 0.96 : 0.92))
                guard sinceDeliveredNs >= thresholdNs else { return (nil, 0) }
                let ts = max(rawNow, self.lastDeliveredNs &+ 1_000_000)
                self.lastDeliveredNs = ts
                self.frameTimestampsNs.append(ts)
                let cutoff = ts - 1_000_000_000
                self.frameTimestampsNs.removeAll { $0 < cutoff }
                self.captureFps = Double(self.frameTimestampsNs.count)
                return (pb, ts)
            }
            if let pb = result.0 {
                self.delegate?.screenCapturer(self, didCapture: pb, timestampNs: result.1)
            }
        }
        timer.resume()
    }

    private func makeStreamConfig(for profile: CaptureProfile) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = profile.width
        config.height = profile.height
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(profile.fps))
        config.queueDepth = profile.queueDepth
        config.showsCursor = profile.showsCursor
        config.scalesToFit = true
        config.capturesAudio = false
        if #available(macOS 14.0, *) {
            config.shouldBeOpaque = true
        }
        return config
    }

    // MARK: - SCStreamOutput
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        guard CMSampleBufferIsValid(sampleBuffer) else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        var dirtyFraction: Double = 0.25
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let first = attachments.first {
            if let statusRaw = first[.status] as? Int,
               let status = SCFrameStatus(rawValue: statusRaw) {
                if status == .idle || status == .blank || status == .suspended {
                    return
                }
            }
            if let rectList = first[.dirtyRects] as? [NSDictionary], !rectList.isEmpty {
                var dirtyArea: Double = 0
                for dict in rectList {
                    if let rect = CGRect(dictionaryRepresentation: dict) {
                        dirtyArea += max(0, Double(rect.width * rect.height))
                    }
                }
                let totalArea = Double(max(1, CVPixelBufferGetWidth(pixelBuffer) * CVPixelBufferGetHeight(pixelBuffer)))
                dirtyFraction = min(1.0, dirtyArea / totalArea)
            }
        }

        let rawNow = Int64(DispatchTime.now().uptimeNanoseconds)

        let ts: Int64 = stateLock.withLock {
            let monotonicTs = max(rawNow, lastDeliveredNs &+ 1_000_000)
            lastPixelBuffer = pixelBuffer
            lastRealFrameNs = monotonicTs
            lastDeliveredNs = monotonicTs
            lastDirtyCoverage = dirtyFraction
            if dirtyFraction >= 0.02 {
                // Snap back to full responsiveness immediately on visual motion
                idleKeepaliveFps = nil
            }
            let cutoff = monotonicTs - 1_000_000_000
            frameTimestampsNs.append(monotonicTs)
            frameTimestampsNs.removeAll { $0 < cutoff }
            realFrameTimestampsNs.append(monotonicTs)
            realFrameTimestampsNs.removeAll { $0 < cutoff }
            captureFps = Double(frameTimestampsNs.count)
            realActivityFps = Double(realFrameTimestampsNs.count)
            return monotonicTs
        }

        delegate?.screenCapturer(self, didCapture: pixelBuffer, timestampNs: ts)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        stateLock.lock()
        isRunning = false
        stateLock.unlock()
        delegate?.screenCapturer(self, didFail: error)
    }

    // MARK: - Synthetic NV12 Test Source (only when --synthetic-test-source is explicitly passed)
    private func startSyntheticStream(profile: CaptureProfile) {
        stateLock.lock()
        syntheticTimer?.cancel()
        isRunning = true
        let timer = DispatchSource.makeTimerSource(queue: videoQueue)
        let intervalNs = max(8_333_333, 1_000_000_000 / max(15, profile.fps))
        timer.schedule(deadline: .now(), repeating: .nanoseconds(intervalNs))
        syntheticTimer = timer
        stateLock.unlock()

        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.emitSyntheticFrame(width: profile.width, height: profile.height)
        }
        timer.resume()
    }

    private func emitSyntheticFrame(width: Int, height: Int) {
        var pbOut: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary,
            &pbOut
        ) == kCVReturnSuccess, let pb = pbOut else { return }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        syntheticFrameIndex &+= 1
        let idx = syntheticFrameIndex

        if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt8.self) {
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let maxBar = Int64(max(1, width - 80))
            let barX = Int((idx &* 8) % maxBar)
            for y in 0..<height {
                let row = yBase.advanced(by: y * yStride)
                let bg: UInt8 = UInt8(((y + Int(idx * 2)) % 96) + 28)
                memset(row, Int32(bg), width)
                if y >= height / 3 && y < (height * 2) / 3 {
                    memset(row.advanced(by: barX), 225, min(80, width - barX))
                }
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1)?.assumingMemoryBound(to: UInt8.self) {
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            let uvH = height / 2
            let uvVal: Int32 = 128
            for y in 0..<uvH {
                memset(uvBase.advanced(by: y * uvStride), uvVal, width)
            }
        }

        let ts = Int64(DispatchTime.now().uptimeNanoseconds)
        stateLock.lock()
        lastPixelBuffer = pb
        lastRealFrameNs = ts
        lastDeliveredNs = ts
        lastDirtyCoverage = 0.25
        frameTimestampsNs.append(ts)
        realFrameTimestampsNs.append(ts)
        let cutoff = ts - 1_000_000_000
        frameTimestampsNs.removeAll { $0 < cutoff }
        realFrameTimestampsNs.removeAll { $0 < cutoff }
        captureFps = Double(frameTimestampsNs.count)
        realActivityFps = Double(realFrameTimestampsNs.count)
        stateLock.unlock()

        delegate?.screenCapturer(self, didCapture: pb, timestampNs: ts)
    }

    static func even(_ n: Int) -> Int {
        let clamped = max(2, n)
        return clamped & ~1
    }
}
