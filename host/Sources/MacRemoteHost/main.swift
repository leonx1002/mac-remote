import Foundation
import AppKit

struct LaunchOptions {
    var headless = false
    var syntheticTestSource = false
    var disableTLS = false
    var httpPort: UInt16?
    var httpsPort: UInt16?
    var fixedPin: String?
}

func parseLaunchOptions() -> LaunchOptions {
    var opts = LaunchOptions()
    let args = CommandLine.arguments
    var i = 1
    while i < args.count {
        switch args[i] {
        case "--headless":
            opts.headless = true
        case "--synthetic-test-source":
            opts.syntheticTestSource = true
        case "--no-tls":
            opts.disableTLS = true
        case "--http-port":
            if i + 1 < args.count, let p = UInt16(args[i + 1]) { opts.httpPort = p; i += 1 }
        case "--https-port":
            if i + 1 < args.count, let p = UInt16(args[i + 1]) { opts.httpsPort = p; i += 1 }
        case "--pin":
            if i + 1 < args.count { opts.fixedPin = args[i + 1]; i += 1 }
        default:
            break
        }
        i += 1
    }
    return opts
}

let opts = parseLaunchOptions()
let configStore = ConfigStore(
    httpPortOverride: opts.httpPort,
    httpsPortOverride: opts.httpsPort,
    disableTLSOverride: opts.disableTLS
)

let authManager = AuthManager(configStore: configStore)
if let fixed = opts.fixedPin, fixed.count == 6, fixed.allSatisfy(\.isNumber) {
    authManager.setPin(fixed)
}

let certManager = CertificateManager()
let webRTCManager = WebRTCManager(configStore: configStore, useSyntheticSource: opts.syntheticTestSource)
let webDistURL = ConfigStore.resolveWebDistPath()

let server = HttpWebSocketServer(
    configStore: configStore,
    authManager: authManager,
    certManager: certManager,
    webRTCManager: webRTCManager,
    webDistURL: webDistURL
)

do {
    try server.start()
} catch {
    fputs("[Fatal] Server konnte nicht gestartet werden: \(error.localizedDescription)\n", stderr)
    exit(1)
}

let info = server.buildPublicInfo(requestHost: nil, isTLS: false)
print("==========================================")
print("  Mac Remote Host gestartet")
print("==========================================")
print("  Mac:          \(info.hostName) (\(info.macModel))")
if let http = info.urls.http {
    print("  Web-Adresse:  \(http)")
}
if let https = info.urls.https {
    print("  HTTPS (PWA):  \(https)")
}
if let mdns = info.urls.mdns {
    print("  Bonjour URL:  \(mdns)")
}
print("  Pairing-PIN:  \(authManager.pairingPin)")
print("  Web-Bundle:   \(webDistURL?.path ?? "NICHT GEFUNDEN (nur API/WS)")")
print("  Bildschirmaufnahme: \(info.screenRecordingGranted ? "OK" : "FEHLT")")
print("  Bedienungshilfen:   \(info.accessibilityGranted ? "OK" : "FEHLT")")
print("  H.264 HW:     \(info.capabilities.hardwareH264 ? "VideoToolbox Hardware" : "Software")")
print("  Max Display:  \(info.capabilities.maxRefreshRateHz) Hz")
if opts.syntheticTestSource {
    print("  Test-Quelle:  SYNTHETISCHES TESTBILD AKTIV (--synthetic-test-source)")
}
print("==========================================")
fflush(stdout)

if opts.headless {
    RunLoop.main.run()
} else {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let state = HostAppState(
        configStore: configStore,
        authManager: authManager,
        webRTCManager: webRTCManager,
        server: server
    )
    webRTCManager.observer = state
    let delegate = HostAppDelegate(state: state, headless: false)
    app.delegate = delegate
    app.run()
}
