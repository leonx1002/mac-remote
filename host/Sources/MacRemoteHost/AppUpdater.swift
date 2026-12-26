import AppKit
import CryptoKit
import Foundation

struct AppVersion: Comparable, Equatable {
    let major: Int
    let minor: Int
    let patch: Int
    let isPrerelease: Bool
    let raw: String

    init?(_ string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let noPrefix = (trimmed.hasPrefix("v") || trimmed.hasPrefix("V"))
            ? String(trimmed.dropFirst())
            : trimmed
        let hyphenParts = noPrefix.split(separator: "-", maxSplits: 1)
        let core = String(hyphenParts[0])
        let parsed = core.split(separator: ".").map { Int($0) }
        guard !parsed.isEmpty, parsed.allSatisfy({ $0 != nil }) else { return nil }

        self.major = parsed.count > 0 ? (parsed[0] ?? 0) : 0
        self.minor = parsed.count > 1 ? (parsed[1] ?? 0) : 0
        self.patch = parsed.count > 2 ? (parsed[2] ?? 0) : 0
        self.isPrerelease = hyphenParts.count > 1
        self.raw = core
    }

    var stringValue: String {
        "\(major).\(minor).\(patch)"
    }

    static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        return lhs.isPrerelease && !rhs.isPrerelease
    }
}

struct GitHubReleaseAsset: Codable, Equatable {
    let name: String
    let browser_download_url: String
    let size: Int
    let digest: String?
}

struct GitHubReleaseInfo: Codable, Equatable {
    let tag_name: String
    let name: String?
    let html_url: String?
    let draft: Bool?
    let prerelease: Bool?
    let body: String?
    let assets: [GitHubReleaseAsset]
}

enum UpdateArchiveKind: String, Equatable {
    case zip
    case dmg
}

struct UpdatePlan: Equatable {
    let targetVersion: AppVersion
    let asset: GitHubReleaseAsset
    let downloadURL: URL
    let archiveKind: UpdateArchiveKind
}

enum AppUpdatePhase: Equatable {
    case idle
    case checking
    case upToDate(version: String)
    case downloading(version: String, progress: Double)
    case verifying(version: String)
    case installing(version: String)
    case error(message: String)

    var statusText: String {
        switch self {
        case .idle:
            return "Bereit für GitHub-Update-Prüfung"
        case .checking:
            return "Suche auf GitHub nach Updates..."
        case .upToDate(let version):
            return "Bereits aktuell (v\(version))"
        case .downloading(let version, let progress):
            let pct = Int((progress * 100).rounded())
            return "Lädt v\(version) herunter (\(pct) %)..."
        case .verifying(let version):
            return "Prüfe Prüfsumme & Signatur für v\(version)..."
        case .installing(let version):
            return "Installiere v\(version) & starte App neu..."
        case .error(let message):
            return message
        }
    }

    var isBusy: Bool {
        switch self {
        case .checking, .downloading, .verifying, .installing:
            return true
        case .idle, .upToDate, .error:
            return false
        }
    }
}

struct AppUpdaterError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

final class AppUpdater {
    static let defaultApiURL = URL(string: "https://api.github.com/repos/leonx1002/mac-remote/releases/latest")!
    static let expectedBundleIdentifier = "com.macremote.host"

    let apiURL: URL
    let currentVersionString: String
    let allowLocalTestURL: Bool

    init(
        apiURL: URL = AppUpdater.defaultApiURL,
        currentVersion: String = AppUpdater.currentVersion,
        allowLocalTestURL: Bool = false
    ) {
        self.apiURL = apiURL
        self.currentVersionString = currentVersion
        self.allowLocalTestURL = allowLocalTestURL
    }

    static var currentVersion: String {
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
           !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return v.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "2.4.0"
    }

    static func isAllowedDownloadURL(_ url: URL, allowLocalTestURL: Bool = false) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else {
            return false
        }
        if allowLocalTestURL && (host == "127.0.0.1" || host == "localhost") {
            return scheme == "http" || scheme == "https"
        }
        guard scheme == "https" else { return false }
        return host == "github.com"
            || host.hasSuffix(".github.com")
            || host == "githubusercontent.com"
            || host.hasSuffix(".githubusercontent.com")
    }

    static func selectUpdate(
        from release: GitHubReleaseInfo,
        currentVersion: String,
        allowLocalTestURL: Bool = false
    ) -> Result<UpdatePlan?, AppUpdaterError> {
        guard !(release.draft ?? false), !(release.prerelease ?? false) else {
            return .success(nil)
        }
        guard let remoteVer = AppVersion(release.tag_name),
              let localVer = AppVersion(currentVersion) else {
            return .failure(AppUpdaterError(message: "Ungültige Versionsangabe (\(release.tag_name))."))
        }
        guard remoteVer > localVer else {
            return .success(nil)
        }

        // Prefer .zip (direct ditto extraction without DMG mount prompts); fallback to .dmg
        let zipAsset = release.assets.first { $0.name.lowercased().hasSuffix(".zip") && $0.name.lowercased().contains("macremote") }
            ?? release.assets.first { $0.name.lowercased().hasSuffix(".zip") }
        let dmgAsset = release.assets.first { $0.name.lowercased().hasSuffix(".dmg") && $0.name.lowercased().contains("macremote") }
            ?? release.assets.first { $0.name.lowercased().hasSuffix(".dmg") }

        let chosen: (GitHubReleaseAsset, UpdateArchiveKind)?
        if let zipAsset {
            chosen = (zipAsset, .zip)
        } else if let dmgAsset {
            chosen = (dmgAsset, .dmg)
        } else {
            chosen = nil
        }

        guard let (asset, kind) = chosen else {
            return .failure(AppUpdaterError(message: "Release v\(remoteVer.stringValue) enthält kein macOS-Paket (.zip/.dmg)."))
        }
        guard asset.size > 1_000, asset.size < 600_000_000 else {
            return .failure(AppUpdaterError(message: "Ungültige Update-Dateigröße (\(asset.size) Bytes)."))
        }
        guard let downloadURL = URL(string: asset.browser_download_url),
              isAllowedDownloadURL(downloadURL, allowLocalTestURL: allowLocalTestURL) else {
            return .failure(AppUpdaterError(message: "Unsichere Update-URL blockiert."))
        }

        return .success(UpdatePlan(
            targetVersion: remoteVer,
            asset: asset,
            downloadURL: downloadURL,
            archiveKind: kind
        ))
    }

    static func verifySha256(fileURL: URL, expectedDigest: String?) -> Bool {
        guard let expectedDigest, !expectedDigest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return true
        }
        let cleaned = expectedDigest.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let expectedHex = cleaned.hasPrefix("sha256:") ? String(cleaned.dropFirst(7)) : cleaned
        guard expectedHex.count == 64 else { return false }

        do {
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            var hasher = SHA256()
            while true {
                let chunk = try handle.read(upToCount: 1_048_576)
                guard let data = chunk, !data.isEmpty else { break }
                hasher.update(data: data)
            }
            let actualHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            return actualHex == expectedHex
        } catch {
            return false
        }
    }

    static func resolveInstallDestination(runningBundleURL: URL = Bundle.main.bundleURL) -> Result<URL, AppUpdaterError> {
        let path = runningBundleURL.path
        guard path.hasSuffix(".app") else {
            return .failure(AppUpdaterError(
                message: "Direkt-Update nur aus der installierten .app möglich (aktuell: \(runningBundleURL.lastPathComponent))."
            ))
        }
        if path.hasPrefix("/Volumes/") {
            return .success(URL(fileURLWithPath: "/Applications/MacRemote.app", isDirectory: true))
        }
        return .success(runningBundleURL)
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func buildSwapScript(
        oldPid: Int32,
        stagedAppURL: URL,
        targetAppURL: URL,
        workingDirURL: URL,
        autoLaunch: Bool = true
    ) -> String {
        let targetQ = shellQuote(targetAppURL.path)
        let stagedQ = shellQuote(stagedAppURL.path)
        let workDirQ = shellQuote(workingDirURL.path)
        let launchCmd = autoLaunch ? "/usr/bin/open -n \"$TARGET\"\n" : ""

        return """
        #!/bin/sh
        set -eu
        PID=\(oldPid)
        TARGET=\(targetQ)
        STAGED_APP=\(stagedQ)
        WORKDIR=\(workDirQ)
        BACKUP="${TARGET}.backup-$$"
        NEW_TEMP="${TARGET}.updating-$$"

        i=0
        while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 60 ]; do
          sleep 0.2
          i=$((i + 1))
        done

        rm -rf "$NEW_TEMP"
        /usr/bin/ditto "$STAGED_APP" "$NEW_TEMP"

        if [ -e "$TARGET" ]; then
          rm -rf "$BACKUP"
          mv "$TARGET" "$BACKUP"
        fi

        if mv "$NEW_TEMP" "$TARGET"; then
          rm -rf "$BACKUP"
        else
          if [ -e "$BACKUP" ] && [ ! -e "$TARGET" ]; then
            mv "$BACKUP" "$TARGET" || true
          fi
          rm -rf "$NEW_TEMP" || true
          exit 1
        fi

        /usr/bin/xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true
        /usr/bin/codesign --verify --deep --strict "$TARGET" >/dev/null 2>&1 || true
        \(launchCmd)rm -rf "$WORKDIR"
        """
    }

    func checkAndInstallUpdate(
        targetBundleOverride: URL? = nil,
        autoLaunchAfterInstall: Bool = true,
        onPhaseChange: @escaping (AppUpdatePhase) -> Void,
        beforeTerminate: @escaping () -> Void,
        onTestInstallCompleted: ((URL) -> Void)? = nil
    ) {
        onPhaseChange(.checking)

        let sessionDelegate = RedirectGuardDelegate(allowLocalTestURL: allowLocalTestURL)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 300
        let apiSession = URLSession(configuration: config, delegate: sessionDelegate, delegateQueue: nil)

        var req = URLRequest(url: apiURL)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("MacRemoteHost/\(currentVersionString)", forHTTPHeaderField: "User-Agent")

        apiSession.dataTask(with: req) { [weak self] data, response, err in
            apiSession.finishTasksAndInvalidate()
            guard let self else { return }

            if let err {
                onPhaseChange(.error(message: "Update-Prüfung fehlgeschlagen: \(err.localizedDescription)"))
                return
            }
            guard let http = response as? HTTPURLResponse else {
                onPhaseChange(.error(message: "Ungültige Antwort von GitHub."))
                return
            }
            guard (200...299).contains(http.statusCode), let data else {
                onPhaseChange(.error(message: "GitHub API Fehler (HTTP \(http.statusCode))."))
                return
            }

            let release: GitHubReleaseInfo
            do {
                release = try JSONDecoder().decode(GitHubReleaseInfo.self, from: data)
            } catch {
                onPhaseChange(.error(message: "Release-Daten konnten nicht gelesen werden."))
                return
            }

            switch Self.selectUpdate(from: release, currentVersion: self.currentVersionString, allowLocalTestURL: self.allowLocalTestURL) {
            case .failure(let appErr):
                onPhaseChange(.error(message: appErr.message))
            case .success(nil):
                onPhaseChange(.upToDate(version: self.currentVersionString))
            case .success(let plan?):
                let destResult = targetBundleOverride.map { .success($0) }
                    ?? Self.resolveInstallDestination()
                guard case .success(let targetAppURL) = destResult else {
                    if case .failure(let destErr) = destResult {
                        onPhaseChange(.error(message: destErr.message))
                    }
                    return
                }
                self.downloadVerifyAndInstall(
                    plan: plan,
                    targetAppURL: targetAppURL,
                    autoLaunchAfterInstall: autoLaunchAfterInstall,
                    onPhaseChange: onPhaseChange,
                    beforeTerminate: beforeTerminate,
                    onTestInstallCompleted: onTestInstallCompleted
                )
            }
        }.resume()
    }

    private func downloadVerifyAndInstall(
        plan: UpdatePlan,
        targetAppURL: URL,
        autoLaunchAfterInstall: Bool,
        onPhaseChange: @escaping (AppUpdatePhase) -> Void,
        beforeTerminate: @escaping () -> Void,
        onTestInstallCompleted: ((URL) -> Void)?
    ) {
        let versionStr = plan.targetVersion.stringValue
        onPhaseChange(.downloading(version: versionStr, progress: 0))

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macremote-update-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        } catch {
            onPhaseChange(.error(message: "Temporärer Update-Ordner konnte nicht erstellt werden."))
            return
        }

        let archiveName = plan.archiveKind == .zip ? "update.zip" : "update.dmg"
        let stagedArchiveURL = workDir.appendingPathComponent(archiveName)

        let delegate = ArchiveDownloadDelegate(
            stagedArchiveURL: stagedArchiveURL,
            expectedBytes: Int64(plan.asset.size),
            allowLocalTestURL: allowLocalTestURL,
            onProgress: { progress in
                onPhaseChange(.downloading(version: versionStr, progress: progress))
            },
            onFinished: { [weak self] result in
                guard let self else { return }
                switch result {
                case .failure(let downloadErr):
                    try? FileManager.default.removeItem(at: workDir)
                    onPhaseChange(.error(message: downloadErr.message))
                case .success(let archiveURL):
                    DispatchQueue.global(qos: .userInitiated).async {
                        self.verifyExtractAndSwap(
                            plan: plan,
                            archiveURL: archiveURL,
                            workDir: workDir,
                            targetAppURL: targetAppURL,
                            autoLaunchAfterInstall: autoLaunchAfterInstall,
                            onPhaseChange: onPhaseChange,
                            beforeTerminate: beforeTerminate,
                            onTestInstallCompleted: onTestInstallCompleted
                        )
                    }
                }
            }
        )

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        let dlSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        var req = URLRequest(url: plan.downloadURL)
        req.setValue("MacRemoteHost/\(currentVersionString)", forHTTPHeaderField: "User-Agent")
        dlSession.downloadTask(with: req).resume()
    }

    private func verifyExtractAndSwap(
        plan: UpdatePlan,
        archiveURL: URL,
        workDir: URL,
        targetAppURL: URL,
        autoLaunchAfterInstall: Bool,
        onPhaseChange: @escaping (AppUpdatePhase) -> Void,
        beforeTerminate: @escaping () -> Void,
        onTestInstallCompleted: ((URL) -> Void)?
    ) {
        let versionStr = plan.targetVersion.stringValue
        onPhaseChange(.verifying(version: versionStr))

        guard Self.verifySha256(fileURL: archiveURL, expectedDigest: plan.asset.digest) else {
            try? FileManager.default.removeItem(at: workDir)
            onPhaseChange(.error(message: "SHA-256-Prüfsumme des Updates stimmt nicht überein."))
            return
        }

        let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
        } catch {
            try? FileManager.default.removeItem(at: workDir)
            onPhaseChange(.error(message: "Entpack-Ordner konnte nicht erstellt werden."))
            return
        }

        let extractedAppURL: URL
        do {
            switch plan.archiveKind {
            case .zip:
                try runSyncProcess("/usr/bin/ditto", arguments: ["-x", "-k", archiveURL.path, extractDir.path])
                extractedAppURL = try findAppBundle(inside: extractDir)
            case .dmg:
                let mountPoint = workDir.appendingPathComponent("dmg-mount", isDirectory: true)
                try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
                try runSyncProcess("/usr/bin/hdiutil", arguments: [
                    "attach", "-nobrowse", "-readonly", "-mountpoint", mountPoint.path, archiveURL.path
                ])
                defer {
                    _ = try? runSyncProcess("/usr/bin/hdiutil", arguments: ["detach", mountPoint.path, "-force"])
                }
                let mountedApp = try findAppBundle(inside: mountPoint)
                let copiedApp = extractDir.appendingPathComponent("MacRemote.app", isDirectory: true)
                try runSyncProcess("/usr/bin/ditto", arguments: [mountedApp.path, copiedApp.path])
                extractedAppURL = copiedApp
            }

            // Validate bundle identifier, main executable, and code signature
            guard let bundle = Bundle(url: extractedAppURL),
                  bundle.bundleIdentifier == Self.expectedBundleIdentifier else {
                throw AppUpdaterError(message: "Ungültige Bundle-ID im heruntergeladenen Update.")
            }
            let execURL = extractedAppURL.appendingPathComponent("Contents/MacOS/MacRemoteHost")
            guard FileManager.default.isExecutableFile(atPath: execURL.path) else {
                throw AppUpdaterError(message: "Ausführbare Datei fehlt im Update-Paket.")
            }
            try runSyncProcess("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", extractedAppURL.path])
            _ = try? runSyncProcess("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", extractedAppURL.path])
        } catch let appErr as AppUpdaterError {
            try? FileManager.default.removeItem(at: workDir)
            onPhaseChange(.error(message: appErr.message))
            return
        } catch {
            try? FileManager.default.removeItem(at: workDir)
            onPhaseChange(.error(message: "Update-Prüfung fehlgeschlagen: \(error.localizedDescription)"))
            return
        }

        // Test hook path for synchronous verification without terminating test harness
        if let onTestInstallCompleted {
            let script = Self.buildSwapScript(
                oldPid: 999_999_999,
                stagedAppURL: extractedAppURL,
                targetAppURL: targetAppURL,
                workingDirURL: workDir,
                autoLaunch: autoLaunchAfterInstall
            )
            let scriptURL = workDir.appendingPathComponent("swap.sh")
            do {
                try script.write(to: scriptURL, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
                try runSyncProcess("/bin/sh", arguments: [scriptURL.path])
                onPhaseChange(.installing(version: versionStr))
                onTestInstallCompleted(targetAppURL)
            } catch {
                try? FileManager.default.removeItem(at: workDir)
                onPhaseChange(.error(message: "Test-Swap fehlgeschlagen: \(error.localizedDescription)"))
            }
            return
        }

        onPhaseChange(.installing(version: versionStr))

        let targetParent = targetAppURL.deletingLastPathComponent().path
        let canWriteDirectly = FileManager.default.isWritableFile(atPath: targetParent)
            && (!FileManager.default.fileExists(atPath: targetAppURL.path) || FileManager.default.isWritableFile(atPath: targetAppURL.path))

        let swapScript = Self.buildSwapScript(
            oldPid: ProcessInfo.processInfo.processIdentifier,
            stagedAppURL: extractedAppURL,
            targetAppURL: targetAppURL,
            workingDirURL: workDir,
            autoLaunch: autoLaunchAfterInstall
        )
        let scriptURL = workDir.appendingPathComponent("update_swap.sh")
        do {
            try swapScript.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        } catch {
            try? FileManager.default.removeItem(at: workDir)
            onPhaseChange(.error(message: "Update-Skript konnte nicht geschrieben werden."))
            return
        }

        if canWriteDirectly {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = [scriptURL.path]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
            } catch {
                try? FileManager.default.removeItem(at: workDir)
                onPhaseChange(.error(message: "Installer konnte nicht gestartet werden."))
                return
            }
        } else {
            // Request macOS administrator privileges only when target folder is write-protected
            let escapedShellCmd = "/bin/sh \(Self.shellQuote(scriptURL.path)) >/dev/null 2>&1 &"
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let appleScriptCmd = "do shell script \"\(escapedShellCmd)\" with administrator privileges"
            do {
                try runSyncProcess("/usr/bin/osascript", arguments: ["-e", appleScriptCmd])
            } catch {
                try? FileManager.default.removeItem(at: workDir)
                onPhaseChange(.error(message: "Update abgebrochen (Administrator-Rechte erforderlich)."))
                return
            }
        }

        DispatchQueue.main.async {
            beforeTerminate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                NSApp.terminate(nil)
            }
        }
    }

    private func findAppBundle(inside root: URL) throws -> URL {
        let fm = FileManager.default
        let direct = root.appendingPathComponent("MacRemote.app", isDirectory: true)
        if fm.fileExists(atPath: direct.path) {
            return direct
        }
        if let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            if let found = items.first(where: { $0.pathExtension.lowercased() == "app" }) {
                return found
            }
            for sub in items {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: sub.path, isDirectory: &isDir), isDir.boolValue,
                   let nested = try? fm.contentsOfDirectory(at: sub, includingPropertiesForKeys: nil),
                   let foundNested = nested.first(where: { $0.pathExtension.lowercased() == "app" }) {
                    return foundNested
                }
            }
        }
        throw AppUpdaterError(message: "Kein .app-Bundle im Update-Archiv gefunden.")
    }

    @discardableResult
    private func runSyncProcess(_ path: String, arguments: [String]) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        proc.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if proc.terminationStatus != 0 {
            let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
            throw AppUpdaterError(message: trimmed.isEmpty ? "Befehl fehlgeschlagen (\(path))" : trimmed)
        }
        return out
    }
}

private final class RedirectGuardDelegate: NSObject, URLSessionTaskDelegate {
    let allowLocalTestURL: Bool

    init(allowLocalTestURL: Bool) {
        self.allowLocalTestURL = allowLocalTestURL
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url,
              AppUpdater.isAllowedDownloadURL(url, allowLocalTestURL: allowLocalTestURL) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

private final class ArchiveDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private let stagedArchiveURL: URL
    private let expectedBytes: Int64
    private let allowLocalTestURL: Bool
    private let onProgress: (Double) -> Void
    private let onFinished: (Result<URL, AppUpdaterError>) -> Void

    private let lock = NSLock()
    private var completed = false
    private var lastReportedProgress: Double = -1
    private var stagedSuccess = false
    private var stagedError: AppUpdaterError?

    init(
        stagedArchiveURL: URL,
        expectedBytes: Int64,
        allowLocalTestURL: Bool,
        onProgress: @escaping (Double) -> Void,
        onFinished: @escaping (Result<URL, AppUpdaterError>) -> Void
    ) {
        self.stagedArchiveURL = stagedArchiveURL
        self.expectedBytes = expectedBytes
        self.allowLocalTestURL = allowLocalTestURL
        self.onProgress = onProgress
        self.onFinished = onFinished
    }

    private func finishOnce(_ result: Result<URL, AppUpdaterError>) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        lock.unlock()
        onFinished(result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url,
              AppUpdater.isAllowedDownloadURL(url, allowLocalTestURL: allowLocalTestURL) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
        guard total > 0 else { return }
        let ratio = min(1.0, max(0.0, Double(totalBytesWritten) / Double(total)))
        lock.lock()
        let delta = ratio - lastReportedProgress
        if delta >= 0.02 || ratio >= 1.0 {
            lastReportedProgress = ratio
            lock.unlock()
            onProgress(ratio)
        } else {
            lock.unlock()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            stagedError = AppUpdaterError(message: "Download fehlgeschlagen (HTTP \(http.statusCode)).")
            return
        }
        do {
            try? FileManager.default.removeItem(at: stagedArchiveURL)
            try FileManager.default.moveItem(at: location, to: stagedArchiveURL)
            stagedSuccess = true
        } catch {
            stagedError = AppUpdaterError(message: "Download konnte nicht gespeichert werden: \(error.localizedDescription)")
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        if let error {
            finishOnce(.failure(AppUpdaterError(message: "Download unterbrochen: \(error.localizedDescription)")))
        } else if let stagedError {
            finishOnce(.failure(stagedError))
        } else if stagedSuccess {
            finishOnce(.success(stagedArchiveURL))
        } else {
            finishOnce(.failure(AppUpdaterError(message: "Unbekannter Download-Fehler.")))
        }
    }
}
