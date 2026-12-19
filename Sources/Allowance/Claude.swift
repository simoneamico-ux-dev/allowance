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

// What the configuration says of the account. `unreadable` is the moment Claude Code rewrites the file, which mustn't
// look like a sign-out, and `changed` an account without the identifier I know, which is a format change.
enum ClaudeAccount: Equatable { case signedIn(String), missing, changed, unreadable }

func claudeAccount() -> ClaudeAccount {
    let fm = FileManager.default
    guard fm.fileExists(atPath: claudeConfig) else { return .missing }
    guard let size = (try? fm.attributesOfItem(atPath: claudeConfig))?[.size] as? NSNumber, size.intValue <= 64_000_000,
          let data = fm.contents(atPath: claudeConfig) else { return .unreadable }
    switch topLevelValue("oauthAccount", in: data) {
    case let .object(account): return (account["accountUuid"] as? String).map(ClaudeAccount.signedIn) ?? .changed
    // A null account reads as no account at all
    case .absent: return .missing
    case .unreadable: return .unreadable
    }
}

/*
 * A later Claude Code may keep the account somewhere else, so without one in
 * the configuration a Claude not known to be signed out (`mayBeSignedIn`: the
 * configuration in use left numbers) is asked for its numbers anyway, if its
 * record names the account they'd stay under (`stored`), so they don't look
 * like a switch. A reply without limits, local or from the model, is a
 * sign-out. An unclear reply, or none because the live check is paused,
 * hides Claude only at the second in a row, so a signed-out Claude Code isn't
 * asked again and again, and these replies leave the pauses of the live check
 * as they are, or a pause would fall on the next sign-in. One known to be
 * signed out starts no process. An account in a format I don't know is asked
 * at every check whatever the record says, since it shows a sign-in, so its
 * replies can pause the live check, and without limits it's only a doubt.
 */
func fetchClaudeLive(_ tools: Tools, mayBeSignedIn: Bool, stored: String?, _ done: @escaping (Live) -> Void) {
    // Nothing of the default configuration is read while the one in use is unknown (see `Homes.unclear`)
    guard !tools.homes.unclear.contains(.claude) else { done(.noLimits(account: nil)); return }
    let account = claudeAccount()
    if account == .unreadable { done(.failed); return }
    if account == .missing && (!mayBeSignedIn || stored == nil) { done(.noLimits(account: nil)); return }
    let unasked: Live
    switch account {
    // Without a request an account is still news
    case let .signedIn(id): unasked = .accountOnly(id)
    case .missing: unasked = .noLimits(account: stored)
    default: unasked = .failed
    }
    guard claudeLiveAllowed(), let exe = tools.claude else { done(unasked); return }
    makeCacheDir()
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
        if case let .signedIn(id) = account {
            done(claudeLive(from: data, status: status, account: id))
        } else {
            done(claudeLive(claudeAnswer(from: data, status: status, pausing: account != .missing), without: account, stored: stored))
        }
    }
    if !run.start(deadline: 30, patience: renewalPatience) { done(unasked) }
}

// Whatever goes wrong, the account read from the configuration is still news, and an account switch is noticed even
// without numbers. Wording I don't know leaves the numbers as they are, and an expired plan shows when its windows end.
func claudeLive(from data: Data, status: Int32?, account: String, at steady: ContinuousClock.Instant = .now) -> Live {
    guard case let .limits(limits) = claudeAnswer(from: data, status: status, at: steady) else { return .accountOnly(account) }
    return .limits(limits, account: account)
}

/*
 * Without an account I can read, limits stay under the account of the record.
 * Only a missing account can be a sign-out, seen at once in a reply without
 * limits, local or from the model, and at the second unclear one in a row. Old
 * bars show a sign-in, so they're only a failed check.
 */
func claudeLive(_ answer: ClaudeAnswer, without account: ClaudeAccount, stored: String?) -> Live {
    switch answer {
    case let .limits(limits): return .limits(limits, account: stored)
    case .stale: return .failed
    case .withoutLimits, .reachedModel: return account == .missing ? .noLimits(account: nil) : .failed
    case .inconclusive: return account == .missing ? .noLimits(account: stored) : .failed
    }
}

// What a reply to `/usage` shows: the limits, old bars it couldn't refresh, a local reply without limits, a reply that
// reached the model, or nothing either way.
enum ClaudeAnswer { case limits([String: Any]), stale, withoutLimits, reachedModel, inconclusive }

// With `pausing` off, for a Claude Code that may be signed out, no reply touches the pauses: its record already stops the asking
func claudeAnswer(from data: Data, status: Int32?, pausing: Bool = true, at steady: ContinuousClock.Instant = .now) -> ClaudeAnswer {
    let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    /*
     * `/usage` is a local command: if an answer, even a failed one, shows model
     * turns (`num_turns`), the requests stop for a week, because every turn
     * uses up the very limits being measured. Only a whole number counts turns,
     * so a true, a false or a fraction shows nothing either way.
     */
    let turns = number(obj?["num_turns"]).flatMap { Int(exactly: $0.doubleValue) }
    if let turns, turns != 0 {
        if pausing {
            makeCacheDir()
            if !FileManager.default.createFile(atPath: claudeLiveOff, contents: nil) { claudeLiveOffInMemory = Date() }
        }
        return .reachedModel
    }
    let local = turns == 0
    if pausing {
        if local { claudeUnsure = ClaudeUnsure() } else { claudeUnsure.note(at: steady) }
    }
    // A reply cut off at the time limit, or one that doesn't show it stayed local, says nothing either way
    guard local, status != nil else { return .inconclusive }
    guard status == 0, let obj, obj["is_error"] as? Bool == false, let text = obj["result"] as? String else { return .withoutLimits }
    // While the limits can't be fetched, as when the provider limits these requests, `/usage` shows the last bars it had
    if refreshFailed(text) { return .stale }
    guard let limits = parseClaudeUsage(text) else { return .withoutLimits }
    return .limits(limits)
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

// Lines like "Current session: 15% used · ... · resets Dec 12 at 4:20pm (Europe/Rome)". The limit messages of Claude
// Code already call the session "5-hour limit", so a later `/usage` may name its line that way too.
func parseClaudeUsage(_ text: String) -> [String: Any]? {
    var out: [String: Any] = [:]
    for (key, label) in [("session", "(?:Current session|5-hour limit)"), ("weekly", "Current week \\(all models\\)")] {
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
    if out["session"] == nil, out["weekly"] != nil, !namesSession(text), !incomplete(text) { out["session"] = NSNull() }
    out["updated"] = now()
    return out
}

/*
 * Every plan with the 5-hour window shows its line, even at 0% before the
 * session starts, so a reply with the week and without it comes from a plan
 * that has no such window. A line whose label, the text before its colon,
 * still speaks of the session or of five hours may be that window under a new
 * name or in a new shape, and a reply with incomplete data may have left it
 * out: in both cases nothing is said of the window, so its row stays instead
 * of disappearing. Only the label counts, because the rest of a line can hold
 * a time like "5h".
 */
func namesSession(_ text: String) -> Bool {
    text.split(whereSeparator: \.isNewline).contains { line in
        guard let colon = line.firstIndex(of: ":") else { return false }
        return line[..<colon].range(of: #"(?i)session|\bfive\b|\b5\s*-?\s*h(?:ours?|rs?)?\b"#, options: .regularExpression) != nil
    }
}

// The notes of `/usage` on numbers it couldn't refresh or complete, matched with any apostrophe and hyphen
func incomplete(_ text: String) -> Bool {
    refreshFailed(text) || text.range(of: #"(?i)partial usage data|breakdown unavailable"#, options: .regularExpression) != nil
}

// Bars that Claude Code couldn't refresh, which it shows from its last reading
func refreshFailed(_ text: String) -> Bool {
    text.range(of: #"(?i)last.known usage|couldn.t refresh"#, options: .regularExpression) != nil
}

// "Dec 16 at 2pm" has no year, so it takes the year that puts it nearest to now: at the end of December a January
// reset falls in the next year, and on New Year's Day a December one in the year before.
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
        let dates = [year - 1, year, year + 1].compactMap { f.date(from: "\(s) \($0)") }
        if let d = dates.min(by: { abs($0.timeIntervalSince(current)) < abs($1.timeIntervalSince(current)) }) { return d }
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
