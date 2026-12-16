/* DESIGN ------------------------------------------------------------------
 * The numbers of Claude come from `claude -p "/usage"`, a local command that
 * must never reach the model, and from the status line snapshots kept by
 * `Store`. I chose to take the account from the Claude Code configuration and
 * never from the credentials, and an answer that shows model turns switches the
 * live check off for a week.
 * ------------------------------------------------------------------------- */

import Foundation

// A missing key and a null key both mean no account
enum ConfigValue {
    case object([String: Any]), absent, unreadable
}

/*
 * `~/.claude.json` grows with the project history and can go past 10 MB, so the
 * whole tree isn't built: a single pass follows strings and nesting, finds the
 * key at the top level and parses only its value. A document that doesn't close
 * is being rewritten, so a key missing from it is unreadable, not absent.
 */
func topLevelValue(_ key: String, in data: Data) -> ConfigValue {
    let needle = Array(key.utf8)
    return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> ConfigValue in
        let b = raw.bindMemory(to: UInt8.self), n = b.count
        func blank(_ c: UInt8) -> Bool { c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 }
        // From an opening quote to just after the closing one, stepping over escaped characters
        func skipString(_ start: Int) -> Int {
            var j = start + 1
            while j < n {
                if b[j] == 0x5C { j += 2; continue }
                if b[j] == 0x22 { return j + 1 }
                j += 1
            }
            return n
        }
        var i = 0, depth = 0
        while i < n, blank(b[i]) { i += 1 }
        // The configuration can only be an object, and anything else is a file being written or replaced
        guard i < n, b[i] == 0x7B else { return .unreadable }
        while i < n {
            let c = b[i]
            if c == 0x22 {
                let end = skipString(i)
                if depth == 1, end - i - 2 == needle.count, (0..<needle.count).allSatisfy({ b[i + 1 + $0] == needle[$0] }) {
                    var j = end
                    while j < n, blank(b[j]) { j += 1 }
                    // Only a string followed by a colon is a key, while the same text as a value isn't
                    if j < n, b[j] == 0x3A {
                        j += 1
                        while j < n, blank(b[j]) { j += 1 }
                        // A null is valid only when the document closes, so a half-written file doesn't look like a sign-out
                        if j + 4 <= n, Array(b[j..<(j + 4)]) == Array("null".utf8) { i = j + 4; continue }
                        guard j < n, b[j] == 0x7B else { return .unreadable }
                        var k = j, d = 0
                        while k < n {
                            if b[k] == 0x22 { k = skipString(k); continue }
                            if b[k] == 0x7B { d += 1 } else if b[k] == 0x7D { d -= 1; if d == 0 { break } }
                            k += 1
                        }
                        guard k < n, let object = (try? JSONSerialization.jsonObject(with: Data(b[j...k]))) as? [String: Any] else { return .unreadable }
                        return .object(object)
                    }
                }
                i = end
                continue
            }
            if c == 0x7B || c == 0x5B { depth += 1 } else if c == 0x7D || c == 0x5D { depth -= 1 }
            i += 1
        }
        return depth == 0 ? .absent : .unreadable
    }
}

// `readable` is false while Claude Code rewrites the file, and that moment mustn't look like a sign-out
func claudeAccount() -> (readable: Bool, id: String?) {
    let fm = FileManager.default
    guard fm.fileExists(atPath: claudeConfig) else { return (true, nil) }
    guard let size = (try? fm.attributesOfItem(atPath: claudeConfig))?[.size] as? NSNumber, size.intValue <= 64_000_000,
          let data = fm.contents(atPath: claudeConfig) else { return (false, nil) }
    switch topLevelValue("oauthAccount", in: data) {
    // An account without the expected identifier is a format change, not a sign-out
    case let .object(account): return (account["accountUuid"] is String, account["accountUuid"] as? String)
    case .absent: return (true, nil)
    case .unreadable: return (false, nil)
    }
}

func fetchClaudeLive(_ tools: Tools, _ done: @escaping (Live) -> Void) {
    // Nothing of the default configuration is read while the one in use is unknown (see `Homes.unclear`)
    guard !tools.homes.unclear.contains(.claude) else { done(.noLimits(account: nil)); return }
    let account = claudeAccount()
    guard account.readable else { done(.failed); return }
    guard let id = account.id else { done(.noLimits(account: nil)); return }
    guard claudeLiveAllowed(), let exe = tools.claude else { done(.accountOnly(id)); return }
    try? FileManager.default.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
    /*
     * `--no-session-persistence` keeps every request out of the `--resume`
     * list, the past sessions you can pick up again. `--bare` would be lighter
     * but doesn't read a sign-in made with the subscription, and
     * `--disable-slash-commands` would turn off `/usage` itself.
     */
    let args = ["-p", "/usage", "--output-format", "json", "--no-session-persistence",
                "--strict-mcp-config", "--setting-sources", "project"]
    // `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` looks like a saving, but it stops `/usage` from fetching the limits, so I left it out
    let run = ToolRun(exe, args, environment: tools.environment, cwd: cacheDir) { data, status in
        done(claudeLive(from: data, status: status, account: id))
    }
    if !run.start(deadline: 30) { done(.accountOnly(id)) }
}

// Whatever goes wrong, the account read from the configuration is still news, and an account switch is noticed even without numbers
func claudeLive(from data: Data, status: Int32?, account: String, at steady: ContinuousClock.Instant = .now) -> Live {
    let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    /*
     * `/usage` is a local command: if an answer, even a failed one, shows model
     * turns (`num_turns`), the requests stop for a week, because every turn
     * uses up the very limits being measured. Only a whole number counts turns,
     * so a true, a false or a fraction shows nothing either way.
     */
    let turns = number(obj?["num_turns"]).flatMap { Int(exactly: $0.doubleValue) }
    if let turns, turns != 0 {
        try? FileManager.default.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
        if !FileManager.default.createFile(atPath: claudeLiveOff, contents: nil) { claudeLiveOffInMemory = Date() }
        return .accountOnly(account)
    }
    let local = turns == 0
    if local { claudeUnsure = ClaudeUnsure() } else { claudeUnsure.note(at: steady) }
    guard status == 0, let obj, obj["is_error"] as? Bool == false, let text = obj["result"] as? String, local else { return .accountOnly(account) }
    // Unrecognized text leaves the numbers as they are, and an expired plan shows itself when its windows end
    guard let limits = parseClaudeUsage(text) else { return .accountOnly(account) }
    return .limits(limits, account: account)
}

// Used only when the switch couldn't be written to disk, so a full or locked disk doesn't turn it into a new attempt at every check
var claudeLiveOffInMemory: Date?

/*
 * A reply cut off at the time limit, or one without a count in `num_turns`,
 * can't show whether `/usage` stayed local, and a request to the model that
 * runs long would end exactly that way. So after two in a row the live check
 * pauses for an hour, each one after that doubles the pause up to the week of
 * a request that reached the model, and a reply that shows the command ran
 * locally starts the count again. The pause is measured with
 * `ContinuousClock`, which doesn't move with the clock of the Mac.
 */
struct ClaudeUnsure {
    var inARow = 0, pause = Duration.zero, until: ContinuousClock.Instant?

    mutating func note(at now: ContinuousClock.Instant) {
        inARow += 1
        guard inARow >= 2 else { return }
        pause = pause == .zero ? .seconds(3600) : min(pause * 2, .seconds(7 * 86400))
        until = now + pause
    }
}
var claudeUnsure = ClaudeUnsure()

// A fixed Claude Code gets the live check back at the cost of at most one attempt a week, and a clock moved back ends the wait
func claudeLiveAllowed(now: Date = Date(), steady: ContinuousClock.Instant = .now) -> Bool {
    if let until = claudeUnsure.until, steady < until { return false }
    if let set = claudeLiveOffInMemory, (0..<7 * 86400).contains(now.timeIntervalSince(set)) { return false }
    guard let set = (try? FileManager.default.attributesOfItem(atPath: claudeLiveOff))?[.modificationDate] as? Date else { return true }
    if (0..<7 * 86400).contains(now.timeIntervalSince(set)) { return false }
    try? FileManager.default.removeItem(atPath: claudeLiveOff)
    return true
}

// Lines like "Current session: 15% used · ... · resets Dec 12 at 4:20pm (Europe/Rome)"
func parseClaudeUsage(_ text: String) -> [String: Any]? {
    var out: [String: Any] = [:]
    for (key, label) in [("session", "Current session"), ("weekly", "Current week \\(all models\\)")] {
        let re = try! NSRegularExpression(pattern: label + #":\s*(\d+(?:\.\d+)?)% used(?:[^\n]*?resets ([^\n(]+?)\s*\(([^)\n]+)\))?"#)
        guard let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let pr = Range(m.range(at: 1), in: text), let pct = Double(text[pr]) else { continue }
        var w: [String: Any] = ["used_percentage": pct]
        if let dr = Range(m.range(at: 2), in: text), let tr = Range(m.range(at: 3), in: text),
           let d = parseReset(String(text[dr]), zone: String(text[tr])) {
            w["resets_at"] = d.timeIntervalSince1970
        }
        if Limit(w) != nil { out[key] = w }
    }
    if out.isEmpty { return nil }
    out["updated"] = now()
    return out
}

// "Dec 16 at 2pm" has no year: at the end of December a January reset falls in the next year
func parseReset(_ s: String, zone: String, now: Date = Date()) -> Date? {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: zone) ?? .current
    f.amSymbol = "am"
    f.pmSymbol = "pm"
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = f.timeZone
    let current = now, year = cal.component(.year, from: current)
    for fmt in ["MMM d 'at' h:mma yyyy", "MMM d 'at' ha yyyy"] {
        f.dateFormat = fmt
        if let d = f.date(from: "\(s) \(year)") {
            return d < current.addingTimeInterval(-86400) ? cal.date(byAdding: .year, value: 1, to: d) : d
        }
    }
    for fmt in ["h:mma", "ha"] {
        f.dateFormat = fmt
        if let t = f.date(from: s) {
            let hm = cal.dateComponents([.hour, .minute], from: t)
            if let d = cal.nextDate(after: current.addingTimeInterval(-60), matching: hm, matchingPolicy: .nextTime) { return d }
        }
    }
    return nil
}
