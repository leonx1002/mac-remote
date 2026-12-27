import Foundation
import Network
import Security
import CryptoKit

final class HttpWebSocketServer {
    private let configStore: ConfigStore
    private let authManager: AuthManager
    private let certManager: CertificateManager
    private let webRTCManager: WebRTCManager
    private let webDistURL: URL?

    private var httpListener: NWListener?
    private var httpsListener: NWListener?
    private let queue = DispatchQueue(label: "com.macremote.server", qos: .userInitiated)

    private let connLock = NSLock()
    private var wsConnections: [String: WebSocketClientConnection] = [:]
    var onStatusChange: (() -> Void)?

    init(
        configStore: ConfigStore,
        authManager: AuthManager,
        certManager: CertificateManager,
        webRTCManager: WebRTCManager,
        webDistURL: URL?
    ) {
        self.configStore = configStore
        self.authManager = authManager
        self.certManager = certManager
        self.webRTCManager = webRTCManager
        self.webDistURL = webDistURL

        self.authManager.onSessionRevoked = { [weak self] webSid in
            self?.disconnectWebSockets(forWebSessionId: webSid, reason: "Sitzung wurde beendet.")
        }
        self.authManager.onAllSessionsRevoked = { [weak self] in
            self?.disconnectAllWebSockets(reason: "Alle Sitzungen wurden beendet.")
        }
    }

    func start() throws {
        if configStore.config.enableTLS {
            let ips = SystemCapabilities.activeLANIPv4Addresses()
            let bonjour = SystemCapabilities.localBonjourHostname()
            if let identity = certManager.ensureIdentity(ips: ips, bonjourHost: bonjour),
               let secIdentity = sec_identity_create(identity) {
                let tlsOpts = NWProtocolTLS.Options()
                sec_protocol_options_set_local_identity(tlsOpts.securityProtocolOptions, secIdentity)
                sec_protocol_options_set_min_tls_protocol_version(tlsOpts.securityProtocolOptions, .TLSv12)
                let paramsTLS = NWParameters(tls: tlsOpts, tcp: NWProtocolTCP.Options())
                paramsTLS.allowLocalEndpointReuse = true

                let httpsPort = configStore.config.httpsPort
                let https = try NWListener(using: paramsTLS, on: NWEndpoint.Port(rawValue: httpsPort)!)
                https.stateUpdateHandler = { state in
                    if case .failed(let err) = state {
                        print("[HTTPS] Listener failed: \(err)")
                    }
                }
                https.newConnectionHandler = { [weak self] conn in
                    self?.acceptConnection(conn, isTLS: true)
                }
                https.start(queue: queue)
                self.httpsListener = https
            }
        }

        let httpPort = configStore.config.httpPort
        let paramsHTTP = NWParameters.tcp
        paramsHTTP.allowLocalEndpointReuse = true
        let http = try NWListener(using: paramsHTTP, on: NWEndpoint.Port(rawValue: httpPort)!)
        http.service = NWListener.Service(
            name: SystemCapabilities.hostName(),
            type: "_macremote._tcp"
        )
        http.stateUpdateHandler = { state in
            if case .failed(let err) = state {
                print("[HTTP] Listener failed: \(err)")
            }
        }
        http.newConnectionHandler = { [weak self] conn in
            self?.acceptConnection(conn, isTLS: false)
        }
        http.start(queue: queue)
        self.httpListener = http
    }

    func stop() {
        httpListener?.cancel()
        httpsListener?.cancel()
        httpListener = nil
        httpsListener = nil
        connLock.lock()
        let conns = Array(wsConnections.values)
        wsConnections.removeAll()
        connLock.unlock()
        for c in conns { c.close() }
    }

    func broadcastHostStatus() {
        let info = buildPublicInfo(headers: [:], remoteIP: "127.0.0.1", isTLS: false)
        guard let infoData = try? JSONEncoder().encode(info),
              let infoObj = try? JSONSerialization.jsonObject(with: infoData) else { return }
        let msg: [String: Any] = ["type": "host_status", "hostInfo": infoObj]

        connLock.lock()
        let conns = Array(wsConnections.values)
        connLock.unlock()
        for c in conns where c.isAuthenticated {
            c.sendJSON(msg)
        }
    }

    func disconnectWebSockets(forWebSessionId sid: String, reason: String) {
        connLock.lock()
        let targets = wsConnections.values.filter { $0.webSessionId == sid }
        connLock.unlock()
        for c in targets {
            c.sendJSON(["type": "session_terminated", "reason": reason])
            webRTCManager.removeSession(c.id)
            c.close()
        }
    }

    func disconnectAllWebSockets(reason: String) {
        connLock.lock()
        let targets = Array(wsConnections.values)
        connLock.unlock()
        for c in targets {
            c.sendJSON(["type": "session_terminated", "reason": reason])
            c.close()
        }
        webRTCManager.disconnectAll(reason: reason)
    }

    func buildPublicInfo(
        headers: [String: String] = [:],
        remoteIP: String = "127.0.0.1",
        isTLS: Bool = false,
        includeSensitiveIceCredentials: Bool = false
    ) -> HostPublicInfoPayload {
        let ips = SystemCapabilities.activeLANIPv4Addresses()
        let primaryIP = ips.first ?? "127.0.0.1"
        let bonjour = SystemCapabilities.localBonjourHostname()
        let httpPort = configStore.config.httpPort
        let httpsPort = configStore.config.httpsPort
        let tlsAvailable = (httpsListener != nil)
        let remoteAccess = TunnelDetector.detect(httpPort: httpPort, httpsPort: httpsPort)
        let allowLocalPin = Self.isDirectPrivateRequest(headers: headers, remoteIP: remoteIP)
        let iceServers: [IceServerConfig] = configStore.config.iceServers.map { s in
            if includeSensitiveIceCredentials {
                return s
            }
            return IceServerConfig(urls: s.urls, username: nil, credential: nil)
        }

        return HostPublicInfoPayload(
            hostName: SystemCapabilities.hostName(),
            macModel: SystemCapabilities.macModel(),
            macOSVersion: SystemCapabilities.macOSVersion(),
            version: SystemCapabilities.appVersion,
            protocolVersion: SmartStreamingProtocol.version,
            supportedFeatures: SmartStreamingProtocol.supportedFeatures,
            online: true,
            requiresApproval: configStore.config.requireManualApproval,
            authConfigured: authManager.isAccountConfigured,
            passkeyCount: authManager.enrolledPasskeyCount,
            allowLocalPin: allowLocalPin,
            screenRecordingGranted: SystemCapabilities.isScreenRecordingGranted(),
            accessibilityGranted: SystemCapabilities.isAccessibilityGranted(),
            activeSessionsCount: webRTCManager.activeSessions().count,
            capabilities: SystemCapabilities.buildCapabilities(),
            urls: HostUrlsPayload(
                http: "http://\(primaryIP):\(httpPort)",
                https: tlsAvailable ? "https://\(primaryIP):\(httpsPort)" : nil,
                mdns: tlsAvailable ? "https://\(bonjour):\(httpsPort)" : "http://\(bonjour):\(httpPort)"
            ),
            remoteAccess: remoteAccess,
            iceServers: iceServers
        )
    }

    private func acceptConnection(_ conn: NWConnection, isTLS: Bool) {
        let client = WebSocketClientConnection(
            connection: conn,
            isTLS: isTLS,
            server: self,
            authManager: authManager,
            webRTCManager: webRTCManager
        )
        connLock.lock()
        wsConnections[client.id] = client
        connLock.unlock()
        client.start()
    }

    fileprivate func unregisterConnection(_ id: String) {
        connLock.lock()
        wsConnections.removeValue(forKey: id)
        connLock.unlock()
    }

    // MARK: - HTTP Routing
    fileprivate func handleHTTPRequest(
        method: String,
        path: String,
        headers: [String: String],
        body: Data,
        remoteIP: String,
        isTLS: Bool
    ) -> (status: Int, contentType: String, extraHeaders: [(String, String)], body: Data) {
        let cleanPath = path.split(separator: "?").first.map(String.init) ?? "/"
        let cookies = Self.parseCookies(headers["cookie"])
        let trustedProxy = Self.isLoopbackIP(remoteIP)
        let secureCookie = isTLS || (trustedProxy && (headers["x-forwarded-proto"]?.lowercased() == "https" || headers["x-forwarded-host"] != nil))
        let effectiveIP = Self.effectiveClientIP(headers: headers, remoteIP: remoteIP)
        let originCtx = WebAuthnService.resolveOriginContext(headers: headers, isTLS: isTLS, isTrustedProxy: trustedProxy)

        if method == "OPTIONS" {
            return (204, "text/plain", [], Data())
        }

        if method == "POST" && !Self.isSameOriginRequest(headers: headers, isTLS: isTLS, remoteIP: remoteIP) {
            return jsonResponse(403, ["error": "Cross-Origin-Anfrage abgelehnt."])
        }

        if method == "GET" && cleanPath == "/api/health" {
            return jsonResponse(200, ["ok": true])
        }

        if method == "GET" && cleanPath == "/api/info" {
            let sid = cookies["macremote_sid"] ?? ""
            let isAuthed = authManager.validateWebSession(sid) != nil
            let info = buildPublicInfo(headers: headers, remoteIP: remoteIP, isTLS: isTLS, includeSensitiveIceCredentials: isAuthed)
            let data = (try? JSONEncoder().encode(info)) ?? Data("{}".utf8)
            return (200, "application/json; charset=utf-8", [("Cache-Control", "no-store")], data)
        }

        // Auth status (safe metadata; never disclose configured username before authentication)
        if method == "GET" && cleanPath == "/api/auth/status" {
            let sid = cookies["macremote_sid"] ?? ""
            let session = authManager.validateWebSession(sid)
            let preAuth = cookies["macremote_preauth"] != nil
            var payload: [String: Any] = [
                "configured": authManager.isAccountConfigured,
                "username": session?.username ?? "",
                "authenticated": session != nil,
                "preAuthActive": preAuth,
                "passkeyCount": authManager.enrolledPasskeyCount,
                "requiresPasskey": authManager.enrolledPasskeyCount > 0,
                "allowLocalPin": Self.isDirectPrivateRequest(headers: headers, remoteIP: remoteIP),
                "rpId": originCtx.rpId,
                "isSecureContext": secureCookie || originCtx.rpId == "localhost"
            ]
            if let s = session {
                payload["session"] = [
                    "id": s.id,
                    "deviceName": s.deviceName,
                    "clientIP": s.clientIP,
                    "createdAt": s.createdAt,
                    "expiresAt": s.expiresAt,
                    "untrustedDevice": s.untrustedDevice
                ]
            }
            return jsonResponse(200, payload, extraHeaders: [("Cache-Control", "no-store")])
        }

        // Localhost-only initial account setup when unconfigured
        if method == "POST" && cleanPath == "/api/auth/setup" {
            guard Self.isLoopbackIP(remoteIP) && headers["x-forwarded-for"] == nil && headers["x-forwarded-host"] == nil else {
                return jsonResponse(403, ["error": "Ersteinrichtung nur lokal auf dem Mac erlaubt."])
            }
            guard !authManager.isAccountConfigured else {
                return jsonResponse(409, ["error": "Konto ist bereits eingerichtet."])
            }
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let username = json["username"] as? String,
                  let password = json["password"] as? String,
                  password.count >= 8 else {
                return jsonResponse(400, ["error": "Benutzername und Passwort (min. 8 Zeichen) erforderlich."])
            }
            guard authManager.setCredentials(username: username, password: password) else {
                return jsonResponse(500, ["error": "Konto konnte nicht gespeichert werden."])
            }
            return jsonResponse(200, ["ok": true])
        }

        // Step 1: Argon2id Password Login
        if method == "POST" && cleanPath == "/api/auth/login/password" {
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let username = json["username"] as? String,
                  let password = json["password"] as? String else {
                return jsonResponse(400, ["error": "Benutzername und Passwort erforderlich."])
            }
            let deviceName = (json["deviceName"] as? String) ?? "Browser"
            let untrusted = (json["untrustedDevice"] as? Bool) ?? true
            let ua = headers["user-agent"] ?? ""

            switch authManager.verifyPasswordStep(
                username: username,
                password: password,
                deviceName: deviceName,
                userAgent: ua,
                clientIP: effectiveIP,
                untrustedDevice: untrusted
            ) {
            case .success(let res):
                if res.requiresPasskey, let pre = res.preAuthToken {
                    let cookie = Self.makeCookie(name: "macremote_preauth", value: pre, maxAge: 180, secure: secureCookie)
                    return jsonResponse(200, [
                        "authenticated": false,
                        "requiresPasskey": true,
                        "rpId": originCtx.rpId
                    ], extraHeaders: [("Set-Cookie", cookie), ("Cache-Control", "no-store")])
                } else if let sess = res.session {
                    let maxAge = max(60, Int(sess.expiresAt - sess.createdAt))
                    let cookie = Self.makeCookie(name: "macremote_sid", value: sess.id, maxAge: maxAge, secure: secureCookie)
                    return jsonResponse(200, [
                        "authenticated": true,
                        "requiresPasskey": false,
                        "passkeyCount": authManager.enrolledPasskeyCount
                    ], extraHeaders: [("Set-Cookie", cookie), ("Cache-Control", "no-store")])
                }
                return jsonResponse(500, ["error": "Unerwarteter Auth-Status."])
            case .failure(let err):
                let status = if case .rateLimited(_) = err { 429 } else { 401 }
                return jsonResponse(status, ["error": err.localizedMessage])
            }
        }

        // Step 2: WebAuthn Passkey Authentication (Options)
        if method == "POST" && cleanPath == "/api/auth/webauthn/login/options" {
            guard let pre = cookies["macremote_preauth"],
                  let options = authManager.beginPasskeyLogin(preAuthToken: pre, clientIP: effectiveIP, ctx: originCtx) else {
                return jsonResponse(401, ["error": "Passwort-Vorprüfung fehlt oder abgelaufen."])
            }
            return jsonResponse(200, options, extraHeaders: [("Cache-Control", "no-store")])
        }

        // Step 2: WebAuthn Passkey Authentication (Verify)
        if method == "POST" && cleanPath == "/api/auth/webauthn/login/verify" {
            guard let pre = cookies["macremote_preauth"],
                  let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let credId = json["id"] as? String,
                  let resp = json["response"] as? [String: Any],
                  let clientData = resp["clientDataJSON"] as? String,
                  let authData = resp["authenticatorData"] as? String,
                  let signature = resp["signature"] as? String else {
                return jsonResponse(400, ["error": "Ungültige Passkey-Antwort."])
            }

            switch authManager.finishPasskeyLogin(
                preAuthToken: pre,
                clientIP: effectiveIP,
                credentialIdB64U: credId,
                clientDataJSONB64U: clientData,
                authenticatorDataB64U: authData,
                signatureB64U: signature,
                ctx: originCtx
            ) {
            case .success(let sess):
                let maxAge = max(60, Int(sess.expiresAt - sess.createdAt))
                let sidCookie = Self.makeCookie(name: "macremote_sid", value: sess.id, maxAge: maxAge, secure: secureCookie)
                let clearPre = Self.makeCookie(name: "macremote_preauth", value: "", maxAge: 0, secure: secureCookie)
                return jsonResponse(200, [
                    "authenticated": true,
                    "sessionId": sess.id
                ], extraHeaders: [
                    ("Set-Cookie", sidCookie),
                    ("Set-Cookie", clearPre),
                    ("Cache-Control", "no-store")
                ])
            case .failure(let err):
                return jsonResponse(401, ["error": err.message])
            }
        }

        // Passkey Registration (requires active authenticated session)
        if method == "POST" && cleanPath == "/api/auth/webauthn/register/options" {
            let sid = cookies["macremote_sid"] ?? ""
            guard let opts = authManager.beginPasskeyRegistration(sessionId: sid, ctx: originCtx) else {
                return jsonResponse(401, ["error": "Nicht angemeldet."])
            }
            return jsonResponse(200, opts, extraHeaders: [("Cache-Control", "no-store")])
        }

        if method == "POST" && cleanPath == "/api/auth/webauthn/register/verify" {
            let sid = cookies["macremote_sid"] ?? ""
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let credId = json["id"] as? String,
                  let resp = json["response"] as? [String: Any],
                  let clientData = resp["clientDataJSON"] as? String,
                  let attObj = resp["attestationObject"] as? String else {
                return jsonResponse(400, ["error": "Ungültige Registrierungsdaten."])
            }
            let transports = (json["transports"] as? [String]) ?? (resp["transports"] as? [String]) ?? ["hybrid", "internal"]
            let label = (json["label"] as? String) ?? "Apple Passkey"

            switch authManager.finishPasskeyRegistration(
                sessionId: sid,
                credentialIdB64U: credId,
                clientDataJSONB64U: clientData,
                attestationObjectB64U: attObj,
                transports: transports,
                label: label,
                ctx: originCtx
            ) {
            case .success(let info):
                let data = (try? JSONEncoder().encode(info)) ?? Data("{}".utf8)
                return (200, "application/json; charset=utf-8", [("Cache-Control", "no-store")], data)
            case .failure(let err):
                return jsonResponse(400, ["error": err.message])
            }
        }

        if method == "GET" && cleanPath == "/api/auth/passkeys" {
            let sid = cookies["macremote_sid"] ?? ""
            guard authManager.validateWebSession(sid) != nil else {
                return jsonResponse(401, ["error": "Nicht angemeldet."])
            }
            let list = authManager.listPasskeys()
            let data = (try? JSONEncoder().encode(["passkeys": list])) ?? Data("{}".utf8)
            return (200, "application/json; charset=utf-8", [("Cache-Control", "no-store")], data)
        }

        if method == "POST" && cleanPath == "/api/auth/passkeys/revoke" {
            let sid = cookies["macremote_sid"] ?? ""
            guard authManager.validateWebSession(sid) != nil else {
                return jsonResponse(401, ["error": "Nicht angemeldet."])
            }
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let id = json["id"] as? String else {
                return jsonResponse(400, ["error": "Passkey-ID fehlt."])
            }
            let ok = authManager.revokePasskey(id: id)
            return jsonResponse(ok ? 200 : 404, ["ok": ok])
        }

        // Session & Device Management
        if method == "GET" && cleanPath == "/api/sessions" {
            let sid = cookies["macremote_sid"] ?? ""
            guard authManager.validateWebSession(sid) != nil else {
                return jsonResponse(401, ["error": "Nicht angemeldet."])
            }
            let sessions = authManager.listWebSessions(currentSessionId: sid)
            let data = (try? JSONEncoder().encode(["sessions": sessions])) ?? Data("{}".utf8)
            return (200, "application/json; charset=utf-8", [("Cache-Control", "no-store")], data)
        }

        if method == "POST" && cleanPath == "/api/sessions/terminate" {
            let sid = cookies["macremote_sid"] ?? ""
            guard authManager.validateWebSession(sid) != nil else {
                return jsonResponse(401, ["error": "Nicht angemeldet."])
            }
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let targetId = json["id"] as? String else {
                return jsonResponse(400, ["error": "Sitzungs-ID fehlt."])
            }
            let ok = authManager.terminateWebSession(id: targetId)
            return jsonResponse(ok ? 200 : 404, ["ok": ok])
        }

        if method == "POST" && cleanPath == "/api/sessions/terminate-all" {
            let sid = cookies["macremote_sid"] ?? ""
            guard authManager.validateWebSession(sid) != nil else {
                return jsonResponse(401, ["error": "Nicht angemeldet."])
            }
            let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let keepCurrent = (json["keepCurrent"] as? Bool) ?? false
            authManager.terminateAllWebSessions(exceptId: keepCurrent ? sid : nil)
            var extra: [(String, String)] = [("Cache-Control", "no-store")]
            if !keepCurrent {
                extra.append(("Set-Cookie", Self.makeCookie(name: "macremote_sid", value: "", maxAge: 0, secure: secureCookie)))
            }
            return jsonResponse(200, ["ok": true], extraHeaders: extra)
        }

        if method == "POST" && cleanPath == "/api/auth/logout" {
            if let sid = cookies["macremote_sid"] {
                _ = authManager.terminateWebSession(id: sid)
            }
            let clearSid = Self.makeCookie(name: "macremote_sid", value: "", maxAge: 0, secure: secureCookie)
            let clearPre = Self.makeCookie(name: "macremote_preauth", value: "", maxAge: 0, secure: secureCookie)
            return jsonResponse(200, ["ok": true], extraHeaders: [
                ("Set-Cookie", clearSid),
                ("Set-Cookie", clearPre),
                ("Cache-Control", "no-store")
            ])
        }

        // Local LAN PIN Pairing (strictly restricted to direct private LAN without proxy headers)
        if method == "POST" && cleanPath == "/api/auth/pair" {
            guard Self.isDirectPrivateRequest(headers: headers, remoteIP: remoteIP) else {
                return jsonResponse(403, ["error": "PIN-Anmeldung ist nur im direkten lokalen WLAN erlaubt."])
            }
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let pin = json["pin"] as? String else {
                return jsonResponse(400, ["error": "PIN erforderlich."])
            }
            let deviceName = (json["deviceName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            switch authManager.verifyPin(pin, clientIP: effectiveIP) {
            case .success(_):
                let token = authManager.issueToken(deviceName: (deviceName?.isEmpty == false ? deviceName! : "LAN Device"))
                return jsonResponse(200, ["token": token])
            case .failure(let authErr):
                return jsonResponse(401, ["error": authErr.localizedMessage])
            }
        }

        if method == "GET" && (cleanPath == "/api/ca.cer" || cleanPath == "/ca.cer") {
            if let der = certManager.caDerData {
                return (200, "application/x-x509-ca-cert", [
                    ("Content-Disposition", "attachment; filename=\"MacRemoteCA.cer\"")
                ], der)
            }
            return (404, "text/plain; charset=utf-8", [], Data("CA certificate not generated".utf8))
        }

        // Static web client files (strict path containment check after percent-decoding & symlink resolution)
        if method == "GET", let dist = webDistURL {
            let rootPath = dist.standardizedFileURL.resolvingSymlinksInPath().path
            let rawRel = cleanPath == "/" ? "index.html" : String(cleanPath.dropFirst())
            let decodedRel = rawRel.removingPercentEncoding ?? rawRel
            if !decodedRel.contains("\0") && !decodedRel.contains("..") && !decodedRel.hasPrefix("/") {
                let candidate = dist.appendingPathComponent(decodedRel)
                let resolvedCandidate = candidate.standardizedFileURL.resolvingSymlinksInPath().path
                var isDir: ObjCBool = false
                if resolvedCandidate.hasPrefix(rootPath + "/"),
                   FileManager.default.fileExists(atPath: resolvedCandidate, isDirectory: &isDir),
                   !isDir.boolValue,
                   let data = try? Data(contentsOf: candidate) {
                    let cache = decodedRel.hasPrefix("assets/") ? "public, max-age=31536000, immutable" : "no-cache"
                    return (200, mimeType(for: candidate.pathExtension), [("Cache-Control", cache)], data)
                }
            }
            let indexURL = dist.appendingPathComponent("index.html")
            if !decodedRel.contains("."), !decodedRel.contains(".."), let idxData = try? Data(contentsOf: indexURL) {
                return (200, "text/html; charset=utf-8", [("Cache-Control", "no-cache")], idxData)
            }
        }

        if cleanPath == "/" {
            let html = """
            <!doctype html><html><body style="font-family:-apple-system;background:#0a0b0f;color:#fff;padding:40px">
            <h2>Mac Remote Host läuft</h2>
            <p>Web-Client Build (web/dist) wurde nicht gefunden. Bitte <code>cd web && npm run build</code> ausführen.</p>
            </body></html>
            """
            return (200, "text/html; charset=utf-8", [], Data(html.utf8))
        }

        return (404, "text/plain; charset=utf-8", [], Data("Not Found".utf8))
    }

    private func jsonResponse(_ status: Int, _ obj: Any, extraHeaders: [(String, String)] = []) -> (Int, String, [(String, String)], Data) {
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        return (status, "application/json; charset=utf-8", extraHeaders, data)
    }

    static func parseCookies(_ header: String?) -> [String: String] {
        guard let header else { return [:] }
        var out: [String: String] = [:]
        for pair in header.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            if parts.count == 2 {
                let k = parts[0].trimmingCharacters(in: .whitespaces)
                let v = parts[1].trimmingCharacters(in: .whitespaces)
                out[k] = v
            }
        }
        return out
    }

    static func makeCookie(name: String, value: String, maxAge: Int, secure: Bool) -> String {
        var parts = ["\(name)=\(value)", "Path=/", "HttpOnly", "SameSite=Strict", "Max-Age=\(maxAge)"]
        if secure { parts.append("Secure") }
        return parts.joined(separator: "; ")
    }

    static func effectiveClientIP(headers: [String: String], remoteIP: String) -> String {
        // Only honor proxy-forwarded client IPs from trusted local reverse proxies (e.g. Tailscale Serve/Funnel)
        if isLoopbackIP(remoteIP),
           let fwd = headers["x-forwarded-for"]?.split(separator: ",").first {
            let trimmed = String(fwd).trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return trimmed }
        }
        return remoteIP
    }

    static func isSameOriginRequest(headers: [String: String], isTLS: Bool, remoteIP: String) -> Bool {
        if let fetchSite = headers["sec-fetch-site"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           fetchSite == "cross-site" {
            return false
        }
        if let origin = headers["origin"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !origin.isEmpty, origin != "null" {
            let trustedProxy = isLoopbackIP(remoteIP)
            let expected = WebAuthnService.resolveOriginContext(headers: headers, isTLS: isTLS, isTrustedProxy: trustedProxy)
            guard let originURL = URL(string: origin),
                  let originScheme = originURL.scheme?.lowercased(),
                  let originHost = originURL.host?.lowercased(),
                  let expectedURL = URL(string: expected.origin),
                  let expectedScheme = expectedURL.scheme?.lowercased(),
                  let expectedHost = expectedURL.host?.lowercased() else {
                return false
            }
            if originScheme != expectedScheme || originHost != expectedHost {
                return false
            }
            if let op = originURL.port, let ep = expectedURL.port, op != ep {
                return false
            }
        }
        return true
    }

    static func isLoopbackIP(_ ip: String) -> Bool {
        let bare = ip.split(separator: "%").first.map(String.init) ?? ip
        return bare == "127.0.0.1" || bare == "::1" || bare.hasPrefix("127.") || bare == "::ffff:127.0.0.1"
    }

    static func isDirectPrivateRequest(headers: [String: String], remoteIP: String) -> Bool {
        guard headers["x-forwarded-for"] == nil && headers["x-forwarded-host"] == nil else {
            return false
        }
        return isLoopbackIP(remoteIP)
            || remoteIP.hasPrefix("192.168.")
            || remoteIP.hasPrefix("10.")
            || remoteIP.hasPrefix("172.")
            || remoteIP.hasPrefix("fe80:")
    }

    private func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json", "webmanifest": return "application/manifest+json; charset=utf-8"
        case "png": return "image/png"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        case "woff2": return "font/woff2"
        default: return "application/octet-stream"
        }
    }
}

// MARK: - Connection + RFC 6455 WebSocket Handler
private final class WebSocketClientConnection {
    let id = UUID().uuidString
    private let connection: NWConnection
    private let isTLS: Bool
    private weak var server: HttpWebSocketServer?
    private let authManager: AuthManager
    private let webRTCManager: WebRTCManager

    private let ioQueue = DispatchQueue(label: "com.macremote.ws.conn", qos: .userInteractive)
    private var buffer = Data()
    private var isWebSocket = false
    private(set) var isAuthenticated = false
    private(set) var webSessionId: String?
    private var authenticatedVia2FA = false
    private var upgradeHeaders: [String: String] = [:]
    private var deviceName = "Unknown Device"
    private var deviceType = "other"
    private var clientCapabilities: ClientCapabilitiesPayload?
    private var closed = false

    private var remoteIP: String {
        if case .hostPort(let host, _) = connection.endpoint {
            return "\(host)"
        }
        return "unknown"
    }

    init(
        connection: NWConnection,
        isTLS: Bool,
        server: HttpWebSocketServer,
        authManager: AuthManager,
        webRTCManager: WebRTCManager
    ) {
        self.connection = connection
        self.isTLS = isTLS
        self.server = server
        self.authManager = authManager
        self.webRTCManager = webRTCManager
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed(_), .cancelled:
                self?.cleanup()
            default:
                break
            }
        }
        connection.start(queue: ioQueue)
        receiveLoop()
    }

    func close() {
        ioQueue.async { [weak self] in
            self?.cleanup()
        }
    }

    private func cleanup() {
        guard !closed else { return }
        closed = true
        connection.cancel()
        webRTCManager.removeSession(id)
        server?.unregisterConnection(id)
    }

    private func receiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                if self.isWebSocket {
                    self.drainWebSocketFrames()
                } else {
                    self.tryParseHTTP()
                }
            }
            if isComplete || error != nil {
                self.cleanup()
                return
            }
            if !self.closed {
                self.receiveLoop()
            }
        }
    }

    private func tryParseHTTP() {
        guard let headerEndRange = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            if buffer.count > 32_768 {
                cleanup()
            }
            return
        }
        guard headerEndRange.lowerBound <= 32_768 else {
            cleanup()
            return
        }
        let headerData = buffer[..<headerEndRange.lowerBound]
        guard let headerStr = String(data: headerData, encoding: .utf8) else {
            cleanup()
            return
        }

        let lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { cleanup(); return }
        let reqParts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard reqParts.count >= 2 else { cleanup(); return }
        let method = String(reqParts[0])
        let path = String(reqParts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        let rawContentLength = Int(headers["content-length"] ?? "0") ?? -1
        let maxBodyBytes = 1_048_576
        if rawContentLength < 0 || rawContentLength > maxBodyBytes {
            let errBody = Data("{\"error\":\"Payload Too Large\"}".utf8)
            let errResp = "HTTP/1.1 413 Payload Too Large\r\nContent-Type: application/json\r\nContent-Length: \(errBody.count)\r\nConnection: close\r\nX-Content-Type-Options: nosniff\r\n\r\n"
            var out = Data(errResp.utf8)
            out.append(errBody)
            connection.send(content: out, completion: .contentProcessed { [weak self] _ in
                self?.cleanup()
            })
            return
        }
        let contentLength = rawContentLength
        let bodyStart = headerEndRange.upperBound
        if buffer.count < bodyStart + contentLength {
            return
        }

        let body = buffer.subdata(in: bodyStart..<(bodyStart + contentLength))
        buffer.removeSubrange(..<(bodyStart + contentLength))

        if headers["upgrade"]?.lowercased() == "websocket",
           let wsKey = headers["sec-websocket-key"],
           path.hasPrefix("/ws") {
            guard HttpWebSocketServer.isSameOriginRequest(headers: headers, isTLS: isTLS, remoteIP: remoteIP) else {
                let errBody = Data("{\"error\":\"Cross-Origin WebSocket abgelehnt.\"}".utf8)
                let errResp = "HTTP/1.1 403 Forbidden\r\nContent-Type: application/json\r\nContent-Length: \(errBody.count)\r\nConnection: close\r\nX-Content-Type-Options: nosniff\r\n\r\n"
                var out = Data(errResp.utf8)
                out.append(errBody)
                connection.send(content: out, completion: .contentProcessed { [weak self] _ in
                    self?.cleanup()
                })
                return
            }
            upgradeHeaders = headers
            upgradeToWebSocket(wsKey: wsKey)
            return
        }

        guard let server else { cleanup(); return }
        let resp = server.handleHTTPRequest(
            method: method,
            path: path,
            headers: headers,
            body: body,
            remoteIP: remoteIP,
            isTLS: isTLS
        )

        var headerOut = "HTTP/1.1 \(resp.status) \(httpStatusText(resp.status))\r\n"
        headerOut += "Content-Type: \(resp.contentType)\r\n"
        headerOut += "Content-Length: \(resp.body.count)\r\n"
        headerOut += "Connection: keep-alive\r\n"
        headerOut += "X-Content-Type-Options: nosniff\r\n"
        headerOut += "X-Frame-Options: DENY\r\n"
        headerOut += "Referrer-Policy: no-referrer\r\n"
        headerOut += "Cross-Origin-Opener-Policy: same-origin\r\n"
        headerOut += "Permissions-Policy: camera=(), microphone=(), geolocation=()\r\n"
        if resp.contentType.hasPrefix("text/html") {
            headerOut += "Content-Security-Policy: default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; connect-src 'self' ws: wss:; img-src 'self' data: blob:; media-src 'self' blob:; manifest-src 'self'; worker-src 'self'; frame-ancestors 'none'\r\n"
        }
        for (k, v) in resp.extraHeaders {
            headerOut += "\(k): \(v)\r\n"
        }
        headerOut += "\r\n"

        var out = Data(headerOut.utf8)
        out.append(resp.body)
        connection.send(content: out, completion: .contentProcessed { [weak self] err in
            if err != nil { self?.cleanup() }
        })

        if !buffer.isEmpty {
            tryParseHTTP()
        }
    }

    private func upgradeToWebSocket(wsKey: String) {
        let magic = wsKey + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data(magic.utf8))
        let accept = Data(digest).base64EncodedString()

        let response = """
        HTTP/1.1 101 Switching Protocols\r
        Upgrade: websocket\r
        Connection: Upgrade\r
        Sec-WebSocket-Accept: \(accept)\r
        \r\n
        """
        isWebSocket = true
        connection.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] err in
            if err != nil { self?.cleanup() }
        })
        if !buffer.isEmpty {
            drainWebSocketFrames()
        }
    }

    private func drainWebSocketFrames() {
        while buffer.count >= 2 {
            let b0 = buffer[buffer.startIndex]
            let b1 = buffer[buffer.startIndex + 1]
            let opcode = b0 & 0x0f
            let masked = (b1 & 0x80) != 0
            var payloadLen = UInt64(b1 & 0x7f)
            var offset = 2

            if payloadLen == 126 {
                guard buffer.count >= 4 else { return }
                payloadLen = (UInt64(buffer[buffer.startIndex + 2]) << 8) | UInt64(buffer[buffer.startIndex + 3])
                offset = 4
            } else if payloadLen == 127 {
                guard buffer.count >= 10 else { return }
                payloadLen = 0
                for i in 0..<8 {
                    payloadLen = (payloadLen << 8) | UInt64(buffer[buffer.startIndex + 2 + i])
                }
                offset = 10
            }

            if payloadLen > 8_388_608 {
                cleanup()
                return
            }

            let maskLen = masked ? 4 : 0
            let totalNeeded = offset + maskLen + Int(payloadLen)
            guard buffer.count >= totalNeeded else { return }

            var payload = Data(count: Int(payloadLen))
            if masked {
                let maskStart = buffer.startIndex + offset
                let mask = [
                    buffer[maskStart],
                    buffer[maskStart + 1],
                    buffer[maskStart + 2],
                    buffer[maskStart + 3]
                ]
                let dataStart = maskStart + 4
                for i in 0..<Int(payloadLen) {
                    payload[i] = buffer[dataStart + i] ^ mask[i & 3]
                }
            } else {
                let dataStart = buffer.startIndex + offset
                payload = buffer.subdata(in: dataStart..<(dataStart + Int(payloadLen)))
            }
            buffer.removeSubrange(..<(buffer.startIndex + totalNeeded))

            switch opcode {
            case 0x1:
                handleWebSocketText(payload)
            case 0x8:
                sendRawFrame(opcode: 0x8, payload: Data())
                cleanup()
                return
            case 0x9:
                sendRawFrame(opcode: 0xA, payload: payload)
            default:
                break
            }
        }
    }

    func sendJSON(_ dict: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return }
        ioQueue.async { [weak self] in
            self?.sendRawFrame(opcode: 0x1, payload: data)
        }
    }

    private func sendRawFrame(opcode: UInt8, payload: Data) {
        guard !closed else { return }
        var frame = Data()
        frame.append(0x80 | (opcode & 0x0f))
        let len = payload.count
        if len < 126 {
            frame.append(UInt8(len))
        } else if len <= 65535 {
            frame.append(126)
            frame.append(UInt8((len >> 8) & 0xff))
            frame.append(UInt8(len & 0xff))
        } else {
            frame.append(127)
            let len64 = UInt64(len)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((len64 >> shift) & 0xff))
            }
        }
        frame.append(payload)
        connection.send(content: frame, completion: .contentProcessed { _ in })
    }

    private func handleWebSocketText(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        if type == "auth" {
            let name = (json["deviceName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.deviceName = (name?.isEmpty == false ? name! : "Browser Client")
            self.deviceType = (json["deviceType"] as? String) ?? "other"
            if let capObj = json["capabilities"],
               let capData = try? JSONSerialization.data(withJSONObject: capObj) {
                self.clientCapabilities = try? JSONDecoder().decode(ClientCapabilitiesPayload.self, from: capData)
            }

            // 1. Prefer HttpOnly Cookie Web Session (2FA Passkey + Argon2id)
            let cookies = HttpWebSocketServer.parseCookies(upgradeHeaders["cookie"])
            if let sid = cookies["macremote_sid"],
               let webSess = authManager.validateWebSession(sid) {
                self.webSessionId = webSess.id
                self.deviceName = webSess.deviceName
                self.authenticatedVia2FA = true
                completeAuth(token: "")
                return
            }

            // 2. Fallback: LAN-only PIN/Token (only allowed on direct private LAN without proxy headers)
            let allowPin = HttpWebSocketServer.isDirectPrivateRequest(headers: upgradeHeaders, remoteIP: remoteIP)
            if allowPin {
                if let token = json["token"] as? String,
                   authManager.verifyToken(token) != nil {
                    completeAuth(token: token)
                    return
                }
                if let pin = json["pin"] as? String {
                    let effectiveIP = HttpWebSocketServer.effectiveClientIP(headers: upgradeHeaders, remoteIP: remoteIP)
                    switch authManager.verifyPin(pin, clientIP: effectiveIP) {
                    case .success(_):
                        let fresh = authManager.issueToken(deviceName: self.deviceName)
                        completeAuth(token: fresh)
                    case .failure(let err):
                        sendJSON(["type": "auth_error", "message": err.localizedMessage])
                    }
                    return
                }
            }

            sendJSON(["type": "auth_error", "message": "Authentifizierung über Login + Passkey erforderlich."])
            return
        }

        guard isAuthenticated else {
            sendJSON(["type": "auth_error", "message": "Nicht authentifiziert."])
            return
        }

        // Re-verify active web session if authenticated via cookie
        if let sid = webSessionId, authManager.validateWebSession(sid) == nil {
            sendJSON(["type": "session_terminated", "reason": "Sitzung abgelaufen oder beendet."])
            cleanup()
            return
        }

        switch type {
        case "start_stream":
            var streamCfg = StreamConfigPayload.default
            if let cfgObj = json["config"],
               let cfgData = try? JSONSerialization.data(withJSONObject: cfgObj),
               let decoded = try? JSONDecoder().decode(StreamConfigPayload.self, from: cfgData) {
                streamCfg = decoded
            }
            let effectiveIP = HttpWebSocketServer.effectiveClientIP(headers: upgradeHeaders, remoteIP: remoteIP)
            webRTCManager.startSession(
                sessionId: id,
                deviceName: deviceName,
                deviceType: deviceType,
                clientIP: effectiveIP,
                bypassManualApproval: authenticatedVia2FA,
                config: streamCfg,
                clientCapabilities: clientCapabilities,
                sendSignal: { [weak self] msg in
                    self?.sendJSON(msg)
                }
            )

        case "answer":
            if let sdp = json["sdp"] as? String {
                webRTCManager.handleAnswer(sessionId: id, sdp: sdp)
            }

        case "ice_candidate":
            if let candidate = json["candidate"] as? String {
                let mid = json["sdpMid"] as? String
                let mIdx = (json["sdpMLineIndex"] as? NSNumber)?.int32Value ?? 0
                webRTCManager.handleIceCandidate(sessionId: id, candidate: candidate, sdpMid: mid, sdpMLineIndex: mIdx)
            }

        case "update_config":
            if let cfgObj = json["config"],
               let cfgData = try? JSONSerialization.data(withJSONObject: cfgObj),
               let parsed = try? JSONDecoder().decode(StreamConfigPayload.self, from: cfgData) {
                webRTCManager.updateConfig(sessionId: id, config: parsed)
            }

        case "disconnect":
            webRTCManager.removeSession(id)

        default:
            break
        }
    }

    private func completeAuth(token: String) {
        isAuthenticated = true
        guard let info = server?.buildPublicInfo(headers: upgradeHeaders, remoteIP: remoteIP, isTLS: isTLS, includeSensitiveIceCredentials: true),
              let infoData = try? JSONEncoder().encode(info),
              let infoObj = try? JSONSerialization.jsonObject(with: infoData) else { return }
        sendJSON([
            "type": "auth_ok",
            "sessionToken": token,
            "hostInfo": infoObj
        ])
    }

    private func httpStatusText(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 409: return "Conflict"
        case 429: return "Too Many Requests"
        default: return "OK"
        }
    }
}
