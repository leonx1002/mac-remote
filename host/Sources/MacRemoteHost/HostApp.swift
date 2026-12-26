import Foundation
import AppKit
import SwiftUI
import CoreImage

final class HostAppState: ObservableObject, WebRTCManagerObserver {
    @Published var pairingPin: String = ""
    @Published var httpUrl: String = ""
    @Published var httpsUrl: String = ""
    @Published var mdnsUrl: String = ""
    @Published var screenRecordingGranted: Bool = false
    @Published var accessibilityGranted: Bool = false
    @Published var requireManualApproval: Bool = false
    @Published var activeSessions: [ActiveClientSessionInfo] = []
    @Published var pendingApproval: (sessionId: String, deviceName: String, clientIP: String)?
    @Published var lastError: String?
    @Published var launchAtLogin: Bool = false
    @Published var turnUrl: String = ""
    @Published var turnUsername: String = ""
    @Published var turnCredential: String = ""
    @Published var turnSavedMessage: String?
    @Published var accountConfigured: Bool = false
    @Published var accountUsername: String = ""
    @Published var accountPasswordInput: String = ""
    @Published var accountSavedMessage: String?
    @Published var passkeyCount: Int = 0
    @Published var remoteAccess: RemoteAccessStatus?
    @Published var funnelMessage: String?
    @Published var confirmDeleteAccounts: Bool = false
    @Published var updatePhase: AppUpdatePhase = .idle
    @Published var currentVersion: String = AppUpdater.currentVersion

    private let appUpdater = AppUpdater()

    private let configStore: ConfigStore
    private let authManager: AuthManager
    private let webRTCManager: WebRTCManager
    private let server: HttpWebSocketServer
    private var permissionTimer: Timer?

    private static let launchAgentLabel = "com.macremote.host"
    private static var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(launchAgentLabel).plist")
    }

    init(configStore: ConfigStore, authManager: AuthManager, webRTCManager: WebRTCManager, server: HttpWebSocketServer) {
        self.configStore = configStore
        self.authManager = authManager
        self.webRTCManager = webRTCManager
        self.server = server
        self.requireManualApproval = configStore.config.requireManualApproval
        self.launchAtLogin = FileManager.default.fileExists(atPath: Self.launchAgentURL.path)
        if let existingTurn = configStore.config.iceServers.first(where: { $0.urls.contains(where: { $0.hasPrefix("turn:") || $0.hasPrefix("turns:") }) }) {
            self.turnUrl = existingTurn.urls.first ?? ""
            self.turnUsername = existingTurn.username ?? ""
            self.turnCredential = existingTurn.credential ?? ""
        }
        refresh()

        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.refreshPermissions()
        }
    }

    func refresh() {
        let info = server.buildPublicInfo()
        pairingPin = authManager.pairingPin
        httpUrl = info.urls.http ?? ""
        httpsUrl = info.urls.https ?? ""
        mdnsUrl = info.urls.mdns ?? ""
        screenRecordingGranted = info.screenRecordingGranted
        accessibilityGranted = info.accessibilityGranted
        activeSessions = webRTCManager.activeSessions()
        accountConfigured = authManager.isAccountConfigured
        accountUsername = authManager.configuredUsername ?? ""
        passkeyCount = authManager.enrolledPasskeyCount
        remoteAccess = info.remoteAccess
    }

    func saveAccountCredentials() {
        let u = accountUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty, accountPasswordInput.count >= 8 else {
            accountSavedMessage = "Benutzername + min. 8 Zeichen Passwort nötig."
            return
        }
        if authManager.setCredentials(username: u, password: accountPasswordInput) {
            accountPasswordInput = ""
            accountConfigured = true
            accountSavedMessage = "Argon2id-Konto gespeichert."
            server.broadcastHostStatus()
        } else {
            accountSavedMessage = "Fehler beim Speichern."
        }
    }

    func deleteAllAccounts() {
        authManager.deleteAllAccounts()
        accountUsername = ""
        accountPasswordInput = ""
        accountConfigured = false
        passkeyCount = 0
        accountSavedMessage = "Alle Konten, Passkeys und Web-Sitzungen gelöscht."
        server.broadcastHostStatus()
    }

    func refreshPermissions() {
        let sr = SystemCapabilities.isScreenRecordingGranted()
        let ax = SystemCapabilities.isAccessibilityGranted()
        if sr != screenRecordingGranted || ax != accessibilityGranted {
            screenRecordingGranted = sr
            accessibilityGranted = ax
            server.broadcastHostStatus()
        }
    }

    func regeneratePin() {
        pairingPin = authManager.regeneratePin()
    }

    func toggleManualApproval(_ enabled: Bool) {
        requireManualApproval = enabled
        configStore.update { $0.requireManualApproval = enabled }
        server.broadcastHostStatus()
    }

    func respondToPending(approved: Bool) {
        guard let req = pendingApproval else { return }
        pendingApproval = nil
        webRTCManager.approvePending(sessionId: req.sessionId, approved: approved)
    }

    func disconnectAll() {
        pendingApproval = nil
        webRTCManager.disconnectAll(reason: "Alle Sitzungen durch Host-Benutzer beendet.")
        authManager.revokeAllTokens()
        pairingPin = authManager.regeneratePin()
    }

    func saveTurnConfig() {
        let trimmedUrl = turnUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        configStore.update { cfg in
            cfg.iceServers.removeAll { $0.urls.contains { $0.hasPrefix("turn:") || $0.hasPrefix("turns:") } }
            if !trimmedUrl.isEmpty {
                cfg.iceServers.append(IceServerConfig(
                    urls: [trimmedUrl],
                    username: turnUsername.isEmpty ? nil : turnUsername,
                    credential: turnCredential.isEmpty ? nil : turnCredential
                ))
            }
        }
        turnSavedMessage = trimmedUrl.isEmpty ? "TURN entfernt (nur STUN aktiv)" : "TURN gespeichert"
        server.broadcastHostStatus()
    }

    func toggleLaunchAtLogin(_ enabled: Bool) {
        if enabled {
            let execPath = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments.first ?? ""
            guard !execPath.isEmpty else { return }
            let plist: [String: Any] = [
                "Label": Self.launchAgentLabel,
                "ProgramArguments": [execPath, "--headless"],
                "RunAtLoad": true,
                "KeepAlive": false
            ]
            let dir = Self.launchAgentURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: Self.launchAgentURL, options: .atomic)
                launchAtLogin = true
            }
        } else {
            try? FileManager.default.removeItem(at: Self.launchAgentURL)
            launchAtLogin = false
        }
    }

    func qrImage(for string: String) -> NSImage? {
        guard !string.isEmpty,
              let data = string.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 7, y: 7))
        let rep = NSCIImageRep(ciImage: scaled)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }

    func relaunchApp() {
        let appURL = Bundle.main.bundleURL
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-n", appURL.path]
        try? task.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            NSApp.terminate(nil)
        }
    }

    func checkAndInstallUpdate() {
        guard !updatePhase.isBusy else { return }
        appUpdater.checkAndInstallUpdate(
            onPhaseChange: { [weak self] phase in
                DispatchQueue.main.async {
                    self?.updatePhase = phase
                }
            },
            beforeTerminate: { [weak self] in
                self?.webRTCManager.disconnectAll(reason: "Host wird auf neue Version aktualisiert.")
            }
        )
    }

    // MARK: - WebRTCManagerObserver
    func webRTCManagerDidUpdateSessions(_ sessions: [ActiveClientSessionInfo]) {
        DispatchQueue.main.async {
            self.activeSessions = sessions
            self.server.broadcastHostStatus()
        }
    }

    func webRTCManagerDidRequestApproval(sessionId: String, deviceName: String, clientIP: String) {
        DispatchQueue.main.async {
            self.pendingApproval = (sessionId, deviceName, clientIP)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func webRTCManagerDidReportCaptureError(_ message: String) {
        DispatchQueue.main.async {
            self.lastError = message
        }
    }
}

struct HostControlView: View {
    @ObservedObject var state: HostAppState

    private var updateStatusColor: Color {
        switch state.updatePhase {
        case .error: return .red
        case .upToDate: return .green
        default: return .secondary
        }
    }

    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 16) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("Mac Remote Host")
                            .font(.system(size: 20, weight: .semibold))
                        Text("v\(state.currentVersion)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.08))
                            .clipShape(Capsule())
                    }
                    Text("\(SystemCapabilities.hostName()) • \(SystemCapabilities.macModel())")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 6) {
                    Circle()
                        .fill(state.activeSessions.isEmpty ? Color.green : Color.blue)
                        .frame(width: 9, height: 9)
                    Text(state.activeSessions.isEmpty ? "Bereit" : "\(state.activeSessions.count) aktiv")
                        .font(.subheadline.weight(.medium))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.08))
                .clipShape(Capsule())
            }

            if let req = state.pendingApproval {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Verbindungsanfrage")
                        .font(.headline)
                    Text("\(req.deviceName) (\(req.clientIP)) möchte deinen Mac steuern.")
                        .font(.subheadline)
                    HStack {
                        Button("Ablehnen", role: .destructive) {
                            state.respondToPending(approved: false)
                        }
                        Spacer()
                        Button("Erlauben") {
                            state.respondToPending(approved: true)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .padding(12)
                .background(Color.orange.opacity(0.15))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }

            // URLs + QR + PIN
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Lokale Webadresse (iPad / Browser)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if !state.httpUrl.isEmpty {
                        Text(state.httpUrl)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    if !state.httpsUrl.isEmpty {
                        Text("\(state.httpsUrl) (PWA HTTPS)")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }

                    Divider().padding(.vertical, 4)

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Pairing-PIN")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(state.pairingPin)
                                .font(.system(size: 26, weight: .bold, design: .monospaced))
                        }
                        Spacer()
                        Button("Neu") { state.regeneratePin() }
                    }
                }

                let targetUrl = state.httpUrl.isEmpty ? state.httpsUrl : state.httpUrl
                if let qr = state.qrImage(for: "\(targetUrl)/?pin=\(state.pairingPin)") {
                    Image(nsImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 112, height: 112)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
            .padding(14)
            .background(Color.primary.opacity(0.05))
            .clipShape(RoundedRectangle(cornerRadius: 12))

            // macOS Permissions
            VStack(alignment: .leading, spacing: 8) {
                Text("macOS Berechtigungen")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                HStack {
                    Label(
                        state.screenRecordingGranted ? "Bildschirmaufnahme erlaubt" : "Bildschirmaufnahme fehlt",
                        systemImage: state.screenRecordingGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(state.screenRecordingGranted ? .green : .orange)
                    Spacer()
                    if !state.screenRecordingGranted {
                        Button("Erlauben") {
                            SystemCapabilities.requestScreenRecording()
                            SystemCapabilities.openPrivacyPane("Privacy_ScreenCapture")
                        }
                    }
                }
                HStack {
                    Label(
                        state.accessibilityGranted ? "Bedienungshilfen erlaubt" : "Bedienungshilfen fehlt",
                        systemImage: state.accessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(state.accessibilityGranted ? .green : .orange)
                    Spacer()
                    if !state.accessibilityGranted {
                        Button("Erlauben") {
                            SystemCapabilities.requestAccessibilityPrompt()
                            SystemCapabilities.openPrivacyPane("Privacy_Accessibility")
                        }
                    }
                }
                Divider().padding(.vertical, 2)
                HStack(spacing: 8) {
                    Text("Nach Update / Neuinstallation:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Berechtigungen reparieren") {
                        SystemCapabilities.resetPermissionsForReinstall()
                    }
                    .controlSize(.small)
                    Button("App neu starten") {
                        state.relaunchApp()
                    }
                    .controlSize(.small)
                }
            }
            .padding(12)
            .background(Color.primary.opacity(0.05))
            .clipShape(RoundedRectangle(cornerRadius: 12))

            // GitHub App Update
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("App-Update (GitHub)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(state.updatePhase.statusText)
                            .font(.caption)
                            .foregroundStyle(updateStatusColor)
                            .lineLimit(2)
                    }
                    Spacer()
                    Button {
                        state.checkAndInstallUpdate()
                    } label: {
                        HStack(spacing: 5) {
                            if state.updatePhase.isBusy {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text(state.updatePhase.isBusy ? "Aktualisiert…" : "Update suchen & installieren")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(state.updatePhase.isBusy)
                }
                if case .downloading(_, let progress) = state.updatePhase {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                }
            }
            .padding(12)
            .background(Color.primary.opacity(0.05))
            .clipShape(RoundedRectangle(cornerRadius: 12))

            // Security Toggles
            Toggle("Manuelle Bestätigung am Mac vor jeder Sitzung", isOn: Binding(
                get: { state.requireManualApproval },
                set: { state.toggleManualApproval($0) }
            ))
            Toggle("Automatisch beim macOS-Start ausführen", isOn: Binding(
                get: { state.launchAtLogin },
                set: { state.toggleLaunchAtLogin($0) }
            ))

            DisclosureGroup("Konto & Fernzugriff (Argon2id / Passkey / Tailscale)") {
                VStack(alignment: .leading, spacing: 8) {
                    Text(state.accountConfigured ? "Konto aktiv: \(state.accountUsername) • \(state.passkeyCount) Passkey(s)" : "Noch kein Login-Konto eingerichtet")
                        .font(.caption)
                        .foregroundStyle(state.accountConfigured ? .green : .orange)
                    HStack {
                        TextField("Benutzername / E-Mail", text: $state.accountUsername)
                            .textFieldStyle(.roundedBorder)
                        SecureField("Neues Passwort (min. 8)", text: $state.accountPasswordInput)
                            .textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        if let msg = state.accountSavedMessage {
                            Text(msg).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Alle Accounts löschen", role: .destructive) {
                            state.confirmDeleteAccounts = true
                        }
                        .disabled(!state.accountConfigured && state.passkeyCount == 0)
                        Button("Konto speichern") { state.saveAccountCredentials() }
                    }
                    .alert("Alle Accounts & Passkeys löschen?", isPresented: $state.confirmDeleteAccounts) {
                        Button("Abbrechen", role: .cancel) {}
                        Button("Alle löschen", role: .destructive) {
                            state.deleteAllAccounts()
                        }
                    } message: {
                        Text("Alle gespeicherten Benutzerkonten, registrierten Passkeys und aktiven Browser-Sitzungen werden unwiderruflich entfernt.")
                    }
                    if let ra = state.remoteAccess {
                        Divider()
                        if let tsUrl = ra.tailscaleUrl {
                            HStack {
                                Text("Tailscale: \(tsUrl) (\(ra.funnelActive ? "Funnel aktiv" : "nur Tailnet"))")
                                    .font(.caption)
                                    .textSelection(.enabled)
                                Spacer()
                                Button(ra.funnelActive ? "Funnel stoppen" : "Funnel starten") {
                                    let next = !ra.funnelActive
                                    DispatchQueue.global(qos: .userInitiated).async {
                                        let res = TunnelDetector.setFunnel(enabled: next, httpPort: 8080)
                                        let updated = TunnelDetector.detect(httpPort: 8080, httpsPort: 8443)
                                        DispatchQueue.main.async {
                                            state.funnelMessage = res.message
                                            state.remoteAccess = updated
                                        }
                                    }
                                }
                                .controlSize(.small)
                            }
                            if let fMsg = state.funnelMessage, !fMsg.isEmpty {
                                Text(fMsg)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        } else {
                            Text("Tailscale nicht aktiv • Funnel-Befehl: \(ra.recommendedFunnelCommand)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
                .padding(.top, 6)
            }

            DisclosureGroup("Internet / TURN-Server (optional)") {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("turn:dein-server.de:3478", text: $state.turnUrl)
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        TextField("Benutzername", text: $state.turnUsername)
                            .textFieldStyle(.roundedBorder)
                        SecureField("Passwort", text: $state.turnCredential)
                            .textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        if let msg = state.turnSavedMessage {
                            Text(msg).font(.caption).foregroundStyle(.green)
                        }
                        Spacer()
                        Button("TURN speichern") { state.saveTurnConfig() }
                    }
                }
                .padding(.top, 6)
            }

            // Active sessions
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Verbundene Geräte (\(state.activeSessions.count))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !state.activeSessions.isEmpty {
                        Button("Alle sofort trennen", role: .destructive) {
                            state.disconnectAll()
                        }
                    }
                }
                if state.activeSessions.isEmpty {
                    Text("Keine aktiven Verbindungen")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(state.activeSessions) { sess in
                        HStack {
                            Text("\(sess.deviceName) (\(sess.clientIP))")
                                .font(.subheadline)
                            Spacer()
                            Text(sess.state)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if let err = state.lastError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

final class HostAppDelegate: NSObject, NSApplicationDelegate {
    let state: HostAppState
    private var statusItem: NSStatusItem?
    private var window: NSWindow?
    private let headless: Bool

    init(state: HostAppState, headless: Bool) {
        self.state = state
        self.headless = headless
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenuBar()
        if !headless {
            openControlWindow()
        }
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "display.and.arrow.down", accessibilityDescription: "Mac Remote")
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Mac Remote Status öffnen", action: #selector(openControlWindowAction), keyEquivalent: "o"))
        menu.addItem(NSMenuItem(title: "Nach Update suchen & installieren…", action: #selector(checkForUpdatesAction), keyEquivalent: "u"))
        menu.addItem(NSMenuItem(title: "Alle Sitzungen trennen", action: #selector(disconnectAllAction), keyEquivalent: "d"))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Mac Remote beenden", action: #selector(quitAction), keyEquivalent: "q"))
        for m in menu.items { m.target = self }
        item.menu = menu
        self.statusItem = item
    }

    @objc private func openControlWindowAction() {
        openControlWindow()
    }

    @objc private func checkForUpdatesAction() {
        openControlWindow()
        state.checkAndInstallUpdate()
    }

    @objc private func disconnectAllAction() {
        state.disconnectAll()
    }

    @objc private func quitAction() {
        state.disconnectAll()
        NSApp.terminate(nil)
    }

    func openControlWindow() {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let hosting = NSHostingView(rootView: HostControlView(state: state))
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 490, height: 610),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Mac Remote Host"
        win.contentView = hosting
        win.center()
        win.isReleasedWhenClosed = false
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = win
    }
}
