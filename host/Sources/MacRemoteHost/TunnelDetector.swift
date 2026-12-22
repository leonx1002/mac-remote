import Foundation

struct RemoteAccessStatus: Codable {
    let tailscaleInstalled: Bool
    let tailscaleRunning: Bool
    let tailscaleDnsName: String?
    let tailscaleUrl: String?
    let funnelActive: Bool
    let cloudflaredInstalled: Bool
    let recommendedFunnelCommand: String
}

enum TunnelDetector {
    static func detect(httpPort: UInt16, httpsPort: UInt16) -> RemoteAccessStatus {
        let tsBin = findBinary(["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"])
        let cfBin = findBinary(["/usr/local/bin/cloudflared", "/opt/homebrew/bin/cloudflared"])

        guard let tsBin else {
            return RemoteAccessStatus(
                tailscaleInstalled: false,
                tailscaleRunning: false,
                tailscaleDnsName: nil,
                tailscaleUrl: nil,
                funnelActive: false,
                cloudflaredInstalled: cfBin != nil,
                recommendedFunnelCommand: "tailscale funnel --bg \(httpPort)"
            )
        }

        let statusOut = runQuick(tsBin, ["status", "--json"])
        var dnsName: String?
        var running = false
        if let data = statusOut?.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let state = json["BackendState"] as? String ?? ""
            running = (state == "Running")
            if let selfNode = json["Self"] as? [String: Any],
               let rawDns = selfNode["DNSName"] as? String {
                dnsName = rawDns.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            }
        }

        var funnelActive = false
        if running, let funnelOut = runQuick(tsBin, ["funnel", "status", "--json"]),
           let fData = funnelOut.data(using: .utf8),
           let fObj = try? JSONSerialization.jsonObject(with: fData) as? [String: Any] {
            funnelActive = !(fObj["AllowFunnel"] as? [String: Any] ?? [:]).isEmpty
        }

        let url = dnsName.map { "https://\($0)" }
        let cmdPrefix = (tsBin == "/usr/local/bin/tailscale" || tsBin == "/opt/homebrew/bin/tailscale")
            ? "tailscale"
            : tsBin
        return RemoteAccessStatus(
            tailscaleInstalled: true,
            tailscaleRunning: running,
            tailscaleDnsName: dnsName,
            tailscaleUrl: url,
            funnelActive: funnelActive,
            cloudflaredInstalled: cfBin != nil,
            recommendedFunnelCommand: "\(cmdPrefix) funnel --bg \(httpPort)"
        )
    }

    static func setFunnel(enabled: Bool, httpPort: UInt16) -> (ok: Bool, message: String) {
        guard let tsBin = findBinary(["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale", "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]) else {
            return (false, "Tailscale ist nicht installiert.")
        }
        let args = enabled ? ["funnel", "--bg", "\(httpPort)"] : ["funnel", "--bg", "\(httpPort)", "off"]
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tsBin)
        p.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        do {
            try p.run()
            p.waitUntilExit()
            let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let combined = [out, err].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
            if p.terminationStatus == 0 {
                return (true, combined.isEmpty ? (enabled ? "Funnel aktiv" : "Funnel gestoppt") : combined)
            }
            return (false, combined.isEmpty ? "Tailscale Funnel Fehler (\(p.terminationStatus))" : combined)
        } catch {
            return (false, "Fehler beim Starten von Tailscale: \(error.localizedDescription)")
        }
    }

    private static func findBinary(_ paths: [String]) -> String? {
        paths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func runQuick(_ path: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return nil }
            return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
        } catch {
            return nil
        }
    }
}
