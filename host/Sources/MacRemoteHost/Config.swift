import Foundation

struct IceServerConfig: Codable {
    var urls: [String]
    var username: String?
    var credential: String?
}

struct HostConfig: Codable {
    var httpPort: UInt16 = 8080
    var httpsPort: UInt16 = 8443
    var enableTLS: Bool = true
    var requireManualApproval: Bool = false
    var hmacSecretHex: String
    var iceServers: [IceServerConfig]

    static func defaultConfig() -> HostConfig {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let secret = bytes.map { String(format: "%02x", $0) }.joined()
        return HostConfig(
            httpPort: 8080,
            httpsPort: 8443,
            enableTLS: true,
            requireManualApproval: false,
            hmacSecretHex: secret,
            iceServers: [
                IceServerConfig(urls: ["stun:stun.l.google.com:19302"], username: nil, credential: nil),
                IceServerConfig(urls: ["stun:stun.cloudflare.com:3478"], username: nil, credential: nil)
            ]
        )
    }
}

final class ConfigStore {
    static var appSupportDir: URL = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent(".macremote", isDirectory: true)
    }()

    static var configURL: URL { appSupportDir.appendingPathComponent("config.json") }
    static var certsDir: URL { appSupportDir.appendingPathComponent("certs", isDirectory: true) }

    private(set) var config: HostConfig
    private let lock = NSLock()

    init(httpPortOverride: UInt16? = nil, httpsPortOverride: UInt16? = nil, disableTLSOverride: Bool = false) {
        try? FileManager.default.createDirectory(at: Self.appSupportDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: Self.certsDir, withIntermediateDirectories: true)

        if let data = try? Data(contentsOf: Self.configURL),
           let decoded = try? JSONDecoder().decode(HostConfig.self, from: data) {
            self.config = decoded
        } else {
            let fresh = HostConfig.defaultConfig()
            self.config = fresh
            Self.saveToDisk(fresh)
        }

        if let p = httpPortOverride { self.config.httpPort = p }
        if let p = httpsPortOverride { self.config.httpsPort = p }
        if disableTLSOverride { self.config.enableTLS = false }
    }

    func update(_ mutate: (inout HostConfig) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        mutate(&config)
        Self.saveToDisk(config)
    }

    func rotateSecret() {
        update { cfg in
            var bytes = [UInt8](repeating: 0, count: 32)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            cfg.hmacSecretHex = bytes.map { String(format: "%02x", $0) }.joined()
        }
    }

    private static func saveToDisk(_ config: HostConfig) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(config) {
            try? data.write(to: configURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        }
    }

    static func resolveWebDistPath() -> URL? {
        let fm = FileManager.default
        if let envPath = ProcessInfo.processInfo.environment["MAC_REMOTE_WEB_DIR"],
           fm.fileExists(atPath: envPath + "/index.html") {
            return URL(fileURLWithPath: envPath, isDirectory: true)
        }
        if let bundleRes = Bundle.main.resourceURL?.appendingPathComponent("web", isDirectory: true),
           fm.fileExists(atPath: bundleRes.appendingPathComponent("index.html").path) {
            return bundleRes
        }
        let cwdWeb = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("web/dist", isDirectory: true)
        if fm.fileExists(atPath: cwdWeb.appendingPathComponent("index.html").path) {
            return cwdWeb
        }
        let siblingWeb = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("../web/dist", isDirectory: true).standardizedFileURL
        if fm.fileExists(atPath: siblingWeb.appendingPathComponent("index.html").path) {
            return siblingWeb
        }
        return nil
    }
}
