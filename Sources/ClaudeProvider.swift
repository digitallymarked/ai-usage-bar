import Foundation

struct ClaudeProvider: UsageProvider {
    let id = "claude"
    let name = "Claude"
    let usagePageURL = URL(string: "https://claude.ai/settings/usage")!

    static let usageURL = URL(string: ProcessInfo.processInfo.environment["AI_USAGE_BAR_CLAUDE_URL"]
        ?? "https://api.anthropic.com/api/oauth/usage")!

    let planRequired = "Claude Pro, Max or Team"
    let connectNotice: String? = "macOS will ask whether AI Usage Bar may use the “Claude Code-credentials” keychain item. That is your existing Claude login. Click Always Allow so it only asks once."

    var reconnectAction: SetupAction? {
        Shell.find("claude").map { _ in SetupAction(title: "Sign in with Claude Code", kind: .runInTerminal("claude auth login")) }
    }

    func setupStatus() -> SetupStatus {
        if ClaudeCreds.hasLogin() { return .signedIn }
        var actions: [SetupAction] = []
        if Shell.find("claude") != nil {
            actions.append(SetupAction(title: "Sign in with Claude Code", kind: .runInTerminal("claude auth login")))
        } else {
            actions.append(SetupAction(title: "Download the Claude app", kind: .openURL(URL(string: "https://claude.ai/download")!)))
            actions.append(SetupAction(title: "Install Claude Code", kind: .openURL(URL(string: "https://docs.claude.com/en/docs/claude-code/overview")!)))
        }
        return .needsSetup(SetupGuide(
            headline: "No Claude login found on this Mac",
            steps: ["Sign in to Claude Code or the Claude desktop app with your Pro, Max or Team account.",
                    "Come back here and press Check again."],
            actions: actions))
    }

    func fetch() async throws -> UsageSnapshot {
        let token = try ClaudeCreds.accessToken()
        var req = URLRequest(url: Self.usageURL, timeoutInterval: 20)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("ai-usage-bar/1.0", forHTTPHeaderField: "User-Agent")
        let j = try await getJSON(req)

        func block(_ key: String, _ label: String) -> LimitInfo? {
            guard let b = j[key] as? [String: Any],
                  let u = (b["utilization"] as? NSNumber)?.doubleValue else { return nil }
            return LimitInfo(label: label, percent: u, resetsAt: ISO.date(b["resets_at"]))
        }

        var others: [LimitInfo] = []
        if let w = block("seven_day", "Weekly (all models)") { others.append(w) }
        if let limits = j["limits"] as? [[String: Any]] {
            for l in limits where (l["kind"] as? String) == "weekly_scoped" {
                let scope = l["scope"] as? [String: Any]
                let model = ((scope?["model"] as? [String: Any])?["display_name"] as? String) ?? "Scoped"
                if let p = (l["percent"] as? NSNumber)?.doubleValue {
                    others.append(LimitInfo(label: "Weekly · \(model)", percent: p, resetsAt: ISO.date(l["resets_at"])))
                }
            }
        }
        for (k, n) in [("seven_day_opus", "Weekly · Opus"), ("seven_day_sonnet", "Weekly · Sonnet")] {
            if let b = block(k, n), !others.contains(where: { $0.label == n }) { others.append(b) }
        }
        return UsageSnapshot(primary: block("five_hour", "Session (5h)"), others: others, fetchedAt: Date())
    }
}

enum ClaudeCreds {
    static let service = "Claude Code-credentials"
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let tokenURL = URL(string: "https://platform.claude.com/v1/oauth/token")!
    static let fileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/.credentials.json")

    @discardableResult
    static func security(_ args: [String], stdin: String? = nil) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = args
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        let inp = Pipe()
        if stdin != nil { p.standardInput = inp }
        do { try p.run() } catch { return (-1, "") }
        if let s = stdin {
            inp.fileHandleForWriting.write(Data(s.utf8))
            inp.fileHandleForWriting.closeFile()
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }

    static var override: URL? {
        ProcessInfo.processInfo.environment["AI_USAGE_BAR_CLAUDE_CREDS"].map { URL(fileURLWithPath: $0) }
    }

    static func blobs() -> [[String: Any]] {
        func parse(_ d: Data) -> [String: Any]? { try? JSONSerialization.jsonObject(with: d) as? [String: Any] }
        if let o = override { return (try? Data(contentsOf: o)).flatMap(parse).map { [$0] } ?? [] }
        var found: [[String: Any]] = []
        let (code, out) = security(["find-generic-password", "-s", service, "-w"])
        if code == 0, let j = parse(Data(out.trimmingCharacters(in: .whitespacesAndNewlines).utf8)) { found.append(j) }
        if let d = try? Data(contentsOf: fileURL), let j = parse(d) { found.append(j) }
        return found
    }

    static func current() -> (token: String, expiresAt: Date)? {
        var best: (String, Date)?
        for b in blobs() {
            guard let o = b["claudeAiOauth"] as? [String: Any], let t = o["accessToken"] as? String, !t.isEmpty else { continue }
            let exp = Date(timeIntervalSince1970: ((o["expiresAt"] as? NSNumber)?.doubleValue ?? 0) / 1000)
            if best == nil || exp > best!.1 { best = (t, exp) }
        }
        return best
    }

    static func hasLogin() -> Bool { current() != nil }

    static func accessToken() throws -> String {
        guard let c = current() else {
            throw FetchError.notSignedIn("sign in to Claude Code or the Claude desktop app")
        }
        if c.expiresAt.timeIntervalSinceNow > 30 { return c.token }
        throw FetchError.loginExpired("Claude login expired — sign in again")
    }
}
