// Usage: how much of each coding-agent subscription has been used, for the
// TRMNL board's account rows.
//
// Every five minutes each menu asks the agents signed in on its Mac, with
// their own commands:
//   Claude Code   claude -p /usage          (answers without a model request)
//   Codex         codex app-server          (account/rateLimits/read)
// Both answer from the vendor's servers, so a figure is current whichever
// device used the account. No token is read or sent here: each tool uses its
// own sign-in. The result rides along with the desk reading (desk.swift), so
// the receiver's accounts reach the board the same way its desktops do.
//
// A second account of the same tool on one Mac lives in a directory of its
// own, ~/.claude-<name> or ~/.codex-<name>: sign in once with
//   CLAUDE_CONFIG_DIR=~/.claude-<name> claude        (then /login)
//   CODEX_HOME=~/.codex-<name> codex login
// and it is read from then on.

import Foundation

private let usageInterval: TimeInterval = 300
private let usageHome = NSHomeDirectory()

// MARK: - running a tool

private final class UsageOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    let finished = DispatchSemaphore(value: 0)
    func append(_ chunk: Data) -> String {
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
        return String(decoding: data, as: UTF8.self)
    }
    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Runs a tool and returns what it printed. With `send`, that text goes to its
/// standard input, which then stays open: the tool is stopped once `done`
/// accepts the output (a server that would otherwise wait for more requests).
private func usageRun(_ tool: String, _ arguments: [String], environment: [String: String], send: String? = nil,
                      timeout: TimeInterval, withErrors: Bool = false, done: (@Sendable (String) -> Bool)? = nil) -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.environment = environment
    process.currentDirectoryURL = URL(fileURLWithPath: installDir)
    let output = Pipe(), input = Pipe()
    process.standardOutput = output
    process.standardError = withErrors ? output : FileHandle.nullDevice
    if send == nil { process.standardInput = FileHandle.nullDevice } else { process.standardInput = input }
    let collected = UsageOutput()
    output.fileHandleForReading.readabilityHandler = { handle in
        let chunk = handle.availableData
        if chunk.isEmpty {                       // the tool closed its output: it is finished
            handle.readabilityHandler = nil
            collected.finished.signal()
        } else if let done, done(collected.append(chunk)) {
            collected.finished.signal()
        } else if done == nil {
            _ = collected.append(chunk)
        }
    }
    do { try process.run() } catch { return "" }
    if let send {
        // A tool that died at once must cost an error here, not a SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? input.fileHandleForWriting.write(contentsOf: Data(send.utf8))
    }
    _ = collected.finished.wait(timeout: .now() + timeout)
    output.fileHandleForReading.readabilityHandler = nil
    if process.isRunning { process.terminate() }
    return collected.text
}

private func usageJSON(_ text: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
}

/// Where the tools are, and the PATH they expect (codex installed with npm
/// needs node on it). A menu-bar app starts with a bare PATH, so the user's
/// login shell is asked; the copies inside the desktop apps are the fallback.
private func usageTools() -> (claude: String?, codex: String?, environment: [String: String]) {
    var environment = ProcessInfo.processInfo.environment
    // Stops at the closing mark: something a shell profile left running may hold the output open.
    let answer = usageRun("/bin/zsh", ["-lic", #"print -r -- "@KW@$(whence -p claude)@KW@$(whence -p codex)@KW@$PATH@KW@""#],
                          environment: environment, timeout: 20) { $0.components(separatedBy: "@KW@").count >= 5 }
    let parts = answer.components(separatedBy: "@KW@")
    var claude = "", codex = ""
    if parts.count >= 5 {
        (claude, codex) = (parts[parts.count - 4], parts[parts.count - 3])
        environment["PATH"] = parts[parts.count - 2]
    }
    let files = FileManager.default
    if !files.isExecutableFile(atPath: claude) {
        let root = "\(usageHome)/Library/Application Support/Claude/claude-code"
        let versions = ((try? files.contentsOfDirectory(atPath: root)) ?? []).sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        claude = versions.lazy.flatMap { version in
            ((try? files.contentsOfDirectory(atPath: "\(root)/\(version)")) ?? []).map { "\(root)/\(version)/\($0)/claude.app/Contents/MacOS/claude" }
        }.first { files.isExecutableFile(atPath: $0) } ?? ""
    }
    if !files.isExecutableFile(atPath: codex) { codex = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex" }
    return (files.isExecutableFile(atPath: claude) ? claude : nil, files.isExecutableFile(atPath: codex) ? codex : nil, environment)
}

/// The tool's own directory when `marker` is in it, then every sibling
/// "<prefix>-<name>" that has one too: one sign-in each.
private func usageDirectories(_ prefix: String, marker: (String) -> String) -> [String] {
    let files = FileManager.default
    let others = ((try? files.contentsOfDirectory(atPath: usageHome)) ?? []).filter { $0.hasPrefix(prefix + "-") }.sorted()
    return ([prefix] + others).map { "\(usageHome)/\($0)" }.filter { files.fileExists(atPath: marker($0)) }
}

private func usageStamp(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

// MARK: - Claude Code

/// "Nov 18 at 9am (America/Los_Angeles)" as a moment. The text has no year,
/// and no day when the reset is today: the next time it comes round is meant.
func usageResetDate(_ text: String, now: Date = Date()) -> Date? {
    var zone = TimeZone.current
    var body = text.trimmingCharacters(in: .whitespaces)
    if let range = body.range(of: #"\s*\(([^)]+)\)$"#, options: .regularExpression) {
        if let named = TimeZone(identifier: body[range].trimmingCharacters(in: CharacterSet(charactersIn: " ()"))) { zone = named }
        body = String(body[..<range.lowerBound])
    }
    body = body.replacingOccurrences(of: #"\s*am$"#, with: "AM", options: [.regularExpression, .caseInsensitive])
        .replacingOccurrences(of: #"\s*pm$"#, with: "PM", options: [.regularExpression, .caseInsensitive])
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = zone
    formatter.defaultDate = calendar.startOfDay(for: now)
    for format in ["MMM d 'at' h:mma", "MMM d 'at' ha", "MMM d, h:mma", "MMM d, ha", "h:mma", "ha"] {
        formatter.dateFormat = format
        guard let date = formatter.date(from: body) else { continue }
        if !format.hasPrefix("MMM") { return date > now ? date : calendar.date(byAdding: .day, value: 1, to: date) }
        return date > now.addingTimeInterval(-86_400) ? date : calendar.date(byAdding: .year, value: 1, to: date)
    }
    return nil
}

/// The limit lines of /usage as meters:
///   Current session: 12% used · resets 3pm (America/Los_Angeles)
///   Current week (all models): 38% used · resets Nov 18 at 9am (America/Los_Angeles)
///   Current week (Fable): 40% used · resets Nov 18 at 9am (America/Los_Angeles)
/// The weekly ones are what the board shows; an account that has only the
/// session line gets that one.
func usageClaudeMeters(_ text: String, now: Date = Date()) -> [[String: Any]] {
    guard let pattern = try? NSRegularExpression(pattern: #"^Current (session|week)(?: \(([^)]*)\))?:\s*<?\s*(\d+(?:\.\d+)?)\s*% used(?:.*?resets (.+))?$"#) else { return [] }
    var weekly: [[String: Any]] = [], session: [[String: Any]] = []
    for line in text.components(separatedBy: .newlines) {
        let line = line.trimmingCharacters(in: .whitespaces)
        guard let match = pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { continue }
        let part = { (index: Int) -> String in Range(match.range(at: index), in: line).map { String(line[$0]) } ?? "" }
        let scope = part(2)
        let label = part(1) == "session" ? "5小时" : scope.isEmpty || scope.lowercased() == "all models" ? "全部" : String(scope.prefix(12))
        var meter: [String: Any] = ["label": label, "used": Int((Double(part(3)) ?? 0).rounded())]
        if let date = usageResetDate(part(4), now: now) { meter["resetsAt"] = usageStamp(date) }
        else if !part(4).isEmpty { meter["resetText"] = String(part(4).prefix(40)) }
        if part(1) == "session" { session.append(meter) } else { weekly.append(meter) }
    }
    return weekly.isEmpty ? session : weekly
}

private func usageClaude(_ tool: String, directory: String, environment: [String: String]) -> [String: Any]? {
    var environment = environment
    let standard = directory == "\(usageHome)/.claude"
    if !standard { environment["CLAUDE_CONFIG_DIR"] = directory }
    let status = usageJSON(usageRun(tool, ["auth", "status"], environment: environment, timeout: 20))
    guard status["loggedIn"] as? Bool == true, let email = status["email"] as? String, !email.isEmpty else {
        return standard ? ["provider": "claude", "error": "Claude Code 没有登录"] : nil
    }
    // Nothing may start for this (hooks, MCP servers, plugins) and nothing is saved as a session. --safe-mode says
    // so in one word; a Claude Code too old to know it gets the older switches.
    let base = ["-p", "/usage", "--output-format", "json", "--no-session-persistence"]
    var said = ""
    for quiet in [["--safe-mode"], ["--strict-mcp-config", "--settings", #"{"disableAllHooks":true}"#]] {
        let answer = usageJSON(usageRun(tool, base + quiet, environment: environment, timeout: 40))
        let meters = usageClaudeMeters(answer["result"] as? String ?? "")
        if !meters.isEmpty {
            return ["provider": "claude", "email": email, "plan": status["planTier"] as? String ?? status["subscriptionType"] as? String ?? "",
                    "meters": meters, "readAt": usageStamp(Date())]
        }
        // Why not, as far as the tool says: its answer if it gave one, else what it printed (errors included).
        said = answer["result"] as? String ?? ""
        if said.isEmpty { said = usageRun(tool, base + quiet, environment: environment, timeout: 40, withErrors: true) }
        if !said.contains("unknown option") { break }
    }
    // The opening line of /usage says nothing; what follows it is what could not be read.
    let lines = said.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty && !$0.hasPrefix("You are currently using") }
    // An answer with the breakdown but no limit lines: Claude Code itself got no limits for this sign-in. How it
    // is signed in, and its version, are what tell why.
    var reason = lines.isEmpty ? "没有输出" : lines.prefix(4).joined(separator: " / ")
    if said.contains("What's contributing") {
        let version = usageRun(tool, ["--version"], environment: environment, timeout: 20).split(separator: " ").first.map(String.init) ?? "?"
        let facts = ["authMethod", "subscriptionType", "planTier"].map { status[$0] as? String ?? "-" } + ["v\(version)"]
        reason = "回答里没有额度行 [\(facts.joined(separator: ", "))]"
    }
    return ["provider": "claude", "error": String("Claude 用量读不出来（\(email)）：\(reason)".prefix(200))]
}

// MARK: - Codex

/// The answers of a codex app-server, by request id.
private func usageCodexAnswers(_ text: String) -> [Int: [String: Any]] {
    var answers: [Int: [String: Any]] = [:]
    for line in text.split(separator: "\n") {
        let message = usageJSON(String(line))
        if let id = message["id"] as? Int { answers[id] = message }
    }
    return answers
}

/// Rate-limit windows as meters, the longest (weekly) first.
func usageCodexMeters(_ limits: [String: Any]) -> [[String: Any]] {
    let minutes = { (window: [String: Any]) in (window["windowDurationMins"] as? NSNumber)?.intValue ?? 0 }
    return ["primary", "secondary"].compactMap { limits[$0] as? [String: Any] }
        .sorted { minutes($0) > minutes($1) }
        .compactMap { window -> [String: Any]? in
            guard let used = (window["usedPercent"] as? NSNumber)?.doubleValue else { return nil }
            let minutes = minutes(window)
            var meter: [String: Any] = ["label": minutes == 10_080 ? "每周" : minutes >= 1440 ? "\(minutes / 1440)天" : minutes >= 60 ? "\(minutes / 60)小时" : "用量",
                                        "used": Int(used.rounded())]
            if let reset = (window["resetsAt"] as? NSNumber)?.doubleValue { meter["resetsAt"] = usageStamp(Date(timeIntervalSince1970: reset)) }
            return meter
        }
}

private func usageCodex(_ tool: String, directory: String, environment: [String: String]) -> [String: Any]? {
    var environment = environment
    let standard = directory == "\(usageHome)/.codex"
    if !standard { environment["CODEX_HOME"] = directory }
    let requests = [
        #"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"kobe-workstation","title":"Kobe Workstation","version":"1"}}}"#,
        #"{"method":"initialized","params":{}}"#,
        #"{"id":2,"method":"account/read","params":{"refreshToken":false}}"#,
        #"{"id":3,"method":"account/rateLimits/read"}"#,
    ].joined(separator: "\n") + "\n"
    let answers = usageCodexAnswers(usageRun(tool, ["app-server"], environment: environment, send: requests, timeout: 30) { text in
        let got = usageCodexAnswers(text)
        return got[2] != nil && got[3] != nil
    })
    let account = (answers[2]?["result"] as? [String: Any])?["account"] as? [String: Any]
    guard let email = account?["email"] as? String, !email.isEmpty else {
        // Signed in with an API key (no plan limits) or not at all: only the main sign-in is worth a word.
        return standard && account == nil ? ["provider": "chatgpt", "error": "Codex 没有登录"] : nil
    }
    let meters = usageCodexMeters((answers[3]?["result"] as? [String: Any])?["rateLimits"] as? [String: Any] ?? [:])
    guard !meters.isEmpty else { return ["provider": "chatgpt", "error": "Codex 用量读不出来（\(email)）"] }
    return ["provider": "chatgpt", "email": email, "plan": account?["planType"] as? String ?? "", "meters": meters, "readAt": usageStamp(Date())]
}

// MARK: - the round

/// One round over every sign-in on this Mac. Takes a few seconds; never on the main thread.
func usageCollect() -> [[String: Any]] {
    let tools = usageTools()
    var entries: [[String: Any]] = []
    let claudes = usageDirectories(".claude") { $0.hasSuffix("/.claude") ? "\(usageHome)/.claude.json" : "\($0)/.claude.json" }
    if let claude = tools.claude {
        entries += claudes.compactMap { usageClaude(claude, directory: $0, environment: tools.environment) }
    } else if !claudes.isEmpty {
        entries.append(["provider": "claude", "error": "找不到 claude 命令"])
    }
    let codexes = usageDirectories(".codex") { "\($0)/auth.json" }
    if let codex = tools.codex {
        entries += codexes.compactMap { usageCodex(codex, directory: $0, environment: tools.environment) }
    } else if !codexes.isEmpty {
        entries.append(["provider": "chatgpt", "error": "找不到 codex 命令"])
    }
    return entries
}

private let usageLock = NSLock()
nonisolated(unsafe) private var usageLatest: [[String: Any]]?
nonisolated(unsafe) private var usageTimer: DispatchSourceTimer?

/// What the last round read; nil until the first one is done.
func usageReading() -> [[String: Any]]? {
    usageLock.lock()
    defer { usageLock.unlock() }
    return usageLatest
}

/// Reads now and then every five minutes, on a queue of its own.
func usageStart() {
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "kobe-workstation.usage", qos: .utility))
    timer.schedule(deadline: .now() + 2, repeating: usageInterval, leeway: .seconds(5))
    timer.setEventHandler {
        let entries = usageCollect()
        usageLock.lock()
        usageLatest = entries
        usageLock.unlock()
    }
    timer.resume()
    usageTimer = timer
}
