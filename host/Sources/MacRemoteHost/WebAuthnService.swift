import Foundation
import CryptoKit
import Security

struct PasskeyCredential: Codable, Identifiable {
    let id: String
    let credentialIdB64U: String
    let label: String
    let publicKeyX963B64: String
    var signCount: UInt32
    var transports: [String]
    let createdAt: Int64
    var lastUsedAt: Int64?
}

struct WebAuthnOriginContext {
    let rpId: String
    let origin: String
}

private struct PendingChallenge {
    let challengeB64U: String
    let purpose: String // "register" | "login"
    let rpId: String
    let origin: String
    let username: String
    let expiresAt: Date
}

enum WebAuthnError: Error {
    case invalidRequest(String)
    case challengeMissingOrExpired
    case originMismatch(String)
    case rpIdMismatch
    case userVerificationRequired
    case unsupportedKeyAlgorithm
    case invalidSignature
    case unknownCredential
    case signCountRegression

    var message: String {
        switch self {
        case .invalidRequest(let msg): return msg
        case .challengeMissingOrExpired: return "WebAuthn-Challenge abgelaufen oder ungültig."
        case .originMismatch(let msg): return "Origin-Prüfung fehlgeschlagen: \(msg)"
        case .rpIdMismatch: return "RP-ID stimmt nicht überein."
        case .userVerificationRequired: return "Biometrische / PIN-Bestätigung (User Verification) erforderlich."
        case .unsupportedKeyAlgorithm: return "Nicht unterstützter Passkey-Algorithmus (ES256 P-256 erwartet)."
        case .invalidSignature: return "Passkey-Signatur ungültig."
        case .unknownCredential: return "Unbekannter oder widerrufener Passkey."
        case .signCountRegression: return "Mögliches Klonen erkannt (SignCount-Fehler)."
        }
    }
}

final class WebAuthnService {
    private let lock = NSLock()
    private var challenges: [String: PendingChallenge] = [:]

    static func resolveOriginContext(headers: [String: String], isTLS: Bool, isTrustedProxy: Bool = false) -> WebAuthnOriginContext {
        let forwardedHost = isTrustedProxy ? headers["x-forwarded-host"]?.split(separator: ",").first.map { String($0).trimmingCharacters(in: .whitespaces) } : nil
        let rawHost = (forwardedHost?.isEmpty == false ? forwardedHost : nil) ?? headers["host"] ?? "localhost"
        let protoHeader = isTrustedProxy ? headers["x-forwarded-proto"]?.split(separator: ",").first.map { String($0).trimmingCharacters(in: .whitespaces).lowercased() } : nil
        let scheme = ((protoHeader == "https") || isTLS || forwardedHost != nil) ? "https" : "http"

        let hostNoPort: String
        if rawHost.hasPrefix("["), let close = rawHost.firstIndex(of: "]") {
            hostNoPort = String(rawHost[rawHost.index(after: rawHost.startIndex)..<close])
        } else {
            hostNoPort = rawHost.split(separator: ":").first.map(String.init) ?? rawHost
        }

        let rpId = (hostNoPort == "127.0.0.1" || hostNoPort == "::1") ? "localhost" : hostNoPort.lowercased()
        let origin = "\(scheme)://\(rawHost)"
        return WebAuthnOriginContext(rpId: rpId, origin: origin)
    }

    func beginRegistration(username: String, existingCredentials: [PasskeyCredential], ctx: WebAuthnOriginContext) -> [String: Any] {
        let challenge = randomChallengeB64U()
        storeChallenge(PendingChallenge(
            challengeB64U: challenge,
            purpose: "register",
            rpId: ctx.rpId,
            origin: ctx.origin,
            username: username,
            expiresAt: Date().addingTimeInterval(120)
        ))

        let userIdB64U = base64URLEncode(Data(SHA256.hash(data: Data(username.utf8))))
        let exclude = existingCredentials.map { cred in
            [
                "type": "public-key",
                "id": cred.credentialIdB64U,
                "transports": cred.transports.isEmpty ? ["internal", "hybrid"] : cred.transports
            ] as [String: Any]
        }

        return [
            "challenge": challenge,
            "rp": ["name": "Mac Remote", "id": ctx.rpId],
            "user": [
                "id": userIdB64U,
                "name": username,
                "displayName": username
            ],
            "pubKeyCredParams": [
                ["type": "public-key", "alg": -7] // ES256 (ECDSA P-256)
            ],
            "timeout": 120000,
            "attestation": "none",
            "excludeCredentials": exclude,
            "authenticatorSelection": [
                "residentKey": "preferred",
                "userVerification": "required"
            ]
        ]
    }

    func finishRegistration(
        credentialIdB64U: String,
        clientDataJSONB64U: String,
        attestationObjectB64U: String,
        transports: [String],
        label: String,
        ctx: WebAuthnOriginContext
    ) throws -> PasskeyCredential {
        guard let clientData = base64URLDecode(clientDataJSONB64U),
              let attData = base64URLDecode(attestationObjectB64U),
              let clientObj = try? JSONSerialization.jsonObject(with: clientData) as? [String: Any],
              let type = clientObj["type"] as? String,
              let challenge = clientObj["challenge"] as? String,
              let origin = clientObj["origin"] as? String else {
            throw WebAuthnError.invalidRequest("Ungültige WebAuthn-Registrierungsdaten.")
        }

        guard type == "webauthn.create" else {
            throw WebAuthnError.invalidRequest("Ungültiger ClientData-Typ.")
        }

        guard let pending = consumeChallenge(challenge, expectedPurpose: "register") else {
            throw WebAuthnError.challengeMissingOrExpired
        }

        guard origin == pending.origin || origin == ctx.origin else {
            throw WebAuthnError.originMismatch("\(origin) != \(pending.origin)")
        }

        let attCbor = try CBORDecoder.decode(attData)
        guard case .map(let attMap) = attCbor,
              let authDataVal = attMap[.text("authData")],
              case .bytes(let authData) = authDataVal else {
            throw WebAuthnError.invalidRequest("authData fehlt in attestationObject.")
        }

        // authData layout: rpIdHash(32) + flags(1) + signCount(4) + aaguid(16) + credIdLen(2) + credId + coseKey
        guard authData.count >= 55 else {
            throw WebAuthnError.invalidRequest("authData zu kurz.")
        }

        let rpIdHash = Data(authData[0..<32])
        let expectedRpHash = Data(SHA256.hash(data: Data(pending.rpId.utf8)))
        guard rpIdHash == expectedRpHash else {
            throw WebAuthnError.rpIdMismatch
        }

        let flags = authData[32]
        let userPresent = (flags & 0x01) != 0
        let userVerified = (flags & 0x04) != 0
        let hasAttestedCred = (flags & 0x40) != 0
        guard userPresent, userVerified, hasAttestedCred else {
            throw WebAuthnError.userVerificationRequired
        }

        let signCount = readUInt32BE(authData, offset: 33)
        let credIdLen = Int((UInt16(authData[53]) << 8) | UInt16(authData[54]))
        let credStart = 55
        let credEnd = credStart + credIdLen
        guard authData.count > credEnd else {
            throw WebAuthnError.invalidRequest("Credential-ID außerhalb der Grenzen.")
        }
        let parsedCredId = Data(authData[credStart..<credEnd])
        let coseSlice = Data(authData[credEnd...])

        let coseVal = try CBORDecoder.decode(coseSlice)
        guard case .map(let coseMap) = coseVal else {
            throw WebAuthnError.unsupportedKeyAlgorithm
        }

        // COSE EC2 P-256: kty(1)=2, alg(3)=-7, crv(-1)=1, x(-2)=32 bytes, y(-3)=32 bytes
        guard case .uint(2) = coseMap[.int(1)],
              case .nint(-7) = coseMap[.int(3)],
              case .uint(1) = coseMap[.int(-1)],
              case .bytes(let xData) = coseMap[.int(-2)],
              case .bytes(let yData) = coseMap[.int(-3)],
              xData.count == 32, yData.count == 32 else {
            throw WebAuthnError.unsupportedKeyAlgorithm
        }

        var x963 = Data([0x04])
        x963.append(xData)
        x963.append(yData)
        _ = try P256.Signing.PublicKey(x963Representation: x963)

        let credIdNormalized = base64URLEncode(parsedCredId)
        let now = Int64(Date().timeIntervalSince1970)
        return PasskeyCredential(
            id: UUID().uuidString,
            credentialIdB64U: credIdNormalized.isEmpty ? credentialIdB64U : credIdNormalized,
            label: label.isEmpty ? "Apple Passkey" : label,
            publicKeyX963B64: x963.base64EncodedString(),
            signCount: signCount,
            transports: transports.isEmpty ? ["hybrid", "internal"] : transports,
            createdAt: now,
            lastUsedAt: now
        )
    }

    func beginAuthentication(username: String, credentials: [PasskeyCredential], ctx: WebAuthnOriginContext) -> [String: Any] {
        let challenge = randomChallengeB64U()
        storeChallenge(PendingChallenge(
            challengeB64U: challenge,
            purpose: "login",
            rpId: ctx.rpId,
            origin: ctx.origin,
            username: username,
            expiresAt: Date().addingTimeInterval(120)
        ))

        let allow = credentials.map { cred in
            [
                "type": "public-key",
                "id": cred.credentialIdB64U,
                // Including "hybrid" instructs desktop browsers to present Cross-Device QR code for iPhone/iPad Face ID
                "transports": Array(Set(cred.transports + ["hybrid", "internal"]))
            ] as [String: Any]
        }

        return [
            "challenge": challenge,
            "rpId": ctx.rpId,
            "timeout": 120000,
            "userVerification": "required",
            "allowCredentials": allow
        ]
    }

    func finishAuthentication(
        credentialIdB64U: String,
        clientDataJSONB64U: String,
        authenticatorDataB64U: String,
        signatureB64U: String,
        credentials: [PasskeyCredential],
        ctx: WebAuthnOriginContext
    ) throws -> (credentialId: String, newSignCount: UInt32) {
        guard let clientData = base64URLDecode(clientDataJSONB64U),
              let authData = base64URLDecode(authenticatorDataB64U),
              let signatureData = base64URLDecode(signatureB64U),
              let clientObj = try? JSONSerialization.jsonObject(with: clientData) as? [String: Any],
              let type = clientObj["type"] as? String,
              let challenge = clientObj["challenge"] as? String,
              let origin = clientObj["origin"] as? String else {
            throw WebAuthnError.invalidRequest("Ungültige WebAuthn-Antwort.")
        }

        guard type == "webauthn.get" else {
            throw WebAuthnError.invalidRequest("Ungültiger ClientData-Typ.")
        }

        guard let pending = consumeChallenge(challenge, expectedPurpose: "login") else {
            throw WebAuthnError.challengeMissingOrExpired
        }

        guard origin == pending.origin || origin == ctx.origin else {
            throw WebAuthnError.originMismatch("\(origin) != \(pending.origin)")
        }

        guard let matched = credentials.first(where: { $0.credentialIdB64U == credentialIdB64U }) else {
            throw WebAuthnError.unknownCredential
        }

        guard authData.count >= 37 else {
            throw WebAuthnError.invalidRequest("authenticatorData zu kurz.")
        }

        let rpIdHash = Data(authData[0..<32])
        let expectedRpHash = Data(SHA256.hash(data: Data(pending.rpId.utf8)))
        guard rpIdHash == expectedRpHash else {
            throw WebAuthnError.rpIdMismatch
        }

        let flags = authData[32]
        let userPresent = (flags & 0x01) != 0
        let userVerified = (flags & 0x04) != 0
        guard userPresent, userVerified else {
            throw WebAuthnError.userVerificationRequired
        }

        let newSignCount = readUInt32BE(authData, offset: 33)
        if matched.signCount > 0 && newSignCount > 0 && newSignCount <= matched.signCount {
            throw WebAuthnError.signCountRegression
        }

        guard let x963Data = Data(base64Encoded: matched.publicKeyX963B64) else {
            throw WebAuthnError.unknownCredential
        }
        let pubKey = try P256.Signing.PublicKey(x963Representation: x963Data)
        let sig = try P256.Signing.ECDSASignature(derRepresentation: signatureData)

        var signedPayload = Data(authData)
        signedPayload.append(Data(SHA256.hash(data: clientData)))
        guard pubKey.isValidSignature(sig, for: signedPayload) else {
            throw WebAuthnError.invalidSignature
        }

        return (matched.id, newSignCount)
    }

    private func storeChallenge(_ item: PendingChallenge) {
        lock.withLock {
            let now = Date()
            challenges = challenges.filter { $0.value.expiresAt > now }
            challenges[item.challengeB64U] = item
        }
    }

    private func consumeChallenge(_ challenge: String, expectedPurpose: String) -> PendingChallenge? {
        lock.withLock {
            guard let item = challenges.removeValue(forKey: challenge) else { return nil }
            guard item.purpose == expectedPurpose, item.expiresAt > Date() else { return nil }
            return item
        }
    }

    private func randomChallengeB64U() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URLEncode(Data(bytes))
    }

    private func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    func base64URLDecode(_ str: String) -> Data? {
        var s = str.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = s.count % 4
        if rem > 0 { s += String(repeating: "=", count: 4 - rem) }
        return Data(base64Encoded: s)
    }
}

// MARK: - Minimal RFC 8949 CBOR Decoder (for WebAuthn attestationObject & COSE keys)
private enum CBORKey: Hashable {
    case int(Int64)
    case text(String)
}

private enum CBORValue {
    case uint(UInt64)
    case nint(Int64)
    case bytes(Data)
    case text(String)
    case array([CBORValue])
    case map([CBORKey: CBORValue])
    case other
}

private enum CBORDecoder {
    static func decode(_ data: Data) throws -> CBORValue {
        var offset = data.startIndex
        return try readValue(data, offset: &offset)
    }

    private static func readValue(_ data: Data, offset: inout Int) throws -> CBORValue {
        guard offset < data.endIndex else {
            throw WebAuthnError.invalidRequest("Unerwartetes Ende der CBOR-Daten.")
        }
        let initial = data[offset]
        offset += 1
        let major = initial >> 5
        let addInfo = initial & 0x1f

        switch major {
        case 0:
            let val = try readLength(data, addInfo: addInfo, offset: &offset)
            return .uint(val)
        case 1:
            let val = try readLength(data, addInfo: addInfo, offset: &offset)
            return .nint(-1 - Int64(val))
        case 2:
            let len = Int(try readLength(data, addInfo: addInfo, offset: &offset))
            guard offset + len <= data.endIndex else { throw WebAuthnError.invalidRequest("CBOR bytes truncation") }
            let slice = Data(data[offset..<(offset + len)])
            offset += len
            return .bytes(slice)
        case 3:
            let len = Int(try readLength(data, addInfo: addInfo, offset: &offset))
            guard offset + len <= data.endIndex else { throw WebAuthnError.invalidRequest("CBOR text truncation") }
            let str = String(data: data[offset..<(offset + len)], encoding: .utf8) ?? ""
            offset += len
            return .text(str)
        case 4:
            let count = Int(try readLength(data, addInfo: addInfo, offset: &offset))
            var arr: [CBORValue] = []
            arr.reserveCapacity(count)
            for _ in 0..<count { arr.append(try readValue(data, offset: &offset)) }
            return .array(arr)
        case 5:
            let count = Int(try readLength(data, addInfo: addInfo, offset: &offset))
            var dict: [CBORKey: CBORValue] = [:]
            for _ in 0..<count {
                let kVal = try readValue(data, offset: &offset)
                let vVal = try readValue(data, offset: &offset)
                switch kVal {
                case .uint(let u): dict[.int(Int64(u))] = vVal
                case .nint(let n): dict[.int(n)] = vVal
                case .text(let s): dict[.text(s)] = vVal
                default: break
                }
            }
            return .map(dict)
        case 6:
            _ = try readLength(data, addInfo: addInfo, offset: &offset)
            return try readValue(data, offset: &offset)
        default:
            _ = try? readLength(data, addInfo: addInfo, offset: &offset)
            return .other
        }
    }

    private static func readLength(_ data: Data, addInfo: UInt8, offset: inout Int) throws -> UInt64 {
        if addInfo < 24 { return UInt64(addInfo) }
        switch addInfo {
        case 24:
            guard offset + 1 <= data.endIndex else { throw WebAuthnError.invalidRequest("CBOR uint8 truncation") }
            let v = UInt64(data[offset]); offset += 1; return v
        case 25:
            guard offset + 2 <= data.endIndex else { throw WebAuthnError.invalidRequest("CBOR uint16 truncation") }
            let v = (UInt64(data[offset]) << 8) | UInt64(data[offset + 1]); offset += 2; return v
        case 26:
            guard offset + 4 <= data.endIndex else { throw WebAuthnError.invalidRequest("CBOR uint32 truncation") }
            var v: UInt64 = 0
            for i in 0..<4 { v = (v << 8) | UInt64(data[offset + i]) }
            offset += 4
            return v
        case 27:
            guard offset + 8 <= data.endIndex else { throw WebAuthnError.invalidRequest("CBOR uint64 truncation") }
            var v: UInt64 = 0
            for i in 0..<8 { v = (v << 8) | UInt64(data[offset + i]) }
            offset += 8
            return v
        default:
            throw WebAuthnError.invalidRequest("Nicht unterstützte CBOR-Länge.")
        }
    }
}
