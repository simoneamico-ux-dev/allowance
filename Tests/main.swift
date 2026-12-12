/* DESIGN ------------------------------------------------------------------
 * Tests for the Allowance logic: parsing /usage, Codex replies, session files,
 * account switches and edits to the Claude Code settings.
 *
 * I chose dependency-free tests compiled together with Allowance.swift: they run
 * in a temporary folder (ALLOWANCE_HOME, set by run.sh), so they never touch real
 * data. Every case comes from a behavior actually observed.
 * ------------------------------------------------------------------------- */

import Foundation

var passed = 0, failed = 0
func check(_ ok: Bool, _ name: String) {
    if ok { passed += 1 } else { failed += 1; print("FAILED: \(name)") }
}

let now = Date().timeIntervalSince1970
let fm = FileManager.default
try? fm.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
try? fm.createDirectory(atPath: home + "/.claude", withIntermediateDirectories: true)

func percent(_ json: [String: Any]?, _ window: String) -> Double? {
    (json?[window] as? [String: Any])?["used_percentage"] as? Double
}

// MARK: - Claude /usage

let usageText = """
You are currently using your subscription to power your Claude Code usage

Current session: 15% used · 2h 50m of 5h · resets Dec 12 at 4:20pm (Europe/Rome)
Current week (all models): 76% used · day 4 of 7 · resets Dec 16 at 2pm (Europe/Rome)
Current week (Fable): 0% used · resets Dec 16 at 2pm (Europe/Rome)
"""
let usage = parseClaudeUsage(usageText)
check(percent(usage, "session") == 15, "session parsed from /usage")
check(percent(usage, "weekly") == 76, "week across all models, not a single model")
check((usage?["session"] as? [String: Any])?["resets_at"] != nil, "session reset time")
check(parseClaudeUsage("Please log in") == nil, "text without limits")
check((parseClaudeUsage("Current session: 0% used")?["session"] as? [String: Any])?["resets_at"] == nil, "session not started, no reset")

var rome = Calendar(identifier: .gregorian)
rome.timeZone = TimeZone(identifier: "Europe/Rome")!
if let d = parseReset("Jan 2 at 10am", zone: "Europe/Rome") {
    let t = d.timeIntervalSince1970
    check(t > now - 86400 && t < now + 367 * 86400, "a reset without a year falls within the next twelve months")
    check(rome.component(.month, from: d) == 1 && rome.component(.hour, from: d) == 10, "reset on January 2 at 10")
} else {
    check(false, "reset with date and hour without minutes")
}
if let d = parseReset("11:05pm", zone: "Europe/Rome") {
    check(d.timeIntervalSince1970 > now - 60 && d.timeIntervalSince1970 < now + 86400, "a reset with only the time falls within a day")
} else {
    check(false, "reset with only the time")
}

// MARK: - Reset phrase

let english = Locale(identifier: "en_US")
check(resetPhrase(until: Date(timeIntervalSince1970: now + 4 * 3600 + 20 * 60 + 30), from: Date(timeIntervalSince1970: now), locale: english) == "resets in 4h 20m", "reset in hours and minutes")
check(resetPhrase(until: Date(timeIntervalSince1970: now + 3 * 86400 + 21 * 3600), from: Date(timeIntervalSince1970: now), locale: english) == "resets in 3d 21h", "reset in days and hours")
check(resetPhrase(until: Date(timeIntervalSince1970: now + 10), from: Date(timeIntervalSince1970: now), locale: english) == "resets in 1m", "a reset under a minute away still reads one minute")

// MARK: - Codex replies

func reply(_ id: Int, _ result: Any) -> [String: Any] { ["id": id, "result": result] }
let chatgpt = reply(2, ["account": ["type": "chatgpt", "email": "user@example.com", "planType": "plus"], "userId": "user-1"])
let windows = reply(3, ["rateLimits": [
    "primary": ["usedPercent": 12, "windowDurationMins": 300, "resetsAt": now + 3600],
    "secondary": ["usedPercent": 40, "windowDurationMins": 10080, "resetsAt": now + 86400],
]])
if case let .limits(d, account) = parseLive(account: chatgpt, limits: windows) {
    check(account == "user-1", "Codex account from the user id")
    check(percent(d, "session") == 12, "5 hour window as session")
    check(percent(d, "weekly") == 40, "7 day window as week")
} else {
    check(false, "Codex limits recognized")
}
if case let .noLimits(a) = parseLive(account: reply(2, ["account": NSNull()]), limits: nil) {
    check(a == nil, "Codex without an account")
} else {
    check(false, "Codex without an account has no limits")
}
if case let .noLimits(a) = parseLive(account: reply(2, ["account": ["type": "apiKey"]]), limits: nil) {
    check(a == nil, "Codex with an API key")
} else {
    check(false, "Codex with an API key has no plan limits")
}
if case .failed = parseLive(account: ["id": 2, "error": ["message": "offline"]], limits: nil) {
    check(true, "Codex error")
} else {
    check(false, "a Codex error is temporary, not a change")
}
if case let .noLimits(a) = parseLive(account: chatgpt, limits: reply(3, ["rateLimits": [String: Any]()])) {
    check(a == "user-1", "account without limits")
} else {
    check(false, "signed in account without limits")
}

// MARK: - Codex session files

let rollout = cacheDir + "/rollout-test.jsonl"
let withTime = #"{"timestamp":"2026-12-01T10:00:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":30.0,"window_minutes":300,"resets_at":1797000000},"secondary":{"used_percent":50.0,"window_minutes":10080,"resets_at":1797500000}}}}"#
let withoutTime = #"{"type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":99.0,"window_minutes":300,"resets_at":1797000000}}}}"#
try! (withTime + "\n" + withoutTime + "\n").write(toFile: rollout, atomically: true, encoding: .utf8)
let fromFile = codexLimits(in: rollout)
check(percent(fromFile, "session") == 30, "an event without a time is ignored")
check(fromFile?["updated"] as? Double == parseDate("2026-12-01T10:00:00.000Z")?.timeIntervalSince1970, "the age of the reading is the event time")

// MARK: - Account switches

func limits(_ s: Double, _ w: Double, updated: Double = now) -> [String: Any] {
    ["session": ["used_percentage": s, "resets_at": now + 3600], "weekly": ["used_percentage": w, "resets_at": now + 86400], "updated": updated]
}
let store = Store()
func saved(_ key: String) -> [String: Any] { readJSON(store.path(key)) ?? [:] }

store.save(limits(80, 50).merging(["account": "A"]) { $1 }, as: "claude")
store.apply(.limits(limits(10, 20), account: "A"), to: "claude")
check(percent(saved("claude"), "session") == 10, "same account: numbers updated")
check(saved("claude")["observed"] != nil, "a live reading is marked as observed now")
store.apply(.failed, to: "claude")
check(percent(saved("claude"), "session") == 10, "temporary error: numbers unchanged")
store.apply(.limits(["session": ["used_percentage": 3.0], "updated": now], account: "B"), to: "claude")
check(saved("claude")["account"] as? String == "B" && percent(saved("claude"), "weekly") == nil, "different account: the old numbers are dropped")
store.apply(.noLimits(account: "B"), to: "claude")
check(store.usage["claude"]?.visible == true, "first confirmation without limits: still visible")
store.apply(.noLimits(account: "B"), to: "claude")
check(store.usage["claude"]?.visible == false, "second confirmation without limits: hidden")
store.apply(.limits(limits(5, 6), account: "B"), to: "claude")
check(store.usage["claude"]?.visible == true, "limits again: shown again")
store.apply(.noLimits(account: nil), to: "claude")
check(store.usage["claude"]?.visible == false, "no account: hidden at once")

store.save(limits(1, 2).merging(["account": "X"]) { $1 }, as: "codex")
store.storeCodex(limits(7, 9, updated: now + 5))
check(percent(saved("codex"), "session") == 7 && saved("codex")["account"] as? String == "X", "newer reading from Codex files, same account")
store.storeCodex(limits(99, 99, updated: now - 3600))
check(percent(saved("codex"), "session") == 7, "an older reading from Codex files is ignored")

// MARK: - Claude Code settings

let script = "/Applications/Allowance.app/Contents/Resources/statusline.sh"
func settings() -> String { (try? String(contentsOfFile: claudeSettings, encoding: .utf8)) ?? "" }
func statusCommand() -> String? { ((readJSON(claudeSettings) ?? [:])["statusLine"] as? [String: Any])?["command"] as? String }
func write(_ text: String) { try! text.write(toFile: claudeSettings, atomically: true, encoding: .utf8) }

try? fm.removeItem(atPath: claudeSettings)
linkStatusLine(script)
check(statusCommand() == script, "missing file: status line added")

let original = "{\n  \"model\": \"opus\",\n  \"theme\": \"dark\"\n}\n"
write(original)
linkStatusLine(script)
check(statusCommand() == script && settings().hasPrefix("{\n  \"model\": \"opus\",\n  \"theme\": \"dark\",\n  \"statusLine\""), "added at the end, the rest untouched")
unlinkStatusLine()
check(settings() == original, "uninstall: the file is back as it was")

let someoneElse = "{\"statusLine\":{\"type\":\"command\",\"command\":\"/opt/altra.sh\"}}"
write(someoneElse)
linkStatusLine(script)
check(settings() == someoneElse, "someone else's status line is left alone")
unlinkStatusLine()
check(settings() == someoneElse, "uninstall leaves someone else's status line alone")

write("{\n  \"statusLine\": {\n    \"type\": \"command\",\n    \"command\": \"~/.local/share/allowance/statusline.sh\"\n  },\n  \"model\": \"opus\"\n}\n")
linkStatusLine(script)
check(statusCommand() == script && (readJSON(claudeSettings)?["model"] as? String) == "opus", "earlier copy: path updated")
unlinkStatusLine()
check(statusCommand() == nil && (readJSON(claudeSettings)?["model"] as? String) == "opus", "uninstall with the status line as the first key")

write("{}")
linkStatusLine(script)
check(statusCommand() == script, "empty file: status line added")

print("\(passed) tests passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
