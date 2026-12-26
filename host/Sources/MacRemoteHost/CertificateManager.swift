import Foundation
import Security

final class CertificateManager {
    private let certsDir: URL
    private(set) var secIdentity: SecIdentity?
    private(set) var caDerData: Data?
    private var ephemeralKeychain: SecKeychain?
    private var ephemeralKeychainPath: String?

    init(certsDir: URL = ConfigStore.certsDir) {
        self.certsDir = certsDir
        try? FileManager.default.createDirectory(at: certsDir, withIntermediateDirectories: true)
    }

    deinit {
        if let kc = ephemeralKeychain {
            SecKeychainDelete(kc)
        }
        if let path = ephemeralKeychainPath {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    func ensureIdentity(ips: [String], bonjourHost: String) -> SecIdentity? {
        let caKeyURL = certsDir.appendingPathComponent("ca.key")
        let caCertURL = certsDir.appendingPathComponent("ca.crt")
        let caDerURL = certsDir.appendingPathComponent("ca.cer")
        let leafKeyURL = certsDir.appendingPathComponent("server.key")
        let leafCsrURL = certsDir.appendingPathComponent("server.csr")
        let leafCertURL = certsDir.appendingPathComponent("server.crt")
        let extURL = certsDir.appendingPathComponent("san.cnf")
        let p12URL = certsDir.appendingPathComponent("server.p12")
        let manifestURL = certsDir.appendingPathComponent("sans.txt")

        guard let opensslPath = findOpenSSL() else {
            print("[TLS] openssl nicht gefunden — HTTPS/WSS deaktiviert.")
            return nil
        }

        let fm = FileManager.default
        if !fm.fileExists(atPath: caKeyURL.path) || !fm.fileExists(atPath: caCertURL.path) {
            _ = runProcess(opensslPath, [
                "req", "-x509", "-new", "-nodes", "-newkey", "rsa:2048",
                "-keyout", caKeyURL.path,
                "-out", caCertURL.path,
                "-days", "3650",
                "-subj", "/CN=Mac Remote Local CA/O=Mac Remote",
                "-addext", "basicConstraints=critical,CA:TRUE",
                "-addext", "keyUsage=critical,keyCertSign,cRLSign"
            ])
            _ = runProcess(opensslPath, ["x509", "-in", caCertURL.path, "-outform", "DER", "-out", caDerURL.path])
        } else if !fm.fileExists(atPath: caDerURL.path) {
            _ = runProcess(opensslPath, ["x509", "-in", caCertURL.path, "-outform", "DER", "-out", caDerURL.path])
        }

        self.caDerData = try? Data(contentsOf: caDerURL)

        var sanEntries = ["DNS:localhost", "DNS:\(bonjourHost)", "IP:127.0.0.1"]
        for ip in ips where !sanEntries.contains("IP:\(ip)") {
            sanEntries.append("IP:\(ip)")
        }
        let sanSignature = sanEntries.joined(separator: ",")
        let existingSig = (try? String(contentsOf: manifestURL, encoding: .utf8)) ?? ""

        if existingSig != sanSignature || !fm.fileExists(atPath: p12URL.path) {
            let extContent = """
            [req]
            distinguished_name = dn
            req_extensions = v3_req
            prompt = no

            [dn]
            CN = \(bonjourHost)

            [v3_req]
            basicConstraints = CA:FALSE
            keyUsage = digitalSignature, keyEncipherment
            extendedKeyUsage = serverAuth
            subjectAltName = \(sanSignature)
            """
            try? extContent.write(to: extURL, atomically: true, encoding: .utf8)

            _ = runProcess(opensslPath, ["genrsa", "-out", leafKeyURL.path, "2048"])
            _ = runProcess(opensslPath, ["req", "-new", "-key", leafKeyURL.path, "-out", leafCsrURL.path, "-config", extURL.path])
            _ = runProcess(opensslPath, [
                "x509", "-req", "-in", leafCsrURL.path,
                "-CA", caCertURL.path, "-CAkey", caKeyURL.path, "-CAcreateserial",
                "-out", leafCertURL.path, "-days", "825", "-sha256",
                "-extensions", "v3_req", "-extfile", extURL.path
            ])
            _ = runProcess(opensslPath, [
                "pkcs12", "-export",
                "-out", p12URL.path,
                "-inkey", leafKeyURL.path,
                "-in", leafCertURL.path,
                "-certfile", caCertURL.path,
                "-passout", "pass:macremote"
            ])
            try? sanSignature.write(to: manifestURL, atomically: true, encoding: .utf8)
        }

        for secretURL in [caKeyURL, leafKeyURL, p12URL] where fm.fileExists(atPath: secretURL.path) {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: secretURL.path)
        }

        guard let p12Data = try? Data(contentsOf: p12URL) else { return nil }

        // Use an isolated ephemeral keychain so Login Keychain ACL prompts never block headless or ad-hoc signed runs
        if let oldKc = ephemeralKeychain {
            SecKeychainDelete(oldKc)
            ephemeralKeychain = nil
        }
        if let oldPath = ephemeralKeychainPath {
            try? FileManager.default.removeItem(atPath: oldPath)
            ephemeralKeychainPath = nil
        }

        let kcPath = NSTemporaryDirectory() + "macremote_\(UUID().uuidString).keychain-db"
        _ = runProcess("/usr/bin/security", ["create-keychain", "-p", "", kcPath])
        _ = runProcess("/usr/bin/security", ["set-keychain-settings", kcPath])
        _ = runProcess("/usr/bin/security", ["unlock-keychain", "-p", "", kcPath])

        var kc: SecKeychain?
        let kcStatus = SecKeychainOpen(kcPath, &kc)
        guard kcStatus == errSecSuccess, let kc else {
            print("[TLS] SecKeychainOpen fehlgeschlagen: \(kcStatus)")
            return nil
        }
        self.ephemeralKeychain = kc
        self.ephemeralKeychainPath = kcPath

        var items: CFArray?
        let options: [String: Any] = [
            kSecImportExportPassphrase as String: "macremote",
            kSecImportExportKeychain as String: kc
        ]
        let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess,
              let array = items as? [[String: Any]],
              let first = array.first,
              let identity = first[kSecImportItemIdentity as String] else {
            print("[TLS] SecPKCS12Import fehlgeschlagen: \(status)")
            return nil
        }

        self.secIdentity = (identity as! SecIdentity)
        return self.secIdentity
    }

    private func findOpenSSL() -> String? {
        for candidate in ["/usr/local/bin/openssl", "/opt/homebrew/bin/openssl", "/usr/bin/openssl"] {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    @discardableResult
    private func runProcess(_ launchPath: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launchPath)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        } catch {
            return -1
        }
    }
}
