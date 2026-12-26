import Foundation
import CryptoKit
import Security

struct StoredAuthDatabase: Codable {
    var username: String
    var passwordHash: String
    var passkeys: [PasskeyCredential]
    var requirePasskeyWhenEnrolled: Bool
}

struct WebSessionRecord: Codable {
    let id: String
    let username: String
    let deviceName: String
    let userAgent: String
    let clientIP: String
    let createdAt: Int64
    var lastSeenAt: Int64
    let expiresAt: Int64
    let idleTimeoutSec: Int64
    let untrustedDevice: Bool
}

struct PublicSessionInfo: Codable {
    let id: String
    let deviceName: String
    let userAgent: String
    let clientIP: String
    let createdAt: Int64
    let lastSeenAt: Int64
    let expiresAt: Int64
    let durationSec: Int64
    let isCurrent: Bool
    let untrustedDevice: Bool
}

struct PublicPasskeyInfo: Codable {
    let id: String
    let label: String
    let transports: [String]
    let createdAt: Int64
    let lastUsedAt: Int64?
}

private struct PreAuthRecord {
    let token: String
    let username: String
    let deviceName: String
    let userAgent: String
    let clientIP: String
    let untrustedDevice: Bool
    let expiresAt: Date
}

struct SessionClaims: Codable {
    let sub: String
    let deviceName: String
    let exp: Int64
    let iat: Int64
}

enum AuthError: Error {
    case invalidCredentials
    case notConfigured
    case rateLimited(seconds: Int)
    case invalidPin

    var localizedMessage: String {
        switch self {
        case .invalidCredentials:
            return "Benutzername oder Passwort ungültig."
        case .notConfigured:
            return "Konto noch nicht eingerichtet. Bitte zuerst auf dem Mac-Host ein Passwort festlegen."
        case .rateLimited(let secs):
            return "Zu viele Fehlversuche. Bitte \(secs) Sekunden warten."
        case .invalidPin:
            return "Ungültige PIN. Bitte prüfe den 6-stelligen Code auf dem Mac."
        }
    }
}

final class AuthManager {
    private static var authFileURL: URL { ConfigStore.appSupportDir.appendingPathComponent("auth.json") }
    private static var sessionsFileURL: URL { ConfigStore.appSupportDir.appendingPathComponent("sessions.json") }

    private let configStore: ConfigStore
    private let webAuthn = WebAuthnService()
    private let lock = NSLock()

    private var authDB: StoredAuthDatabase?
    private var webSessions: [String: WebSessionRecord] = [:]
    private var preAuths: [String: PreAuthRecord] = [:]
    private var failedAttemptsByIP: [String: (count: Int, lockedUntil: Date)] = [:]
    private var globalFailedAttempts: (count: Int, lockedUntil: Date) = (0, .distantPast)

    private(set) var pairingPin: String
    var onSessionRevoked: ((_ sessionId: String) -> Void)?
    var onAllSessionsRevoked: (() -> Void)?

    init(configStore: ConfigStore) {
        self.configStore = configStore
        self.pairingPin = Self.generateSixDigitPin()
        loadFromDisk()
    }

    // MARK: - Account Setup & Status
    var isAccountConfigured: Bool {
        lock.withLock { authDB != nil }
    }

    var configuredUsername: String? {
        lock.withLock { authDB?.username }
    }

    var enrolledPasskeyCount: Int {
        lock.withLock { authDB?.passkeys.count ?? 0 }
    }

    func setCredentials(username: String, password: String) -> Bool {
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty, password.count >= 8 else { return false }
        guard let hash = Argon2Hasher.hashPassword(password) else { return false }

        lock.lock()
        let existingKeys = authDB?.passkeys ?? []
        let requirePK = authDB?.requirePasskeyWhenEnrolled ?? true
        authDB = StoredAuthDatabase(
            username: cleanUser,
            passwordHash: hash,
            passkeys: existingKeys,
            requirePasskeyWhenEnrolled: requirePK
        )
        saveAuthLocked()
        lock.unlock()
        return true
    }

    func deleteAllAccounts() {
        lock.lock()
        authDB = nil
        webSessions.removeAll()
        preAuths.removeAll()
        failedAttemptsByIP.removeAll()
        try? FileManager.default.removeItem(at: Self.authFileURL)
        try? FileManager.default.removeItem(at: Self.sessionsFileURL)
        lock.unlock()

        configStore.rotateSecret()
        onAllSessionsRevoked?()
    }

    // MARK: - Step 1: Argon2id Password Login
    func verifyPasswordStep(
        username: String,
        password: String,
        deviceName: String,
        userAgent: String,
        clientIP: String,
        untrustedDevice: Bool
    ) -> Result<(requiresPasskey: Bool, preAuthToken: String?, session: WebSessionRecord?), AuthError> {
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // Rate limit check (per-IP + global distributed attack defense)
        lock.lock()
        if let waitSecs = activeLockoutSecondsLocked(ip: clientIP) {
            lock.unlock()
            return .failure(.rateLimited(seconds: waitSecs))
        }
        guard let db = authDB else {
            lock.unlock()
            return .failure(.notConfigured)
        }
        let expectedUser = db.username.lowercased()
        let storedHash = db.passwordHash
        let hasPasskeys = !db.passkeys.isEmpty && db.requirePasskeyWhenEnrolled
        let displayUser = db.username
        lock.unlock()

        // Always execute Argon2id verify even if username differs to mitigate username timing side-channels
        let hashOk = Argon2Hasher.verify(password: password, encodedHash: storedHash)
        let userOk = constantTimeEquals(cleanUser, expectedUser)

        guard hashOk && userOk else {
            lock.lock()
            recordFailureLocked(ip: clientIP)
            lock.unlock()
            return .failure(.invalidCredentials)
        }

        lock.lock()
        failedAttemptsByIP.removeValue(forKey: clientIP)
        globalFailedAttempts = (0, .distantPast)
        if hasPasskeys {
            let token = Self.randomOpaqueToken()
            preAuths[token] = PreAuthRecord(
                token: token,
                username: displayUser,
                deviceName: deviceName.isEmpty ? "Browser" : deviceName,
                userAgent: userAgent,
                clientIP: clientIP,
                untrustedDevice: untrustedDevice,
                expiresAt: Date().addingTimeInterval(180)
            )
            lock.unlock()
            return .success((true, token, nil))
        } else {
            let sess = createSessionLocked(
                username: displayUser,
                deviceName: deviceName,
                userAgent: userAgent,
                clientIP: clientIP,
                untrustedDevice: untrustedDevice
            )
            lock.unlock()
            return .success((false, nil, sess))
        }
    }

    // MARK: - Step 2: WebAuthn Passkey Login
    func beginPasskeyLogin(preAuthToken: String, clientIP: String, ctx: WebAuthnOriginContext) -> [String: Any]? {
        lock.lock()
        prunePreAuthsLocked()
        guard let pre = preAuths[preAuthToken], pre.clientIP == clientIP, let db = authDB, !db.passkeys.isEmpty else {
            lock.unlock()
            return nil
        }
        let creds = db.passkeys
        let user = pre.username
        lock.unlock()
        return webAuthn.beginAuthentication(username: user, credentials: creds, ctx: ctx)
    }

    func finishPasskeyLogin(
        preAuthToken: String,
        clientIP: String,
        credentialIdB64U: String,
        clientDataJSONB64U: String,
        authenticatorDataB64U: String,
        signatureB64U: String,
        ctx: WebAuthnOriginContext
    ) -> Result<WebSessionRecord, WebAuthnError> {
        lock.lock()
        prunePreAuthsLocked()
        if let waitSecs = activeLockoutSecondsLocked(ip: clientIP) {
            lock.unlock()
            return .failure(.invalidRequest("Zu viele Fehlversuche. Bitte \(waitSecs)s warten."))
        }
        guard let pre = preAuths[preAuthToken], pre.clientIP == clientIP, let db = authDB else {
            lock.unlock()
            return .failure(.challengeMissingOrExpired)
        }
        let creds = db.passkeys
        lock.unlock()

        do {
            let verified = try webAuthn.finishAuthentication(
                credentialIdB64U: credentialIdB64U,
                clientDataJSONB64U: clientDataJSONB64U,
                authenticatorDataB64U: authenticatorDataB64U,
                signatureB64U: signatureB64U,
                credentials: creds,
                ctx: ctx
            )
            let session = lock.withLock { () -> WebSessionRecord in
                preAuths.removeValue(forKey: preAuthToken)
                failedAttemptsByIP.removeValue(forKey: clientIP)
                globalFailedAttempts = (0, .distantPast)
                if let idx = authDB?.passkeys.firstIndex(where: { $0.id == verified.credentialId }) {
                    authDB?.passkeys[idx].signCount = verified.newSignCount
                    authDB?.passkeys[idx].lastUsedAt = Int64(Date().timeIntervalSince1970)
                    saveAuthLocked()
                }
                return createSessionLocked(
                    username: pre.username,
                    deviceName: pre.deviceName,
                    userAgent: pre.userAgent,
                    clientIP: pre.clientIP,
                    untrustedDevice: pre.untrustedDevice
                )
            }
            return .success(session)
        } catch let err as WebAuthnError {
            lock.withLock { recordFailureLocked(ip: clientIP) }
            return .failure(err)
        } catch {
            lock.withLock { recordFailureLocked(ip: clientIP) }
            return .failure(.invalidSignature)
        }
    }

    // MARK: - Passkey Registration & Revocation (requires active authenticated session)
    func beginPasskeyRegistration(sessionId: String, ctx: WebAuthnOriginContext) -> [String: Any]? {
        guard let sess = validateWebSession(sessionId) else { return nil }
        let creds = lock.withLock { authDB?.passkeys ?? [] }
        return webAuthn.beginRegistration(username: sess.username, existingCredentials: creds, ctx: ctx)
    }

    func finishPasskeyRegistration(
        sessionId: String,
        credentialIdB64U: String,
        clientDataJSONB64U: String,
        attestationObjectB64U: String,
        transports: [String],
        label: String,
        ctx: WebAuthnOriginContext
    ) -> Result<PublicPasskeyInfo, WebAuthnError> {
        guard validateWebSession(sessionId) != nil else {
            return .failure(.invalidRequest("Keine gültige Sitzung."))
        }
        do {
            let cred = try webAuthn.finishRegistration(
                credentialIdB64U: credentialIdB64U,
                clientDataJSONB64U: clientDataJSONB64U,
                attestationObjectB64U: attestationObjectB64U,
                transports: transports,
                label: label,
                ctx: ctx
            )
            lock.withLock {
                authDB?.passkeys.append(cred)
                saveAuthLocked()
            }
            return .success(PublicPasskeyInfo(
                id: cred.id,
                label: cred.label,
                transports: cred.transports,
                createdAt: cred.createdAt,
                lastUsedAt: cred.lastUsedAt
            ))
        } catch let err as WebAuthnError {
            return .failure(err)
        } catch {
            return .failure(.invalidRequest(error.localizedDescription))
        }
    }

    func listPasskeys() -> [PublicPasskeyInfo] {
        lock.withLock {
            (authDB?.passkeys ?? []).map {
                PublicPasskeyInfo(id: $0.id, label: $0.label, transports: $0.transports, createdAt: $0.createdAt, lastUsedAt: $0.lastUsedAt)
            }
        }
    }

    func revokePasskey(id: String) -> Bool {
        lock.withLock {
            guard let countBefore = authDB?.passkeys.count else { return false }
            authDB?.passkeys.removeAll { $0.id == id }
            let removed = (authDB?.passkeys.count ?? 0) < countBefore
            if removed { saveAuthLocked() }
            return removed
        }
    }

    // MARK: - Session Management
    func validateWebSession(_ sessionId: String) -> WebSessionRecord? {
        guard !sessionId.isEmpty else { return nil }
        return lock.withLock {
            let now = Int64(Date().timeIntervalSince1970)
            pruneSessionsLocked(now: now)
            guard var sess = webSessions[sessionId] else { return nil }
            sess.lastSeenAt = now
            webSessions[sessionId] = sess
            return sess
        }
    }

    func listWebSessions(currentSessionId: String?) -> [PublicSessionInfo] {
        lock.withLock {
            let now = Int64(Date().timeIntervalSince1970)
            pruneSessionsLocked(now: now)
            return webSessions.values
                .sorted { $0.createdAt > $1.createdAt }
                .map { s in
                    PublicSessionInfo(
                        id: s.id,
                        deviceName: s.deviceName,
                        userAgent: s.userAgent,
                        clientIP: s.clientIP,
                        createdAt: s.createdAt,
                        lastSeenAt: s.lastSeenAt,
                        expiresAt: s.expiresAt,
                        durationSec: max(0, now - s.createdAt),
                        isCurrent: s.id == currentSessionId,
                        untrustedDevice: s.untrustedDevice
                    )
                }
        }
    }

    func terminateWebSession(id: String) -> Bool {
        let removed = lock.withLock { () -> Bool in
            let existed = webSessions.removeValue(forKey: id) != nil
            if existed { saveSessionsLocked() }
            return existed
        }
        if removed {
            onSessionRevoked?(id)
        }
        return removed
    }

    func terminateAllWebSessions(exceptId: String? = nil) {
        let removedIds = lock.withLock { () -> [String] in
            var removed: [String] = []
            for key in Array(webSessions.keys) where key != exceptId {
                webSessions.removeValue(forKey: key)
                removed.append(key)
            }
            saveSessionsLocked()
            return removed
        }
        if exceptId == nil {
            onAllSessionsRevoked?()
        } else {
            for id in removedIds { onSessionRevoked?(id) }
        }
    }

    // MARK: - Local LAN Optional PIN & Legacy Token Compatibility
    @discardableResult
    func regeneratePin() -> String {
        lock.withLock {
            pairingPin = Self.generateSixDigitPin()
            return pairingPin
        }
    }

    func setPin(_ customPin: String) {
        lock.withLock { pairingPin = customPin }
    }

    func verifyPin(_ pin: String, clientIP: String) -> Result<String, AuthError> {
        lock.lock()
        if let waitSecs = activeLockoutSecondsLocked(ip: clientIP) {
            lock.unlock()
            return .failure(.rateLimited(seconds: waitSecs))
        }
        let expected = pairingPin
        lock.unlock()

        let trimmed = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard constantTimeEquals(trimmed, expected) else {
            lock.lock()
            recordFailureLocked(ip: clientIP)
            lock.unlock()
            return .failure(.invalidPin)
        }

        lock.withLock {
            failedAttemptsByIP.removeValue(forKey: clientIP)
            globalFailedAttempts = (0, .distantPast)
        }
        return .success(issueToken(deviceName: "LAN Device"))
    }

    func issueToken(deviceName: String, ttlSeconds: Int64 = 60 * 60 * 12) -> String {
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
        return "\(payloadB64).\(base64URLEncode(Data(sig)))"
    }

    func verifyToken(_ token: String) -> SessionClaims? {
        let parts = token.split(separator: ".")
        guard parts.count == 2 else { return nil }
        let payloadPart = String(parts[0])
        let sigPart = String(parts[1])
        guard let payloadData = base64URLDecode(payloadPart),
              let sigData = base64URLDecode(sigPart) else { return nil }
        let key = SymmetricKey(data: Data(hexString: configStore.config.hmacSecretHex) ?? Data(configStore.config.hmacSecretHex.utf8))
        guard HMAC<SHA256>.isValidAuthenticationCode(sigData, authenticating: Data(payloadPart.utf8), using: key),
              let claims = try? JSONDecoder().decode(SessionClaims.self, from: payloadData),
              claims.exp > Int64(Date().timeIntervalSince1970) else { return nil }
        return claims
    }

    func revokeAllTokens() {
        configStore.rotateSecret()
        terminateAllWebSessions()
    }

    private func activeLockoutSecondsLocked(ip: String) -> Int? {
        let now = Date()
        var maxWait = 0
        if let rec = failedAttemptsByIP[ip], rec.lockedUntil > now {
            maxWait = max(maxWait, Int(ceil(rec.lockedUntil.timeIntervalSince(now))))
        }
        if globalFailedAttempts.lockedUntil > now {
            maxWait = max(maxWait, Int(ceil(globalFailedAttempts.lockedUntil.timeIntervalSince(now))))
        }
        return maxWait > 0 ? maxWait : nil
    }

    private func recordFailureLocked(ip: String) {
        let now = Date()
        let nextIP = (failedAttemptsByIP[ip]?.count ?? 0) + 1
        let lockSecsIP = nextIP >= 5 ? min(600, 30 * (1 << min(4, nextIP - 5))) : 0
        failedAttemptsByIP[ip] = (nextIP, lockSecsIP > 0 ? now.addingTimeInterval(TimeInterval(lockSecsIP)) : .distantPast)

        let nextGlobal = globalFailedAttempts.count + 1
        let lockSecsGlobal = nextGlobal >= 15 ? min(600, 30 * (1 << min(4, nextGlobal - 15))) : 0
        globalFailedAttempts = (nextGlobal, lockSecsGlobal > 0 ? now.addingTimeInterval(TimeInterval(lockSecsGlobal)) : .distantPast)
    }

    // MARK: - Helpers
    private func createSessionLocked(
        username: String,
        deviceName: String,
        userAgent: String,
        clientIP: String,
        untrustedDevice: Bool
    ) -> WebSessionRecord {
        let now = Int64(Date().timeIntervalSince1970)
        let maxAge: Int64 = untrustedDevice ? 60 * 60 * 2 : 60 * 60 * 12
        let idle: Int64 = untrustedDevice ? 60 * 30 : 60 * 60 * 4
        let sid = Self.randomOpaqueToken()
        let rec = WebSessionRecord(
            id: sid,
            username: username,
            deviceName: deviceName.isEmpty ? "Browser" : deviceName,
            userAgent: userAgent,
            clientIP: clientIP,
            createdAt: now,
            lastSeenAt: now,
            expiresAt: now + maxAge,
            idleTimeoutSec: idle,
            untrustedDevice: untrustedDevice
        )
        webSessions[sid] = rec
        saveSessionsLocked()
        return rec
    }

    private func pruneSessionsLocked(now: Int64) {
        var changed = false
        for (id, s) in webSessions {
            if now >= s.expiresAt || (now - s.lastSeenAt) >= s.idleTimeoutSec {
                webSessions.removeValue(forKey: id)
                changed = true
            }
        }
        if changed { saveSessionsLocked() }
    }

    private func prunePreAuthsLocked() {
        let now = Date()
        preAuths = preAuths.filter { $0.value.expiresAt > now }
    }

    private func loadFromDisk() {
        if let data = try? Data(contentsOf: Self.authFileURL),
           let decoded = try? JSONDecoder().decode(StoredAuthDatabase.self, from: data) {
            self.authDB = decoded
        }
        if let sData = try? Data(contentsOf: Self.sessionsFileURL),
           let sList = try? JSONDecoder().decode([WebSessionRecord].self, from: sData) {
            let now = Int64(Date().timeIntervalSince1970)
            for s in sList where now < s.expiresAt && (now - s.lastSeenAt) < s.idleTimeoutSec {
                webSessions[s.id] = s
            }
        }
    }

    private func saveAuthLocked() {
        guard let db = authDB else { return }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(db) {
            try? data.write(to: Self.authFileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.authFileURL.path)
        }
    }

    private func saveSessionsLocked() {
        let enc = JSONEncoder()
        if let data = try? enc.encode(Array(webSessions.values)) {
            try? data.write(to: Self.sessionsFileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.sessionsFileURL.path)
        }
    }

    private static func randomOpaqueToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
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
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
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
