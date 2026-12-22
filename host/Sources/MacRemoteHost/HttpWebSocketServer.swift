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
        let info = buildPublicInfo(requestHost: nil, isTLS: false)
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

    func buildPublicInfo(requestHost: String?, isTLS: Bool) -> HostPublicInfoPayload {
        let ips = SystemCapabilities.activeLANIPv4Addresses()
        let primaryIP = ips.first ?? "127.0.0.1"
        let bonjour = SystemCapabilities.localBonjourHostname()
        let httpPort = configStore.config.httpPort
        let httpsPort = configStore.config.httpsPort
        let tlsAvailable = (httpsListener != nil)

        return HostPublicInfoPayload(
            hostName: SystemCapabilities.hostName(),
            macModel: SystemCapabilities.macModel(),
            macOSVersion: SystemCapabilities.macOSVersion(),
            version: SystemCapabilities.appVersion,
            online: true,
            requiresApproval: configStore.config.requireManualApproval,
            screenRecordingGranted: SystemCapabilities.isScreenRecordingGranted(),
            accessibilityGranted: SystemCapabilities.isAccessibilityGranted(),
            activeSessionsCount: webRTCManager.activeSessions().count,
            capabilities: SystemCapabilities.buildCapabilities(),
            urls: HostUrlsPayload(
                http: "http://\(primaryIP):\(httpPort)",
                https: tlsAvailable ? "https://\(primaryIP):\(httpsPort)" : nil,
                mdns: tlsAvailable ? "https://\(bonjour):\(httpsPort)" : "http://\(bonjour):\(httpPort)"
            ),
            iceServers: configStore.config.iceServers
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

    fileprivate func handleHTTPRequest(
        method: String,
        path: String,
        headers: [String: String],
        body: Data,
        remoteIP: String,
        isTLS: Bool
    ) -> (status: Int, contentType: String, extraHeaders: [String: String], body: Data) {
        let cleanPath = path.split(separator: "?").first.map(String.init) ?? "/"

        if method == "OPTIONS" {
            return (204, "text/plain", corsHeaders(), Data())
        }

        if method == "GET" && cleanPath == "/api/health" {
            let ok = try! JSONSerialization.data(withJSONObject: ["ok": true])
            return (200, "application/json; charset=utf-8", corsHeaders(), ok)
        }

        if method == "GET" && cleanPath == "/api/info" {
            let info = buildPublicInfo(requestHost: headers["host"], isTLS: isTLS)
            let data = (try? JSONEncoder().encode(info)) ?? Data("{}".utf8)
            return (200, "application/json; charset=utf-8", corsHeaders(), data)
        }

        if method == "POST" && cleanPath == "/api/auth/pair" {
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let pin = json["pin"] as? String else {
                let err = try! JSONSerialization.data(withJSONObject: ["error": "PIN erforderlich."])
                return (400, "application/json; charset=utf-8", corsHeaders(), err)
            }
            let deviceName = (json["deviceName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            switch authManager.verifyPin(pin, clientIP: remoteIP) {
            case .success(_):
                let token = authManager.issueToken(deviceName: (deviceName?.isEmpty == false ? deviceName! : "Remote Device"))
                let res = try! JSONSerialization.data(withJSONObject: ["token": token])
                return (200, "application/json; charset=utf-8", corsHeaders(), res)
            case .failure(let authErr):
                let err = try! JSONSerialization.data(withJSONObject: ["error": authErr.localizedMessage])
                return (401, "application/json; charset=utf-8", corsHeaders(), err)
            }
        }

        if method == "GET" && (cleanPath == "/api/ca.cer" || cleanPath == "/ca.cer") {
            if let der = certManager.caDerData {
                return (200, "application/x-x509-ca-cert", [
                    "Content-Disposition": "attachment; filename=\"MacRemoteCA.cer\""
                ], der)
            }
            return (404, "text/plain; charset=utf-8", [:], Data("CA certificate not generated".utf8))
        }

        // Static web client files
        if method == "GET", let dist = webDistURL {
            var rel = cleanPath == "/" ? "index.html" : String(cleanPath.dropFirst())
            // Prevent path traversal
            rel = rel.replacingOccurrences(of: "..", with: "")
            let candidate = dist.appendingPathComponent(rel)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue,
               let data = try? Data(contentsOf: candidate) {
                let cache = rel.hasPrefix("assets/") ? "public, max-age=31536000, immutable" : "no-cache"
                return (200, mimeType(for: candidate.pathExtension), ["Cache-Control": cache], data)
            }
            // SPA fallback for non-asset routes
            let indexURL = dist.appendingPathComponent("index.html")
            if !rel.contains("."), let idxData = try? Data(contentsOf: indexURL) {
                return (200, "text/html; charset=utf-8", ["Cache-Control": "no-cache"], idxData)
            }
        }

        if cleanPath == "/" {
            let html = """
            <!doctype html><html><body style="font-family:-apple-system;background:#0a0b0f;color:#fff;padding:40px">
            <h2>Mac Remote Host läuft</h2>
            <p>Web-Client Build (web/dist) wurde nicht gefunden. Bitte <code>cd web && npm run build</code> ausführen.</p>
            </body></html>
            """
            return (200, "text/html; charset=utf-8", [:], Data(html.utf8))
        }

        return (404, "text/plain; charset=utf-8", [:], Data("Not Found".utf8))
    }

    private func corsHeaders() -> [String: String] {
        [
            "Access-Control-Allow-Origin": "*",
            "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
            "Access-Control-Allow-Headers": "Content-Type, Authorization"
        ]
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
        guard let headerEndRange = buffer.range(of: Data("\r\n\r\n".utf8)) else { return }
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

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headerEndRange.upperBound
        if buffer.count < bodyStart + contentLength {
            return // wait for full request body
        }

        let body = buffer.subdata(in: bodyStart..<(bodyStart + contentLength))
        buffer.removeSubrange(..<(bodyStart + contentLength))

        if headers["upgrade"]?.lowercased() == "websocket",
           let wsKey = headers["sec-websocket-key"],
           path.hasPrefix("/ws") {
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
            case 0x1: // Text frame
                handleWebSocketText(payload)
            case 0x8: // Close
                sendRawFrame(opcode: 0x8, payload: Data())
                cleanup()
                return
            case 0x9: // Ping -> Pong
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

            if let token = json["token"] as? String,
               let _ = authManager.verifyToken(token) {
                completeAuth(token: token)
                return
            }

            if let pin = json["pin"] as? String {
                switch authManager.verifyPin(pin, clientIP: remoteIP) {
                case .success(_):
                    let fresh = authManager.issueToken(deviceName: self.deviceName)
                    completeAuth(token: fresh)
                case .failure(let err):
                    sendJSON(["type": "auth_error", "message": err.localizedMessage])
                }
                return
            }

            sendJSON(["type": "auth_error", "message": "Authentifizierung mit PIN oder gültigem Token erforderlich."])
            return
        }

        guard isAuthenticated else {
            sendJSON(["type": "auth_error", "message": "Nicht authentifiziert."])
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
            webRTCManager.startSession(
                sessionId: id,
                deviceName: deviceName,
                deviceType: deviceType,
                clientIP: remoteIP,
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
        guard let info = server?.buildPublicInfo(requestHost: nil, isTLS: isTLS),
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
        case 404: return "Not Found"
        default: return "OK"
        }
    }
}
