// Checks how usage.swift reads the agents' answers, then (with "live") reads
// the accounts signed in on this Mac and prints what the board would get.
import Foundation

let installDir = NSTemporaryDirectory()

func expect(_ condition: Bool, _ what: String) {
    if !condition { FileHandle.standardError.write(Data("FAIL: \(what)\n".utf8)); exit(1) }
}
func stamp(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

let now = stamp("2026-11-17T21:00:00Z")          // Nov 17, 1pm in Los Angeles
let sample = """
You are currently using your subscription to power your Claude Code usage

Current session: 12% used · resets 3pm (America/Los_Angeles)
Current week (all models): 38% used · resets Nov 18 at 9am (America/Los_Angeles)
Current week (Fable): 40% used · resets Nov 18 at 9:30am (America/Los_Angeles)
Current week (Sonnet): 0% used

What's contributing to your usage?
  83%  Start fresh when you switch tasks · run /clear
"""
let meters = usageClaudeMeters(sample, now: now)
expect(meters.map { $0["label"] as? String } == ["全部", "Fable", "Sonnet"], "weekly lines only, in order, got \(meters)")
expect(meters.map { $0["used"] as? Int } == [38, 40, 0], "percent used")
expect(meters[0]["resetsAt"] as? String == "2026-11-18T17:00:00Z", "reset with a date, got \(meters[0])")
expect(meters[1]["resetsAt"] as? String == "2026-11-18T17:30:00Z", "reset with minutes, got \(meters[1])")
expect(meters[2]["resetsAt"] == nil && meters[2]["resetText"] == nil, "a line without a reset")
expect(usageResetDate("3pm (America/Los_Angeles)", now: now) == stamp("2026-11-17T23:00:00Z"), "a time alone is today")
expect(usageResetDate("9am (America/Los_Angeles)", now: now) == stamp("2026-11-18T17:00:00Z"), "a time already past is tomorrow")
expect(usageResetDate("Jan 2 at 9am (America/Los_Angeles)", now: stamp("2026-12-30T00:00:00Z")) == stamp("2027-01-02T17:00:00Z"), "a date next year")
expect(usageResetDate("someday soon", now: now) == nil, "unreadable text is no date")
expect((usageClaudeMeters("Current week (all models): 5% used · resets someday soon", now: now).first?["resetText"] as? String) == "someday soon", "unreadable reset is kept as text")

let quiet = usageClaudeMeters("Current session: <1% used · resets 3pm (America/Los_Angeles)\nCurrent week (all models):  0% used", now: now)
expect(quiet.map { $0["label"] as? String } == ["全部"] && quiet[0]["used"] as? Int == 0, "weekly wins over session, got \(quiet)")
let only = usageClaudeMeters("Current session: <1% used · resets 3pm (America/Los_Angeles)", now: now)
expect(only.map { $0["label"] as? String } == ["5小时"] && only[0]["used"] as? Int == 1 && only[0]["resetsAt"] as? String == "2026-11-17T23:00:00Z", "session alone is shown, got \(only)")

let codex = usageCodexMeters(["primary": ["usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1795000000],
                              "secondary": ["usedPercent": 29.4, "windowDurationMins": 10080, "resetsAt": 1795235673]])
expect(codex.map { $0["label"] as? String } == ["每周", "5小时"], "weekly window first, got \(codex)")
expect(codex.map { $0["used"] as? Int } == [29, 12], "codex percent used")
expect(codex[0]["resetsAt"] as? String == "2026-11-21T04:34:33Z", "codex reset, got \(codex[0])")
expect(usageCodexMeters(["primary": NSNull(), "secondary": NSNull()]).isEmpty, "no windows")
print("PASS: Claude and Codex answers read into meters")

if CommandLine.arguments.contains("live") {
    let started = Date()
    for entry in usageCollect() {
        let line = entry["error"] as? String ?? "\(entry["email"] ?? "") [\(entry["plan"] ?? "")] \(entry["meters"] ?? "")"
        print("LIVE \(entry["provider"] ?? ""): \(line)")
    }
    print(String(format: "LIVE round took %.1f s", Date().timeIntervalSince(started)))
}
