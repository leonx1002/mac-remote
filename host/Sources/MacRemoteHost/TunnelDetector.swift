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
        return RemoteAccessStatus(
            tailscaleInstalled: true,
            tailscaleRunning: running,
            tailscaleDnsName: dnsName,
            tailscaleUrl: url,
            funnelActive: funnelActive,
            cloudflaredInstalled: cfBin != nil,
            recommendedFunnelCommand: "tailscale funnel --bg \(httpPort)"
        )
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
