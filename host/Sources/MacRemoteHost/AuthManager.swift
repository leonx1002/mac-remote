import Foundation
import CryptoKit

struct SessionClaims: Codable {
    let sub: String
    let deviceName: String
    let exp: Int64
    let iat: Int64
}

final class AuthManager {
    private let configStore: ConfigStore
    private let lock = NSLock()
    private(set) var pairingPin: String
    private var failedAttemptsByIP: [String: (count: Int, lockedUntil: Date)] = [:]

    init(configStore: ConfigStore) {
        self.configStore = configStore
        self.pairingPin = Self.generateSixDigitPin()
    }

    @discardableResult
    func regeneratePin() -> String {
        lock.lock()
        defer { lock.unlock() }
        pairingPin = Self.generateSixDigitPin()
        return pairingPin
    }

    func setPin(_ customPin: String) {
        lock.lock()
        defer { lock.unlock() }
        pairingPin = customPin
    }

    func verifyPin(_ pin: String, clientIP: String) -> Result<String, AuthError> {
        lock.lock()
        defer { lock.unlock() }

        if let record = failedAttemptsByIP[clientIP], record.lockedUntil > Date() {
            let secs = Int(ceil(record.lockedUntil.timeIntervalSinceNow))
            return .failure(.rateLimited(seconds: max(1, secs)))
        }

        let trimmed = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard constantTimeEquals(trimmed, pairingPin) else {
            let prev = failedAttemptsByIP[clientIP]?.count ?? 0
            let next = prev + 1
            let lockUntil = next >= 5 ? Date().addingTimeInterval(30) : Date.distantPast
            failedAttemptsByIP[clientIP] = (next >= 5 ? 0 : next, lockUntil)
            return .failure(.invalidPin)
        }

        failedAttemptsByIP.removeValue(forKey: clientIP)
        return .success(issueToken(deviceName: "Paired Device"))
    }

    func issueToken(deviceName: String, ttlSeconds: Int64 = 60 * 60 * 24 * 7) -> String {
        let now = Int64(Date().timeIntervalSince1970)
        let claims = SessionClaims(
            sub: UUID().uuidString,
            deviceName: deviceName,
            exp: now + ttlSeconds,
            iat: now
        )
        let payloadData = (try? JSONEncoder().encode(claims)) ?? Data()
        let payloadB64 = base64URLEncode(payloadData)
        let key = SymmetricKey(data: Data(hexString: configStore.config.hmacSecretHex) ?? Data(configStore.config.hmacSecretHex.utf8))
        let sig = HMAC<SHA256>.authenticationCode(for: Data(payloadB64.utf8), using: key)
        let sigB64 = base64URLEncode(Data(sig))
        return "\(payloadB64).\(sigB64)"
    }

    func verifyToken(_ token: String) -> SessionClaims? {
        let parts = token.split(separator: ".")
        guard parts.count == 2 else { return nil }
        let payloadPart = String(parts[0])
        let sigPart = String(parts[1])
        guard let payloadData = base64URLDecode(payloadPart),
              let sigData = base64URLDecode(sigPart) else { return nil }

        let key = SymmetricKey(data: Data(hexString: configStore.config.hmacSecretHex) ?? Data(configStore.config.hmacSecretHex.utf8))
        guard HMAC<SHA256>.isValidAuthenticationCode(sigData, authenticating: Data(payloadPart.utf8), using: key) else {
            return nil
        }

        guard let claims = try? JSONDecoder().decode(SessionClaims.self, from: payloadData) else {
            return nil
        }
        guard claims.exp > Int64(Date().timeIntervalSince1970) else {
            return nil
        }
        return claims
    }

    func revokeAllTokens() {
        configStore.rotateSecret()
    }

    private static func generateSixDigitPin() -> String {
        var val: UInt32 = 0
        _ = SecRandomCopyBytes(kSecRandomDefault, MemoryLayout<UInt32>.size, &val)
        return String(format: "%06d", Int(val % 1_000_000))
    }

    private func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }

    private func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func base64URLDecode(_ str: String) -> Data? {
        var s = str.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = s.count % 4
        if rem > 0 { s += String(repeating: "=", count: 4 - rem) }
        return Data(base64Encoded: s)
    }
}

enum AuthError: Error {
    case invalidPin
    case rateLimited(seconds: Int)

    var localizedMessage: String {
        switch self {
        case .invalidPin:
            return "Ungültige PIN. Bitte prüfe den 6-stelligen Code auf dem Mac."
        case .rateLimited(let secs):
            return "Zu viele Fehlversuche. Bitte \(secs) Sekunden warten."
        }
    }
}

private extension Data {
    init?(hexString: String) {
        let chars = Array(hexString)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        for i in stride(from: 0, to: chars.count, by: 2) {
            guard let byte = UInt8(String(chars[i...i+1]), radix: 16) else { return nil }
            out.append(byte)
        }
        self = out
    }
}
