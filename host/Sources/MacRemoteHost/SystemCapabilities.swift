import Foundation
import AppKit
import CoreGraphics
import ApplicationServices
import SystemConfiguration
import VideoToolbox
import WebRTC
import Darwin

struct DisplayDescriptor: Codable {
    let id: UInt32
    let name: String
    let width: Int
    let height: Int
    let scaleFactor: Double
    let refreshRateHz: Int
    let isMain: Bool
}

struct HostCapabilitiesPayload: Codable {
    let supportedResolutions: [String]
    let supportedFps: [Int]
    let maxRefreshRateHz: Int
    let hardwareH264: Bool
    let hardwareHevc: Bool
    let hevcWebRtcSupported: Bool
    let supportedWebRtcCodecs: [String]
    let displays: [DisplayDescriptor]
}

struct HostPublicInfoPayload: Codable {
    let hostName: String
    let macModel: String
    let macOSVersion: String
    let version: String
    let protocolVersion: Int
    let supportedFeatures: [String]
    let online: Bool
    let requiresApproval: Bool
    let authConfigured: Bool
    let passkeyCount: Int
    let allowLocalPin: Bool
    let screenRecordingGranted: Bool
    let accessibilityGranted: Bool
    let activeSessionsCount: Int
    let capabilities: HostCapabilitiesPayload
    let urls: HostUrlsPayload
    let remoteAccess: RemoteAccessStatus
    let iceServers: [IceServerConfig]
}

struct HostUrlsPayload: Codable {
    let http: String?
    let https: String?
    let mdns: String?
}

final class SystemCapabilities {
    static var appVersion: String {
        AppUpdater.currentVersion
    }

    private static var prevCpuTicks: (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)?

    static func hostName() -> String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }

    static func localBonjourHostname() -> String {
        if let local = SCDynamicStoreCopyLocalHostName(nil) as String?, !local.isEmpty {
            return local.hasSuffix(".local") ? local : "\(local).local"
        }
        let raw = ProcessInfo.processInfo.hostName
        let firstLabel = raw.split(separator: ".").first.map(String.init) ?? raw
        return "\(firstLabel).local"
    }

    static func macModel() -> String {
        runSysctl("hw.model") ?? "Mac"
    }

    static func macOSVersion() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    static func isScreenRecordingGranted() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    static func isAccessibilityGranted() -> Bool {
        AXIsProcessTrusted()
    }

    static func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
    }

    static func requestAccessibilityPrompt() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    static func openPrivacyPane(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Clears stale macOS TCC entries (e.g. after updating/reinstalling an ad-hoc signed bundle)
    /// and re-triggers clean permission prompts.
    static func resetPermissionsForReinstall() {
        let bundleId = Bundle.main.bundleIdentifier ?? "com.macremote.host"
        for service in ["ScreenCapture", "Accessibility"] {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            task.arguments = ["reset", service, bundleId]
            task.standardOutput = Pipe()
            task.standardError = Pipe()
            try? task.run()
            task.waitUntilExit()
        }
        requestScreenRecording()
        requestAccessibilityPrompt()
        openPrivacyPane("Privacy_ScreenCapture")
    }

    static func activeLANIPv4Addresses() -> [String] {
        var addresses: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp, !isLoopback, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: hostname)
                    if !ip.hasPrefix("169.254.") && !ip.hasPrefix("127.") {
                        let name = String(cString: current.pointee.ifa_name)
                        if name == "en0" {
                            addresses.insert(ip, at: 0)
                        } else if !addresses.contains(ip) {
                            addresses.append(ip)
                        }
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return addresses
    }

    static func queryDisplays() -> [DisplayDescriptor] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)

        let mainId = CGMainDisplayID()
        let screens = NSScreen.screens

        return ids.enumerated().map { idx, id in
            let mode = CGDisplayCopyDisplayMode(id)
            let pixelW = mode?.pixelWidth ?? Int(CGDisplayPixelsWide(id))
            let pixelH = mode?.pixelHeight ?? Int(CGDisplayPixelsHigh(id))
            let pointW = max(1, Int(CGDisplayBounds(id).width))
            let scale = Double(pixelW) / Double(pointW)
            var hz = Int((mode?.refreshRate ?? 0).rounded())
            if hz <= 0 {
                if let matchingScreen = screens.first(where: {
                    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id
                }) {
                    hz = matchingScreen.maximumFramesPerSecond
                }
            }
            if hz <= 0 { hz = 60 }
            let name = id == mainId ? "Integriertes Display" : "Display \(idx + 1)"
            return DisplayDescriptor(
                id: id,
                name: name,
                width: pixelW,
                height: pixelH,
                scaleFactor: (scale * 100).rounded() / 100,
                refreshRateHz: hz,
                isMain: id == mainId
            )
        }
    }

    static func probeHardwareEncoder(codecType: CMVideoCodecType) -> Bool {
        var session: VTCompressionSession?
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true
        ]
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: 1920,
            height: 1080,
            codecType: codecType,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        if let s = session {
            VTCompressionSessionInvalidate(s)
        }
        return status == noErr
    }

    private static let cachedHardwareH264: Bool = probeHardwareEncoder(codecType: kCMVideoCodecType_H264)
    private static let cachedHardwareHevc: Bool = probeHardwareEncoder(codecType: kCMVideoCodecType_HEVC)

    static func buildCapabilities() -> HostCapabilitiesPayload {
        let displays = queryDisplays()
        let mainDisplay = displays.first(where: { $0.isMain }) ?? displays.first
        let maxW = mainDisplay?.width ?? 1920
        let maxH = mainDisplay?.height ?? 1080
        let maxHz = max(60, displays.map { $0.refreshRateHz }.max() ?? 60)

        var resolutions: [String] = ["auto", "720p", "1080p"]
        if maxW >= 2560 || maxH >= 1440 { resolutions.append("1440p") }
        if maxW >= 3840 || maxH >= 2160 { resolutions.append("4k") }

        var fpsOptions: [Int] = [30, 60]
        if maxHz >= 90 { fpsOptions.append(90) }
        if maxHz >= 120 { fpsOptions.append(120) }

        var webRtcCodecs: [String] = ["h264", "h264-baseline"]
        let registered = Set(RTCDefaultVideoEncoderFactory.supportedCodecs().map { $0.name.lowercased() })
        for name in ["vp9", "av1", "vp8"] where registered.contains(name) {
            webRtcCodecs.append(name)
        }

        return HostCapabilitiesPayload(
            supportedResolutions: resolutions,
            supportedFps: fpsOptions,
            maxRefreshRateHz: maxHz,
            hardwareH264: cachedHardwareH264,
            hardwareHevc: cachedHardwareHevc,
            // WebRTC M159 binary framework does not register H265 RTP payload types in SDP
            hevcWebRtcSupported: false,
            supportedWebRtcCodecs: webRtcCodecs,
            displays: displays
        )
    }

    static func currentCpuUsagePct() -> Double {
        var cpuInfo: processor_info_array_t?
        var numCpuInfo: mach_msg_type_number_t = 0
        var numCpus: natural_t = 0
        let err = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCpus, &cpuInfo, &numCpuInfo)
        guard err == KERN_SUCCESS, let info = cpuInfo else { return 0 }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(Int(numCpuInfo) * MemoryLayout<integer_t>.stride))
        }

        var user: UInt64 = 0
        var sys: UInt64 = 0
        var idle: UInt64 = 0
        var nice: UInt64 = 0
        for i in 0..<Int(numCpus) {
            let base = i * Int(CPU_STATE_MAX)
            user += UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
            sys += UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
            idle += UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
            nice += UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
        }

        defer { prevCpuTicks = (user, sys, idle, nice) }
        guard let prev = prevCpuTicks else { return 0 }
        let dUser = user &- prev.user
        let dSys = sys &- prev.system
        let dIdle = idle &- prev.idle
        let dNice = nice &- prev.nice
        let total = dUser + dSys + dIdle + dNice
        guard total > 0 else { return 0 }
        return ((Double(dUser + dSys + dNice) / Double(total)) * 1000).rounded() / 10
    }

    private static func runSysctl(_ key: String) -> String? {
        var size = 0
        sysctlbyname(key, nil, &size, nil, 0)
        guard size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(key, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }
}
