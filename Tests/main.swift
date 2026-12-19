/* DESIGN ------------------------------------------------------------------
 * These are the tests of the logic of Allowance, namely the parsing of
 * `/usage`, the answers of Codex, the session files, the per-session snapshots,
 * the account switches, the changes to the Claude Code settings, the
 * configurations moved with `CLAUDE_CONFIG_DIR` or `CODEX_HOME`, what the item
 * in the menu bar shows, the updates and the window of the release image.
 *
 * I chose tests with no dependencies, compiled together with the sources of the
 * app. They create a new temporary home (`ALLOWANCE_HOME`, set by run.sh), so a
 * symbolic link left in a folder already used can't lead them to real files.
 * The tests come in groups, and each group runs in a process of its own with a
 * home of its own, so no group can lean on what another left behind.
 * ------------------------------------------------------------------------- */

import Foundation
import AppKit

// One line at a time, so a crash doesn't take away the failures printed before it
setvbuf(stdout, nil, _IOLBF, 0)

// Two modes of this binary for the update tests that need another process: report its own session, or wait and end
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--report-session" {
    try? "\(getsid(0)) \(getpid())".write(toFile: CommandLine.arguments[2], atomically: true, encoding: .utf8)
    exit(0)
}
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--linger", let seconds = Double(CommandLine.arguments[2]) {
    Thread.sleep(forTimeInterval: seconds)
    exit(0)
}

// The groups in the order run.sh runs them, each in a process of its own
let groups: KeyValuePairs<String, () -> Void> = [
    "usage": usageGroup, "numbers": numbersGroup, "view": viewGroup, "account": accountGroup, "finding": findingGroup,
    "running": runningGroup, "codex": codexGroup, "logs": logsGroup, "snapshots": snapshotsGroup, "settings": settingsGroup,
    "moved": movedGroup, "checks": checksGroup, "updates": updatesGroup, "downloads": downloadsGroup, "schedule": scheduleGroup,
    "window": windowGroup,
]
if CommandLine.arguments.dropFirst().elementsEqual(["--list"]) {
    for (name, _) in groups { print(name) }
    exit(0)
}
guard CommandLine.arguments.count == 2, let group = groups.first(where: { $0.key == CommandLine.arguments[1] }) else {
    print("Name one group to run: " + groups.map { $0.key }.joined(separator: ", "))
    exit(64)
}

// Symbolic links and spellings with "/." are resolved first, so only a real temporary folder passes. Resolving drops
// "/private" from a path that exists, so both spellings of /tmp are valid.
func resolved(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().standardized.path }
func allowedHome(_ path: String) -> Bool {
    let testHome = resolved(path)
    let temporary = [resolved(NSTemporaryDirectory()), "/private/tmp", "/tmp", "/private/var/folders"]
    return testHome != resolved(NSHomeDirectoryForUser(NSUserName()) ?? "/")
        && temporary.contains(where: { testHome.hasPrefix($0 + "/") })
}
guard let testHome = ProcessInfo.processInfo.environment["ALLOWANCE_HOME"], allowedHome(testHome),
      mkdir(home, 0o700) == 0 else {
    print("Refusing to run: set ALLOWANCE_HOME to a new, empty temporary folder, as Tests/run.sh does")
    exit(2)
}

var passed = 0, failed = 0
// A failure names the line of its check, so it can be found without running the suite again
func check(_ ok: Bool, _ name: String, line: UInt = #line) {
    if ok { passed += 1 } else { failed += 1; print("FAILED line \(line): \(name)") }
}
// One value against the one expected: a failure prints both
func expect<T: Equatable>(_ actual: T, _ expected: T, _ name: String, line: UInt = #line) {
    check(actual == expected, actual == expected ? name : "\(name): expected \(expected), got \(actual)", line: line)
}
// Seconds on a clock that a change of the system time can't move, for the time limits measured here
func uptime() -> Double { ProcessInfo.processInfo.systemUptime }
// Runs the run loop until a condition holds; when time runs out it fails out loud, naming what it waited for
@discardableResult
func waitFor(_ what: String, within seconds: Double = 10, line: UInt = #line, until done: () -> Bool) -> Bool {
    let started = uptime()
    while !done() {
        guard uptime() - started < seconds else {
            check(false, "timed out after \(Int(seconds)) seconds waiting for \(what)", line: line)
            return false
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    return true
}

let t0 = now()
let fm = FileManager.default
try? fm.createDirectory(atPath: claudeSessionsDir, withIntermediateDirectories: true)
try? fm.createDirectory(atPath: home + "/.claude", withIntermediateDirectories: true)
try? fm.createDirectory(atPath: codexDir, withIntermediateDirectories: true)
check(!allowedHome("/private/tmp-other/missing-\(UUID())") && !allowedHome("/tmp-other/missing-\(UUID())") && allowedHome(home),
      "even a nonexistent home needs a real temporary parent")
// A preferences store given by path lives in that file: inside the new test home each run has its own and leaves nothing behind
let prefsDomain = home + "/preferences"
prefs = UserDefaults(suiteName: prefsDomain)!
prefs.set(true, forKey: "probe")
CFPreferencesAppSynchronize(prefsDomain as CFString)
check(fm.fileExists(atPath: prefsDomain + ".plist"), "the test preferences are kept inside the test home")
prefs.removeObject(forKey: "probe")

func percent(_ json: [String: Any]?, _ window: String) -> Double? {
    (json?[window] as? [String: Any])?["used_percentage"] as? Double
}
func writeJSON(_ object: Any, to path: String) {
    try! JSONSerialization.data(withJSONObject: object).write(to: URL(fileURLWithPath: path))
}
func windows(_ s: Double, _ w: Double) -> [String: Any] {
    ["session": ["used_percentage": s, "resets_at": t0 + 3600], "weekly": ["used_percentage": w, "resets_at": t0 + 86400]]
}
// Stops what a test app may leave running: its timers, its watch on the files, and a reading of the logs
// still under way, which would otherwise draw and save its doubts in the middle of a later scenario.
@MainActor func tearDown(_ app: AppDelegate) {
    app.resetTimer?.invalidate()
    app.stopWatching()
    app.generation += 1
    app.work.sync {}
    drainMain()
}

// MARK: - Claude /usage

func usageGroup() {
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
    let notStarted = parseClaudeUsage("Current session: 0% used")
    check(percent(notStarted, "session") == 0 && (notStarted?["session"] as? [String: Any])?["resets_at"] == nil, "session not started, no reset")

    // A plan without the 5-hour window, as a verified Ultra one, shows the week and no session line
    let weekLine = "Current week (all models): 42% used · day 4 of 7 · resets Dec 16 at 2pm (Europe/Rome)"
    let weekAlone = parseClaudeUsage(weekLine + "\nCurrent week (Fable): 0% used · resets Dec 16 at 2pm (Europe/Rome)")
    check(weekAlone?["session"] is NSNull && percent(weekAlone, "weekly") == 42,
          "a reply with the week and no session line comes from a plan without the 5-hour window")
    check(!(usage?["session"] is NSNull) && !(notStarted?["session"] is NSNull), "a reply with the session line, even at 0%, comes from a plan with it")
    let renamed = parseClaudeUsage("5-hour limit: 10% used · resets Dec 12 at 4:20pm (Europe/Rome)\n" + weekLine)
    check(percent(renamed, "session") == 10 && (renamed?["session"] as? [String: Any])?["resets_at"] != nil,
          "a session line named as in the limit messages, \"5-hour limit\", is still the session")
    for label in ["Session", "Current 5h window", "Five-hour window", "5 hour limit", "Current 5-hours", "Rolling session (5 hours)"] {
        let other = parseClaudeUsage("\(label): 10% used\n" + weekLine)
        check(other?["session"] == nil && percent(other, "weekly") == 42,
              "a percentage whose label speaks of the session or of five hours (\(label)) leaves that window unknown, never absent")
    }
    for line in ["Current session: not started", "Current session: 2h 50m left · 15% used"] {
        let shaped = parseClaudeUsage(line + "\n" + weekLine)
        check(shaped?["session"] == nil && percent(shaped, "weekly") == 42,
              "a session line in a shape not known yet (\(line)) leaves that window unknown, never absent")
    }
    let crlf = parseClaudeUsage(weekLine + "\r\nCurrent session: not started")
    check(crlf?["session"] == nil && percent(crlf, "weekly") == 42, "the label of every line counts, even in a reply whose lines end in \\r\\n")
    let lateInWeek = parseClaudeUsage("Current week (all models): 98% used · resets in 5h 10m\nCurrent week (Fable): 0% used · resets in 5h 10m")
    check(lateInWeek?["session"] is NSNull, "a time like 5h after the label of the week doesn't keep the week from standing alone")
    for note in ["Partial usage data", "Per-model breakdown unavailable", "Showing last-known usage", "Couldn’t refresh usage data"] {
        let noted = parseClaudeUsage(note + "\n" + weekLine)
        check(noted?["session"] == nil && percent(noted, "weekly") == 42, "a reply with the note \"\(note)\" never says the plan lacks the 5-hour window")
    }

    var rome = Calendar(identifier: .gregorian)
    rome.timeZone = TimeZone(identifier: "Europe/Rome")!
    func inRome(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0, year: Int = 2026) -> Date {
        rome.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }
    func resetSeen(_ text: String, at now: Date) -> Date? { parseReset(text, zone: "Europe/Rome", now: now) }
    let midJune = inRome(6, 15, 12)
    expect(resetSeen("Jun 16 at 4:20pm", at: midJune), inRome(6, 16, 16, 20), "a reset without a year still ahead stays in this year")
    expect(resetSeen("Jan 2 at 10am", at: midJune), inRome(1, 2, 10),
           "far from now, a reset without a year is taken as already ended rather than months ahead")
    expect(resetSeen("Dec 31 at 11pm", at: inRome(1, 1, 0, 30, year: 2027)), inRome(12, 31, 23),
           "on New Year's Day a reset of the evening before belongs to the year before")
    expect(resetSeen("Mar 8 at 3pm", at: inRome(3, 10, 12)), inRome(3, 8, 15),
           "a reset two days ago stays in its year instead of moving to the next")
    expect(resetSeen("Jan 2 at 10am", at: inRome(12, 31, 20)), inRome(1, 2, 10, year: 2027), "on the last day of the year a reset in January is next year's")
    expect(resetSeen("11:05pm", at: midJune), inRome(6, 15, 23, 5), "a reset with only the time is later the same day")
    expect(resetSeen("9am", at: midJune), inRome(6, 16, 9), "a reset with only a time already past is the next day")

    func claudeReply(_ fields: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["type": "result", "result": usageText, "is_error": false, "num_turns": 0].merging(fields) { $1 })
    }
    if case let .limits(d, account) = claudeLive(from: claudeReply([:]), status: 0, account: "A") {
        check(account == "A" && percent(d, "session") == 15, "a clean /usage reply gives the limits")
    } else {
        check(false, "a clean /usage reply gives the limits")
    }
    if case .accountOnly("A") = claudeLive(from: claudeReply(["is_error": true]), status: 0, account: "A") { check(true, "") } else { check(false, "an error reply gives the account without numbers") }
    if case .accountOnly("A") = claudeLive(from: claudeReply(["num_turns": NSNull()]), status: 0, account: "A") { check(true, "") } else { check(false, "a reply without num_turns is not trusted") }
    if case .accountOnly("A") = claudeLive(from: claudeReply(["num_turns": false]), status: 0, account: "A") { check(true, "") } else { check(false, "nor one whose num_turns is true or false, which counts no turns") }
    if case .accountOnly("A") = claudeLive(from: claudeReply(["num_turns": 0.5]), status: 0, account: "A") { check(true, "") } else { check(false, "nor one with a fraction of a turn") }
    claudeUnsure = ClaudeUnsure()
    if case .accountOnly("A") = claudeLive(from: claudeReply([:]), status: 1, account: "A") { check(true, "") } else { check(false, "a non-zero exit gives the account without numbers") }
    if case .accountOnly("A") = claudeLive(from: claudeReply(["result": "Something new"]), status: 0, account: "A") { check(true, "") } else { check(false, "unknown wording keeps the numbers, it does not hide the service") }
    check(parseClaudeUsage("Current session: 5000% used") == nil, "an absurd percentage from /usage is never saved")
    // Without an account to follow, what a reply shows decides whether Claude leaves
    if case .withoutLimits = claudeAnswer(from: claudeReply(["is_error": true]), status: 1) { check(true, "") } else {
        check(false, "a reply that stayed local with an error ended without limits")
    }
    if case .withoutLimits = claudeAnswer(from: claudeReply(["result": "Something new"]), status: 0) { check(true, "") } else {
        check(false, "and so did one with wording I don't know")
    }
    if case .inconclusive = claudeAnswer(from: claudeReply([:]), status: nil) { check(true, "") } else {
        check(false, "a reply cut off at the time limit shows nothing either way")
    }
    if case .limits = claudeAnswer(from: claudeReply([:]), status: 0) { check(true, "") } else {
        check(false, "a clean reply shows the limits")
    }
    // Bars that Claude Code couldn't refresh are its last numbers, which only look new
    for note in ["Showing last-known usage", "Showing last known usage", "Couldn’t refresh usage data", "Couldn't refresh usage data"] {
        let old = claudeReply(["result": note + "\n" + usageText])
        if case .stale = claudeAnswer(from: old, status: 0) { check(true, "") } else { check(false, "a reply with the note \"\(note)\" brings old bars") }
        if case .accountOnly("A") = claudeLive(from: old, status: 0, account: "A") { check(true, "") } else {
            check(false, "for a known account, old bars leave the numbers unconfirmed (\(note))")
        }
    }
    if case .limits = claudeAnswer(from: claudeReply(["result": "Partial usage data\n" + usageText]), status: 0) { check(true, "") } else {
        check(false, "a note on partial data doesn't make fresh bars old")
    }
    if case .failed = claudeLive(.stale, without: .missing, stored: "S") { check(true, "") } else {
        check(false, "no account and old bars is only a failed check, never a sign-out")
    }
    let someLimits = parseClaudeUsage(usageText) ?? [:]
    if case let .limits(_, account) = claudeLive(.limits(someLimits), without: .missing, stored: "S") {
        check(account == "S", "limits with no account in the configuration stay under the account of the record, so they aren't a switch")
    } else {
        check(false, "limits with no account in the configuration are kept")
    }
    if case .noLimits(nil) = claudeLive(.withoutLimits, without: .missing, stored: "S") { check(true, "") } else {
        check(false, "no account and a reply without limits is a sign-out")
    }
    if case .failed = claudeLive(.withoutLimits, without: .changed, stored: "S") { check(true, "") } else {
        check(false, "an account in a format I don't know and a reply without limits is only a doubt")
    }
    if case .noLimits("S") = claudeLive(.inconclusive, without: .missing, stored: "S") { check(true, "") } else {
        check(false, "no account and a reply that shows nothing either way hides Claude only at the second in a row")
    }
    if case .failed = claudeLive(.inconclusive, without: .changed, stored: "S") { check(true, "") } else {
        check(false, "an account in a format I don't know and a reply that shows nothing either way is only a doubt")
    }
    if case .noLimits(nil) = claudeLive(.reachedModel, without: .missing, stored: "S") { check(true, "") } else {
        check(false, "no account and a reply that reached the model is a sign-out, so no model request is repeated")
    }
    if case .failed = claudeLive(.reachedModel, without: .changed, stored: "S") { check(true, "") } else {
        check(false, "an account in a format I don't know and a reply that reached the model is only a doubt")
    }
    if case .accountOnly("A") = claudeLive(from: claudeReply(["num_turns": 2, "is_error": true]), status: 1, account: "A") {
        check(fm.fileExists(atPath: claudeLiveOff), "model turns in a failed reply still turn the live check off")
    } else {
        check(false, "a failed reply with model turns is rejected")
    }
    try? fm.removeItem(atPath: claudeLiveOff)
    if case .accountOnly("A") = claudeLive(from: claudeReply(["num_turns": 1]), status: 0, account: "A") {
        check(fm.fileExists(atPath: claudeLiveOff), "a reply that went through the model turns the live check off")
    } else {
        check(false, "a reply that went through the model is rejected")
    }
    if case .reachedModel = claudeAnswer(from: claudeReply(["num_turns": 1]), status: 0) { check(true, "") } else {
        check(false, "a reply that went through the model is told apart from one that shows nothing either way")
    }
    check(!claudeLiveAllowed(), "a switch just set keeps the live check off")
    let switchSet = Date(timeIntervalSince1970: now().rounded(.down)), aWeek: TimeInterval = 7 * 86400
    try! fm.setAttributes([.modificationDate: switchSet], ofItemAtPath: claudeLiveOff)
    check(!claudeLiveAllowed(now: switchSet.addingTimeInterval(aWeek - 60)), "the switch keeps the live check off until the week is over")
    check(claudeLiveAllowed(now: switchSet.addingTimeInterval(aWeek)) && !fm.fileExists(atPath: claudeLiveOff), "after a week the live check gets one more try")
    check(claudeLiveAllowed(), "without the switch the live check runs")
    fm.createFile(atPath: claudeLiveOff, contents: nil)
    try! fm.setAttributes([.modificationDate: Date().addingTimeInterval(3600)], ofItemAtPath: claudeLiveOff)
    check(claudeLiveAllowed(), "a switch dated in the future, after the clock moved back, does not wait longer")
    try? fm.removeItem(atPath: claudeLiveOff)
    // Without `pausing`, as for a Claude Code that may be signed out, a reply leaves the pauses as they are
    for (permissions, place) in [(0o755, ""), (0o500, ", nor in memory when the switch can't be written")] {
        try! fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: cacheDir)
        if case .reachedModel = claudeAnswer(from: claudeReply(["num_turns": 1]), status: 0, pausing: false) {
            check(!fm.fileExists(atPath: claudeLiveOff) && claudeLiveOffInMemory == nil && claudeLiveAllowed(),
                  "without pausing, a reply that reached the model turns nothing off" + place)
        } else {
            check(false, "without pausing, a reply that reached the model is still told apart")
        }
    }
    _ = claudeLive(from: claudeReply(["num_turns": 1]), status: 0, account: "A")
    check(!fm.fileExists(atPath: claudeLiveOff) && !claudeLiveAllowed(), "a switch that cannot be written to disk still holds in memory")
    let heldSince = claudeLiveOffInMemory ?? Date()
    check(!claudeLiveAllowed(now: heldSince.addingTimeInterval(aWeek - 60)), "kept in memory, the switch holds until the week is over")
    check(claudeLiveAllowed(now: heldSince.addingTimeInterval(aWeek)), "kept in memory, the switch lets go once the week is over")
    try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cacheDir)
    claudeLiveOffInMemory = nil

    // Replies that can't show whether `/usage` stayed local, as a request to the model cut off at the time limit would be
    claudeUnsure = ClaudeUnsure()
    claudeUnsure.inARow = 1
    _ = claudeAnswer(from: Data(#"{"type":"resu"#.utf8), status: nil, pausing: false)
    check(claudeUnsure.inARow == 1 && claudeUnsure.until == nil,
          "without pausing, an unclear reply adds nothing to the count of unclear ones")
    _ = claudeAnswer(from: claudeReply([:]), status: 0, pausing: false)
    check(claudeUnsure.inARow == 1, "nor does a reply that stayed local start it again, since a signed-out Claude Code shows nothing of it")
    claudeUnsure = ClaudeUnsure()
    let start = ContinuousClock.now, hour = Duration.seconds(3600), week = Duration.seconds(7 * 86400), minute = Duration.seconds(60)
    func unsure(at instant: ContinuousClock.Instant) { _ = claudeLive(from: Data(#"{"type":"resu"#.utf8), status: nil, account: "A", at: instant) }
    unsure(at: start)
    check(claudeLiveAllowed(steady: start), "one reply cut off at the time limit doesn't pause the live check, since the network may be to blame")
    unsure(at: start)
    check(!claudeLiveAllowed(steady: start + hour - minute), "a second one in a row pauses the live check")
    check(claudeLiveAllowed(steady: start + hour), "for an hour, and no longer")
    _ = claudeLive(from: claudeReply(["num_turns": NSNull()]), status: 0, account: "A", at: start + hour)
    check(!claudeLiveAllowed(steady: start + hour * 3 - minute) && claudeLiveAllowed(steady: start + hour * 3),
          "each one after that doubles the pause, a reply without num_turns included")
    for _ in 0..<10 { unsure(at: start) }
    check(!claudeLiveAllowed(steady: start + week - minute) && claudeLiveAllowed(steady: start + week), "the pause grows up to a week, and no longer")
    _ = claudeLive(from: claudeReply([:]), status: 0, account: "A", at: start + week)
    unsure(at: start + week)
    check(claudeLiveAllowed(steady: start + week), "a reply that shows the command ran locally starts the count again")
    unsure(at: start + week)
    check(!claudeLiveAllowed(steady: start + week + hour - minute) && claudeLiveAllowed(steady: start + week + hour),
          "and the pause again from an hour")
    claudeUnsure = ClaudeUnsure()
}

// MARK: - Numbers and words

let bothExpired = Usage(["session": ["used_percentage": 50, "resets_at": t0 - 10], "weekly": ["used_percentage": 30, "resets_at": t0 - 10]])
func numbersGroup() {
    let english = Locale(identifier: "en_US")
    let start = Date(timeIntervalSince1970: t0)
    func resetIn(_ seconds: TimeInterval) -> String { resetPhrase(until: start.addingTimeInterval(seconds), from: start, locale: english) }
    let hoursAndMinutes = resetIn(4 * 3600 + 20 * 60)
    check(resetIn(4 * 3600 + 20 * 60 + 30) == hoursAndMinutes && hoursAndMinutes != resetIn(4 * 3600), "a reset reads hours and minutes, without the seconds")
    check(resetIn(3 * 86400 + 21 * 3600) != resetIn(3 * 86400) && resetIn(3 * 86400 + 21 * 3600) == resetIn(3 * 86400 + 21 * 3600 + 5 * 60),
          "a reset days away reads days and hours, without the minutes")
    expect(resetIn(10), resetIn(60), "a reset under a minute away still reads one minute")
    check(Limit(["used_percentage": true, "resets_at": t0 + 3600]) == nil && Limit(["used_percentage": 1, "resets_at": t0 + 3600]) != nil,
          "a true or false is never read as a percentage")
    check(Limit(["used_percentage": 1e30]) == nil, "an absurd percentage is rejected instead of crashing")
    check(Limit(["used_percentage": -5]) == nil, "a negative percentage is rejected")
    check(Limit(["used_percentage": 42, "resets_at": t0 + 1000 * 86400])?.resets == nil, "a reset years away is ignored")
    check(fillWidth(16, track: 20) == 3.2 && fillWidth(40, track: 20) == 8 && fillWidth(72, track: 20) == 14.4, "the bar fill is proportional to the percentage")
    let sliver = fillWidth(0.5, track: 20)
    check(fillWidth(0, track: 20) == 0 && sliver >= 1 && sliver < 4 && fillWidth(250, track: 20) == 20,
          "an empty bar stays empty, a tiny value stays visible but small, overflow is capped")
    let almost = Limit(["used_percentage": 89.6, "resets_at": t0 + 3600]), below = Limit(["used_percentage": 89.4, "resets_at": t0 + 3600])
    let claudeColor = Service.claude.color
    check(pct(almost) == "90%" && fillColor(almost, service: claudeColor) == claudeColor && fillColor(below, service: claudeColor) == .labelColor,
          "a bar takes its service color from the rounded 90%, so the color matches the digits")
    func alpha(of color: NSColor, in name: NSAppearance.Name) -> CGFloat {
        var alpha: CGFloat = 0
        NSAppearance(named: name)!.performAsCurrentDrawingAppearance { alpha = color.usingColorSpace(.sRGB)!.alphaComponent }
        return alpha
    }
    let darkTrack = alpha(of: trackColor, in: .darkAqua), lightTrack = alpha(of: trackColor, in: .aqua)
    check(lightTrack > 0 && darkTrack > lightTrack && darkTrack < 1, "the empty part is translucent, and stronger on a dark bar than on a light one")
    let sample: [String: Any] = ["session": ["used_percentage": 27], "weekly": ["used_percentage": 72], "updated": t0]
    let currentItem = barImage([Reading(service: .claude, usage: Usage(sample))])
    let staleItem = barImage([Reading(service: .claude, usage: Usage(sample), current: false)])
    let otherStale = barImage([Reading(service: .claude, usage: reading(80, 5, updated: t0), current: false)])
    check(staleItem.tiffRepresentation == otherStale.tiffRepresentation && staleItem.tiffRepresentation != currentItem.tiffRepresentation,
          "a reading that is not current shows the same dashes whatever its numbers, in place of bars and numbers")
    // An opaque grey, as macOS makes secondary text in the menu bar, vanished on a middle grey bar. There the dash must
    // move the grey by at least 40 of 255 levels, lighter under a dark appearance and darker under a light one.
    func dashShift(in name: NSAppearance.Name) -> Int {
        let image = barImage([Reading(service: .claude, usage: Usage(sample), current: false)])
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(image.size.width) * 2, pixelsHigh: Int(image.size.height) * 2,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(deviceRed: 124 / 255, green: 124 / 255, blue: 124 / 255, alpha: 1).setFill()
        NSRect(origin: .zero, size: image.size).fill()
        NSAppearance(named: name)!.performAsCurrentDrawingAppearance { image.draw(in: NSRect(origin: .zero, size: image.size)) }
        NSGraphicsContext.restoreGraphicsState()
        // The dash ends the image, so its middle is measured from the right edge, away from the mark
        let shifts = ((rep.pixelsWide - 12)..<(rep.pixelsWide - 2)).flatMap { x in
            (0..<rep.pixelsHigh).map { y in Int((rep.colorAt(x: x, y: y)!.redComponent * 255).rounded()) - 124 }
        }
        return shifts.max { abs($0) < abs($1) }!
    }
    let darkBars: [NSAppearance.Name] = [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua, .accessibilityHighContrastVibrantDark]
    let lightBars: [NSAppearance.Name] = [.aqua, .vibrantLight, .accessibilityHighContrastAqua, .accessibilityHighContrastVibrantLight]
    check(darkBars.allSatisfy { dashShift(in: $0) >= 40 } && lightBars.allSatisfy { dashShift(in: $0) <= -40 },
          "on a middle grey bar the dash stands out under every appearance, lighter on a dark menu bar and darker on a light one")
    let delegateMethods = [#selector(NSMenuDelegate.menuNeedsUpdate(_:)), #selector(NSMenuDelegate.menuWillOpen(_:)),
                           #selector(NSMenuDelegate.menuDidClose(_:)),
                           #selector(NSApplicationDelegate.applicationShouldHandleReopen(_:hasVisibleWindows:))]
    check(delegateMethods.allSatisfy { AppDelegate.instancesRespond(to: $0) }, "the delegate methods in every file still reach AppKit")
    let failedTwice = Checks(failures: 2)
    check(failedTwice.current(reading: nil, age: 120, offline: true) && !Checks().current(reading: nil, age: 120.5, offline: true),
          "two minutes exactly is still current, a moment more is not")
    let oneExpired = Usage(["session": ["used_percentage": 50, "resets_at": t0 - 10], "weekly": ["used_percentage": 30, "resets_at": t0 + 86400]])
    check(oneExpired.visible(at: Date()) && pct(oneExpired.session) == "0%" && pct(oneExpired.weekly) == "30%",
          "an expired window reads 0% while the other keeps its value")
    check(!bothExpired.visible(at: Date()), "with every window expired the service hides")
    // A session that hadn't started has no reset, and here the week has already reset
    let unstarted = Usage(["session": ["used_percentage": 0], "weekly": ["used_percentage": 30, "resets_at": t0 - 10], "updated": t0 - 5 * 3600])
    check(unstarted.visible(at: at.addingTimeInterval(-1)) && !unstarted.visible(at: at),
          "a session that hadn't started counts until five hours have passed since the reading, and no longer")
    let unstartedWeek = Usage(["weekly": ["used_percentage": 0], "updated": t0 - 7 * 86400])
    check(unstartedWeek.visible(at: at.addingTimeInterval(-1)) && !unstartedWeek.visible(at: at),
          "a week that hadn't started counts until seven days have passed since the reading, and no longer")
    let liveStore = Store()
    try? fm.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
    writeJSON(["session": ["used_percentage": 0], "updated": t0 - 5 * 3600 + 60, "observed": t0 - 5 * 3600 + 60], to: liveStore.path(.claude))
    liveStore.reloadClaude()
    check(liveStore.usage[.claude]?.visible(at: at) == true && liveStore.usage[.claude]?.visible(at: at.addingTimeInterval(60)) == false,
          "a Claude session that hadn't started counts for five hours from the answer that reported it")
    try? fm.removeItem(atPath: liveStore.path(.claude))
    let weekMissing = Usage(["session": ["used_percentage": 0, "resets_at": t0 + 3600]])
    check(weekMissing.visible(at: Date()) && pct(weekMissing.session) == "0%" && pct(weekMissing.weekly) == "–", "a zero reads 0%, a missing window reads as a dash")
    check(Checks().current(reading: nil, age: 3600, offline: false) && Checks().current(reading: nil, age: .infinity, offline: false),
          "an old reading stays until a check fails or cannot run: a Mac left idle shows no dashes")
    check(!Checks().current(reading: nil, age: 400, offline: true) && !failedTwice.current(reading: nil, age: 400, offline: false),
          "old, and two checks in a row failed or the network is gone: it turns to dashes")
    check(duration(14 * 60 + 20, locale: english) == duration(14 * 60, locale: english)
          && duration(3 * 3600 + 5 * 60, locale: english) != duration(3 * 3600, locale: english),
          "the age of a reading leaves out the seconds and keeps the minutes after the hours")
}

// MARK: - What the user sees

func reading(_ s: Double, _ w: Double, updated: Double = t0 - 60) -> Usage {
    Usage(["session": ["used_percentage": s, "resets_at": t0 + 3600], "weekly": ["used_percentage": w, "resets_at": t0 + 86400], "updated": updated])
}
func kind(_ state: ItemState) -> String {
    switch state {
    case .hidden: return "hidden"
    case let .neutral(k): return "\(k)"
    case let .services(list): return list.map { $0.service.rawValue + ($0.current ? "" : "-") }.joined(separator: ",")
    }
}
func bar(_ list: Reading...) -> ItemState { .services(list) }
// What the bar shows of one service, built the way the app records its last drawing: current numbers, or dashes
func showing(_ service: Service, _ session: Double, _ weekly: Double) -> String {
    barSignature(bar(Reading(service: service, usage: reading(session, weekly))))
}
func dashed(_ service: Service) -> String { barSignature(bar(Reading(service: service, usage: reading(0, 0), current: false))) }
let at = Date(timeIntervalSince1970: t0)
// A moment given in seconds from `at`
func moment(_ s: Double) -> Date { at.addingTimeInterval(s) }
// A wake-up shortly after a boundary, so the reading it redraws has already turned stale
func justPast(_ seconds: Double?, _ boundary: Double) -> Bool { seconds.map { $0 > boundary && $0 < boundary + 5 } ?? false }

func viewGroup() {
    let both = readings([.codex: reading(3, 10), .claude: reading(27, 72)]) { $0 == .claude }
    check(kind(.services(both)) == "claude,codex-", "the bar lists Claude then Codex, each with its own freshness")
    check(readings([.claude: bothExpired, .codex: reading(3, 10)]) { _ in true }.map(\.service) == [.codex],
          "a service whose windows all expired leaves the bar")
    check(kind(itemState(both, offline: true, checking: true, neutralShown: true)) == "claude,codex-", "numbers to show come before any ring")
    check(kind(itemState([], offline: false, checking: true, neutralShown: false)) == "checking", "with no numbers yet the rings say a check is running")
    check(kind(itemState([], offline: true, checking: true, neutralShown: true)) == "offline", "offline, the rings name the network first")
    check(kind(itemState([], offline: false, checking: false, neutralShown: true)) == "noData", "after the checks, the rings say there is no data")
    check(kind(itemState([], offline: true, checking: false, neutralShown: false)) == "hidden" &&
          kind(itemState([], offline: false, checking: false, neutralShown: false)) == "hidden", "once the neutral minute is over the item hides")

    let claudeNow = Reading(service: .claude, usage: reading(27, 72))
    check(barSignature(bar(claudeNow)) == barSignature(bar(Reading(service: .claude, usage: reading(27.3, 71.8)))),
          "the bar is not redrawn while the rounded numbers stay the same")
    check(barSignature(bar(Reading(service: .claude, usage: reading(0, 72)))) != barSignature(bar(Reading(service: .claude, usage: reading(0.3, 72)))),
          "a bar going from empty to a hair is redrawn though both read 0%")
    let claudeStale = Reading(service: .claude, usage: reading(27, 72), current: false)
    check(barSignature(bar(claudeStale)) == barSignature(bar(Reading(service: .claude, usage: reading(50, 90), current: false))) &&
          barSignature(bar(claudeStale)) != barSignature(bar(claudeNow)), "dashes ignore the numbers behind them, and differ from bars")
    check(barSignature(.neutral(.checking)) == barSignature(.neutral(.noData)) && barSignature(.neutral(.checking)) != barSignature(.hidden),
          "the rings are one picture whatever they say, and hiding is a change of its own")

    // True when every part appears in the text, in this order
    func inOrder(_ text: String, _ parts: [String]) -> Bool {
        var rest = Substring(text)
        for part in parts {
            guard let found = rest.range(of: part) else { return false }
            rest = rest[found.upperBound...]
        }
        return true
    }
    check(inOrder(spoken(bar(claudeNow)), [Service.claude.name, "27%", "72%"]), "VoiceOver reads both limits of a current reading, the 5-hour one first")
    let codexStale = Reading(service: .codex, usage: reading(3, 10, updated: t0 - 860), current: false)
    check(staleness(codexStale.usage, now: at).contains(duration(860)), "the age of a stale reading counts from its last update")
    let mixed = spoken(bar(claudeNow, codexStale), now: at)
    check(inOrder(mixed, [Service.claude.name, "27%", "72%", Service.codex.name, duration(860)])
          && !mixed.contains("3%") && !mixed.contains("10%"), "VoiceOver says a stale reading is not available, and since when, without its old numbers")

    // A plan without the 5-hour window shows its week alone, while a session merely missing keeps its place with a dash
    let weekAlone = Reading(service: .claude, usage: Usage(["session": NSNull(), "weekly": ["used_percentage": 72, "resets_at": t0 + 86400], "updated": t0 - 60]))
    let sessionUnknown = Reading(service: .claude, usage: Usage(["weekly": ["used_percentage": 72, "resets_at": t0 + 86400], "updated": t0 - 60]))
    expect(spoken(bar(weekAlone)), "\(Service.claude.name): \(L("Weekly")) 72%", "VoiceOver reads only the week of a plan without the 5-hour window")
    check(spoken(bar(sessionUnknown)).contains(L("5-hour limit")), "and still names a session that is merely missing")
    check(barSignature(bar(weekAlone)) != barSignature(bar(sessionUnknown)), "the bar is redrawn when the plan loses or gains the 5-hour window")
    let dashedAlone = Reading(service: .claude, usage: weekAlone.usage, current: false)
    let dashedPair = Reading(service: .claude, usage: sessionUnknown.usage, current: false)
    check(barSignature(bar(dashedAlone)) != barSignature(bar(dashedPair)), "and so is a bar of dashes, which has one for each window")
    // The rows of ink right of the mark, from the top, in points
    func inkRows(_ image: NSImage) -> (top: CGFloat, bottom: CGFloat) {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(image.size.width) * 2, pixelsHigh: Int(image.size.height) * 2,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance { image.draw(in: NSRect(origin: .zero, size: image.size)) }
        NSGraphicsContext.restoreGraphicsState()
        let inked = (0..<rep.pixelsHigh).filter { y in (36..<rep.pixelsWide).contains { (rep.colorAt(x: $0, y: y)?.alphaComponent ?? 0) > 0.2 } }
        return (CGFloat(inked.first ?? 0) / 2, CGFloat((inked.last ?? 0) + 1) / 2)
    }
    let alone = inkRows(barImage([weekAlone])), pair = inkRows(barImage([sessionUnknown]))
    check(abs((alone.top + alone.bottom) / 2 - 11) < 1 && alone.bottom - alone.top < (pair.bottom - pair.top) * 0.7,
          "the week alone is one row, centered on the mark, where a session merely missing keeps two")
    let aloneDash = inkRows(barImage([dashedAlone])), pairDash = inkRows(barImage([dashedPair]))
    check(abs((aloneDash.top + aloneDash.bottom) / 2 - 11) < 1 && aloneDash.bottom - aloneDash.top < (pairDash.bottom - pairDash.top) * 0.7,
          "and when its numbers can't be confirmed, its single dash sits on the mark too")
    // Countdowns and ages under 100 days, from their parts, in every language and in both sizes of the menu's digits
    let languages = ["de", "en", "es-419", "es", "fr", "hi", "id", "it", "ja", "ko", "pt-BR"]
    check(languages.allSatisfy { id in
        let locale = Locale(identifier: id), formatter = durationFormatter(locale: locale)
        var spans: [String] = []
        for d in [0, 1, 2, 9, 10, 99] { for h in [0, 1, 2, 9, 10, 23] { for m in [0, 1, 2, 9, 10, 59] {
            spans.append(formatter.string(from: DateComponents(day: d, hour: h, minute: m)) ?? "")
        } } }
        return longestDurations(locale: locale).count == 3 && [11, 13].allSatisfy { size in
            let digits = NSFont.monospacedDigitSystemFont(ofSize: CGFloat(size), weight: .regular)
            let room = longestDurations(locale: locale).map { str($0, digits).size().width }.max()!
            return spans.allSatisfy { str($0, digits).size().width <= room }
        }
    }, "the menu reserves room for the widest countdowns and ages under 100 days, in every language")
    check(duration(99 * 86_400 + 82_800) == durationFormatter().string(from: DateComponents(day: 99, hour: 23)),
          "a span of 99 days and 23 hours reads as such, with no hour added or taken by daylight saving time")
    let ringWords = [Neutral.checking, .offline, .noData].map { spoken(.neutral($0)) }
    check(Set(ringWords).count == 3 && !ringWords.contains("") && spoken(.hidden) == "", "each ring state has its own words, a hidden item says nothing")

    let soon = [Service.claude: Usage(["session": ["used_percentage": 10, "resets_at": t0 + 600], "weekly": ["used_percentage": 10, "resets_at": t0 - 10],
                                       "updated": t0 - 40])]
    func wake(_ usage: [Service: Usage], neutral: Double = -1, checking: Double? = nil, watched: [Service] = [], dashed: [Service] = []) -> Double? {
        nextRender(after: at, usage: usage, neutralUntil: at.addingTimeInterval(neutral),
                   checkingUntil: checking.map { at.addingTimeInterval($0) }, watched: watched, dashed: dashed)
            .map { ($0.timeIntervalSince(at) * 100).rounded() / 100 }
    }
    check(wake(soon) == 600, "the item wakes at the next reset, an expired one ignored")
    check(justPast(wake(soon, watched: [.claude]), 80) && wake(soon, watched: [.codex]) == 600,
          "a reading turning stale wakes the item only while its service is watched")
    check(wake(soon, neutral: 60, checking: 30, watched: [.claude]) == 30 && wake(soon, neutral: 60) == 60,
          "the end of the start or of the neutral minute wakes the item when it comes first")
    check(wake([.claude: bothExpired], neutral: -5, checking: -1, watched: [.claude]) == nil, "nothing in the past wakes the item")
    check(wake([.claude: Usage(["session": ["used_percentage": 0], "updated": t0 - 5 * 3600 + 900])]) == 900,
          "the item wakes when a window that hadn't started reaches its length")
    let longStale = [Service.codex: Usage(["session": ["used_percentage": 3, "resets_at": t0 + 7200], "updated": t0 - 200])]
    check(wake(longStale, dashed: [.codex]) == 40 && wake(longStale) == 7200,
          "a reading shown as dashes wakes the item at the next minute of its age, so VoiceOver hears it grow")
    check(justPast(wake([.codex: reading(1, 2, updated: t0 - 120)], watched: [.codex]), 0),
          "at exactly two minutes a current reading still has a wake-up for dashes")
    check(wake([.codex: reading(1, 2, updated: t0 + 100)], dashed: [.codex]) == 160,
          "after a rollback past the observation VoiceOver still wakes when its age starts advancing")

    // The checks of a service, second by second, starting from numbers taken at `at`
    var c = Checks()
    check(c.due(age: 30, at: moment(30)), "a service never checked is asked at once")
    c.start(at: moment(-1))
    c.finish(settled: true, reading: moment(0), age: 0, at: moment(0))
    check(!c.due(age: 59, at: moment(59)) && c.due(age: 60, at: moment(60)), "a service is asked again when its numbers turn a minute old")
    var files = Checks()
    files.start(at: moment(-400))
    files.finish(settled: true, reading: moment(-400), age: 0, at: moment(-399))
    check(!files.due(age: 50, at: moment(50)) && files.due(age: 60, at: moment(60)),
          "numbers from the files are checked when they turn a minute old, however long ago the last check answered")
    check(!c.due(age: 30, at: moment(598)) && c.due(age: 30, at: moment(599)),
          "fresh numbers from the files skip the check, but every ten minutes it runs anyway, for an account switch")
    c.start(at: moment(60))
    c.finish(settled: false, reading: moment(0), age: 61.5, at: moment(61.5))
    check(c.current(reading: moment(0), age: 61.5, offline: false) && c.current(reading: moment(0), age: 121, offline: false),
          "one failed check on fresh numbers shows no dashes, even once they pass two minutes")
    check(!c.due(age: 121, at: moment(121)) && c.due(age: 121.5, at: moment(121.5)), "a minute after the answer of a first failed check it is asked again")
    c.start(at: moment(121.5))
    c.finish(settled: false, reading: moment(0), age: 123, at: moment(123))
    check(!c.current(reading: moment(0), age: 123, offline: false), "the second failure in a row turns numbers over two minutes old to dashes")
    check(!c.due(age: 182, at: moment(182)) && c.due(age: 183, at: moment(183)),
          "after a second failure the checks stay at one a minute, so a lasting breakage never adds requests")
    c.start(at: moment(183))
    c.finish(settled: true, reading: moment(184), age: 0, at: moment(184))
    check(c.current(reading: moment(184), age: 0, offline: false) && c.failures == 0, "new numbers end the dashes and the count")

    var n = Checks()
    n.start(at: moment(-1))
    n.finish(settled: true, reading: moment(0), age: 0, at: moment(0))
    check(n.current(reading: moment(0), age: 120, offline: true) && !n.current(reading: moment(0), age: 121, offline: true),
          "offline, numbers turn to dashes once past two minutes")
    n.doubt(moment(0))
    check(!n.current(reading: moment(0), age: 400, offline: false), "the network coming back is not enough: the dashes wait for new numbers")
    check(n.current(reading: moment(401.5), age: 0, offline: false), "the first new numbers end the dashes")
    var stillFailing = n
    stillFailing.start(at: moment(400))
    stillFailing.finish(settled: false, reading: moment(0), age: 401.5, at: moment(401.5))
    check(!stillFailing.current(reading: moment(0), age: 401.5, offline: false), "back online with a failed check, the dashes stay")

    var w = Checks()
    w.start(at: moment(-3601))
    w.finish(settled: true, reading: moment(-3600), age: 0, at: moment(-3600))
    check(w.current(reading: moment(-3600), age: 3600, offline: false) && w.due(age: 3600, at: moment(0)),
          "a Mac left idle keeps its last numbers, and checks them as soon as it is used again")
    w.start(at: moment(0))
    w.finish(settled: false, reading: moment(-3600), age: 3601.5, at: moment(1.5))
    check(!w.current(reading: moment(-3600), age: 3601.5, offline: false) && w.failures == 1,
          "a failed check on numbers over two minutes old shows dashes at once")
    var exact = Checks(), past = Checks()
    exact.finish(settled: false, reading: at, age: 120, at: moment(120))
    past.finish(settled: false, reading: at, age: 120.1, at: moment(120.1))
    check(exact.current(reading: at, age: 121, offline: false) && !past.current(reading: at, age: 121, offline: false),
          "the first failure gets a grace period at exactly two minutes and none a moment later")
    // Answers that brought the session alone, to checks started at 100 seconds, while the week still comes from `at`
    var partial = Checks(), recent = Checks(), twice = Checks(failures: 2)
    partial.start(at: moment(100))
    recent.start(at: moment(100))
    twice.start(at: moment(100))
    partial.finish(settled: true, reading: at, age: 120.1, at: moment(120.1))
    recent.finish(settled: true, reading: at, age: 120, at: moment(120))
    twice.finish(settled: true, reading: at, age: 110, at: moment(110))
    check(!partial.current(reading: at, age: 120.1, offline: false) && recent.current(reading: at, age: 120, offline: false),
          "a check that brings only some numbers leaves the others unconfirmed once past two minutes, and not before")
    check(partial.current(reading: moment(120.1), age: 0, offline: false), "the numbers that check brought stay current")
    check(!twice.current(reading: at, age: 121, offline: false),
          "after two failures, a check that brings only some numbers still fails for the others, which get dashes at two minutes")
    var moved = Checks()
    moved.start(at: moment(100))
    moved.clockChanged(at: moment(105))
    moved.finish(settled: true, reading: at, age: 121, at: moment(121))
    check(!moved.current(reading: at, age: 121, offline: false), "an answer whose start a clock change erased can't show it renewed an old week")

    var ahead = Checks()
    ahead.start(at: moment(3600))
    check(ahead.due(age: 0, at: moment(0)), "a check dated in the future, after the clock moved back, does not stop the next ones")
    ahead.start(at: moment(0))
    ahead.finish(settled: false, reading: at, age: 30, at: moment(30))
    check(ahead.due(age: 150, at: moment(15)), "even a clock correction within the last check makes the next one due")
    ahead.doubt(moment(-200))
    ahead.clockChanged()
    check(ahead.started == nil && ahead.answered == nil && !ahead.current(reading: moment(-200), age: 170, offline: false),
          "a clock correction clears the check times without restoring a doubted reading")
    ahead.clockChanged(at: moment(-300))
    ahead.doubt(moment(-200))
    check(!ahead.current(reading: moment(-200), age: -100, offline: false)
          && !ahead.current(reading: moment(-310), age: 10, offline: false)
          && ahead.current(reading: moment(-299), age: 0, offline: false),
          "a rollback past a doubted reading lets a new observation on the corrected clock recover")
    ahead.clockChanged(at: moment(-310))
    check(!ahead.current(reading: moment(-200), age: -110, offline: false), "a second clock correction still remembers the original reading")
    var missingTime = Checks()
    var impossible = Checks()
    impossible.finish(settled: false, reading: moment(301), age: .infinity, at: at)
    check(impossible.doubted == nil && impossible.current(reading: moment(1), age: 0, offline: false),
          "a failure cannot set the doubt threshold beyond the accepted clock skew")
    missingTime.finish(settled: false, reading: nil, age: .infinity, at: at)
    check(!missingTime.current(reading: nil, age: .infinity, offline: false) && missingTime.current(reading: at, age: 0, offline: false),
          "an undated reading is old on the first failure and a dated reading can replace it")
    var early = Checks()
    early.start(at: moment(20))
    early.finish(settled: false, reading: at, age: 22, at: moment(22))
    check(!early.due(age: 81, at: moment(81)) && early.due(age: 82, at: moment(82)),
          "even after a menu failure the next check waits a minute from its answer")
    early.start(at: moment(120))
    early.clockChanged(at: moment(123))
    early.finish(settled: true, reading: moment(125), age: 0, at: moment(125))
    check(!early.due(age: 0, at: moment(126)) && early.due(age: 0, at: moment(725)),
          "an answer in flight across a clock change starts a new ten minute interval")
    var opened = Checks()
    opened.start(at: moment(0))
    check(!opened.dueOnOpen(age: 20, at: moment(14)) && opened.dueOnOpen(age: 20, at: moment(15)) && !opened.dueOnOpen(age: 15, at: moment(60)),
          "opening the menu asks for numbers over 15 seconds old, at most once every 15 seconds")

    // Allowance draws the marks itself: each service has its own, and the two never look alike
    func ink(_ image: NSImage) -> [Bool] {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                   isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: 32, height: 32))
        NSGraphicsContext.restoreGraphicsState()
        return (0..<32 * 32).map { rep.colorAt(x: $0 % 32, y: $0 / 32)!.alphaComponent > 0.5 }
    }
    let claudeInk = ink(Service.claude.mark), codexInk = ink(Service.codex.mark)
    check(Service.allCases.allSatisfy { $0.mark.size.width > 0 && $0.mark.size.width == $0.mark.size.height }, "every service has a square mark")
    check(claudeInk.filter { $0 }.count > 40 && codexInk.filter { $0 }.count > 40, "both marks leave a visible shape")
    check(zip(claudeInk, codexInk).filter { $0 != $1 }.count > 60, "the two marks differ in shape, not only in a few pixels")
}

// MARK: - Claude account

func config(_ text: String) { try! text.write(toFile: claudeConfig, atomically: true, encoding: .utf8) }
func accountGroup() {
    config(#"{"a":1,"oauthAccount":{"accountUuid":"U1","x":{"y":"}"}},"b":[1,{"c":"{"}]}"#)
    check(claudeAccount() == .signedIn("U1"), "the account is read from the top level object, braces inside strings included")
    config(#"{"note":"say \"oauthAccount\": {\"accountUuid\":\"FAKE\"}","oauthAccount":{"accountUuid":"REAL"}}"#)
    check(claudeAccount() == .signedIn("REAL"), "the same text inside another string is not mistaken for the key")
    config(#"{"path":"C:\\","oauthAccount":{"accountUuid":"U2"}}"#)
    check(claudeAccount() == .signedIn("U2"), "an escaped backslash before a closing quote ends the string")
    config(#"{"projects":{"p":{"oauthAccount":{"accountUuid":"NESTED"}}}}"#)
    check(claudeAccount() == .missing, "a nested key with the same name is not the account")
    config(#"{"oauthAccount":null,"x":1}"#)
    check(claudeAccount() == .missing, "a null account is no account, as when the key is missing")
    config(#"{"x":1,"oauthAccount":null"#)
    check(claudeAccount() == .unreadable, "a null in a file still being written is not a sign out")
    config("[]")
    check(claudeAccount() == .unreadable, "a configuration that is not an object is unreadable, not empty")
    config(#"{"oauthAccount":{"uuid":"renamed"}}"#)
    check(claudeAccount() == .changed, "an account without the identifier I know is a format change, not a sign out")
    config(#"{"a":1,"projects":{"x":"y""#)
    check(claudeAccount() == .unreadable, "a document that does not close is being rewritten, not signed out")
    config("{\"history\":\"" + String(repeating: "x", count: 6_000_000) + "\",\"oauthAccount\":{\"accountUuid\":\"BIG\"}}")
    check(claudeAccount() == .signedIn("BIG"), "a configuration larger than the old 5 MB limit is still read")
    config(#"{"oauthAccount":{"accountUuid":"OFF"}}"#)
    let fakeClaude = home + "/fake-claude"
    fm.createFile(atPath: fakeClaude, contents: Data(#"""
    #!/bin/sh
    : > called
    [ -f reply ] && { cat reply; exit 1; }
    [ -z "$CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC" ] && shown=7 || shown=0
    printf '{"type":"result","is_error":false,"num_turns":0,"result":"Current session: %s%% used"}' "$shown"
    """#.utf8), attributes: [.posixPermissions: 0o755])
    func askClaude(mayBeSignedIn: Bool = false, stored: String? = nil) -> Live? {
        var asked: Live?
        fetchClaudeLive(Tools(claude: fakeClaude), mayBeSignedIn: mayBeSignedIn, stored: stored) { asked = $0 }
        waitFor("the live check of Claude to answer") { asked != nil }
        return asked
    }
    fm.createFile(atPath: claudeLiveOff, contents: nil)
    if case .accountOnly("OFF")? = askClaude() { check(true, "") } else { check(false, "with the live check off the account is still followed") }
    config(#"{"oauthAccount":null}"#)
    if case .noLimits(nil)? = askClaude() { check(true, "") } else {
        check(false, "with the live check off a Claude known to be signed out stays hidden")
    }
    if case .noLimits("KEPT")? = askClaude(mayBeSignedIn: true, stored: "KEPT") { check(true, "") } else {
        check(false, "with the live check off, no account while Claude may be signed in hides it only at the second time in a row")
    }
    config(#"{"oauthAccount":{"uuid":"renamed"}}"#)
    if case .failed? = askClaude(stored: "KEPT") { check(true, "") } else {
        check(false, "with the live check off, an account in a format I don't know is only a doubt")
    }
    check(!fm.fileExists(atPath: cacheDir + "/called"), "with the live check off the tool never runs")
    try? fm.removeItem(atPath: claudeLiveOff)
    config(#"{"oauthAccount":{"accountUuid":"LIVE"}}"#)
    if case let .limits(d, account)? = askClaude() {
        check(fm.fileExists(atPath: cacheDir + "/called") && account == "LIVE" && percent(d, "session") == 7,
              "the live check runs claude with its traffic untouched, or /usage loses the limits")
    } else {
        check(false, "the live check runs claude and reads its reply")
    }
    // An account that a later Claude Code keeps somewhere else
    try? fm.removeItem(atPath: cacheDir + "/called")
    config(#"{"x":1}"#)
    if case .noLimits(nil)? = askClaude(stored: "KEPT") {
        check(!fm.fileExists(atPath: cacheDir + "/called"),
              "no account with Claude known to be signed out keeps it hidden, and runs nothing")
    } else {
        check(false, "no account with Claude known to be signed out keeps it hidden")
    }
    if case .noLimits(nil)? = askClaude(mayBeSignedIn: true) {
        check(!fm.fileExists(atPath: cacheDir + "/called"),
              "no account and a record that names none hides Claude at once, and runs nothing")
    } else {
        check(false, "no account and a record that names none hides Claude at once")
    }
    if case let .limits(d, account)? = askClaude(mayBeSignedIn: true, stored: "KEPT") {
        check(fm.fileExists(atPath: cacheDir + "/called") && account == "KEPT" && percent(d, "session") == 7,
              "no account while Claude may be signed in asks for the numbers, and keeps them under the account of its record")
    } else {
        check(false, "no account while Claude may be signed in asks for the numbers")
    }
    let notSignedIn = Data(#"{"type":"result","is_error":true,"num_turns":0,"result":"Not logged in"}"#.utf8)
    fm.createFile(atPath: cacheDir + "/reply", contents: notSignedIn)
    if case .noLimits(nil)? = askClaude(mayBeSignedIn: true, stored: "KEPT") { check(true, "") } else {
        check(false, "a reply that stayed local without limits is a sign-out, so Claude leaves at once")
    }
    let fromTheModel = Data(#"{"type":"result","is_error":true,"num_turns":1,"result":"Not logged in"}"#.utf8)
    fm.createFile(atPath: cacheDir + "/reply", contents: fromTheModel)
    if case .noLimits(nil)? = askClaude(mayBeSignedIn: true, stored: "KEPT") {
        check(!fm.fileExists(atPath: claudeLiveOff) && claudeLiveAllowed(),
              "a reply that reached the model is a sign-out too, and pauses nothing")
    } else {
        check(false, "no account and a reply that reached the model hides Claude at once")
    }
    claudeUnsure = ClaudeUnsure()
    fm.createFile(atPath: cacheDir + "/reply", contents: Data(#"{"type":"result","is_error":true,"result":"Not logged in"}"#.utf8))
    for _ in 0..<2 {
        if case .noLimits("KEPT")? = askClaude(mayBeSignedIn: true, stored: "KEPT") { check(true, "") } else {
            check(false, "no account and an unclear reply hide Claude only at the second in a row")
        }
    }
    check(claudeLiveAllowed() && claudeUnsure.inARow == 0, "and two unclear replies in a row to the question pause nothing")
    fm.createFile(atPath: cacheDir + "/reply", contents: notSignedIn)
    try? fm.removeItem(atPath: cacheDir + "/called")
    config(#"{"oauthAccount":{"uuid":"renamed"}}"#)
    if case .failed? = askClaude(stored: "KEPT") {
        check(fm.fileExists(atPath: cacheDir + "/called"),
              "an account in a format I don't know is asked whatever the record says, and a reply without limits is only a doubt")
    } else {
        check(false, "an account in a format I don't know with a reply without limits is only a doubt")
    }
    fm.createFile(atPath: cacheDir + "/reply", contents: fromTheModel)
    if case .failed? = askClaude(stored: "KEPT") {
        check(fm.fileExists(atPath: claudeLiveOff),
              "an account in a format I don't know, asked at every check, keeps the pauses of its replies")
    } else {
        check(false, "an account in a format I don't know with a reply that reached the model is only a doubt")
    }
    try? fm.removeItem(atPath: claudeLiveOff)
    claudeUnsure = ClaudeUnsure()
    try? fm.removeItem(atPath: cacheDir + "/reply")
    if case let .limits(_, account)? = askClaude(stored: "KEPT") {
        check(account == "KEPT", "and its limits stay under the account of its record")
    } else {
        check(false, "an account in a format I don't know still gets its limits")
    }

    // A refresh tells the live check whether Claude may still be signed in, and which account its record belongs to
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        app.tools = Tools(claude: fakeClaude, answered: true)
        app.networkUp = true
        config(#"{"x":1}"#)
        try? fm.removeItem(atPath: cacheDir + "/called")
        try? fm.removeItem(atPath: app.store.path(.claude))
        check(!app.store.mayBeSignedIn(.claude), "with no record and nothing on screen Claude is known to be signed out")
        let signedOut: [String: Any] = ["empty": true, "updated": now(), "observed": now(), "accountSince": 1.0]
        writeJSON(signedOut, to: app.store.path(.claude))
        check(!app.store.mayBeSignedIn(.claude), "and so it is with the empty record a sign-out leaves")
        app.refresh(.claude)
        waitFor("the refresh of Claude to end") { app.fetching.isEmpty }
        check(!fm.fileExists(atPath: cacheDir + "/called"), "so a refresh without an account runs nothing")
        let numbers = windows(5, 6).merging(["updated": now(), "observed": now(), "account": "KEPT", "accountSince": 1.0]) { $1 }
        writeJSON(numbers.merging(["config": canonical(home + "/elsewhere")]) { $1 }, to: app.store.path(.claude))
        check(!app.store.mayBeSignedIn(.claude) && app.store.ownRecord(.claude) == nil,
              "numbers left by another configuration say nothing of the one in use")
        app.refresh(.claude)
        waitFor("the refresh of Claude to end") { app.fetching.isEmpty }
        check(!fm.fileExists(atPath: cacheDir + "/called"), "so a refresh without an account runs nothing for them either")
        config(#"{"oauthAccount":{"uuid":"renamed"}}"#)
        writeJSON(numbers.merging(["config": canonical(home + "/elsewhere"), "account": "OTHER"]) { $1 }, to: app.store.path(.claude))
        app.refresh(.claude)
        waitFor("the refresh of Claude to end") { app.fetching.isEmpty }
        let unknown = app.store.record(.claude)
        check(percent(unknown, "session") == 7 && unknown?["account"] == nil && unknown?["accountSince"] as? Double != 1.0,
              "an account in a format I don't know takes no account from the record of another configuration")
        config(#"{"x":1}"#)
        writeJSON(signedOut.merging(["config": canonical(claudeHome)]) { $1 }, to: app.store.path(.claude))
        check(!app.store.mayBeSignedIn(.claude), "an empty record is a sign-out whichever configuration it names")
        writeJSON(signedOut.merging(["config": canonical(claudeHome), "account": "KEPT"]) { $1 }, to: app.store.path(.claude))
        try? fm.removeItem(atPath: cacheDir + "/called")
        app.refresh(.claude)
        waitFor("the refresh of Claude to end") { app.fetching.isEmpty }
        check(!fm.fileExists(atPath: cacheDir + "/called"),
              "an empty record asks nothing, even one that names the account and the configuration in use")
        writeJSON(numbers.merging(["config": canonical(claudeHome)]) { $1 }, to: app.store.path(.claude))
        app.store.usage[.claude] = nil
        check(app.store.mayBeSignedIn(.claude) && app.store.usage[.claude]?.visible(at: Date()) != true,
              "numbers left by the configuration in use may still be signed in, even off screen")
        app.refresh(.claude)
        waitFor("the refresh of Claude to end") { app.fetching.isEmpty }
        let record = app.store.record(.claude)
        check(fm.fileExists(atPath: cacheDir + "/called") && percent(record, "session") == 7 && record?["account"] as? String == "KEPT"
              && record?["accountSince"] as? Double == 1.0,
              "a refresh without an account asks for the numbers, and keeps them under that account without a switch")
        // With the live check off nothing can be asked, so the sign-out holds at the second check in a row
        fm.createFile(atPath: claudeLiveOff, contents: nil)
        app.refresh(.claude)
        waitFor("the refresh of Claude to end") { app.fetching.isEmpty }
        check(app.store.record(.claude)?["empty"] as? Bool != true, "one check that can ask nothing keeps Claude")
        app.refresh(.claude)
        waitFor("the refresh of Claude to end") { app.fetching.isEmpty }
        let gone = app.store.record(.claude)
        check(gone?["empty"] as? Bool == true && gone?["account"] as? String == "KEPT" && !app.store.mayBeSignedIn(.claude),
              "the second in a row hides it, so a signed-out Claude Code isn't asked again")
        try? fm.removeItem(atPath: claudeLiveOff)
    }

    // `claude` is an alias that sets its own configuration folder, which only the alias knows
    try? fm.removeItem(atPath: cacheDir + "/called")
    var unclear: Live?
    fetchClaudeLive(Tools(claude: fakeClaude, homes: Homes(unclear: [.claude])), mayBeSignedIn: true, stored: "KEPT") { unclear = $0 }
    waitFor("the live check of Claude to answer") { unclear != nil }
    if case .noLimits(nil)? = unclear { check(true, "") } else { check(false, "Claude hides when the configuration in use is unknown, rather than show the account of the default one") }
    check(!fm.fileExists(atPath: cacheDir + "/called"), "and the default configuration is never asked for its numbers")
    try? fm.removeItem(atPath: claudeConfig)
    check(claudeAccount() == .missing, "no configuration at all is no account")
}

// MARK: - Finding the tools

func findingGroup() {
    let localClaude = home + "/.claude/local/claude"
    try? fm.createDirectory(atPath: home + "/.claude/local", withIntermediateDirectories: true)
    // A usual folder counts only if nobody else can change it, so its mode can't be left to the umask
    chmod(home + "/.claude/local", 0o755)
    fm.createFile(atPath: localClaude, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
    check(toolPath(localClaude) == localClaude, "a plain path to an executable is accepted")
    check(toolPath("alias claude='\(localClaude)'") == localClaude && toolPath("alias claude=\(localClaude)") == localClaude, "an alias to an executable is followed, quoted or not")
    check(toolPath("~/.claude/local/claude") == localClaude, "a path starting with the home folder is expanded")
    check(toolPath("alias claude='claude --model opus'") == nil && toolPath("") == nil && toolPath("claude: not found") == nil, "an alias with arguments or an empty answer is not a tool")
    let answer = toolsFromShell("Welcome!\n@path=/opt/bin:/usr/bin\n@claude=\n@codex=\n@claudehome=/Users/x/.claude-work/\n@codexhome=work/codex\n@end=\n")
    check(answer.path == "/opt/bin:/usr/bin" && answer.homes.claude == "/Users/x/.claude-work/" && answer.homes.codex == nil,
          "the shell's configuration folders are read as written, and a relative folder is ignored")
    check(answer.answered && !toolsFromShell("@path=/usr/bin\n@claude=\n@codex=\n@claudehome=\n").answered,
          "an answer cut off before the last line is incomplete")
    let cutShort = "@path=/usr/bin\n@claude=\n@codex=\n@claudehome=\n@codexhome="
    check(!toolsFromShell(cutShort).answered && !toolsFromShell("@end=\n" + cutShort).answered
          && !toolsFromShell(cutShort + "\n@end=other\n").answered,
          "only the closing line after the last value completes the answer")
    check(!toolsFromShell(cutShort + "\n@end=\n", status: nil).answered && !toolsFromShell("@path=/bin\n@end=\n").answered,
          "neither a timeout nor a missing value can change the followed folders")
    let plainAnswer = toolsFromShell("@path=/usr/bin\n@foo=bar\n@claude=\n@codex=\n@claudehome=\n@codexhome=\n@end=\n")
    check(plainAnswer.answered && plainAnswer.homes == Homes(),
          "a line of the user's own profile that looks like mine does not spoil the answer, and unset folders mean the default ones")
    let localBin = home + "/.local/bin", npmBin = home + "/.npm-global/bin"
    for folder in [localBin, npmBin] {
        try! fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        chmod(folder, 0o755)
    }
    let twice = toolsFromShell("@path=bin\n@claudehome=/first\n@claudehome=/x/a=b\n")
    check(twice.path.hasPrefix(home + "/.local/bin:") && twice.homes.claude == "/x/a=b",
          "a relative PATH keeps the usual folders, and the last answer wins, an equals sign in it included")
    check(toolsFromShell("@path=./node_modules/.bin:/opt/x/bin::bin:/usr/bin\n").path == "/opt/x/bin:/usr/bin",
          "a PATH with relative entries keeps its absolute ones, and only those, since the others depend on the current folder")
    let fromFolders = withUsualFolders(Tools(path: "/usr/bin:/bin", codex: "/x/codex"))
    check(fromFolders.claude == localClaude && fromFolders.path.hasPrefix("/usr/bin:/bin:\(home)/.claude/local:\(localBin):"),
          "a tool the shell didn't find is taken from a usual folder, and runs with those folders after the PATH of the shell")
    check(withUsualFolders(Tools(path: "/usr/bin:/bin", claude: "/x/claude", codex: "/x/codex")).path == "/usr/bin:/bin",
          "a tool the shell found runs with the PATH of the shell alone")

    // Another account on the same Mac could change some usual folders. The first one holds a Claude and a Codex, and the
    // next one others, so finding those shows that the first folder was passed over.
    let localFolder = home + "/.claude/local", localCodex = localFolder + "/codex"
    let laterClaude = localBin + "/claude", laterCodex = localBin + "/codex"
    for tool in [localCodex, laterClaude, laterCodex] {
        fm.createFile(atPath: tool, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
    }
    func entries(_ tools: Tools) -> [String] { tools.path.split(separator: ":").map(String.init) }
    func lookup(_ folders: [String] = ownToolFolders()) -> Tools { withUsualFolders(Tools(path: "/usr/bin:/bin"), folders: folders) }
    func passedOver() -> Bool { lookup().claude == laterClaude && lookup().codex == laterCodex && !entries(lookup()).contains(localFolder) }
    check(lookup().claude == localClaude && lookup().codex == localCodex, "a usual folder only the user can change serves both tools")
    chmod(localFolder, 0o757)
    check(passedOver() && entries(lookup()).contains(localBin),
          "a usual folder anyone can write to is passed over, for the tools and for their PATH")
    // Every account of the Mac belongs to staff (group 20), while the administrators (group 80) can act as anyone already
    check(chown(localFolder, getuid(), 20) == 0 && chmod(localFolder, 0o775) == 0 && passedOver(),
          "and so is one its group can write to, when that group isn't the administrators'")
    chmod(localFolder, 0o755)
    chmod(localBin, 0o757)
    check(!entries(toolsFromShell("@path=bin\n")).contains(localBin) && entries(toolsFromShell("@path=bin\n")).contains(npmBin),
          "without a PATH from the shell, the one the tools get leaves out a usual folder anyone can write to")
    chmod(localBin, 0o755)
    try! fm.removeItem(atPath: npmBin)
    check(entries(toolsFromShell("@path=bin\n")).contains(localBin) && !entries(toolsFromShell("@path=bin\n")).contains(npmBin),
          "a usual folder that doesn't exist yet stays out of the PATH, which is kept for hours without looking at it again")
    // Seen from another account, the folders of the tests belong to someone else, and one that leads to `/usr/bin` to macOS
    try! fm.createSymbolicLink(atPath: npmBin, withDestinationPath: "/usr/bin")
    let other: uid_t = getuid() == 4242 ? 4243 : 4242, seenByOther = ownToolFolders(user: other)
    check(!seenByOther.contains(localFolder) && !seenByOther.contains(localBin) && seenByOther.contains(npmBin),
          "a usual folder that belongs to another account is passed over, and one of macOS still counts")
    try! fm.removeItem(atPath: npmBin)
    // On every Mac the administrators can write to `/Applications`, as to the folders Homebrew leaves, whoever runs the tests
    try! fm.createSymbolicLink(atPath: npmBin, withDestinationPath: "/Applications")
    check(ownToolFolders().contains(npmBin), "a folder the administrators can write to, as Homebrew leaves its own, still counts")
    try! fm.removeItem(atPath: npmBin)
    try! fm.removeItem(atPath: localBin)
    try! fm.removeItem(atPath: localCodex)
    prefs.removeObject(forKey: "homesKnown")
    check(savedHomes() == nil, "no folders are known before a complete answer")
    saveHomes(Homes(claude: "/x/work/", codex: nil))
    check(savedHomes() == Homes(claude: "/x/work/", codex: nil), "the folders of a complete answer are kept for the next start")
    let ownFolders = toolsFromShell("@path=/usr/bin\n@claude=alias claude='CLAUDE_CONFIG_DIR=~/.claude-work claude'\n"
                                    + "@codex=alias codex='env CODEX_HOME=/x/work codex'\n@claudehome=\n@codexhome=\n@end=\n")
    check(ownFolders.answered && ownFolders.homes.unclear == [.claude, .codex],
          "an alias that sets the configuration folder itself, directly or through env, leaves the configuration in use unknown")
    let otherAliases = toolsFromShell("@path=/usr/bin\n@claude=alias claude='CODEX_HOME=/x claude --model opus'\n"
                                      + "@codex=alias codex='MY_CODEX_HOME=/x codex'\n@claudehome=\n@codexhome=\n@end=\n")
    check(otherAliases.homes.unclear.isEmpty, "an alias that sets another variable, even one with a similar name, keeps the folder the shell exports")
    saveHomes(Homes(unclear: [.claude]))
    check(savedHomes() == Homes(unclear: [.claude]), "a configuration in use that is unknown stays so at the next start, before the shell answers again")
    saveHomes(Homes())
    check(savedHomes() == Homes(), "back to the default folders, nothing stale remains")
    let npmPackage = home + "/npm/lib/node_modules/@openai/codex"
    let nativeBinary = npmPackage + "/node_modules/@openai/codex-\(codexPlatform)/bin/codex"
    for file in [npmPackage + "/bin/codex.js", nativeBinary] {
        try! fm.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        fm.createFile(atPath: file, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
    }
    try! fm.createDirectory(atPath: home + "/npm/bin", withIntermediateDirectories: true)
    try! fm.createSymbolicLink(atPath: home + "/npm/bin/codex", withDestinationPath: "../lib/node_modules/@openai/codex/bin/codex.js")
    check(nativeCodex(for: home + "/npm/bin/codex") == canonical(nativeBinary), "the npm wrapper leads to the native binary of its own package, wherever npm lives")
    check(nativeCodex(for: localClaude) == nil, "any other executable is used as it is")

    // Only Codex was found, and Claude is installed meanwhile
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        var searches = 0
        app.findTools = { done in
            searches += 1
            done(Tools(claude: localClaude, codex: localClaude, answered: true))
        }
        app.resolved(Tools(codex: localClaude, answered: true))
        app.reopened()
        check(app.tools?.claude == localClaude, "opening the app again finds a tool installed after the last search")
        let searched = searches
        app.reopened()
        check(searches == searched, "opening the app again with both tools known doesn't ask the shell")
    }

    // Only Codex was found, and Claude is installed meanwhile in a folder of the PATH that didn't exist yet
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        let folder = home + "/installed-later/bin", installed = folder + "/claude"
        app.findTools = { done in
            done(Tools(path: folder, claude: fm.isExecutableFile(atPath: installed) ? installed : nil, codex: localClaude, answered: true))
        }
        app.resolved(Tools(path: folder, codex: localClaude, answered: true))
        check(app.toolsStream != nil, "while Claude is missing, the folders where it can appear are watched")
        try! fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        fm.createFile(atPath: installed, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        if waitFor("the tool installed in a folder of the PATH to be found", until: { app.tools?.claude == installed }) {
            check(true, "a tool installed after the last search is found as soon as it appears, without opening the app again")
        }
        check(app.toolsStream == nil, "once both tools are found, nothing is watched any more")
    }

    // Of what changes in a watched folder, only what could be the missing tool asks the shell again
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        // FSEvents reports the physical path
        let folder = home + "/tools-now/bin", reported = canonical(home) + "/tools-now/bin"
        try! fm.createDirectory(atPath: folder + "/inner", withIntermediateDirectories: true)
        for name in ["claude-helper", "codex", "inner/claude"] {
            fm.createFile(atPath: folder + "/" + name, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        }
        fm.createFile(atPath: folder + "/claude", contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o644])
        var searches = 0
        app.findTools = { searches += 1; $0(Tools(path: folder, codex: localClaude, answered: true)) }
        app.resolved(Tools(path: folder, codex: localClaude, answered: true))
        func asks(_ name: String) -> Bool {
            searches = 0
            app.toolsChanged([reported + "/" + name])
            return searches > 0
        }
        check(!asks("claude-helper"), "a file of another name doesn't ask the shell")
        check(!asks("codex"), "nor does one named after a tool already found")
        check(!asks("inner/claude"), "nor one deeper in the folder, where the shell doesn't look")
        check(!asks("claude"), "nor one that can't run yet, which a shell recreating it at every start would otherwise ask for again and again")
        // Only this folder, so the tools installed on the Mac that runs the tests take no part
        app.toolFolders = [reported]
        searches = 0
        app.toolsChanged([reported], rescan: true)
        check(searches == 0, "changes macOS couldn't report one by one don't ask the shell while no tool that can run is in place")
        try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder + "/claude")
        check(asks("claude"), "once it can run, the shell is asked")
        check(!asks("claude") && app.nextResolve <= Date().addingTimeInterval(60),
              "and within 60 seconds of that search only the scheduled one comes forward, so a shell can't be asked over and over")
        app.lastResolve = .distantPast
        app.toolFolders = [reported]
        searches = 0
        app.toolsChanged([reported], rescan: true)
        check(searches == 1, "changes macOS couldn't report one by one make it look in every place a tool could be")
    }

    // A later answer adds a folder to the PATH, and Claude is installed there
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        let first = home + "/first-path/bin", added = home + "/added-path/bin", installed = added + "/claude"
        app.findTools = { done in
            done(Tools(path: "\(first):\(added)", claude: fm.isExecutableFile(atPath: installed) ? installed : nil, codex: localClaude, answered: true))
        }
        app.resolved(Tools(path: first, codex: localClaude, answered: true))
        app.resolved(Tools(path: "\(first):\(added)", codex: localClaude, answered: true))
        try! fm.createDirectory(atPath: added, withIntermediateDirectories: true)
        fm.createFile(atPath: installed, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        if waitFor("the tool installed in a folder the PATH gained to be found", until: { app.tools?.claude == installed }) {
            check(true, "the watch follows the folders of the latest answer")
        }
    }

    // Claude is installed while the shell is still answering, too late for that answer to see it
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        let folder = home + "/during-search/bin"
        try! fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        var answers: [(Tools) -> Void] = []
        app.findTools = { answers.append($0) }
        app.resolved(Tools(path: folder, codex: localClaude, answered: true))
        app.resolve()
        // Without the limit of one search a minute, which has its own test
        app.lastResolve = .distantPast
        fm.createFile(atPath: folder + "/claude", contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        // Long enough for the watch to report it while the search is still running
        let reported = Date().addingTimeInterval(2)
        while Date() < reported { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        check(answers.count == 1, "a tool that appears during a search doesn't start another one alongside it")
        answers[0](Tools(path: folder, codex: localClaude, answered: true))
        if waitFor("the tool that appeared during the search to be looked for again", until: { answers.count == 2 }) {
            check(true, "it is looked for again once that search ends without it")
        }
    }

    // A missing tool creates its configuration folder at its first start, wherever it was installed
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app); homes = Homes() }
        let config = home + "/first-start/claude", existing = home + "/first-start/existing", codexConfig = home + "/first-start/codex"
        try! fm.createDirectory(atPath: existing, withIntermediateDirectories: true)
        var searches = 0
        app.findTools = { searches += 1; $0(Tools(codex: localClaude, homes: Homes(claude: config, codex: codexConfig), answered: true)) }
        app.resolved(Tools(codex: localClaude, homes: Homes(claude: existing, codex: codexConfig), answered: true))
        check(!app.awaitedFolders.contains(existing),
              "a configuration folder that exists already isn't watched, since a tool already running may write it all the time")
        check(!app.awaitedFolders.contains(codexConfig), "nor is the folder of Codex once Codex is found")
        app.resolved(Tools(codex: localClaude, homes: Homes(claude: config, codex: codexConfig), answered: true))
        check(app.awaitedFolders == [config], "while Claude is missing, the folder it creates at its first start is watched until it exists")
        // FSEvents reports the physical path
        let reported = canonical(home) + "/first-start/claude"
        app.toolsChanged([reported])
        check(searches == 0, "a change that doesn't create that folder doesn't ask the shell")
        try! fm.createDirectory(atPath: config, withIntermediateDirectories: true)
        app.toolsChanged([reported + "/settings.json"])
        check(searches == 1, "the folder appearing asks the shell")
        check(app.awaitedFolders.isEmpty, "once it exists it leaves the watch, so a tool the shell doesn't find asks only once")
    }

    // Claude is installed in a folder the PATH gained after the last search, and starts for the first time
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app); homes = Homes() }
        let config = home + "/started-later/config", installed = home + "/started-later/node/bin/claude"
        try! fm.createDirectory(atPath: (installed as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        fm.createFile(atPath: installed, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        app.findTools = { $0(Tools(claude: installed, codex: localClaude, homes: Homes(claude: config), answered: true)) }
        app.resolved(Tools(codex: localClaude, homes: Homes(claude: config), answered: true))
        try! fm.createDirectory(atPath: config + "/projects", withIntermediateDirectories: true)
        if waitFor("the tool that started in a folder Allowance doesn't watch to be found", until: { app.tools?.claude == installed }) {
            check(true, "a tool that starts for the first time is found even in a folder the PATH gained after the last search")
        }
    }

    // Claude Code is found before its first start, which creates its folder
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app); homes = Homes() }
        let config = home + "/found-early/config"
        var searches = 0
        app.findTools = { searches += 1; $0(Tools(claude: localClaude, codex: localClaude, homes: Homes(claude: config), answered: true)) }
        app.resolved(Tools(claude: localClaude, codex: localClaude, homes: Homes(claude: config), answered: true))
        check(app.awaitedFolders == [config], "the folder of Claude Code is awaited even once Claude Code is found, since its status line needs it")
        try! fm.createDirectory(atPath: config, withIntermediateDirectories: true)
        app.toolsChanged([canonical(home) + "/found-early/config"])
        check(searches == 1, "when that folder appears the shell is asked again, since only a complete answer can add the status line")
        check(app.toolsStream == nil, "with both tools found and that folder there, nothing is watched any more")
    }

    // Codex starts for the first time while the shell is still answering
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app); homes = Homes() }
        let config = home + "/during-answer/codex"
        var answers: [(Tools) -> Void] = []
        app.findTools = { answers.append($0) }
        app.resolved(Tools(claude: localClaude, homes: Homes(codex: config), answered: true))
        app.resolve()
        try! fm.createDirectory(atPath: config, withIntermediateDirectories: true)
        answers[0](Tools(claude: localClaude, homes: Homes(codex: config), answered: true))
        check(app.awaitedFolders.contains(config),
              "a configuration folder created while the shell was answering stays awaited, since that answer couldn't see the tool")
        if waitFor("the folder created during the search to bring the next one forward", until: { app.nextResolve <= Date().addingTimeInterval(60) }) {
            check(true, "and the next search comes forward, so the tool is looked for again within a minute")
        }
    }

    // A configuration folder behind a link the tool can't follow, which FSEvents would resolve to a folder that exists
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app); homes = Homes() }
        let config = home + "/odd-link/codex"
        try! fm.createDirectory(atPath: home + "/odd-link/dotfiles/codex", withIntermediateDirectories: true)
        try! fm.createSymbolicLink(atPath: config, withDestinationPath: "missing/../dotfiles/codex")
        var searches = 0
        app.findTools = { searches += 1; $0(Tools(claude: localClaude, homes: Homes(codex: config), answered: true)) }
        app.resolved(Tools(claude: localClaude, homes: Homes(codex: config), answered: true))
        app.toolsChanged([])
        check(searches == 0, "a configuration folder the tool can't reach isn't taken for one that appeared, so no search repeats")
    }

    let above = (home as NSString).deletingLastPathComponent, linked = home + "/linked-tools", dangling = home + "/dangling-tools"
    try? fm.createDirectory(atPath: home + "/real-tools", withIntermediateDirectories: true)
    try? fm.createSymbolicLink(atPath: linked, withDestinationPath: home + "/real-tools")
    try? fm.createSymbolicLink(atPath: dangling, withDestinationPath: "later-tools/bin")
    let watched = watchedToolFolders(path: "\(home)/bin/:\(home):\(above):/:\(linked)/bin:\(dangling)")
    check(watched.isSuperset(of: [canonical(home) + "/bin", canonical(home) + "/.local/bin"]), "the folders of the PATH are watched, and the usual ones")
    check(watched.contains(canonical(home) + "/real-tools/bin"),
          "a folder still to come behind a symbolic link is watched where the link leads, since FSEvents can't follow the link to it")
    check(watched.contains(canonical(home) + "/later-tools/bin"), "and so is a link that leads to a folder still to come")
    check(watched.isDisjoint(with: [home, above, canonical(home), canonical(above), "/"]),
          "the root, the home folder and a folder above it are not watched, since every change under them would be reported")
}

// MARK: - Running the tools

// Runs the main queue until what was already queued on it has run, such as a late reply the app sends there
final class Flag: @unchecked Sendable { var raised = false }
func drainMain(line: UInt = #line) {
    let flag = Flag()
    DispatchQueue.main.async { flag.raised = true }
    waitFor("the main queue to run what was queued on it", line: line) { flag.raised }
}
func runTool(_ exe: String, _ args: [String], deadline: TimeInterval,
             environment: [String: String?] = ["PATH": "/usr/bin:/bin"]) -> (data: Data, status: Int32?, seconds: Double)? {
    var result: (Data, Int32?)?
    let started = uptime()
    let run = ToolRun(exe, args, environment: environment) { data, status in result = (data, status) }
    guard run.start(deadline: deadline) else { return nil }
    waitFor("\(exe) to end or be cut off", within: deadline + 15) { result != nil }
    return result.map { ($0.0, $0.1, uptime() - started) }
}
func runningGroup() {
    let echoed = runTool("/bin/echo", ["hello"], deadline: 5)
    check(echoed.map { String(decoding: $0.data, as: UTF8.self) == "hello\n" && $0.status == 0 } ?? false, "a tool's output and exit status come back")
    let flood = runTool("/usr/bin/yes", [], deadline: 10)
    check(flood.map { $0.status == nil && $0.data.count < 2 * maxToolOutput } ?? false, "endless output stops near the cap without crashing")
    let stuck = runTool("/bin/sleep", ["30"], deadline: 0.5)
    check(stuck.map { $0.status == nil && $0.seconds < 10 } ?? false, "a tool that hangs is cut off at the deadline, long before it would end")
    // A shell profile can leave a program in the background that keeps the output open after the shell has quit
    let background = runTool("/bin/sh", ["-c", "sleep 30 & echo $!"], deadline: 10)
    let leftover = background.flatMap { Int32(String(decoding: $0.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) }
    check(background?.status == 0 && leftover != nil,
          "a tool that quits while a program it left in the background keeps the output open still gives its exit status and output")
    if let leftover { kill(leftover, SIGTERM) }
    let broken = Pipe()
    try? broken.fileHandleForReading.close()
    check((try? broken.fileHandleForWriting.write(contentsOf: Data("x".utf8))) == nil, "a write to a tool that already exited fails instead of killing the app")

    // Tools that print their process number and then wait, cut off at half a second, with some patience or none, as by default
    func lingering(_ script: String, patience: TimeInterval? = nil) -> (pid: pid_t, start: Double, answered: Double)? {
        var result: Data?
        let start = uptime()
        let run = ToolRun("/bin/sh", ["-c", script], environment: ["PATH": "/usr/bin:/bin"]) { data, _ in result = data }
        guard patience.map({ run.start(deadline: 0.5, patience: $0) }) ?? run.start(deadline: 0.5) else { return nil }
        waitFor("the answer at the time limit") { result != nil }
        guard let pid = result.flatMap({ pid_t(String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) }) else { return nil }
        return (pid, start, uptime() - start)
    }
    func gone(_ pid: pid_t) -> Bool { kill(pid, 0) != 0 }
    let quits = "echo $$; exec /bin/sleep 30", refuses = #"trap "" TERM; echo $$; exec /bin/sleep 30"#
    if let hasty = lingering(quits) {
        waitFor("a tool without patience to quit") { gone(hasty.pid) }
        check(uptime() - hasty.start < 2, "by default, a tool still running at the time limit is asked to quit at once")
    } else {
        check(false, "a tool without patience starts and prints its process number")
    }
    // With 2 seconds of patience, `SIGTERM` comes at 2.5 seconds and `SIGKILL` at 4.5, so each check has a second of margin
    if let patient = lingering(quits, patience: 2), let stubborn = lingering(refuses, patience: 2) {
        check(patient.answered < 1.5 && !gone(patient.pid), "with patience, the answer still comes at the time limit while the tool goes on")
        waitFor("most of the patience to pass") { uptime() - patient.start >= 1.5 }
        check(!gone(patient.pid), "the tool is left alone during its patience")
        waitFor("the tool to quit when asked after its patience") { gone(patient.pid) }
        check(uptime() - patient.start < 4, "once the patience is over, the tool is asked to quit")
        waitFor("a tool that refuses to quit to outlast the request") { uptime() - stubborn.start >= 3.5 }
        check(!gone(stubborn.pid), "a tool that ignores the request to quit gets 2 more seconds")
        waitFor("the tool that refuses to quit to be stopped") { gone(stubborn.pid) }
        check(uptime() - stubborn.start < 7, "and is then stopped for good")
    } else {
        check(false, "tools with patience start and print their process number")
    }
    setenv("CODEX_HOME", "/inherited/codex", 1)
    let seenByTool = runTool("/bin/sh", ["-c", #"printf '%s|%s' "${CLAUDE_CONFIG_DIR-unset}" "${CODEX_HOME-unset}""#], deadline: 5,
                             environment: Tools(homes: Homes(claude: "/x/claude/", codex: nil)).environment)
    check(seenByTool.map { String(decoding: $0.data, as: UTF8.self) == "/x/claude/|unset" } ?? false,
          "tools get the followed folders exactly as the shell has them, and an unset one is removed even when Allowance inherited it")
    unsetenv("CODEX_HOME")
    let probeBin = home + "/probe-bin"
    try! fm.createDirectory(atPath: probeBin, withIntermediateDirectories: true)
    for name in ["claude", "codex"] {
        fm.createFile(atPath: probeBin + "/" + name, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
    }
    for shell in ["/bin/sh", "/bin/bash", "/bin/zsh"] {
        let answer = runTool(shell, ["-c", shellProbe], deadline: 5,
                             environment: ["PATH": probeBin + ":/usr/bin:/bin", "CLAUDE_CONFIG_DIR": "/x/work/", "CODEX_HOME": nil])
        let found = toolsFromShell(answer.map { String(decoding: $0.data, as: UTF8.self) } ?? "")
        check(found.answered && found.path == probeBin + ":/usr/bin:/bin" && found.claude == probeBin + "/claude" && found.codex == probeBin + "/codex"
              && found.homes == Homes(claude: "/x/work/", codex: nil), "the shell probe gets the same answers from \(shell)")
    }
    let shadowBin = home + "/shadow-bin"
    try! fm.createDirectory(atPath: shadowBin, withIntermediateDirectories: true)
    fm.createFile(atPath: shadowBin + "/printenv", contents: Data("#!/bin/sh\necho wrong\nexit 1\n".utf8), attributes: [.posixPermissions: 0o755])
    let shadowed = runTool("/bin/sh", ["-c", shellProbe], deadline: 5,
                           environment: ["PATH": shadowBin + ":/usr/bin:/bin", "CLAUDE_CONFIG_DIR": "/x/claude/", "CODEX_HOME": nil])
    let probed = toolsFromShell(String(decoding: shadowed?.data ?? Data(), as: UTF8.self), status: shadowed?.status)
    check(probed.answered && probed.path == shadowBin + ":/usr/bin:/bin" && probed.homes == Homes(claude: "/x/claude/", codex: nil),
          "the probe reads the environment with /usr/bin/printenv, whatever PATH the profile leaves")

    /*
     * Both scripts close the running copies of the app with `Tools/stop.sh`.
     * The fake copies here carry an identifier of their own, so the app really
     * running on this Mac can't be touched, and take half a second to quit, so
     * the script is seen waiting for them. Each one says it's ready with a
     * file, so the script never reaches one that is still starting.
     */
    let stop = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().path + "/Tools/stop.sh"
    let waiting = home + "/waiting", testID = "com.example.allowance-stop-test", script = home + "/Applications/Allowance.app"
    try! """
    #include <fcntl.h>
    #include <signal.h>
    #include <stdlib.h>
    #include <unistd.h>
    static void quit(int number) { (void)number; }
    int main(void) {
        signal(SIGTERM, getenv("STUCK") ? SIG_IGN : quit);
        close(open(getenv("READY"), O_CREAT | O_WRONLY, 0644));
        pause();
        usleep(500000);
        return 0;
    }
    """.write(toFile: waiting + ".c", atomically: true, encoding: .utf8)
    check(runTool("/usr/bin/cc", ["-o", waiting, waiting + ".c"], deadline: 120)?.status == 0,
          "the fake copies have a program that waits without using the processor")
    func started(_ executable: String, _ arguments: [String], stuck: Bool = false) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = ["READY": executable + ".ready"].merging(stuck ? ["STUCK": "1"] : [:]) { $1 }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try! process.run()
        waitFor("\(executable) to be ready") { fm.fileExists(atPath: executable + ".ready") }
        return process
    }
    // A copy opened with arguments, as an update opens it
    func copy(in folder: String, id: String, stuck: Bool = false) -> Process {
        let bundle = home + "/" + folder + "/Allowance.app"
        try! fm.createDirectory(atPath: bundle + "/Contents/MacOS", withIntermediateDirectories: true)
        (["CFBundleIdentifier": id] as NSDictionary).write(toFile: bundle + "/Contents/Info.plist", atomically: true)
        try! fm.copyItem(atPath: waiting, toPath: bundle + "/Contents/MacOS/Allowance")
        return started(bundle + "/Contents/MacOS/Allowance", ["--updated", home + "/update"], stuck: stuck)
    }
    let own = copy(in: "Applications", id: testID), elsewhere = copy(in: "Elsewhere", id: testID)
    let other = copy(in: "Other", id: testID + ".other"), blank = copy(in: "Blank", id: "")
    let quoting = started(waiting, [script + "/Contents/MacOS/Allowance"])
    _ = runTool("/bin/sh", [stop, "", script], deadline: 20)
    let said = runTool("/bin/sh", [stop, testID, script], deadline: 20)
    check(!own.isRunning && !elsewhere.isRunning, "when the script ends, the copies it closed have already quit")
    waitFor("the copies with the identifier to close") { !own.isRunning && !elsewhere.isRunning }
    check(!own.isRunning, "the copy in the folder of the script closes, even opened with arguments as after an update")
    check(!elsewhere.isRunning, "a copy opened from another folder closes too, since the new app would hand over to it and quit")
    check(other.isRunning, "an app with the same name and another identifier stays open")
    check(quoting.isRunning, "a process that only quotes the path of the app stays open")
    check(blank.isRunning, "without an identifier nothing closes, not even an app that has none")
    let named = String(decoding: said?.data ?? Data(), as: UTF8.self).split(separator: "\n")
    check(named.count == 1 && named[0].contains(home + "/Elsewhere/Allowance.app"), "only the copy from another folder is named, since it stays installed")
    let left = [own, elsewhere, other, quoting, blank].filter(\.isRunning)
    left.forEach { $0.terminate() }
    left.forEach { $0.waitUntilExit() }

    // A copy that ignores the request to quit, as one stuck would
    let frozen = copy(in: "Stuck", id: testID, stuck: true)
    let refused = runTool("/bin/sh", [stop, testID, script], deadline: 20)
    check(frozen.isRunning && refused?.status == 1, "a copy still open after the wait makes the script fail, so the caller changes nothing")
    check(String(decoding: refused?.data ?? Data(), as: UTF8.self).contains("still open from " + home + "/Stuck/Allowance.app"),
          "the script names the copy that didn't quit")
    kill(frozen.processIdentifier, SIGKILL)
    frozen.waitUntilExit()
}

// MARK: - Codex answers

func codexGroup() {
    func reply(_ id: Int, _ result: Any) -> [String: Any] { ["id": id, "result": result] }
    let chatgpt = reply(2, ["account": ["type": "chatgpt", "email": "user@example.com", "planType": "plus"], "userId": "user-1"])
    let codexWindows: [String: Any] = [
        "primary": ["usedPercent": 12, "windowDurationMins": 300, "resetsAt": t0 + 3600],
        "secondary": ["usedPercent": 40, "windowDurationMins": 10080, "resetsAt": t0 + 86400],
    ]
    if case let .limits(d, account) = parseLive([2: chatgpt, 3: reply(3, ["rateLimits": codexWindows])]) {
        check(account == "user-1", "Codex account from the user id")
        check(percent(d, "session") == 12 && percent(d, "weekly") == 40, "5 hour and 7 day windows recognized")
    } else {
        check(false, "Codex limits recognized")
    }
    let premium: [String: Any] = ["limitId": "premium", "primary": ["usedPercent": 99, "windowDurationMins": 300, "resetsAt": t0 + 3600]]
    if case let .limits(d, _) = parseLive([2: chatgpt, 3: reply(3, ["rateLimits": premium, "rateLimitsByLimitId": ["codex": codexWindows]])]) {
        check(percent(d, "session") == 12, "the codex bucket wins over another bucket")
    } else {
        check(false, "the codex bucket is found by id")
    }
    if case .accountOnly("user-1") = parseLive([2: chatgpt, 3: reply(3, ["rateLimits": premium])]) { check(true, "") } else { check(false, "only another bucket is a format change") }
    if case .accountOnly("user-1") = parseLive([2: chatgpt]) { check(true, "") } else { check(false, "limits that never came still let a known account count") }
    if case let .noLimits(a) = parseLive([2: reply(2, ["account": NSNull()])]) { check(a == nil, "Codex signed out") } else { check(false, "Codex signed out has no limits") }
    if case let .noLimits(a) = parseLive([2: reply(2, ["account": ["type": "apiKey"]])]) { check(a == nil, "Codex with an API key") } else { check(false, "Codex with an API key has no plan limits") }
    if case .failed = parseLive([2: reply(2, ["account": ["type": "enterprise-sso"]])]) { check(true, "") } else { check(false, "an unknown account type is a format change, not a sign out") }
    if case .failed = parseLive([2: reply(2, ["user": "renamed field"])]) { check(true, "") } else { check(false, "a missing account field is a format change") }
    if case .failed = parseLive([2: ["id": 2, "error": ["message": "offline"]]]) { check(true, "") } else { check(false, "a Codex error is temporary") }
    check(window(299) == "session" && window(10079) == "weekly" && window(1440) == nil && window(0) == nil, "windows a few minutes off still count, a daily one does not")
    check(window(315) == "session" && window(316) == nil && window(10584) == "weekly" && window(10585) == nil,
          "a window may be off by 5% at most")
    let daily: [String: Any] = ["primary": ["usedPercent": 5, "windowDurationMins": 1440, "resetsAt": t0 + 3600]]
    if case .accountOnly = parseLive([2: chatgpt, 3: reply(3, ["rateLimits": daily])]) { check(true, "") } else { check(false, "an unknown window length is not shown as the 5 hour one") }
    if case .accountOnly = parseLive([2: chatgpt, 3: reply(3, ["rateLimits": ["windows": codexWindows]])]) { check(true, "") } else { check(false, "renamed window fields are a format change, not an expired plan") }
    let oneMalformed: [String: Any] = ["primary": ["usedPercent": 12, "windowDurationMins": 300, "resetsAt": t0 + 3600],
                                       "secondary": ["windowDurationMins": 10080]]
    if case .accountOnly("user-1") = parseLive([2: chatgpt, 3: reply(3, ["rateLimits": oneMalformed])]) { check(true, "") } else {
        check(false, "live, a malformed window makes the whole reading unknown, with the account still known")
    }
    for value: Any in ["soon", [1], true, false, ["usedPercent": 7, "windowDurationMins": true]] {
        let shapeless = codexWindows.merging(["secondary": value]) { $1 }
        if case .accountOnly("user-1") = parseLive([2: chatgpt, 3: reply(3, ["rateLimits": shapeless])]) { check(true, "") } else {
            check(false, "live, an unreadable secondary window invalidates the whole reading (\(value))")
        }
    }
    let partial = codexWindows.merging(["secondary": NSNull()]) { $1 }
    if case .limits = parseLive([2: chatgpt, 3: reply(3, ["rateLimits": partial])]) { check(true, "") } else { check(false, "a null second window leaves the first usable") }
    let boolean: [String: Any] = ["primary": ["usedPercent": true, "windowDurationMins": 300, "resetsAt": t0 + 3600]]
    if case .accountOnly = parseLive([2: chatgpt, 3: reply(3, ["rateLimits": boolean])]) { check(true, "") } else { check(false, "live, a true or false is never a percentage") }
    let anonymous = reply(2, ["account": ["type": "chatgpt", "planType": "plus"]])
    let blank = reply(2, ["account": ["type": "chatgpt", "email": " "], "userId": ""])
    let noWindows = reply(3, ["rateLimits": ["primary": NSNull(), "secondary": NSNull()]])
    for account in [anonymous, blank] {
        let response = parseLive([2: account, 3: reply(3, ["rateLimits": codexWindows])])
        if case .failed = response { check(true, "") } else { check(false, "even complete limits need an account identifier") }
        let known = Store()
        known.save(windows(85, 90).merging(["account": "A", "updated": t0]) { $1 }, as: .codex)
        known.apply(response, to: .codex)
        check(known.usage[.codex]?.session?.percent == 85 && readJSON(known.path(.codex))?["account"] as? String == "A",
              "anonymous limits cannot erase the known account")
        known.apply(.accountOnly("B"), to: .codex)
        check(known.usage[.codex]?.session == nil, "a later switch still clears the original account's numbers")
        try? fm.removeItem(atPath: known.path(.codex))
        if case .failed = parseLive([2: account, 3: noWindows]) { check(true, "") } else {
            check(false, "an account without an identifier reporting no windows is not taken for a sign out")
        }
    }
    let byEmail = reply(2, ["account": ["type": "chatgpt", "email": "user@example.com"], "userId": ""])
    if case .noLimits("user@example.com") = parseLive([2: byEmail, 3: noWindows]) { check(true, "") } else { check(false, "a blank identifier leaves the email as the account") }
    let absurd: [String: Any] = ["primary": ["usedPercent": 1e9, "windowDurationMins": 300, "resetsAt": t0 + 3600]]
    if case .accountOnly = parseLive([2: chatgpt, 3: reply(3, ["rateLimits": absurd])]) { check(true, "") } else { check(false, "an absurd percentage never replaces a good reading") }
    if case let .noLimits(a) = parseLive([2: chatgpt, 3: reply(3, ["rateLimits": ["primary": NSNull(), "secondary": NSNull()]])]) {
        check(a == "user-1", "signed in without limits")
    } else {
        check(false, "explicitly no windows means no limits")
    }
    // The answer of the free plan, seen on 17 December 2026 when a Plus subscription expired: a single window of 30 days
    let monthly: [String: Any] = ["usedPercent": 0, "windowDurationMins": 43200, "resetsAt": t0 + 2_592_000]
    let free: [String: Any] = ["limitId": "codex", "limitName": NSNull(), "primary": monthly, "secondary": NSNull(), "planType": "free",
                               "credits": ["hasCredits": false, "unlimited": false, "balance": NSNull()], "rateLimitReachedType": NSNull()]
    let freeAnswer = reply(3, ["ordinaryUsageAllowed": true, "rateLimits": free, "rateLimitsByLimitId": ["codex": free]])
    if case .noLimits("user-1") = parseLive([2: chatgpt, 3: freeAnswer]) { check(true, "") } else {
        check(false, "a plan with neither the 5 hour nor the weekly window, like the free one, has no limits to show")
    }
    let daily1440: [String: Any] = ["usedPercent": 5, "windowDurationMins": 1440, "resetsAt": t0 + 3600]
    let otherLengths: [[String: Any]] = [["primary": NSNull(), "secondary": monthly],
                                         ["primary": monthly.merging(["usedPercent": 100]) { $1 }, "secondary": NSNull()],
                                         ["primary": daily1440, "secondary": monthly]]
    for answer in otherLengths {
        if case .noLimits("user-1") = parseLive([2: chatgpt, 3: reply(3, ["rateLimits": answer])]) { check(true, "") } else {
            check(false, "windows of other lengths alone, in either place and even used up, also leave no limits to show (\(answer))")
        }
    }
    if case let .limits(d, _) = parseLive([2: chatgpt, 3: reply(3, ["rateLimits": codexWindows.merging(["secondary": monthly]) { $1 }])]) {
        check(percent(d, "session") == 12 && percent(d, "weekly") == nil,
              "next to a known window, one of another length is left out, as in the logs")
    } else {
        check(false, "a known window next to one of another length still gives its number")
    }
    let unreadable: [[String: Any]] = [monthly.merging(["usedPercent": true]) { $1 }, monthly.merging(["usedPercent": 1e9]) { $1 },
                                       monthly.filter { $0.key != "usedPercent" }, monthly.merging(["windowDurationMins": 0]) { $1 },
                                       monthly.merging(["windowDurationMins": -43200]) { $1 },
                                       monthly.merging(["windowDurationMins": NSNull()]) { $1 },
                                       monthly.merging(["windowDurationMins": "43200"]) { $1 }]
    for window in unreadable {
        if case .accountOnly("user-1") = parseLive([2: chatgpt, 3: reply(3, ["rateLimits": ["primary": window, "secondary": NSNull()]])]) {
            check(true, "")
        } else {
            check(false, "an unreadable window is a format change, never a plan without limits (\(window))")
        }
    }
    let unreachable: [String: Any] = ["id": 3, "error": ["code": -32603, "message": "failed to fetch codex rate limits"]]
    if case .accountOnly("user-1") = parseLive([2: chatgpt, 3: unreachable]) { check(true, "") } else {
        check(false, "limits that can't be fetched, as without a connection, never hide Codex")
    }
    // The answer of Pro since July 2026 (openai/codex#32707): the week in `primary` and nothing in `secondary`
    let weekly40: [String: Any] = ["usedPercent": 40.0, "windowDurationMins": 10080, "resetsAt": t0 + 86400]
    let weekOnly: [([String: Any], String)] = [(["primary": weekly40, "secondary": NSNull()], "the other window empty"),
                                               (["primary": monthly, "secondary": weekly40], "the other window of another length")]
    for (answer, other) in weekOnly {
        if case let .limits(d, _) = parseLive([2: chatgpt, 3: reply(3, ["rateLimits": answer])]) {
            check(d["session"] is NSNull && percent(d, "weekly") == 40, "a plan with only the week, \(other), has no 5-hour window")
        } else {
            check(false, "a plan with only the week, \(other), gives its limits")
        }
    }
    if case let .limits(d, _) = parseLive([2: chatgpt, 3: reply(3, ["rateLimits": ["primary": weekly40]])]) {
        check(d["session"] == nil && percent(d, "weekly") == 40, "without the key of the other window, nothing is said of the 5-hour one")
    } else {
        check(false, "a week without the key of the other window still gives its limits")
    }
    if case let .limits(d, _) = parseLive([2: chatgpt, 3: reply(3, ["rateLimits": partial])]) {
        check(percent(d, "session") == 12 && d["weekly"] == nil && !d.values.contains { $0 is NSNull }, "a session beside an empty week says nothing of the week")
    } else {
        check(false, "a session beside an empty week gives its limits")
    }
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        app.store.save(windows(84, 45).merging(["account": "user-1", "updated": now()]) { $1 }, as: .codex)
        app.store.load()
        app.received(parseLive([2: chatgpt, 3: freeAnswer]), for: .codex, generation: 0)
        check(app.lastDrawn.contains(showing(.codex, 84, 45)), "a first answer of the free plan could be a mistake, so the numbers stay")
        app.received(parseLive([2: chatgpt, 3: freeAnswer]), for: .codex, generation: 0)
        check(!app.lastDrawn.contains(Service.codex.rawValue), "the second answer in a row takes Codex off the bar")
        // A session that went on after the expiry: its last event of the paid plan is older than the hiding
        let continued = codexDir + "/rollout-expired.jsonl"
        let paid = event(iso.string(from: Date().addingTimeInterval(-600)), 30)
        let freeEvent = event(iso.string(from: Date().addingTimeInterval(-60)), 0, minutes: 43200)
        try! [paid, freeEvent].joined(separator: "\n").write(toFile: continued, atomically: true, encoding: .utf8)
        check(percent(codexLimits(in: continued), "session") == 30, "the log falls back past the event of the free plan to the paid one")
        if let fromLog = codexLimits(in: continued) { app.store.storeCodex(fromLog, from: continued) }
        check(app.store.usage[.codex]?.visible(at: Date()) != true,
              "an event of the paid plan from before the hiding doesn't bring Codex back")
        try? fm.removeItem(atPath: continued)
        app.received(parseLive([2: chatgpt, 3: reply(3, ["rateLimits": codexWindows])]), for: .codex, generation: 0)
        check(app.lastDrawn.contains(showing(.codex, 12, 40)), "a plan with the windows brings Codex back at the first answer")
        try? fm.removeItem(atPath: app.store.path(.codex))
    }
    func fakeCodex(_ name: String, _ script: String) -> String {
        let path = home + "/" + name
        fm.createFile(atPath: path, contents: Data(("#!/bin/sh\n" + script).utf8), attributes: [.posixPermissions: 0o755])
        return path
    }
    func askCodex(_ exe: String) -> (live: Live?, seconds: Double) {
        var result: Live?
        let started = uptime()
        fetchCodexLive(Tools(codex: exe)) { result = $0 }
        waitFor("the live check of Codex to answer", within: 30) { result != nil }
        return (result, uptime() - started)
    }
    let fragmented = fakeCodex("codex-fragments", #"""
    read -r line
    printf '{"id":1,'; sleep 0.2; printf '"result":{}}\n'
    read -r line; read -r line; read -r line
    printf '{"id":2,"result":{"account":{"type":"chatgpt"},"userId":"frag"}}\n{"id":3,'; sleep 0.2
    printf '"result":{"rateLimits":{"primary":{"usedPercent":12,"windowDurationMins":300,"resetsAt":%s}}}}\n' "$(($(date +%s) + 3600))"
    read -r line
    """#)
    if case let .limits(d, account)? = askCodex(fragmented).live {
        check(account == "frag" && percent(d, "session") == 12, "replies split across several writes are put back together")
    } else {
        check(false, "a Codex server that answers in fragments is understood")
    }
    let flooding = fakeCodex("codex-flood", #"""
    read -r line
    yes '{"method":"noise","params":{}}' | head -c 6000000
    printf '\n{"id":1,"result":{}}\n{"id":2,"result":{"account":null}}\n{"id":3,"result":{}}\n'
    """#)
    /*
     * I measured a flood at 2 to 3 times one parse of its 4 MB, here and on
     * GitHub's Intel Macs, and at 32 times when everything is parsed again at
     * every chunk. The limit follows the speed of the machine, that is the
     * faster of the parses measured just before and just after the flood, and
     * a flood that's cut off but over the limit is measured once more, because
     * a busy moment of this Mac once made a correct one 12 times slower. After
     * the 6 MB the server gives a valid answer, so a reader that went past the
     * 4 MB limit would find a reading.
     */
    let noise = Data(String(repeating: #"{"method":"noise","params":{}}"# + "\n", count: maxToolOutput / 31).utf8)
    func parseOnce() -> Double { let start = uptime(); _ = replies(in: noise); return uptime() - start }
    var before = parseOnce(), flooded = askCodex(flooding), after = parseOnce(), parse = min(before, after)
    if case .failed? = flooded.live, flooded.seconds >= 10 * parse {
        before = after
        flooded = askCodex(flooding)
        after = parseOnce()
        parse = min(before, after)
    }
    if case .failed? = flooded.live {
        check(flooded.seconds < 10 * parse, "a server that floods its output is cut off within a few parses of it"
              + " (\(String(format: "%.2f", flooded.seconds)) s, one parse \(String(format: "%.2f", parse)) s)")
    } else {
        check(false, "a flooding server gives no reading")
    }
    let replyLines: [String] = [#"{"id":1,"result":{}}"#, #"{"method":"note"}"#, #"{"id":3,"result":{"x":1}}"#]
    let lines = Data((replyLines.joined(separator: "\n") + "\n").utf8)
    check(Set(replies(in: lines).keys) == [1, 3], "replies are matched by id")
    var replyReader = ReplyReader(), grown = Data()
    for (piece, ids) in [(#"{"id":1,"#, [Int]()), (#""result":{}}"# + "\n" + #"{"id":3,"#, [1]), (#""result":{"x":1}}"# + "\n", [1, 3])] {
        grown.append(Data(piece.utf8))
        replyReader.read(grown)
        expect(Set(replyReader.found.keys), Set(ids), "a reply is read once its line is complete, and not before (\(grown.count) bytes)")
    }
    // A line already read is never parsed again: here it changes after the first read, so a second parse would show
    var readOnce = ReplyReader()
    readOnce.read(Data((#"{"id":1,"result":{"n":1}}"# + "\n").utf8))
    readOnce.read(Data((#"{"id":1,"result":{"n":2}}"# + "\n" + #"{"id":2,"result":{}}"# + "\n").utf8))
    check(readOnce.found[2] != nil, "the line after one already read is read")
    expect((readOnce.found[1]?["result"] as? [String: Any])?["n"] as? Int, 1, "a line already read is not parsed again")

    // `codex` is an alias that sets its own configuration folder, which only the alias knows
    let asked = home + "/codex-asked"
    let defaultCodex = fakeCodex("codex-default", #"""
    : > '\#(asked)'
    read -r line
    printf '{"id":1,"result":{}}\n'
    read -r line; read -r line; read -r line
    printf '{"id":2,"result":{"account":{"type":"chatgpt"},"userId":"default"}}\n'
    printf '{"id":3,"result":{"rateLimits":{"primary":{"usedPercent":12,"windowDurationMins":300,"resetsAt":%s}}}}\n' "$(($(date +%s) + 3600))"
    read -r line
    """#)
    if case let .limits(_, account)? = askCodex(defaultCodex).live { check(account == "default", "the default configuration has an account with numbers") } else { check(false, "the default configuration answers") }
    try? fm.removeItem(atPath: asked)
    var unclear: Live?
    fetchCodexLive(Tools(codex: defaultCodex, homes: Homes(unclear: [.codex]))) { unclear = $0 }
    waitFor("the live check of Codex to answer", within: 30) { unclear != nil }
    if case .noLimits(nil)? = unclear { check(true, "") } else { check(false, "Codex hides when the configuration in use is unknown, rather than show the account of the default one") }
    check(!fm.fileExists(atPath: asked), "and the default configuration is never asked for its numbers")
}

// MARK: - Codex session files

func event(_ time: String?, _ pct: Double, minutes: Int = 300, limit: String? = "codex") -> String {
    var line = "{"
    if let time { line += #""timestamp":"\#(time)","# }
    line += #""type":"event_msg","payload":{"type":"token_count","rate_limits":{"#
    if let limit { line += #""limit_id":"\#(limit)","# }
    line += #""primary":{"used_percent":\#(pct),"window_minutes":\#(minutes),"resets_at":\#(Int(t0) + 3600)}}}}"#
    return line
}
let iso = ISO8601DateFormatter()
iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
// A Codex log on disk, since the time the file was created places it before or after an account switch
func codexLog(_ name: String) -> String {
    let path = codexDir + "/" + name
    try! event("2026-12-01T10:00:00.000Z", 30).write(toFile: path, atomically: true, encoding: .utf8)
    return path
}
func logsGroup() {
    let rollout = codexDir + "/rollout-a.jsonl"
    try! [event("2026-12-01T10:00:00.000Z", 30), event(nil, 99), event("2026-12-01T11:00:00.000Z", 77, limit: "premium"),
          event("2026-12-01T12:00:00.000Z", 55, minutes: 1440)].joined(separator: "\n").write(toFile: rollout, atomically: true, encoding: .utf8)
    let fromFile = codexLimits(in: rollout)
    check(percent(fromFile, "session") == 30, "events without a time, from other buckets or with unknown windows are skipped")
    check(fromFile?["updated"] as? Double == parseDate("2026-12-01T10:00:00.000Z")?.timeIntervalSince1970, "the age of the reading is the event time")
    let halfBroken = codexDir + "/rollout-half.jsonl"
    try! (#"{"timestamp":"2026-12-02T10:00:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","#
          + #""primary":{"used_percent":21,"window_minutes":300,"resets_at":\#(Int(t0) + 3600)},"secondary":{"window_minutes":10080}}}}"#)
        .write(toFile: halfBroken, atomically: true, encoding: .utf8)
    check(percent(codexLimits(in: halfBroken), "session") == 21 && percent(codexLimits(in: halfBroken), "weekly") == nil,
          "in the logs a malformed window is skipped and the valid one kept")
    try! fm.removeItem(atPath: halfBroken)
    let aheadLog = codexDir + "/rollout-ahead.jsonl"
    try! [event("2026-12-01T10:00:00.000Z", 30), event(iso.string(from: Date().addingTimeInterval(86400)), 88)].joined(separator: "\n")
        .write(toFile: aheadLog, atomically: true, encoding: .utf8)
    check(percent(codexLimits(in: aheadLog), "session") == 30, "a log event dated in the future, from a clock that ran ahead, is skipped")
    try! fm.removeItem(atPath: aheadLog)
    let resumed = codexDir + "/rollout-b.jsonl"
    try! event("2026-11-20T10:00:00.000Z", 10).write(toFile: resumed, atomically: true, encoding: .utf8)
    try! fm.setAttributes([.modificationDate: Date()], ofItemAtPath: resumed)
    try! fm.setAttributes([.modificationDate: Date().addingTimeInterval(-600)], ofItemAtPath: rollout)
    check(latestCodex(in: codexDir, after: 0)?.json["updated"] as? Double == parseDate("2026-12-01T10:00:00.000Z")?.timeIntervalSince1970,
          "the newest event wins over the most recently modified file")
    check(latestCodex(in: codexDir, after: 0, excluding: ["rollout-a.jsonl"])?.json["updated"] as? Double
          == parseDate("2026-11-20T10:00:00.000Z")?.timeIntervalSince1970, "a log excluded by name is skipped by the scan")

    // An account switch an hour ago, after which 10 logs of the previous account were picked up again
    let switchDir = home + "/switch-logs", switched = now() - 3600
    try! fm.createDirectory(atPath: switchDir, withIntermediateDirectories: true)
    func switchLog(_ name: String, _ pct: Double, created: Double, modified: Double) -> String {
        let path = switchDir + "/" + name
        try! event(iso.string(from: Date(timeIntervalSince1970: modified)), pct).write(toFile: path, atomically: true, encoding: .utf8)
        // A modification date earlier than the creation date would move the creation date too, so it's set first
        try! fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: path)
        try! fm.setAttributes([.creationDate: Date(timeIntervalSince1970: created)], ofItemAtPath: path)
        return path
    }
    let afterSwitch = switchLog("current.jsonl", 40, created: switched + 300, modified: switched + 600)
    let beforeSwitch = (0..<10).map { switchLog("previous-\($0).jsonl", 90, created: switched - 3600, modified: switched + 1200 + Double($0)) }
    check(creationDate(afterSwitch) > switched && beforeSwitch.allSatisfy { creationDate($0) < switched },
          "the 10 logs modified last were created before the switch, the older one after it")
    check(percent(latestCodex(in: switchDir, after: switched)?.json, "session") == 40,
          "logs of the previous account touched after the switch can't hide the only log of the account in use")
    try? fm.removeItem(atPath: switchDir)
}

// MARK: - Snapshots and accounts

func session(_ name: String, _ s: Double, _ w: Double?, observed: Double, started: Double) {
    var j: [String: Any] = ["session": ["used_percentage": s, "resets_at": t0 + 3600], "updated": observed, "observed": observed, "started": started]
    if let w { j["weekly"] = ["used_percentage": w, "resets_at": t0 + 86400] }
    writeJSON(j, to: claudeSessionsDir + "/\(name).json")
}
func snapshotsGroup() {
    let store = Store()
    let rollout = codexLog("rollout-a.jsonl")
    session("old", 10, 70, observed: t0 - 200, started: t0 - 9000)
    session("new", 20, nil, observed: t0 - 100, started: t0 - 500)
    store.reloadClaude()
    check(store.usage[.claude]?.session?.percent == 20, "the newest session snapshot wins")
    check(store.usage[.claude]?.weekly?.percent == 70, "a window the newest snapshot lacks comes from the next one")
    check(abs(store.age(.claude) - (now() - (t0 - 200))) < 2, "the numbers are as old as the older of the windows they come from")
    writeJSON(["session": [String: Any](), "updated": t0, "observed": t0, "started": t0 - 500], to: claudeSessionsDir + "/empty-window.json")
    store.reloadClaude()
    check(store.usage[.claude]?.session?.percent == 20 && abs(store.age(.claude) - (now() - (t0 - 200))) < 2,
          "a snapshot with no window I can read changes neither the numbers nor their age")
    writeJSON(["empty": true, "observed": t0, "started": t0 - 500], to: claudeSessionsDir + "/empty-window.json")
    store.reloadClaude()
    check(store.usage[.claude]?.session?.percent == 20, "only the live record can hide a service")
    try? fm.removeItem(atPath: claudeSessionsDir + "/empty-window.json")

    // The live check said 85 and 25, a later status line says 84 and 23 for the same windows: 85 is rounding, 23 a real change
    writeJSON(["session": ["used_percentage": 25.0, "resets_at": t0 + 3600], "weekly": ["used_percentage": 85.0, "resets_at": t0 + 86400],
               "updated": t0 - 90, "observed": t0 - 90, "config": canonical(claudeHome)], to: store.path(.claude))
    session("rounded", 23, 84, observed: t0 - 30, started: t0 - 500)
    store.reloadClaude()
    check(store.usage[.claude]?.weekly?.percent == 85, "a reading one point below an earlier one of the same window is rounding: the higher stays")
    check(store.usage[.claude]?.session?.percent == 23, "two points below is a real change, and the newer reading wins")
    check(abs(store.age(.claude) - (now() - (t0 - 30))) < 2, "the newer reading still says how old the numbers are")
    session("rounded", 23, 86, observed: t0 - 30, started: t0 - 500)
    store.reloadClaude()
    check(store.usage[.claude]?.weekly?.percent == 86, "a newer higher reading is shown as it is")
    writeJSON(["session": ["used_percentage": 25.0, "resets_at": t0 + 3600], "weekly": ["used_percentage": 85.0, "resets_at": t0 + 86400 - 7 * 86400],
               "updated": t0 - 90, "observed": t0 - 90, "config": canonical(claudeHome)], to: store.path(.claude))
    session("rounded", 23, 84, observed: t0 - 30, started: t0 - 500)
    store.reloadClaude()
    check(store.usage[.claude]?.weekly?.percent == 84, "a reading from an earlier window never raises the current one")
    try? fm.removeItem(atPath: claudeSessionsDir + "/rounded.json")
    try? fm.removeItem(atPath: store.path(.claude))

    store.apply(.limits(windows(30, 80).merging(["updated": t0]) { $1 }, account: "A"), to: .claude)
    check(store.usage[.claude]?.session?.percent == 30, "a live reading beats older session snapshots")
    check(store.cutoff(.claude) == 0, "the first account seen sets no cutoff, so running sessions still count")
    store.apply(.failed, to: .claude)
    check(store.usage[.claude]?.session?.percent == 30, "a temporary failure keeps the numbers")

    store.apply(.limits(["session": ["used_percentage": 3.0], "updated": now()], account: "B"), to: .claude)
    check(store.cutoff(.claude) >= t0, "a new account sets a cutoff")
    session("before-switch", 90, 90, observed: now() + 50, started: t0 - 1000)
    store.reloadClaude()
    check(store.usage[.claude]?.session?.percent == 3, "a session started before the account switch is ignored")

    // A session of the same account, older than the answers, still holds numbers
    session("b-running", 40, 50, observed: now() - 5, started: now())
    store.apply(.noLimits(account: "B"), to: .claude)
    check(store.usage[.claude]?.visible(at: Date()) == true, "first report without limits: still visible")
    store.apply(.noLimits(account: "B"), to: .claude)
    check(store.usage[.claude]?.visible(at: Date()) == false, "second report without limits: hidden, the account's older snapshots included")
    let hiddenAt = store.usage[.claude]?.updated(at: at)
    writeJSON(["session": [:] as [String: Any], "observed": now() + 1, "started": now()], to: claudeSessionsDir + "/empty-window.json")
    store.reloadClaude()
    check(store.usage[.claude]?.visible(at: Date()) == false && store.usage[.claude]?.updated(at: at) == hiddenAt,
          "a malformed snapshot cannot outrank the observation that hid the service")
    try! fm.removeItem(atPath: claudeSessionsDir + "/empty-window.json")
    session("partial", 7, nil, observed: now() + 2, started: now())
    store.reloadClaude()
    check(store.usage[.claude]?.session?.percent == 7 && store.usage[.claude]?.weekly == nil,
          "a new session cannot bring back the weekly number from before the service hid")
    try! fm.removeItem(atPath: claudeSessionsDir + "/partial.json")
    store.apply(.limits(windows(5, 6).merging(["updated": now()]) { $1 }, account: "B"), to: .claude)
    check(store.usage[.claude]?.visible(at: Date()) == true, "limits again: shown again")
    store.apply(.noLimits(account: nil), to: .claude)
    check(store.usage[.claude]?.visible(at: Date()) == false, "signed out: hidden at once")
    session("after-signout", 7, 8, observed: now() + 100, started: now() + 1)
    store.reloadClaude()
    // Limits can reach only a session with a signed-in account, so a snapshot more recent than the sign-out means a new sign-in
    check(store.usage[.claude]?.session?.percent == 7, "a session that got limits after a sign out shows up")

    store.save(windows(1, 2).merging(["account": "X", "updated": t0]) { $1 }, as: .codex)
    store.storeCodex(windows(7, 9).merging(["updated": t0 + 5]) { $1 }, from: rollout)
    check(store.usage[.codex]?.session?.percent == 7 && readJSON(store.path(.codex))?["account"] as? String == "X", "a newer Codex event keeps the account")
    store.storeCodex(windows(99, 99).merging(["updated": t0 - 3600]) { $1 }, from: rollout)
    check(store.usage[.codex]?.session?.percent == 7, "an older Codex event is ignored")
    store.storeCodex(windows(66, 66).merging(["updated": now() + 3600]) { $1 }, from: rollout)
    check(store.usage[.codex]?.session?.percent == 7, "a Codex event dated in the future is ignored")
    var future = readJSON(store.path(.codex))!
    future["accountSince"] = now() + 100
    writeJSON(future, to: store.path(.codex))
    store.storeCodex(windows(50, 50).merging(["updated": t0 + 10]) { $1 }, from: rollout)
    check(store.usage[.codex]?.session?.percent == 7, "a Codex log from before the account switch is ignored")
    store.save(windows(1, 2).merging(["updated": now() + 3600]) { $1 }, as: .codex)
    check(store.usage[.codex] == nil, "saving a future record cannot put it in memory")
    store.load()
    check(store.usage[.codex] == nil, "a future event cached before a clock correction stays out of the bar")
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        app.store.load()
        app.received(.accountOnly("A"), for: .codex, generation: 0)
        let remembered = readJSON(app.store.path(.codex))
        check(app.store.usage[.codex] == nil && remembered?["account"] as? String == "A" && remembered?["session"] == nil,
              "remembering the first account saves only metadata for a rejected record")
        app.received(.limits(windows(21, 22).merging(["updated": now()]) { $1 }, account: "A"), for: .codex, generation: 0)
        check(app.lastDrawn.contains(showing(.codex, 21, 22)), "a live reading immediately recovers from a rejected future record")
    }
    writeJSON(windows(1, 2).merging(["updated": now() + 3600]) { $1 }, to: store.path(.codex))
    store.storeCodex(windows(8, 9).merging(["updated": now() + 299]) { $1 }, from: rollout)
    check(store.usage[.codex]?.session?.percent == 8, "a small clock difference still allows a usable event to replace a future one")

    // Logs that could read the session alone, after a check that brought both windows 70 seconds ago
    func sessionOnly(_ percent: Double, at time: Double) -> [String: Any] {
        ["session": ["used_percentage": percent, "resets_at": t0 + 3600], "updated": time]
    }
    var lastCheck = Checks()
    lastCheck.start(at: Date().addingTimeInterval(-71))
    lastCheck.finish(settled: true, reading: Date().addingTimeInterval(-70), age: 0, at: Date().addingTimeInterval(-70))
    store.save([:], as: .codex)
    store.apply(.limits(windows(40, 98).merging(["updated": now() - 70]) { $1 }, account: nil), to: .codex)
    store.storeCodex(sessionOnly(45, at: now() - 10), from: rollout)
    check(store.usage[.codex]?.session?.percent == 45 && store.usage[.codex]?.weekly?.percent == 98,
          "a Codex log that lacks a window keeps the one already known")
    check(abs(store.age(.codex) - 70) < 2, "the window kept has its own date, so the pair is as old as the reading that had it")
    check(lastCheck.due(age: store.age(.codex), at: Date()), "a log that lacks a window doesn't put off the check that renews it")
    store.storeCodex(sessionOnly(46, at: now() - 5), from: rollout)
    check(abs(store.age(.codex) - 70) < 2, "a second log without the week still keeps the date of the reading that had it")
    homes = Homes(codex: home + "/codex-other/")
    store.storeCodex(sessionOnly(7, at: now() - 3), from: rollout)
    check(store.usage[.codex]?.session?.percent == 7 && store.usage[.codex]?.weekly == nil,
          "a log of the configuration `CODEX_HOME` moves to doesn't take the week of the one left")
    homes = Homes()
    writeJSON(windows(1, 2).merging(["updated": now() + 3600, "config": canonical(codexDir)]) { $1 }, to: store.path(.codex))
    store.storeCodex(sessionOnly(47, at: now()), from: rollout)
    check(store.usage[.codex]?.session?.percent == 47 && store.usage[.codex]?.weekly == nil,
          "a record dated in the future gives way to the present without lending it a window")

    // A plan the live check found without the 5-hour window, then logs that bring the week alone
    func weekOnly(_ percent: Double, at time: Double) -> [String: Any] {
        ["weekly": ["used_percentage": percent, "resets_at": t0 + 86400], "updated": time]
    }
    let withoutSession: [String: Any] = ["session": NSNull(), "weekly": ["used_percentage": 40.0, "resets_at": t0 + 86400], "updated": now() - 70]
    store.save([:], as: .codex)
    store.apply(.limits(withoutSession, account: nil), to: .codex)
    store.storeCodex(weekOnly(41, at: now() - 10), from: rollout)
    check(store.usage[.codex]?.noSession == true && store.usage[.codex]?.weekly?.percent == 41 && abs(store.age(.codex) - 10) < 2,
          "a log with the week alone keeps a plan without the 5-hour window as it is, with the age of the log")
    store.storeCodex(sessionOnly(12, at: now() - 5), from: rollout)
    check(store.usage[.codex]?.noSession == false && store.usage[.codex]?.session?.percent == 12 && store.usage[.codex]?.weekly?.percent == 41,
          "a log that brings the 5-hour window shows it again, beside the week already known")
    store.save([:], as: .codex)
    store.apply(.limits(withoutSession, account: nil), to: .codex)
    homes = Homes(codex: home + "/codex-other/")
    store.storeCodex(weekOnly(42, at: now() - 3), from: rollout)
    check(store.usage[.codex]?.noSession == false && store.usage[.codex]?.weekly?.percent == 42,
          "a log of the configuration `CODEX_HOME` moves to doesn't take the plan of the one left")
    homes = Homes()

    // Files of the default folders written after the live checks hid both services, as they hide them while the
    // configuration in use is unknown.
    func filesAfterHiding() {
        for s in Service.allCases {
            try? fm.removeItem(atPath: store.path(s))
            store.apply(.noLimits(account: nil), to: s)
        }
        writeJSON(["session": ["used_percentage": 50.0, "resets_at": t0 + 3600], "updated": now() + 1, "observed": now() + 1,
                   "started": now() - 60, "config": canonical(claudeHome)], to: claudeSessionsDir + "/default-config.json")
        store.reloadClaude()
        store.storeCodex(windows(30, 40).merging(["updated": now() + 1]) { $1 }, from: rollout)
    }
    filesAfterHiding()
    check(store.visibleServices() == [.claude, .codex], "with the configuration in use known, newer files bring both services back")
    homes = Homes(unclear: [.claude, .codex])
    filesAfterHiding()
    check(store.usage[.claude]?.visible(at: Date()) != true, "while the configuration in use is unknown, a snapshot of the default one doesn't bring Claude back")
    check(store.usage[.codex]?.visible(at: Date()) != true, "nor does a log of the default one bring Codex back")
    homes = Homes()
    try? fm.removeItem(atPath: claudeSessionsDir + "/default-config.json")
    for s in Service.allCases { try? fm.removeItem(atPath: store.path(s)) }

    store.save(windows(1, 2).merging(["updated": now()]) { $1 }, as: .codex)
    store.apply(.noLimits(account: "Y"), to: .codex)
    check(store.usage[.codex]?.visible(at: Date()) == true, "numbers from the logs only, then one report without limits: still visible")
    store.apply(.noLimits(account: "Y"), to: .codex)
    check(store.usage[.codex]?.visible(at: Date()) == false && store.cutoff(.codex) == 0, "second report: hidden, and the first account seen sets no cutoff")
    store.apply(.limits(windows(3, 4).merging(["updated": now()]) { $1 }, account: "Y"), to: .codex)
    store.apply(.noLimits(account: "Y"), to: .codex)
    store.apply(.failed, to: .codex)
    store.apply(.noLimits(account: "Y"), to: .codex)
    check(store.usage[.codex]?.visible(at: Date()) == true, "a failure between two reports without limits starts the count over")
    store.apply(.accountOnly("Y"), to: .codex)
    store.apply(.noLimits(account: "Y"), to: .codex)
    check(store.usage[.codex]?.visible(at: Date()) == true, "an account read without numbers also starts the count over")
    store.apply(.limits(windows(3, 4).merging(["updated": now()]) { $1 }, account: "Y"), to: .codex)
    store.apply(.noLimits(account: "Z"), to: .codex)
    check(store.usage[.codex]?.visible(at: Date()) == false && store.cutoff(.codex) > 0, "another account without limits: hidden at once, with a cutoff")
    var hiddenRecord = readJSON(store.path(.codex))!
    hiddenRecord["accountSince"] = t0 - 1000
    writeJSON(hiddenRecord, to: store.path(.codex))
    store.apply(.limits(windows(3, 4).merging(["updated": now()]) { $1 }, account: "W"), to: .codex)
    check(store.cutoff(.codex) >= t0, "a hidden service still knows its account, so the next switch sets a cutoff too")

    for file in (try? fm.contentsOfDirectory(atPath: claudeSessionsDir)) ?? [] { try? fm.removeItem(atPath: claudeSessionsDir + "/" + file) }
    try? fm.removeItem(atPath: store.path(.claude))
    let lockedBefore = Service.allCases.map { readJSON(store.path($0)) }
    let locked = Store()
    for service in Service.allCases { locked.save(windows(40, 50).merging(["updated": now(), "account": "P"]) { $1 }, as: service) }
    try! fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: cacheDir)
    for service in Service.allCases { locked.apply(.accountOnly("Q"), to: service) }
    for service in Service.allCases {
        check(locked.usage[service]?.visible(at: Date()) == false, "an account switch the cache cannot save still drops the old numbers of \(service.name)")
    }
    locked.load()
    for service in Service.allCases { check(locked.usage[service]?.visible(at: Date()) == false, "reading the cache again cannot bring back \(service.name)") }
    let restarted = Store(), restartedAt = now()
    restarted.load()
    for service in Service.allCases {
        check(readJSON(store.path(service))?["account"] as? String == "P", "the cache of \(service.name) that cannot be written still holds the account just left")
        check(restarted.usage[service]?.visible(at: Date()) == true, "after a restart the numbers of \(service.name) come back from that cache")
    }
    for service in Service.allCases { restarted.apply(.accountOnly("Q"), to: service) }
    for service in Service.allCases {
        check(restarted.usage[service]?.visible(at: Date()) == false, "after a restart the first check drops the old numbers of \(service.name) again")
        check(restarted.cutoff(service) >= restartedAt, "after a restart the first check notices the switch of \(service.name) again")
    }
    try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cacheDir)
    for (service, json) in zip(Service.allCases, lockedBefore) {
        if let json { writeJSON(json, to: store.path(service)) } else { try? fm.removeItem(atPath: store.path(service)) }
    }
    session("live-off", 12, 34, observed: now() - 60, started: now() - 600)
    store.reloadClaude()
    store.apply(.accountOnly("C"), to: .claude)
    check(store.usage[.claude]?.session?.percent == 12 && readJSON(store.path(.claude))?["account"] as? String == "C" && store.cutoff(.claude) == 0,
          "live check off: a first account is remembered, the numbers stay and no cutoff is set")
    store.apply(.accountOnly("C"), to: .claude)
    check(store.usage[.claude]?.session?.percent == 12, "live check off: the same account changes nothing")
    store.apply(.accountOnly("D"), to: .claude)
    check(store.usage[.claude]?.visible(at: Date()) == false && store.cutoff(.claude) > 0, "live check off: an account switch still drops the old numbers")
    session("live-off-new", 5, 6, observed: now() + 50, started: now() + 1)
    store.reloadClaude()
    check(store.usage[.claude]?.session?.percent == 5, "live check off: sessions of the new account show up")

    // A plan the live check found without the 5-hour window, beside snapshots that come and go with the sessions
    for file in (try? fm.contentsOfDirectory(atPath: claudeSessionsDir)) ?? [] { try? fm.removeItem(atPath: claudeSessionsDir + "/" + file) }
    try? fm.removeItem(atPath: store.path(.claude))
    session("before-ultra", 30, 40, observed: now() - 300, started: now() - 3000)
    store.apply(.limits(["session": NSNull(), "weekly": ["used_percentage": 42.0, "resets_at": t0 + 86400], "updated": now()], account: nil), to: .claude)
    check(store.usage[.claude]?.noSession == true && store.usage[.claude]?.session == nil && store.usage[.claude]?.weekly?.percent == 42,
          "the live check saying the plan has no 5-hour window also hides the older session of a snapshot")
    writeJSON(["weekly": ["used_percentage": 43.0, "resets_at": t0 + 86400], "updated": now() + 1, "observed": now() + 1, "started": now() - 60],
              to: claudeSessionsDir + "/week-alone.json")
    store.reloadClaude()
    check(store.usage[.claude]?.noSession == true && store.usage[.claude]?.weekly?.percent == 43,
          "a newer snapshot with the week alone says nothing of the session, so the plan stays without it")
    store.apply(.accountOnly("U"), to: .claude)
    check(store.usage[.claude]?.noSession == true && readJSON(store.path(.claude))?["account"] as? String == "U",
          "remembering a first account keeps what the live check said of the plan")
    var repaired = readJSON(store.path(.claude))!
    repaired["accountSince"] = now() + 1000
    writeJSON(repaired, to: store.path(.claude))
    store.settleFutureTimes()
    check(store.usage[.claude]?.noSession == true && readJSON(store.path(.claude))?["session"] is NSNull,
          "a cutoff brought back to the present after a clock correction keeps what the live check said")
    homes = Homes(claude: home + "/claude-other/")
    store.reloadClaude()
    check(store.usage[.claude]?.noSession == false, "for another configuration, what the live check said of the one left counts for nothing")
    homes = Homes()
    session("back-to-max", 5, 44, observed: now() + 2, started: now() + 1)
    store.reloadClaude()
    check(store.usage[.claude]?.noSession == false && store.usage[.claude]?.session?.percent == 5,
          "a newer snapshot with the session brings it back, as after a change of plan")
    // The status line leaves out a window it can't use, so a null in a snapshot comes from a damaged or foreign file
    writeJSON(["session": NSNull(), "weekly": ["used_percentage": 45.0, "resets_at": t0 + 86400], "updated": now() + 3, "observed": now() + 3,
               "started": now() + 1], to: claudeSessionsDir + "/null-session.json")
    store.reloadClaude()
    check(store.usage[.claude]?.noSession == false && store.usage[.claude]?.session?.percent == 5, "a null in a snapshot never denies the session")
    for file in (try? fm.contentsOfDirectory(atPath: claudeSessionsDir)) ?? [] { try? fm.removeItem(atPath: claudeSessionsDir + "/" + file) }
    try? fm.removeItem(atPath: store.path(.claude))

    // The cache names the accounts and the folders of the conversations, which other accounts of the Mac could read
    // under the usual umask, so the checks run with it.
    let umaskBefore = umask(0o022)
    func permissions(_ path: String) -> String {
        String((try? fm.attributesOfItem(atPath: path)[.posixPermissions] as? Int) ?? -1, radix: 8)
    }
    chmod(cacheDir, 0o755)
    Store().load()
    expect(permissions(cacheDir), "700", "a cache an older version left open is closed to the other accounts at the next start")
    chmod(cacheDir, 0o555)
    Store().load()
    expect(permissions(cacheDir), "500", "closing the cache to the other accounts leaves the user's own access as it was")
    chmod(cacheDir, 0o755)
    try! fm.removeItem(atPath: cacheDir)
    Store().save(windows(1, 2).merging(["updated": now()]) { $1 }, as: .codex)
    expect(permissions(cacheDir), "700", "a cache Allowance creates can be opened by the user alone")
    // A cache the user moved through a symbolic link keeps the mode of the folder it leads to, which may be shared
    try! fm.removeItem(atPath: cacheDir)
    let elsewhere = home + "/elsewhere"
    try! fm.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
    chmod(elsewhere, 0o755)
    try! fm.createSymbolicLink(atPath: cacheDir, withDestinationPath: elsewhere)
    Store().load()
    expect(permissions(elsewhere), "755", "a cache moved through a symbolic link is left as the user set it")
    umask(umaskBefore)
}

// MARK: - Claude Code settings

let script = "/Applications/Allowance.app/Contents/Resources/statusline.sh"
let quoted = shellQuote(script)
func settings() -> String { (try? String(contentsOfFile: claudeSettings, encoding: .utf8)) ?? "" }
func statusCommand() -> String? { ((readJSON(claudeSettings) ?? [:])["statusLine"] as? [String: Any])?["command"] as? String }
func write(_ text: String) { try! text.write(toFile: claudeSettings, atomically: true, encoding: .utf8) }
func fresh() { for key in ["statusLineSettings", "statusLineCommands"] { prefs.removeObject(forKey: key) } }
// The app always removes the status line from all the files together; here the tests do it one file at a time to keep these cases apart
@discardableResult
func unlinkStatusLine(_ path: String = claudeSettings) -> Bool { unlink([path]) }
let original = "{\n  \"model\": \"opus\",\n  \"theme\": \"dark\"\n}\n"
func settingsGroup() {

    try? fm.removeItem(atPath: claudeSettings)
    fresh(); linkStatusLine(script)
    check(statusCommand() == quoted, "missing file: status line added with a quoted path")

    write(original); fresh(); linkStatusLine(script)
    check(statusCommand() == quoted && settings().hasPrefix("{\n  \"model\": \"opus\",\n  \"theme\": \"dark\",\n  \"statusLine\""), "added at the end, the rest untouched")
    unlinkStatusLine()
    check(settings() == original, "uninstall: the file is back as it was")
    linkStatusLine(script)
    check(settings() == original, "a status line the user removed is not added back")

    for (text, name) in [("{\"statusLine\":{\"type\":\"command\",\"command\":\"/opt/other.sh\"}}", "someone else's status line"),
                         ("{\"statusLine\":{\"type\":\"command\",\"command\":\"/Users/x/allowance-tools/statusline.sh\"}}", "an unrelated script with a similar folder name"),
                         ("{\"statusLine\":{\"type\":\"command\"}}", "a status line in an unknown shape"),
                         ("{\"statusLine\":{\"type\":\"command\",\"command\":\"my-wrapper /Applications/Allowance.app/Contents/Resources/statusline.sh\"}}", "a wrapper around the script"),
                         ("{\"statusLine\":{\"type\":\"command\",\"command\":\"/usr/bin/env /Applications/Allowance.app/Contents/Resources/statusline.sh\"}}", "a command that runs the script through another program"),
                         ("{\"statusLine\":{\"type\":\"command\",\"command\":\"'/bin/sh' '/Applications/Allowance.app/Contents/Resources/statusline.sh'\"}}", "two quoted words that run the script through a shell")] {
        write(text); fresh(); linkStatusLine(script)
        check(settings() == text, "\(name) is left alone")
        unlinkStatusLine()
        check(settings() == text, "uninstall leaves \(name) alone")
    }

    let unreadable = Data([0x7B, 0xFF, 0xFE, 0x7D])
    try! unreadable.write(to: URL(fileURLWithPath: claudeSettings))
    fresh(); linkStatusLine(script)
    check(fm.contents(atPath: claudeSettings) == unreadable, "a settings file that cannot be read is never replaced")
    check(!linkedSettings().contains(claudeSettings), "an unreadable file is not marked as linked")
    check(unlinkStatusLine() && fm.contents(atPath: claudeSettings) == unreadable,
          "an unreadable file Allowance never linked doesn't stop the uninstall, and stays as it is")
    write(original); fresh(); linkStatusLine(script)
    try! unreadable.write(to: URL(fileURLWithPath: claudeSettings))
    check(!unlinkStatusLine(), "a linked file that can no longer be read stops the uninstall, since it may still hold the status line")

    write("{\n  \"statusLine\": {\n    \"type\": \"command\",\n    \"command\": \"/Users/x/Desktop/Allowance.app/Contents/Resources/statusline.sh\"\n  },\n  \"model\": \"opus\"\n}\n")
    fresh(); linkStatusLine(script)
    check(statusCommand() == quoted && (readJSON(claudeSettings)?["model"] as? String) == "opus", "an earlier copy of the app: path updated")
    unlinkStatusLine()
    check(statusCommand() == nil && (readJSON(claudeSettings)?["model"] as? String) == "opus", "uninstall with the status line as the first key")

    // `claude` is an alias that sets its own configuration folder, so the default one may not be in use
    homes = Homes(unclear: [.claude])
    write(original); fresh(); linkStatusLine(script)
    check(settings() == original, "a configuration that may not be the one in use never gets the status line")
    write("{\n  \"statusLine\": {\n    \"type\": \"command\",\n    \"command\": \"/Users/x/Desktop/Allowance.app/Contents/Resources/statusline.sh\"\n  }\n}\n")
    fresh(); linkStatusLine(script)
    check(statusCommand() == quoted, "a status line of Allowance already there still follows the app, so it never leads to a script that's gone")
    homes = Homes()

    let spaced = "/Users/x/My Apps/Allowance.app/Contents/Resources/statusline.sh"
    write("{}"); fresh(); linkStatusLine(spaced)
    check(statusCommand() == "'/Users/x/My Apps/Allowance.app/Contents/Resources/statusline.sh'" && isOurScript(statusCommand() ?? ""), "a path with spaces is quoted and still recognized")
    check(isOurScript(shellQuote("/Users/x/Downloads/Allowance 2.app/Contents/Resources/statusline.sh"))
          && !isOurScript(shellQuote("/Users/x/MyAllowance.app/Contents/Resources/statusline.sh")), "any copy of the app is recognized, another app is not")
    // A copy renamed before its first launch, to a name the path alone doesn't recognize
    let renamed = "/Applications/MyAllowance.app/Contents/Resources/statusline.sh"
    write(original); fresh(); linkStatusLine(renamed)
    check(statusCommand() == shellQuote(renamed), "a renamed copy links its own status line")
    check(unlinkStatusLine() && settings() == original, "uninstall removes the status line of a renamed copy")
    write(original); fresh(); linkStatusLine(renamed); linkStatusLine(script)
    check(statusCommand() == quoted, "a copy with the usual name takes over the status line of a renamed one")
    for separator in [";", "|", "&&", ">", "\n", "$HOME", "`pwd`", "\\", "*", "?", "[ab]", "(x)", "{a,b}", "'", "\""] {
        let compound = "/bin/echo" + separator + script
        check(!isOurScript(compound) && isOurScript(shellQuote(compound)), "shell syntax belongs to a path only inside quotes (\(separator))")
    }
    let compoundEntry = #"{"statusLine":{"command":"/bin/x;\#(script)"}}"#
    write(compoundEntry); fresh(); linkStatusLine(script)
    expect(settings(), compoundEntry, "a compound command survives linking")
    let compoundRemoved = unlinkStatusLine()
    check(compoundRemoved && settings() == compoundEntry, "a compound command survives removal")
    let escaped = "{\"hooks\":{\"x\":\"'/Old/Allowance.app/Contents/Resources/statusline.sh'\"},"
        + "\"statusLine\":{\"type\":\"command\",\"command\":\"'\\/Old\\/Allowance.app\\/Contents\\/Resources\\/statusline.sh'\"}}"
    write(escaped); fresh(); linkStatusLine(script)
    check(statusCommand() == quoted && ((readJSON(claudeSettings)?["hooks"] as? [String: Any])?["x"] as? String)?.hasPrefix("'/Old/") == true,
          "with escaped slashes the status line is updated and a hook holding the same text is not")

    let nested = "{\n  \"other\": {\"statusLine\": {\"type\": \"command\", \"command\": \"/opt/x.sh\"}},\n  \"statusLine\": {\"type\": \"command\", \"command\": \(jsonString(quoted))}\n}\n"
    write(nested)
    check(unlinkStatusLine() && statusCommand() == nil && (readJSON(claudeSettings)?["other"] as? [String: Any])?["statusLine"] != nil,
          "uninstall removes my top level entry and keeps a nested one that is not mine")

    let dotfiles = home + "/dotfiles"
    func link(to target: String) {
        try? fm.removeItem(atPath: claudeSettings)
        try! fm.createSymbolicLink(atPath: claudeSettings, withDestinationPath: "../dotfiles/" + target)
    }
    func linkTarget() -> String? { try? fm.destinationOfSymbolicLink(atPath: claudeSettings) }
    try! fm.createDirectory(atPath: dotfiles, withIntermediateDirectories: true)
    try! original.write(toFile: dotfiles + "/settings.json", atomically: true, encoding: .utf8)
    link(to: "settings.json")
    fresh(); linkStatusLine(script)
    check(linkTarget() == "../dotfiles/settings.json" && statusCommand() == quoted, "a symlinked settings file stays a symlink and its target gets the status line")
    check(unlinkStatusLine() && linkTarget() == "../dotfiles/settings.json" && settings() == original, "uninstall through the symlink restores its target")
    fresh(); linkStatusLine(script)
    check(statusCommand() == quoted, "the status line goes back in through the symlink")
    try! original.write(toFile: dotfiles + "/other.json", atomically: true, encoding: .utf8)
    link(to: "other.json")
    check(unlinkEverywhere() && (try? String(contentsOfFile: dotfiles + "/settings.json", encoding: .utf8)) == original,
          "after the symlink moves elsewhere, uninstall still cleans the file it pointed to")
    link(to: "settings.json")
    link(to: "missing.json")
    fresh(); linkStatusLine(script)
    check(linkTarget() == "../dotfiles/missing.json" && !fm.fileExists(atPath: dotfiles + "/missing.json"), "a symlink pointing nowhere is left alone")
    check(unlinkStatusLine() && linkTarget() == "../dotfiles/missing.json", "uninstall leaves a symlink pointing nowhere alone")
    try! fm.removeItem(atPath: claudeSettings)

    // Two configurations whose settings files are two links to the same file of the dotfiles
    try! original.write(toFile: dotfiles + "/settings.json", atomically: true, encoding: .utf8)
    link(to: "settings.json")
    fresh(); linkStatusLine(script)
    check(statusCommand() == quoted, "the first link gets the status line")
    try! original.write(toFile: dotfiles + "/settings.json", atomically: true, encoding: .utf8)
    homes = Homes(claude: home + "/.claude-work", codex: nil)
    try! fm.createDirectory(atPath: claudeHome, withIntermediateDirectories: true)
    link(to: "settings.json")
    linkStatusLine(script)
    check(settings() == original, "a status line the user removed stays out when another link leads to the same file")
    try! fm.removeItem(atPath: claudeHome)
    homes = Homes()
    try! fm.removeItem(atPath: claudeSettings)
    fresh()

    // A configuration folder kept as a link to the one of the dotfiles, and later followed by its real path
    let realFolder = dotfiles + "/claude", linkedFolder = home + "/claude-linked"
    try! fm.createDirectory(atPath: realFolder, withIntermediateDirectories: true)
    try! fm.createSymbolicLink(atPath: linkedFolder, withDestinationPath: realFolder)
    func use(_ folder: String) { homes = Homes(claude: folder, codex: nil) }
    try! original.write(toFile: realFolder + "/settings.json", atomically: true, encoding: .utf8)
    use(linkedFolder); fresh(); linkStatusLine(script)
    use(realFolder); linkStatusLine(script)
    check(statusCommand() == quoted, "the status line added through the linked folder is the one its real path shows")
    check(unlinkEverywhere() && settings() == original, "the uninstall removes it once, though Allowance knows the file by two names")
    use(linkedFolder); fresh(); linkStatusLine(script)
    write(original)
    use(realFolder); linkStatusLine(script)
    check(settings() == original, "a status line the user removed stays out when the real path of the folder leads to the same file")
    homes = Homes()
    try! fm.removeItem(atPath: linkedFolder)
    try! fm.removeItem(atPath: realFolder)
    fresh()

    write(original)
    writeSettings("{\"changed\": true}", replacing: "{\"someone\": \"else\"}")
    check(settings() == original, "a file changed by someone else meanwhile is not overwritten")
    try! fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: claudeSettings)
    check(!writeSettings("{\"changed\": true}", replacing: "{}\n"), "a file that cannot be read is not taken for missing settings")
    try! fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: claudeSettings)
}

// MARK: - Moved configurations

func movedGroup() {
    let store = Store(), rollout = codexLog("rollout-a.jsonl")
    let moved = home + "/claude-work"
    let defaultSettings = home + "/.claude/settings.json", movedSettings = moved + "/settings.json"
    try! fm.createDirectory(atPath: moved + "/projects/p", withIntermediateDirectories: true)
    homes = Homes(claude: moved + "/", codex: home + "/codex-work/")
    check(claudeConfig == moved + "/.claude.json" && claudeSettings == movedSettings && codexDir == home + "/codex-work/sessions",
          "a moved configuration takes the account file, the settings and the Codex logs with it, written tidily")
    config(#"{"oauthAccount":{"accountUuid":"WORK"}}"#)
    check(claudeAccount() == .signedIn("WORK"), "the account is read from the moved configuration")

    fresh()
    homes = Homes()
    try! original.write(toFile: defaultSettings, atomically: true, encoding: .utf8)
    linkStatusLine(script)
    try! fm.moveItem(atPath: home + "/.claude", toPath: home + "/.claude-away")
    homes = Homes(claude: moved)
    try! original.write(toFile: movedSettings, atomically: true, encoding: .utf8)
    linkStatusLine(script)
    check(statusCommand() == quoted && Set(linkedSettings()) == [defaultSettings, movedSettings],
          "the moved configuration gets the status line too, with no default folder at all, and both files are remembered")
    try! fm.moveItem(atPath: home + "/.claude-away", toPath: home + "/.claude")
    unlinkStatusLine()
    linkStatusLine(script)
    check(statusCommand() == nil, "removed by the user in the moved configuration, it is not added back")
    write("{\n  \"statusLine\": {\"type\": \"command\", \"command\": \(jsonString(quoted))}\n}\n")
    homes = Homes()
    try! Data([0x7B, 0xFF, 0x7D]).write(to: URL(fileURLWithPath: movedSettings))
    check(!unlinkEverywhere() && statusCommand() == quoted, "a file that cannot be read stops the uninstall before anything is touched")
    try! "{\n  \"statusLine\": {\"type\": \"command\", \"command\": \(jsonString(quoted))}\n}\n".write(toFile: movedSettings, atomically: true, encoding: .utf8)
    check(unlinkEverywhere() && statusCommand() == nil && readJSON(movedSettings)?["statusLine"] == nil && settings() == original,
          "uninstall clears every file it linked, even without knowing the moved configuration")
    let ours = "{\n  \"statusLine\": {\"type\": \"command\", \"command\": \(jsonString(quoted))}\n}\n"
    write(ours)
    try! ours.write(toFile: movedSettings, atomically: true, encoding: .utf8)
    try! fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: moved)
    let movedFirst = [movedSettings, defaultSettings]
    check(!unlink([defaultSettings, movedSettings]) && settings() == ours && (try? String(contentsOfFile: movedSettings, encoding: .utf8)) == ours,
          "a write that fails puts back the files already cleaned")
    check(!unlink(movedFirst) && settings() == ours, "whatever the order")
    let editedMeanwhile = "{\n  \"theme\": \"dark\"\n}\n"
    let failedWithEdit = unlink([defaultSettings, movedSettings], write: { new, old, target in
        // The user edits the file already cleaned just before the write that fails
        if target != settingsTarget(defaultSettings) { write(editedMeanwhile) }
        return writeSettings(new, replacing: old, in: target)
    })
    check(!failedWithEdit && settings() == editedMeanwhile, "putting the files back never overwrites a change the user made in the meantime")
    write(ours)
    try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: moved)
    check(unlinkEverywhere() && statusCommand() == nil, "once the folder can be written again, the uninstall completes")

    for file in (try? fm.contentsOfDirectory(atPath: claudeSessionsDir)) ?? [] { try? fm.removeItem(atPath: claudeSessionsDir + "/" + file) }
    try? fm.removeItem(atPath: store.path(.claude))
    homes = Homes(claude: moved)
    func snapshot(_ name: String, _ s: Double, config: String?, folder: String?, observed: Double) {
        var j: [String: Any] = ["session": ["used_percentage": s, "resets_at": t0 + 3600], "updated": observed, "observed": observed, "started": t0 - 100]
        if let config { j["config"] = config }
        if let folder { j["folder"] = folder }
        writeJSON(j, to: claudeSessionsDir + "/\(name).json")
        store.reloadClaude()
    }
    let workHome = canonical(moved), baseHome = canonical(home + "/.claude"), otherHome = canonical(home) + "/claude-work-old"
    check(canonical(home + "/not-yet") == home + "/not-yet", "a folder that does not exist yet keeps the path as written")
    snapshot("work", 21, config: workHome, folder: workHome + "/projects/p", observed: now() - 50)
    check(store.usage[.claude]?.session?.percent == 21, "a session of the followed configuration counts")
    snapshot("personal", 64, config: baseHome, folder: baseHome + "/projects/p", observed: now() - 40)
    check(store.usage[.claude]?.session?.percent == 21, "a session of another configuration never mixes in")
    snapshot("lookalike", 88, config: otherHome, folder: otherHome + "/projects/p", observed: now() - 30)
    check(store.usage[.claude]?.session?.percent == 21, "a configuration whose name starts like the followed one is still another one")
    snapshot("unknown-config", 45, config: nil, folder: workHome + "/projects/p", observed: now() - 20)
    check(store.usage[.claude]?.session?.percent == 45, "a transcript in the followed folder is enough when the configuration is unknown")
    snapshot("lookalike-folder", 47, config: nil, folder: otherHome + "/projects/p", observed: now() - 18)
    check(store.usage[.claude]?.session?.percent == 45, "a transcript in a folder whose name starts like the followed one is not")
    snapshot("transcripts-moved", 52, config: workHome, folder: canonical(home) + "/elsewhere/p", observed: now() - 10)
    check(store.usage[.claude]?.session?.percent == 52, "running with the followed configuration is enough, wherever the transcript lives")
    snapshot("nested", 61, config: workHome + "/nested", folder: workHome + "/nested/projects/p", observed: now() - 8)
    check(store.usage[.claude]?.session?.percent == 52, "a configuration nested inside the followed one is another one")
    snapshot("conflict", 62, config: baseHome, folder: workHome + "/projects/p", observed: now() - 6)
    check(store.usage[.claude]?.session?.percent == 52, "when the configuration is known, it decides alone")
    snapshot("earlier-build", 33, config: nil, folder: nil, observed: now() - 4)
    check(store.usage[.claude]?.session?.percent == 52, "a snapshot from an earlier build is not taken for a moved configuration")
    homes = Homes()
    store.reloadClaude()
    check(store.usage[.claude]?.session?.percent == 33, "a snapshot from an earlier build still counts for the default configuration")
    snapshot("from-the-future", 99, config: baseHome, folder: baseHome + "/projects/p", observed: now() + 3600)
    check(store.usage[.claude]?.session?.percent == 33, "a reading dated in the future never outranks the present")
    snapshot("far-future", 98, config: baseHome, folder: baseHome + "/projects/p", observed: now() + 3 * 86400)
    snapshot("week-old", 12, config: baseHome, folder: baseHome + "/projects/p", observed: now() - 7 * 86400)
    snapshot("too-old", 13, config: baseHome, folder: baseHome + "/projects/p", observed: now() - 9 * 86400)
    // What a folder redirected elsewhere might hold: someone else's file, a symbolic link, a folder, an unreadable file
    writeJSON(["theme": "dark"], to: claudeSessionsDir + "/settings.json")
    writeJSON(["observed": 0.0, "note": "kept by another app"], to: claudeSessionsDir + "/other.json")
    let outside = home + "/outside.json"
    try! fm.copyItem(atPath: claudeSessionsDir + "/too-old.json", toPath: outside)
    try! fm.createSymbolicLink(atPath: claudeSessionsDir + "/linked.json", withDestinationPath: outside)
    let foreign: [[String: Any]] = [
        ["observed": 0, "session": NSNull()], ["observed": 0, "weekly": "Monday"],
        ["observed": 0, "session": ["used_percentage": -1]], ["session": ["used_percentage": 3]],
        ["observed": true, "weekly": ["used_percentage": 3]]
    ]
    for (i, json) in foreign.enumerated() { writeJSON(json, to: claudeSessionsDir + "/foreign\(i).json") }
    writeJSON(["observed": 0, "weekly": ["used_percentage": 3]], to: claudeSessionsDir + "/week-only.json")
    try! fm.createDirectory(atPath: claudeSessionsDir + "/folder.json", withIntermediateDirectories: true)
    fm.createFile(atPath: claudeSessionsDir + "/unreadable.json", contents: Data("not json".utf8))
    store.pruneSessions()
    for i in foreign.indices {
        check(fm.fileExists(atPath: claudeSessionsDir + "/foreign\(i).json"), "pruning requires a numeric observation and a readable window (foreign\(i))")
    }
    check(!fm.fileExists(atPath: claudeSessionsDir + "/week-only.json"), "a weekly window alone identifies an old snapshot")
    for i in foreign.indices { try? fm.removeItem(atPath: claudeSessionsDir + "/foreign\(i).json") }
    check(["settings.json", "other.json", "folder.json", "unreadable.json"].allSatisfy { fm.fileExists(atPath: claudeSessionsDir + "/" + $0) }
          && (try? fm.destinationOfSymbolicLink(atPath: claudeSessionsDir + "/linked.json")) != nil,
          "pruning removes only snapshots: never another file, a link, a folder or a file it cannot read")
    for name in ["settings.json", "other.json", "linked.json", "folder.json", "unreadable.json"] { try? fm.removeItem(atPath: claudeSessionsDir + "/" + name) }
    check(!fm.fileExists(atPath: claudeSessionsDir + "/far-future.json") && fm.fileExists(atPath: claudeSessionsDir + "/from-the-future.json"),
          "a reading days in the future is removed, a slightly early one waits")
    check(!fm.fileExists(atPath: claudeSessionsDir + "/too-old.json") && fm.fileExists(atPath: claudeSessionsDir + "/week-old.json"),
          "a snapshot is removed after eight days, a week old one stays")
    writeJSON(["accountSince": now() + 3600, "observed": now() - 100, "updated": now() - 100], to: store.path(.claude))
    let correction = now() - 30
    store.settleFutureTimes(at: correction)
    session("after-clock-fix", 44, nil, observed: correction + 20, started: correction + 5)
    store.load()
    check(store.cutoff(.claude) == correction && store.usage[.claude]?.session?.percent == 44,
          "a session started after the clock correction but before the next load survives the fixed cutoff")
    let codexBefore = readJSON(store.path(.codex))
    writeJSON(["empty": true, "observed": now() + 120, "updated": now() + 120, "accountSince": now() + 120], to: store.path(.codex))
    store.load()
    let fixed = readJSON(store.path(.codex))!
    check((fixed["accountSince"] as? Double ?? .infinity) <= now() && (fixed["observed"] as? Double ?? .infinity) <= now()
          && (fixed["updated"] as? Double ?? .infinity) <= now(), "even a small clock correction fixes both times of a hidden service on disk")
    writeJSON(["empty": true, "observed": now() + 3600, "updated": now() + 3600, "accountSince": 0.0], to: store.path(.codex))
    store.load()
    store.storeCodex(windows(11, 12).merging(["updated": now() + 1]) { $1 }, from: rollout)
    check(store.usage[.codex]?.session?.percent == 11, "a hidden service can return with an event after the clock correction")
    if let codexBefore { writeJSON(codexBefore, to: store.path(.codex)) } else { try? fm.removeItem(atPath: store.path(.codex)) }
    let fractional = now() - 50.6
    writeJSON(["accountSince": fractional, "observed": now() - 100, "updated": now() - 100], to: store.path(.claude))
    var sameSecond: [String: Any] = ["session": ["used_percentage": 46.0, "resets_at": t0 + 3600], "updated": now(), "observed": now() + 10,
                                     "started": fractional.rounded(.down), "config": baseHome]
    writeJSON(sameSecond, to: claudeSessionsDir + "/same-second.json")
    store.reloadClaude()
    check(store.usage[.claude]?.session?.percent == 46, "a session started in the same second as the switch still counts")
    sameSecond["started"] = fractional.rounded(.down) - 1
    writeJSON(sameSecond, to: claudeSessionsDir + "/same-second.json")
    store.reloadClaude()
    check(store.usage[.claude]?.session?.percent != 46, "a session started the second before the switch does not")
    for file in (try? fm.contentsOfDirectory(atPath: claudeSessionsDir)) ?? [] { try? fm.removeItem(atPath: claudeSessionsDir + "/" + file) }
    try? fm.removeItem(atPath: store.path(.claude))
    // An earlier status line dated its idle session with the time it ran, 10 minutes after its last answer
    writeJSON(["session": ["used_percentage": 30.0, "resets_at": t0 + 3600], "updated": now(), "observed": now() - 600, "started": now() - 900,
               "config": baseHome], to: claudeSessionsDir + "/idle.json")
    store.reloadClaude()
    check(store.usage[.claude]?.session?.percent == 30 && store.age(.claude) > 590 && store.age(.claude) < 610,
          "a status line run alone does not make old numbers fresh: their age is when they were seen")
}

// MARK: - From a check to the item

func checksGroup() {
    let store = Store()
    // A moved configuration with an account signed in, which the tests below follow and leave
    let moved = home + "/claude-work"
    try! fm.createDirectory(atPath: moved + "/projects/p", withIntermediateDirectories: true)
    homes = Homes(claude: moved)
    config(#"{"oauthAccount":{"accountUuid":"WORK"}}"#)
    homes = Homes()
    let workHome = canonical(moved)

    // These tests start no app and no menu bar item, and use only the files in the test home and the synchronous
    // answers of the missing tools.
    MainActor.assumeIsolated {
        let app = AppDelegate()
        app.idleSeconds = { 0 }
        defer { tearDown(app) }
        let end = app.checkingUntil
        app.redraw(at: end.addingTimeInterval(-1))
        check(kind(app.state(at: end.addingTimeInterval(-1))) == "checking" && app.resetTimer?.fireDate == end
              && (app.resetTimer?.tolerance ?? .infinity) <= 5, "the first checks have a short timer even when discovery stalls")
        app.checked(.codex)
        app.redraw(at: end)
        app.checked(.claude)
        check(kind(app.state(at: end)) == "noData" && app.resetTimer?.fireDate == end.addingTimeInterval(60)
              && app.neutralUntil == end.addingTimeInterval(60), "the last answer after the timeout cannot restart the neutral minute")
        app.redraw(at: end.addingTimeInterval(60))
        check(kind(app.state(at: end.addingTimeInterval(60))) == "hidden" && app.resetTimer == nil,
              "the item hides at the end of the neutral minute without another wake-up")

        let first = moment(600)
        app.store.usage[.codex] = reading(6, 8, updated: first.timeIntervalSince1970)
        app.networkUp = false
        app.redraw(at: moment(720))
        check(app.lastDrawn == showing(.codex, 6, 8) && justPast(app.resetTimer?.fireDate.timeIntervalSince(first), 120),
              "the picture and the next wake-up agree at exactly two minutes")
        app.redraw(at: moment(721))
        check(app.lastDrawn == dashed(.codex) && app.resetTimer?.fireDate == moment(780),
              "dashes wake VoiceOver at the next minute of the reading")
        app.redraw(at: moment(780))
        check(app.resetTimer?.fireDate == moment(840), "at the minute itself the next minute is scheduled")
        let clock = app.clock
        check(clock.timeInterval + clock.tolerance <= 20, "the clock starts a check within 20 seconds of the numbers turning a minute old")
        clock.invalidate()
        app.networkUp = true
        app.redraw(at: moment(700))
        check(app.lastDrawn == dashed(.codex), "a clock change cannot restore the numbers behind dashes")
        app.store.usage[.codex] = reading(6, 8, updated: moment(701).timeIntervalSince1970)
        app.redraw(at: moment(701))
        check(app.lastDrawn == showing(.codex, 6, 8), "a new file observation ends the dashes without a live reply")
        app.redraw(at: moment(3600))
        check(app.lastDrawn == showing(.codex, 0, 8) && spoken(app.state(at: moment(3600)), now: moment(3600)).contains("0%")
              && app.resetTimer?.fireDate == moment(86400), "the bar and VoiceOver use the same reset instant")
        app.redraw(at: moment(86400))
        check(app.lastDrawn == barSignature(.hidden), "expiration of the final window hides the service at the render time")
    }

    MainActor.assumeIsolated {
        let app = AppDelegate()
        app.idleSeconds = { 0 }
        defer { tearDown(app) }
        app.store.usage[.codex] = reading(2, 4, updated: now() - 181)
        app.networkChanged(true)
        check(app.lastDrawn == showing(.codex, 2, 4), "the initial online path is not a reconnection")
        app.store.usage[.codex] = reading(2, 4)
        app.fetching.insert(.codex)
        app.networkChanged(false)
        app.networkChanged(true)
        check(app.lastDrawn == showing(.codex, 2, 4), "a short interruption on fresh numbers does not start dashes")
        app.networkChanged(false)
        app.store.usage[.codex] = reading(2, 4, updated: now() - 181)
        app.networkChanged(true)
        app.received(.failed, for: .codex, generation: app.generation)
        check(app.lastDrawn == dashed(.codex) && app.checks[.codex]?.failures == 1, "an outstanding request failing after reconnection cannot lift dashes")
    }

    // The open menu, through the morning a Mac came back online with the menu open
    MainActor.assumeIsolated {
        let app = AppDelegate()
        app.idleSeconds = { 0 }
        defer { tearDown(app) }
        app.checking.removeAll()
        app.optionHeld = { false }
        let menu = NSMenu()
        func open() {
            app.menuNeedsUpdate(menu)
            app.menuWillOpen(menu)
        }
        func date(_ t: Double) -> Date { Date(timeIntervalSince1970: t) }
        func views() -> [NSView] { menu.items.compactMap(\.view) }
        func fields(_ view: NSView) -> [NSTextField] { view.subviews.compactMap { $0 as? NSTextField } }
        func frames() -> [NSRect] { views().flatMap { [$0.frame] + fields($0).map(\.frame) } }
        // The visible texts of the row that starts with the name of the service, that is the name and then the age
        func heading(_ service: Service) -> [String]? {
            views().map { fields($0).filter { !$0.isHidden }.map(\.stringValue) }.first { $0.first == service.name }
        }
        // The size a text needs, measured on a label of its own with the same font
        func needed(_ field: NSTextField) -> NSSize {
            let probe = NSTextField(labelWithString: field.stringValue)
            probe.font = field.font
            probe.sizeToFit()
            return probe.frame.size
        }
        // Where the ink of a label ends, in points from its left edge
        func inkEnd(_ label: NSTextField) -> CGFloat {
            let rep = label.bitmapImageRepForCachingDisplay(in: label.bounds)!
            label.cacheDisplay(in: label.bounds, to: rep)
            let columns = (0..<rep.pixelsWide).filter { x in (0..<rep.pixelsHigh).contains { (rep.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.3 } }
            return CGFloat((columns.last ?? 0) + 1) * label.bounds.width / CGFloat(rep.pixelsWide)
        }
        // Every text fits its label, and an age sits on the baseline of the name, aligned to the right
        func fits() -> Bool {
            views().allSatisfy { view in
                let f = fields(view)
                return f.allSatisfy { needed($0).width <= $0.frame.width && needed($0).height <= $0.frame.height }
                    && (f.count < 2 || f[0].frame.maxX <= f[1].frame.minX && f[1].alignment == .right
                        && abs((f[0].frame.maxY - f[0].firstBaselineOffsetFromTop) - (f[1].frame.maxY - f[1].firstBaselineOffsetFromTop)) < 0.5)
            }
        }
        let start = now(), later = start + 30
        // Both limits at 100%, with long countdowns, close to 23h 59m and 99d 59m, and numbers from the given moment
        func full(updated: Double) -> Usage {
            Usage(["session": ["used_percentage": 100, "resets_at": later + 86_340], "weekly": ["used_percentage": 100, "resets_at": later + 99 * 86_400 + 3540],
                   "updated": updated])
        }
        app.networkUp = false
        app.store.usage = [.claude: Usage(["session": ["used_percentage": 0], "weekly": ["used_percentage": 95], "updated": start - 600])]
        open()
        let items = menu.items.map(ObjectIdentifier.init), opened = frames(), timer = app.menuTimer
        check(heading(.claude)?.count == 2 && heading(.claude)?.last?.hasPrefix(String(format: L("Not updated for %@"), "")) == true && views().count == 3,
              "offline with numbers to show, the age stands next to the name of the service, and no other row repeats it")

        let fresh = full(updated: later)
        app.networkUp = true
        app.store.usage = [.claude: fresh, .codex: reading(6, 8)]
        app.redraw(at: date(later))
        let texts = menuTexts(menu)
        check(menu.items.map(ObjectIdentifier.init) == items && frames() == opened && heading(.claude) == [Service.claude.name] && heading(.codex) == nil
              && texts.contains("\(L("5-hour limit")): 100% (\(resetPhrase(until: date(later + 86_340), from: date(later))))")
              && texts.contains("\(L("Weekly")): 100% (\(resetPhrase(until: date(later + 99 * 86_400 + 3540), from: date(later))))"),
              "when the connection comes back with the menu open, the new numbers take the old ones' place in the same rows, the age goes, and a new service waits")
        app.updateOpenMenu(at: date(later + 60))
        check(menuTexts(menu).contains("\(L("5-hour limit")): 100% (\(resetPhrase(until: date(later + 86_340), from: date(later + 60))))")
              && menuTexts(menu).contains("\(L("Weekly")): 100% (\(resetPhrase(until: date(later + 99 * 86_400 + 3540), from: date(later + 60))))"),
              "while the menu stays open, both countdowns follow the clock")
        let fitsFresh = fits()

        // An age close to 99d 23h
        let old = full(updated: later - 99 * 86_400 - 82_800)
        app.networkUp = false
        app.store.usage[.claude] = old
        app.redraw(at: date(later))
        check(menu.items.map(ObjectIdentifier.init) == items && frames() == opened && heading(.claude)?.last == staleness(old, now: date(later)),
              "when the network goes with the menu open, the age appears next to the name, in the row it already had")
        check(fitsFresh && fits(), "every text fits the row it was given at opening, the longest countdown and age included, the age on the right")
        let row = views().first { fields($0).first?.stringValue == Service.claude.name } ?? NSView()
        let before = fields(row).map(\.frame), ink = fields(row).last.map(inkEnd) ?? 0
        row.setFrameSize(NSSize(width: row.frame.width + 100, height: row.frame.height))
        let after = fields(row)
        check(before.count == 2 && after[1].frame.width == before[1].width + 100 && after[1].frame.maxX == row.frame.width - app.rowInset
              && after[0].frame == before[0] && abs(inkEnd(after[1]) - ink - 100) < 1,
              "in a menu wider than the row, the age gains the room and its text still ends at the right edge, where the shortcuts end")
        row.setFrameSize(NSSize(width: row.frame.width - 100, height: row.frame.height))

        // What a sign-out leaves behind, that is a record with no limits
        app.store.usage[.claude] = Usage([:])
        app.redraw(at: date(later))
        check(heading(.claude) == [Service.claude.name, L("Not available")] && menuTexts(menu).contains("\(L("5-hour limit")): –")
              && menuTexts(menu).contains("\(L("Weekly")): –") && !menuTexts(menu).contains { $0.contains("100%") },
              "a service that leaves the bar with the menu open stays there as not available, with dashes instead of its old numbers")
        let running = timer?.isValid == true
        app.menuDidClose(menu)
        check(running && timer?.isValid == false && app.menuTimer == nil, "the menu has a timer that updates it while open, stopped when it closes")

        open()
        check(heading(.claude) == nil && heading(.codex) == [Service.codex.name], "at the next opening the menu has the services of the bar, a new one included")
        app.store.usage[.codex] = full(updated: later - 3600)
        app.redraw(at: date(later))
        check(heading(.codex)?.count == 2 && fits(), "an age that appears after a menu opened with current numbers fits the room kept for it")

        app.store.usage = [:]
        app.neutralUntil = .distantPast
        app.redraw(at: Date())
        let rings = app.lastDrawn == barSignature(.neutral(.offline))
        app.store.usage[.codex] = reading(6, 8)
        app.redraw(at: Date())
        let back = app.lastDrawn == showing(.codex, 6, 8)
        app.store.usage = [:]
        app.redraw(at: Date())
        app.menuDidClose(menu)
        check(rings && back && app.lastDrawn == barSignature(.hidden),
              "with the menu open, an item with nothing left to show keeps the rings instead of old numbers, and hides once the menu closes")

        app.networkUp = true
        app.checking = Set(Service.allCases)
        app.checkingUntil = Date().addingTimeInterval(30)
        open()
        let checking = menuTexts(menu).contains(spoken(Neutral.checking))
        app.networkUp = false
        app.redraw(at: Date())
        check(checking && menuTexts(menu).contains(spoken(Neutral.offline)) && !menuTexts(menu).contains(spoken(Neutral.checking)) && fits(),
              "with no numbers, the heading of the open menu follows the state, from a check to no connection")
        app.menuDidClose(menu)

        // A plan without the 5-hour window has its week alone in the menu, as in the bar
        app.networkUp = true
        app.checking.removeAll()
        app.store.usage = [.claude: Usage(["session": NSNull(), "weekly": ["used_percentage": 42, "resets_at": now() + 86_400], "updated": now()]),
                           .codex: reading(6, 8, updated: now())]
        open()
        let weekOnly = menuTexts(menu)
        check(heading(.claude) == [Service.claude.name] && weekOnly.filter { $0.hasPrefix(L("5-hour limit")) }.count == 1
              && weekOnly.contains { $0.hasPrefix("\(L("5-hour limit")): 6%") } && weekOnly.contains { $0.hasPrefix("\(L("Weekly")): 42%") }
              && fits(), "a plan without the 5-hour window has only its week in the menu, while the other service keeps both rows")
        app.menuDidClose(menu)
    }

    MainActor.assumeIsolated {
        let app = AppDelegate()
        app.idleSeconds = { 0 }
        defer { tearDown(app) }
        app.tools = Tools()
        app.refreshAll()
        check(app.checks.isEmpty, "discovery cannot launch a check until the first network path arrives")
        app.networkChanged(false)
        check(app.checking.isEmpty && kind(app.state(at: Date())) == "offline", "starting offline ends the wait for answers")
        app.screensSlept()
        app.store.usage[.codex] = reading(3, 5, updated: now() - 181)
        app.networkChanged(true)
        check(app.lastDrawn == dashed(.codex) && app.checks[.codex]?.started == nil,
              "reconnection in sleep remembers numbers that went stale without a render")
        app.fetching.insert(.claude)
        app.screensWoke()
        check(app.lastDrawn == dashed(.codex) && app.checks[.codex]?.failures == 1, "a failed wake check keeps the dashes")
        app.woke()
        check(app.checks[.codex]?.failures == 1, "the second wake notification does not check twice")
        app.lastAutoRefresh = Date().addingTimeInterval(10)
        app.woke()
        check(app.checks[.codex]?.failures == 2, "a wake time in the future cannot prevent a refresh")
        app.screensSlept()
        app.clockReference.wall.addTimeInterval(3600)
        app.neutralUntil = Date().addingTimeInterval(3650)
        app.checkingUntil = Date().addingTimeInterval(3620)
        app.clockChanged()
        check((15...21).contains(app.checkingUntil.timeIntervalSinceNow) && (45...51).contains(app.neutralUntil.timeIntervalSinceNow),
              "a clock correction preserves the time left on the rings and the neutral minute")
        check(app.checks[.codex]?.started == nil && app.checks[.codex]?.answered == nil && Date().timeIntervalSince(app.lastAutoRefresh) > 3600,
              "a clock correction clears both schedules even in sleep")
    }

    MainActor.assumeIsolated {
        let app = AppDelegate()
        app.idleSeconds = { 0 }
        defer { tearDown(app); homes = Homes() }
        let old = Tools(homes: Homes(codex: home + "/one"))
        let new = Tools(homes: Homes(claude: moved, codex: home + "/two"))
        app.networkChanged(true)
        app.resolved(old)
        check(app.checks[.codex]?.failures == 1, "an immediate failure on first discovery counts once")
        app.stopWatching()
        try! fm.moveItem(atPath: claudeSessionsDir, toPath: home + "/old-snapshots")
        let missedLive = readJSON(app.store.path(.claude))
        writeJSON(windows(41, 42).merging(["updated": now(), "observed": now()]) { $1 }, to: app.store.path(.claude))
        app.resolved(old)
        check(fm.fileExists(atPath: claudeSessionsDir) && app.checks[.codex]?.failures == 1,
              "the next discovery retries an absent watch without repeating the checks")
        check(app.stream != nil && app.store.usage[.claude]?.session?.percent == 41, "a watch started late reads once what it missed")
        if let missedLive { writeJSON(missedLive, to: app.store.path(.claude)) } else { try? fm.removeItem(atPath: app.store.path(.claude)) }
        app.store.reloadClaude()
        app.store.save(windows(5, 6).merging(["updated": now() - 300, "account": "A"]) { $1 }, as: .codex)
        let previous = app.generation
        app.received(.failed, for: .codex, generation: previous)
        app.received(.noLimits(account: "A"), for: .codex, generation: previous)
        check((app.checks[.codex]?.failures ?? 0) >= 2 && app.lastDrawn == dashed(.codex),
              "a single report without limits cannot undo two failed checks")
        app.fetching.insert(.codex)
        app.screensSlept()
        app.lastAutoRefresh = Date()
        app.resolved(new)
        check(app.checks[.codex]?.started == nil && app.checks[.codex]?.answered == nil && app.checks[.codex]?.failures == 0
              && app.store.noLimitsBefore.isEmpty && Date().timeIntervalSince(app.lastAutoRefresh) > 3600 && app.lastDrawn == dashed(.codex),
              "switching folders forgets the old checks but cannot revive the very same saved numbers")
        check(app.fetching == [.codex], "a request still running keeps its place, so no second one starts beside it")
        app.received(.noLimits(account: nil), for: .codex, generation: previous)
        check(app.lastDrawn == dashed(.codex) && app.store.usage[.codex]?.session?.percent == 5 && app.fetching.isEmpty,
              "a reply for the previous configuration cannot sign out the new one, and frees the place for the next check")
        try? fm.removeItem(atPath: app.store.path(.claude))
        writeJSON(["config": workHome, "started": t0 - 500, "observed": t0 - 300, "session": ["used_percentage": 42]],
                  to: claudeSessionsDir + "/work.json")
        app.store.reloadClaude()
        expect(app.store.usage[.claude]?.session?.percent, 42, "the moved configuration shows its own reading")
        app.screensWoke()
        expect(app.checks[.claude]?.doubted, Date(timeIntervalSince1970: t0 - 300), "an account without a live check leaves old file numbers unconfirmed")
        app.resolved(old)
        check(app.checks[.codex]?.failures == 1 && app.checks[.codex]?.started != nil,
              "changing folders while awake starts a check immediately")
        check(app.checks[.claude]?.doubted == nil, "doubt from another configuration cannot attach to a different reading")
        let current = app.generation
        app.received(.noLimits(account: "A"), for: .codex, generation: current)
        app.received(.noLimits(account: "A"), for: .codex, generation: current)
        check(app.checks[.codex]?.failures == 0 && app.store.usage[.codex]?.visible(at: Date()) == false,
              "the confirmation that hides a service ends the failures")
        app.received(.accountOnly("A"), for: .codex, generation: current)
        app.received(.noLimits(account: "A"), for: .codex, generation: current)
        check(app.checks[.codex]?.failures == 2, "neither an account alone nor an unconfirmed reply settles a check just because the bar was empty")
        app.received(.accountOnly("B"), for: .codex, generation: current)
        check(app.checks[.codex]?.failures == 0, "an account switch ends the previous account's failures")
        app.received(.failed, for: .codex, generation: current)
        app.received(.limits(windows(9, 10).merging(["updated": now()]) { $1 }, account: "B"), for: .codex, generation: current)
        check(app.checks[.codex]?.failures == 0 && app.lastDrawn == showing(.codex, 9, 10), "new live numbers end the failures and the dashes")
    }

    // With the screens asleep a discovery starts no check, so the default configuration keeps its own reading on screen
    try? fm.removeItem(atPath: store.path(.claude))
    for key in prefs.dictionaryRepresentation().keys where key.hasPrefix("doubted.") { prefs.removeObject(forKey: key) }
    MainActor.assumeIsolated {
        let app = AppDelegate()
        app.idleSeconds = { 0 }
        defer { tearDown(app); homes = Homes() }
        app.screensSlept()
        writeJSON(["config": workHome, "started": t0 - 500, "observed": t0 - 300, "session": ["used_percentage": 42]],
                  to: claudeSessionsDir + "/work.json")
        session("base", 17, nil, observed: t0 - 400, started: t0 - 900)
        app.resolved(Tools(homes: Homes(claude: moved)))
        expect(app.store.usage[.claude]?.session?.percent, 42, "the moved configuration shows its own reading")
        app.checks[.claude]?.doubt(app.store.usage[.claude]?.updated(at: Date()))
        expect(app.checks[.claude]?.doubted, Date(timeIntervalSince1970: t0 - 300), "a failed check doubts the reading on screen")
        app.resolved(Tools(homes: Homes()))
        expect(app.store.usage[.claude]?.session?.percent, 17, "back in the default configuration its own reading is shown")
        check(app.checks[.claude]?.doubted == nil, "the doubt of one reading does not follow the discovery onto another")
        try? fm.removeItem(atPath: claudeSessionsDir + "/base.json")
    }

    MainActor.assumeIsolated {
        let app = AppDelegate()
        app.idleSeconds = { 0 }
        defer { tearDown(app) }
        app.networkChanged(true)
        fm.createFile(atPath: claudeLiveOff, contents: nil)
        let suspendedAt = now() - 110
        app.store.usage[.claude] = reading(2, 4, updated: suspendedAt)
        app.redraw(at: Date())
        check(app.current(.claude, at: Date()) && !app.current(.claude, at: Date().addingTimeInterval(15)),
              "while the live check is suspended, Claude numbers turn to dashes past two minutes")
        check(justPast(app.resetTimer.map { $0.fireDate.timeIntervalSince1970 - suspendedAt }, 120),
              "while the live check is suspended, the bar wakes at the two minute boundary")
        try? fm.removeItem(atPath: claudeLiveOff)
        app.store.usage[.claude] = nil
        app.checks[.claude] = nil

        app.store.save(windows(6, 7).merging(["updated": now() - 600, "account": "R"]) { $1 }, as: .codex)
        app.received(.failed, for: .codex, generation: app.generation)
        check(app.lastDrawn == dashed(.codex), "a first failed check on numbers 10 minutes old turns them to dashes at once")

        // A new `AppDelegate` restores the doubt for the same configuration
        let again = AppDelegate()
        again.idleSeconds = { 0 }
        defer { tearDown(again) }
        again.store.load()
        again.resolved(Tools(homes: homes))
        again.redraw(at: Date())
        check(again.checks[.codex]?.doubted != nil && again.lastDrawn == dashed(.codex), "dashes outlive a restart of the app")
        app.store.save(windows(6, 7).merging(["updated": now(), "account": "R"]) { $1 }, as: .codex)
        again.store.load()
        again.redraw(at: Date())
        check(again.lastDrawn == showing(.codex, 6, 7), "newer numbers end the restored dashes")

        again.store.usage[.codex] = reading(8, 9, updated: now())
        again.screensSlept()
        again.woke()
        check(again.lastDrawn == showing(.codex, 8, 9), "a wake redraws even when no check may start")
        again.nextResolve = Date().addingTimeInterval(3600)
        let planned = again.nextResolve
        again.clockReference = (wall: Date().addingTimeInterval(-600), steady: ContinuousClock.now)
        again.clockChanged()
        check(abs(again.nextResolve.timeIntervalSince(planned) - 600) < 2, "the next discovery moves with a clock correction")

        // The clock ran 3 days ahead when the doubt was saved, and it was corrected while Allowance was closed
        let corrected = AppDelegate()
        corrected.idleSeconds = { 0 }
        defer { tearDown(corrected) }
        prefs.set(now() + 3 * 86400, forKey: corrected.doubtKey(.codex))
        app.store.save(windows(6, 7).merging(["updated": now() - 30, "account": "R"]) { $1 }, as: .codex)
        corrected.store.load()
        corrected.resolved(Tools(homes: homes))
        corrected.redraw(at: Date())
        check(corrected.lastDrawn == dashed(.codex), "a reading from before the launch keeps the dashes of a doubt saved ahead of the clock")
        app.store.save(windows(6, 7).merging(["updated": now() + 1, "account": "R"]) { $1 }, as: .codex)
        corrected.store.load()
        corrected.redraw(at: Date())
        check(corrected.lastDrawn == showing(.codex, 6, 7), "a reading newer than the launch ends a doubt saved ahead of the clock")
        for key in prefs.dictionaryRepresentation().keys where key.hasPrefix("doubted.") { prefs.removeObject(forKey: key) }
    }

    // A Claude session dated a little ahead keeps the bar visible after a sign-out was saved, so the check isn't settled
    for file in (try? fm.contentsOfDirectory(atPath: claudeSessionsDir)) ?? [] { try? fm.removeItem(atPath: claudeSessionsDir + "/" + file) }
    homes = Homes()
    writeJSON(windows(10, 20).merging(["account": "Z", "updated": now() - 10, "observed": now() - 10]) { $1 }, to: store.path(.claude))
    writeJSON(["session": ["used_percentage": 12.0, "resets_at": t0 + 3600], "updated": now() + 100, "observed": now() + 100,
               "started": now() + 50, "config": canonical(home + "/.claude")], to: claudeSessionsDir + "/ahead.json")
    let signOutSettled = store.apply(.noLimits(account: nil), to: .claude)
    check(!signOutSettled && store.usage[.claude]?.visible(at: Date()) == true, "a sign out saved while a session still shows numbers does not settle the check")
    try? fm.removeItem(atPath: claudeSessionsDir + "/ahead.json")
    try? fm.removeItem(atPath: store.path(.claude))

    // One point can be rounding only between sources that report the same window
    func observation(_ name: String, _ percent: Double, _ time: Any?, reset: Double = t0 + 3600,
                     config: String? = canonical(claudeHome), started: Double = t0 - 600) {
        let path = name == "live" ? store.path(.claude) : claudeSessionsDir + "/" + name + ".json"
        var data: [String: Any] = ["session": ["used_percentage": percent, "resets_at": reset], "started": started]
        data["observed"] = time
        data["config"] = config
        writeJSON(data, to: path)
        store.reloadClaude()
    }
    let shot = claudeSessionsDir + "/shot.json", middleShot = claudeSessionsDir + "/middle.json"
    observation("shot", 85, t0 - 50)
    for gap in [Store.sameWindow - 1, Store.sameWindow, Store.sameWindow + 1] {
        observation("live", 84, t0 - 10, reset: t0 + 3600 + gap)
        expect(store.usage[.claude]?.session?.percent, gap < Store.sameWindow ? 85 : 84,
               "resets \(gap) seconds apart are the same window only below the tolerance")
    }
    observation("live", 84, t0 - 10)
    observation("middle", 84, t0 - 30)
    check(store.usage[.claude]?.session?.percent == 84, "only the latest snapshot can raise a live reading")
    // A comparable live record that reports only the week leaves the session to the two snapshots alone
    writeJSON(["weekly": ["used_percentage": 50.0, "resets_at": t0 + 86400], "observed": t0 - 5, "config": canonical(claudeHome)],
              to: store.path(.claude))
    store.reloadClaude()
    check(store.usage[.claude]?.session?.percent == 84, "two snapshots cannot round one another up")
    observation("live", 85, t0 - 60)
    observation("shot", 84, t0 - 10)
    for value in [94.0, 80] {
        observation("middle", value, t0 - 30)
        check(store.usage[.claude]?.session?.percent == 84, "an intervening \(value) breaks the rounding comparison")
    }
    observation("middle", 94, t0 - 30, reset: t0 + 7200)
    check(store.usage[.claude]?.session?.percent == 85, "another window in between does not break the comparison")
    try! fm.removeItem(atPath: middleShot)
    for other in [nil, home + "/elsewhere"] {
        observation("live", 85, t0 - 50, config: other)
        check(store.usage[.claude]?.session?.percent == 84, "an unknown or different live configuration cannot raise a snapshot (\(other ?? "none"))")
        observation("shot", 85, t0 - 50)
        observation("live", 84, t0 - 10, config: other)
        check(store.usage[.claude]?.session?.percent == 84, "a live reading of uncertain origin cannot be raised either (\(other ?? "none"))")
        observation("shot", 84, t0 - 10)
    }
    observation("live", 84, t0 - 10)
    observation("shot", 85, t0 - 50, config: home + "/elsewhere")
    check(store.usage[.claude]?.session?.percent == 84, "a snapshot from another configuration cannot supply the extra point")
    for time: Any? in [nil, true, "yesterday", t0 + 3600] {
        observation("shot", 85, time)
        check(store.usage[.claude]?.session?.percent == 84, "a comparison needs a valid observation on the snapshot (\(String(describing: time)))")
    }
    observation("shot", 85, t0 - 50, reset: t0 - 10)
    observation("live", 84, t0 - 10, reset: t0 + 250)
    check(store.usage[.claude]?.session?.percent == 84, "an expired snapshot cannot raise a live window")
    let aliasHome = home + "/alias"
    try! fm.createSymbolicLink(atPath: aliasHome, withDestinationPath: moved)
    homes = Homes(claude: aliasHome)
    observation("shot", 85, t0 - 50)
    store.apply(.limits(windows(84, 84), account: "A"), to: .claude)
    check(readJSON(store.path(.claude))?["config"] as? String == canonical(claudeHome) && store.usage[.claude]?.session?.percent == 85,
          "live limits record the physical configuration for comparison")
    store.apply(.limits(windows(84, 84), account: "B"), to: .claude)
    check(store.usage[.claude]?.session?.percent == 84, "an account switch also rules out rounding from old sessions")
    homes = Homes()
    try! fm.removeItem(atPath: store.path(.claude))

    // Only a fallback snapshot still running can give the pair its age, even without a new file event
    observation("shot", 45, t0 - 400, reset: t0 + 60)
    writeJSON(["weekly": ["used_percentage": 21, "resets_at": t0 + 7200], "observed": t0, "started": t0 - 600],
              to: middleShot)
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        app.networkUp = false
        app.checking = []
        app.store.reloadClaude()
        app.redraw(at: at)
        check(app.lastDrawn == dashed(.claude) && app.store.age(.claude, at: at) == 400 && app.resetTimer?.fireDate == moment(20),
              "two active windows take the age of the older one")
        app.redraw(at: moment(60))
        check(app.lastDrawn == showing(.claude, 0, 21) && app.store.age(.claude, at: moment(60)) == 60
              && justPast(app.resetTimer?.fireDate.timeIntervalSince(at), 120),
              "the reset alone lifts dashes and moves the next stale deadline to the remaining window")
        app.redraw(at: moment(121))
        check(app.lastDrawn == dashed(.claude) && app.resetTimer?.fireDate == moment(180)
              && spoken(app.state(at: moment(121)), now: moment(121)).contains(duration(121)),
              "the menu and VoiceOver age the surviving window alone")
    }
    observation("shot", 45, t0 - 400, reset: t0 - 60)
    check(store.age(.claude, at: at) == 0, "a fallback already expired at load contributes no age")
    try! fm.removeItem(atPath: shot)
    try! fm.removeItem(atPath: middleShot)

    // A live check that reads the session alone, while the week comes from a snapshot an hour old
    session("hour-old", 10, 70, observed: now() - 3600, started: t0 - 7200)
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        app.checking = []
        app.store.reloadClaude()
        // Each check starts as `refresh` starts it, and its answer reads the session alone
        func sessionOnly(_ percent: Double) {
            app.checks[.claude, default: Checks()].start(at: Date())
            app.received(.limits(["session": ["used_percentage": percent, "resets_at": t0 + 3600], "updated": now()], account: "A"),
                         for: .claude, generation: app.generation)
        }
        sessionOnly(30)
        check(app.store.usage[.claude]?.weekly?.percent == 70 && app.lastDrawn == dashed(.claude),
              "a check that confirms only the session leaves the week of an hour ago unconfirmed, so it turns to dashes")
        sessionOnly(32)
        check(app.store.usage[.claude]?.session?.percent == 32 && app.lastDrawn == dashed(.claude),
              "a newer session alone doesn't end the dashes, since the week is still the old one")
        session("hour-old", 33, 71, observed: now(), started: t0 - 7200)
        app.store.reloadClaude()
        app.render()
        check(app.lastDrawn == showing(.claude, 33, 71), "a newer reading of the week ends the dashes")
    }
    try! fm.removeItem(atPath: claudeSessionsDir + "/hour-old.json")
    try! fm.removeItem(atPath: store.path(.claude))
    for key in prefs.dictionaryRepresentation().keys where key.hasPrefix("doubted.") { prefs.removeObject(forKey: key) }

    // Two such checks while the week, from a snapshot half a minute old, is still recent
    let recentWeek = now() - 30
    session("recent-week", 10, 70, observed: recentWeek, started: t0 - 7200)
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        app.checking = []
        app.store.reloadClaude()
        for percent in [30.0, 31] {
            app.checks[.claude, default: Checks()].start(at: Date())
            app.received(.limits(["session": ["used_percentage": percent, "resets_at": t0 + 3600], "updated": now()], account: "A"),
                         for: .claude, generation: app.generation)
        }
        check(app.lastDrawn == showing(.claude, 31, 70) && justPast(app.resetTimer.map { $0.fireDate.timeIntervalSince1970 - recentWeek }, 120),
              "two checks that leave a recent week unconfirmed keep its number and wake the bar at its two minutes")
        app.redraw(at: Date(timeIntervalSince1970: recentWeek + 121))
        check(app.lastDrawn == dashed(.claude), "at its two minutes the week those checks left unconfirmed turns to dashes")
    }
    try! fm.removeItem(atPath: claudeSessionsDir + "/recent-week.json")
    try! fm.removeItem(atPath: store.path(.claude))
    for key in prefs.dictionaryRepresentation().keys where key.hasPrefix("doubted.") { prefs.removeObject(forKey: key) }

    // Codex numbers three and four minutes old, then a log that brings the week alone
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        app.checking = []
        let log = codexLog("week-only.jsonl")
        // The session as old as the record, the week kept from an earlier reading with its own date
        func numbers(session: Double, week: Double) {
            writeJSON(["session": ["used_percentage": 20.0, "resets_at": t0 + 3600],
                       "weekly": ["used_percentage": 60.0, "resets_at": t0 + 86400, "observed": now() - week],
                       "updated": now() - session, "observed": now() - session, "config": canonical(codexDir)], to: app.store.path(.codex))
            app.store.load()
            app.checks[.codex] = Checks()
        }
        // The dashes before the new week, and those after it
        func newWeek() -> (String, String) {
            let before = app.lastDrawn
            app.store.storeCodex(["weekly": ["used_percentage": 61.0, "resets_at": t0 + 86400], "updated": now()], from: log)
            app.render()
            return (before, app.lastDrawn)
        }
        numbers(session: 180, week: 240)
        app.checks[.codex]?.start(at: Date())
        app.received(.failed, for: .codex, generation: app.generation)
        check(newWeek() == (dashed(.codex), dashed(.codex)), "after a failed check, a newer week alone doesn't end the dashes of an old session")
        numbers(session: 180, week: 240)
        app.networkUp = false
        app.networkChanged(true)
        check(newWeek() == (dashed(.codex), dashed(.codex)), "nor does it once the connection comes back")
        numbers(session: 180, week: 240)
        app.networkUp = false
        app.render()
        app.networkUp = true
        check(newWeek() == (dashed(.codex), dashed(.codex)), "nor after dashes drawn while offline")
        numbers(session: 60, week: 240)
        app.checks[.codex]?.start(at: Date())
        app.received(.failed, for: .codex, generation: app.generation)
        check(newWeek() == (dashed(.codex), showing(.codex, 20, 61)), "a session still recent when the check failed comes back with the newer week")
        try? fm.removeItem(atPath: log)
    }
    try? fm.removeItem(atPath: store.path(.codex))
    for key in prefs.dictionaryRepresentation().keys where key.hasPrefix("doubted.") { prefs.removeObject(forKey: key) }

    // Codex in use, checked 70 seconds ago, with a log just written and nothing else known
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        let exe = home + "/codex-silent"
        fm.createFile(atPath: exe, contents: Data("#!/bin/sh\nread -r line\n".utf8), attributes: [.posixPermissions: 0o755])
        app.tools = Tools(codex: exe)
        app.networkUp = true
        app.idleSeconds = { 0 }
        app.checking = []
        func checked(after numbers: [String: Any]) -> Bool {
            app.store.save(numbers.merging(["updated": now() - 5, "config": canonical(codexDir)]) { $1 }, as: .codex)
            app.checks[.codex] = Checks(started: Date() - 71, answered: Date() - 70)
            app.checks[.claude] = Checks(started: Date(), answered: Date())
            app.liveTick()
            defer { waitFor("the live check of Codex to end") { !app.fetching.contains(.codex) } }
            return app.fetching.contains(.codex)
        }
        check(!checked(after: windows(40, 98)), "a log that brings both windows puts off the check")
        check(checked(after: ["session": ["used_percentage": 45.0, "resets_at": t0 + 3600]]),
              "a log that brings the session alone, with no week to keep, doesn't put off the check that would bring it")
        check(checked(after: ["session": ["used_percentage": 45.0, "resets_at": t0 + 3600],
                              "weekly": ["used_percentage": 60.0, "resets_at": now() - 60]]),
              "nor does one that leaves a week already reset, whose new numbers no file has brought")
        check(!checked(after: ["session": NSNull(), "weekly": ["used_percentage": 60.0, "resets_at": t0 + 86400]]),
              "for a plan without the 5-hour window, a log with its week puts off the check like a complete pair")
        check(checked(after: ["weekly": ["used_percentage": 60.0, "resets_at": t0 + 86400]]),
              "while a week whose session is merely missing doesn't")
        try? fm.removeItem(atPath: exe)
    }
    try? fm.removeItem(atPath: store.path(.codex))
    for key in prefs.dictionaryRepresentation().keys where key.hasPrefix("doubted.") { prefs.removeObject(forKey: key) }

    // A sign-out followed by a clock correction can put an old session ahead of the new cutoff
    let rollback = now() - 180
    session("signed-out", 85, 85, observed: rollback + 160, started: rollback + 150)
    store.apply(.limits(windows(85, 85), account: "A"), to: .claude)
    store.apply(.noLimits(account: nil), to: .claude)
    session("post-switch", 8, 8, observed: now() + 50, started: now() + 10)
    store.settleFutureTimes(at: rollback)
    check(store.usage[.claude]?.session?.percent == 8, "a session already started after the switch survives repair")
    try! fm.removeItem(atPath: claudeSessionsDir + "/post-switch.json")
    store.load()
    check(store.usage[.claude]?.session == nil, "repairing a sign out keeps the already excluded snapshot out")
    store.apply(.limits(windows(84, 84), account: "B"), to: .claude)
    store.load()
    check(store.usage[.claude]?.session?.percent == 84, "even a one point difference cannot cross the repaired account cutoff")
    session("signed-out", 96, 96, observed: now() + 40, started: rollback + 150)
    session("after-switch", 7, 8, observed: now() + 10, started: now() + 1)
    let excludedLog = codexDir + "/before-repair.jsonl"
    try! event(iso.string(from: Date().addingTimeInterval(30)), 85).write(toFile: excludedLog, atomically: true, encoding: .utf8)
    let oldCutoff = creationDate(excludedLog) + 60
    check(creationDate(excludedLog) > rollback, "the log would pass the repaired cutoff by time alone")
    writeJSON(["accountSince": oldCutoff, "empty": true, "observed": now() + 1, "updated": now() + 1], to: store.path(.codex))
    store.settleFutureTimes(at: rollback)
    store.load()
    check(store.excluded(.codex).contains("before-repair.jsonl"), "a repaired cutoff remembers the excluded log on disk")
    check(store.usage[.claude]?.session?.percent == 7, "the old snapshot stays excluded by name while new sessions count")
    store.apply(.noLimits(account: nil), to: .claude)
    check(store.excluded(.claude).contains("signed-out.json"), "hiding the service keeps the names excluded by clock repair")
    store.apply(.limits(windows(84, 84).merging(["updated": now()]) { $1 }, account: "B"), to: .codex)
    store.storeCodex(windows(85, 85).merging(["updated": now() + 50]) { $1 }, from: excludedLog)
    check(store.usage[.codex]?.session?.percent == 84, "a log excluded before clock repair cannot return on a file event")
    let freshLog = codexDir + "/fresh.jsonl"
    try! event(iso.string(from: Date().addingTimeInterval(10)), 12).write(toFile: freshLog, atomically: true, encoding: .utf8)
    let latest = latestCodex(in: codexDir, after: store.cutoff(.codex), excluding: store.excluded(.codex))
    check(percent(latest?.json, "session") == 12, "an excluded log cannot crowd out a newer session during a rescan")
    store.storeCodex(windows(12, 12).merging(["updated": now() + 10]) { $1 }, from: freshLog)
    store.load()
    store.storeCodex(windows(85, 85).merging(["updated": now() + 60]) { $1 }, from: excludedLog)
    check(store.usage[.codex]?.session?.percent == 12, "a new log counts and keeps the exclusions through another load")
    writeJSON(windows(45, 50).merging(["updated": true]) { $1 }, to: store.path(.codex))
    store.load()
    check(store.usage[.codex] == nil, "a cached event needs a numeric time")

    // An uninstall that removes nothing, because the Claude Code settings couldn't be updated
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        app.watch()
        check(!app.removeEverything { false } && !app.update.ended && app.stream != nil,
              "a failed uninstall leaves the updates and the watch on the files as they were")
    }

    // The uninstall from the menu, with the files still watched and a reading on its way
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        app.watch()
        let before = app.generation
        let removed = app.removeEverything { (try? fm.removeItem(atPath: cacheDir)) != nil }
        app.received(.limits(windows(6, 8), account: "R"), for: .codex, generation: before)
        check(removed && app.stream == nil && !fm.fileExists(atPath: cacheDir),
              "the uninstall stops watching the files and drops a reading on its way, so the cache it removed stays gone")
        check(app.update.ended, "after the uninstall no update can start, so none can put the app back")
    }
    try! fm.createDirectory(atPath: claudeSessionsDir, withIntermediateDirectories: true)

    // The uninstall from the menu while a slow login shell is still answering the search for the tools
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        let stub = home + "/stub-codex"
        fm.createFile(atPath: stub, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        var answer: ((Tools) -> Void)?, searches = 0
        app.findTools = { searches += 1; answer = $0 }
        app.resolve()
        check(answer != nil, "the search for the tools is still running when the uninstall starts")
        prefs.removeObject(forKey: "homesKnown")
        app.tools = Tools(codex: stub, answered: true)
        app.networkUp = true
        let removed = app.removeEverything { (try? fm.removeItem(atPath: cacheDir)) != nil }
        answer?(Tools(codex: stub, answered: true))
        check(removed && savedHomes() == nil && app.stream == nil && !fm.fileExists(atPath: cacheDir),
              "a search that answers after the uninstall saves nothing and watches nothing")
        app.resolve()
        app.refresh(.codex)
        check(searches == 1 && app.fetching.isEmpty, "after the uninstall no search for the tools and no check can start")
        prefs.removeObject(forKey: app.doubtKey(.codex))
        app.checks[.codex] = Checks(doubted: Date())
        app.render()
        check(prefs.object(forKey: app.doubtKey(.codex)) == nil, "after the uninstall a doubt is no longer saved")
        try? fm.removeItem(atPath: stub)
    }
    try! fm.createDirectory(atPath: claudeSessionsDir, withIntermediateDirectories: true)

    // FSEvents reports physical paths, and the test home is under /var, a symbolic link to /private/var, so this
    // snapshot arrives like one in a cache folder reached through a link.
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        app.watch()
        let staged = home + "/staged.json", watched = claudeSessionsDir + "/watched.json"
        writeJSON(["session": ["used_percentage": 41, "resets_at": now() + 3600], "observed": now() - 5, "started": now() - 600,
                   "config": canonical(claudeHome)], to: staged)
        check(app.stream != nil && app.store.usage[.claude] == nil, "the files are watched and no snapshot has been read yet")
        // Another process writes it, since the watch ignores what Allowance writes itself
        _ = runTool("/bin/cp", [staged, watched], deadline: 5)
        if waitFor("the snapshot written by another process to reach the numbers", within: 20, until: {
            app.store.usage[.claude]?.session?.percent == 41
        }) { check(true, "a snapshot written while the files are watched reaches the numbers, through the physical path") }
        try? fm.removeItem(atPath: staged)
        try? fm.removeItem(atPath: watched)
    }

    // An app open for weeks, on an idle Mac, so the clock does nothing else
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        app.idleSeconds = { 700 }
        let old = claudeSessionsDir + "/old.json"
        func tick(lastRemoval hours: Double) -> Bool {
            session("old", 10, 20, observed: now() - 9 * 86400, started: now() - 9 * 86400 - 600)
            if hours > 0 { app.pruned = Date().addingTimeInterval(-hours * 3600) }
            app.liveTick()
            return fm.fileExists(atPath: old)
        }
        check(tick(lastRemoval: 24 - 1.0 / 60), "less than a day after the last removal, the old snapshots stay")
        check(!tick(lastRemoval: 24 + 1.0 / 60), "a day after the last removal the clock removes the old snapshots, with the app still open")
        check(tick(lastRemoval: 0), "the clock removes them at most once a day")
        try? fm.removeItem(atPath: old)
    }

    // The Quit item, which macOS 26 marks with an image of its own when the item uses the standard action
    MainActor.assumeIsolated {
        let app = AppDelegate()
        app.idleSeconds = { 0 }
        defer { tearDown(app) }
        app.optionHeld = { false }
        var quits = 0
        app.quit = { quits += 1 }
        // As in the real menu, where nothing re-enables an item the code turned off
        let menu = NSMenu()
        menu.autoenablesItems = false
        app.menuNeedsUpdate(menu)
        let items = menu.items, at = items.firstIndex { $0.title == String(format: L("Quit %@"), "Allowance") }
        let quit = at.map { items[$0] } ?? NSMenuItem()
        /*
         * The width of a menu holding only a copy of the item. Since macOS 27
         * hides the images it adds, there the test shows them anyway, setting
         * `preferredImageVisibility` by name because the CI builds with SDKs
         * that don't have it yet.
         */
        func width(_ item: NSMenuItem) -> CGFloat {
            let copy = item.copy() as! NSMenuItem, single = NSMenu()
            if copy.responds(to: Selector(("setPreferredImageVisibility:"))) { copy.setValue(1, forKey: "preferredImageVisibility") }
            single.addItem(copy)
            return single.size.width
        }
        let twin = NSMenuItem(title: quit.title, action: nil, keyEquivalent: quit.keyEquivalent)
        twin.keyEquivalentModifierMask = quit.keyEquivalentModifierMask
        check(at != nil && width(quit) == width(twin),
              "the Quit item gets no image from macOS, so its text starts where the rows above start")
        check(quit.isEnabled && !quit.isAlternate && quit.keyEquivalent == "q" && quit.keyEquivalentModifierMask == .command,
              "the Quit item stays enabled, with Command-Q")
        // Sent only to the app, so the standard action can never end the tests themselves
        if let target = quit.target as? AppDelegate, target === app, let action = quit.action, target.responds(to: action) {
            _ = target.perform(action)
        }
        check(quits == 1, "choosing Quit quits through the step the tests replace")
        let next = at.flatMap { $0 + 1 < items.count ? items[$0 + 1] : nil }
        check(next?.isAlternate == true && next?.keyEquivalent == "q" && next?.keyEquivalentModifierMask == [.command, .option]
              && next?.action == #selector(AppDelegate.uninstall) && next?.target === app,
              "Uninstall still takes the place of Quit while Option is held")
    }
}

// MARK: - Updates of the published copies

// The folder of the update tests by its physical path: /var is a symbolic link to /private/var, and a copy reached
// through a link isn't replaced automatically.
func updatesFolder() -> String {
    try! fm.createDirectory(atPath: home + "/updates", withIntermediateDirectories: true)
    return physical(home + "/updates")!
}
// A real executable, so the fake apps can carry a real signature; the marker tells the copies apart
func makeApp(_ path: String, build: String = "5", identifier: String = appIdentifier, marker: String, minimum: String? = nil) {
    try! fm.createDirectory(atPath: path + "/Contents/MacOS", withIntermediateDirectories: true)
    try! fm.createDirectory(atPath: path + "/Contents/Resources", withIntermediateDirectories: true)
    var info = ["CFBundleIdentifier": identifier, "CFBundleVersion": build, "CFBundleExecutable": "Allowance", "CFBundlePackageType": "APPL"]
    if let minimum { info["LSMinimumSystemVersion"] = minimum }
    (info as NSDictionary).write(toFile: path + "/Contents/Info.plist", atomically: true)
    try! fm.copyItem(atPath: "/usr/bin/true", toPath: path + "/Contents/MacOS/Allowance")
    fm.createFile(atPath: path + "/Contents/Resources/marker", contents: Data(marker.utf8))
}
func marker(_ path: String) -> String? { try? String(contentsOfFile: path + "/Contents/Resources/marker", encoding: .utf8) }
/*
 * What a test image holds, as the published image does: the app, a link to
 * the Applications folder and the hidden files of the window, which an update
 * must leave aside. The window comes from the script release.sh runs, because
 * hdiutil drops a .DS_Store it can't read, and a stand-in file would never
 * reach the image.
 */
func makeImageSource(in updates: String) -> String {
    let source = updates + "/dmg-source"
    makeApp(source + "/Allowance.app", marker: "dmg")
    try! fm.createSymbolicLink(atPath: source + "/Applications", withDestinationPath: "/Applications")
    expect(layOutWindow(source, volume: "Allowance"), 0, "the test image gets the window of the published one")
    return source
}
func forgetUpdates() {
    for key in ["lastUpdateCheck", "automaticUpdatesOff", "manualBuild", "failedBuild", "unsupportedRelease", "handoff",
                "behindDays", "behindDay", "behindBuild"] { prefs.removeObject(forKey: key) }
}
func updatesGroup() {
    // A rule read back as macOS compiled it, nil when macOS cannot compile it
    func compiledRule(_ text: String) -> String? {
        var out: CFString?
        guard let rule = secRequirement(text), SecRequirementCopyString(rule, [], &out) == errSecSuccess else { return nil }
        return out as String?
    }
    // The rules written out again, so a clause lost, two rules swapped or clauses joined by `or` show
    for (what, rule, identifier) in [("app", appRequirement, appIdentifier), ("image", imageRequirement, appIdentifier + ".dmg")] {
        let promised = "anchor apple generic and identifier \"\(identifier)\" and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"\(Release.team)\" and notarized"
        check(compiledRule(rule) != nil, "the rule for the \(what) compiles")
        expect(compiledRule(rule), compiledRule(promised), "the \(what) is installed only when it is ours, notarized and signed by the same developer")
    }
    check(!Release.built && !publishedCopy(), "a copy built without the release flag never checks for updates")
    check(buildNumber("12\n") == 12 && buildNumber(" 7 ") == 7 && buildNumber("0") == nil && buildNumber("-3") == nil
          && buildNumber("12a") == nil && buildNumber("") == nil && buildNumber("99999999999999999999999") == nil && buildNumber(nil) == nil,
          "a build number is a positive integer and nothing else")
    func version(_ text: String?) -> [Int]? { systemVersion(text).map { [$0.majorVersion, $0.minorVersion, $0.patchVersion] } }
    expect(version("14.0"), [14, 0, 0], "a version of macOS is read with its minor number")
    expect(version("15.4.1"), [15, 4, 1], "and with its patch number")
    expect(version("15"), [15, 0, 0], "a version with the major number alone has the others at 0")
    expect(version("14.10"), [14, 10, 0], "a version of two numbers keeps its minor number")
    for malformed in ["", "15.", ".4", "15..1", "15.4.1.2", "15.a", "+15.0", "-15.0", " 15.0", "15.0\n", "١٥.0", "99999999999999999999.0"] {
        check(version(malformed) == nil, "\(malformed.debugDescription) is not a version of macOS")
    }
    check(version(nil) == nil, "no text is no version")
    func os(_ v: (Int, Int, Int)) -> OperatingSystemVersion { OperatingSystemVersion(majorVersion: v.0, minorVersion: v.1, patchVersion: v.2) }
    for (running, needed, opens) in [((15, 0, 0), (15, 0, 0), true), ((15, 1, 0), (15, 0, 0), true), ((16, 0, 0), (15, 9, 0), true),
                                     ((15, 0, 1), (15, 0, 0), true), ((14, 9, 0), (15, 0, 0), false), ((14, 9, 0), (14, 10, 0), false),
                                     ((15, 0, 0), (15, 0, 1), false), ((15, 9, 9), (16, 0, 0), false)] {
        expect(atLeast(os(running), os(needed)), opens, "macOS \(running) is at least \(needed)")
    }
    let written = announcement("42 14.0\n")
    expect(written.map { [$0.build, $0.macOS.majorVersion, $0.macOS.minorVersion, $0.macOS.patchVersion] }, [42, 14, 0, 0],
           "the announcement as release.sh writes it is read")
    let announced = announcement("42 14.10.2\r\n")
    expect(announced?.build, 42, "the announcement starts with the build")
    expect(announced.map { [$0.macOS.majorVersion, $0.macOS.minorVersion, $0.macOS.patchVersion] }, [14, 10, 2],
           "and ends with the macOS it needs, all three numbers")
    for malformed in ["42", "42 ", "14.0", "42  14.0", "0 14.0", "42 fourteen", "42 14.0x", "42\t14.0", "",
                      "+42 14.0", "042 14.0", "42\n 14.0"] {
        check(announcement(malformed) == nil, "\(malformed.debugDescription) is not an announcement")
    }
    check(announcement(nil) == nil, "no text is no announcement")
    for grown in ["42 14.0 x", "42 14.0 sha256:0a1b\n", "42 14.0\nanother line", "\n42 14.0", "42 14.0\r\nanother line"] {
        expect(announcement(grown).map { [$0.build, $0.macOS.majorVersion] }, [42, 14],
               "\(grown.debugDescription) gives its build and macOS, and the rest is left to later versions")
    }
    let releases = updatesFolder()
    for (i, (announced, minimum, matches)) in [((14, 0, 0), "14.0", true), ((14, 0, 0), "14", true), ((14, 0, 0), "13.6", false),
                                               ((14, 0, 0), "14.1", false), ((14, 0, 0), "14.0.1", false), ((14, 0, 0), "fourteen", false),
                                               ((14, 0, 0), nil, false), ((14, 0, 1), "14.0.1", true), ((14, 0, 1), "14.0", false)].enumerated() {
        let app = releases + "/release-\(i)/Allowance.app"
        makeApp(app, marker: "release", minimum: minimum)
        expect(announcesMinimum(of: URL(fileURLWithPath: app), os(announced)), matches,
               "a release announced for macOS \(announced) matches an app that asks for \(minimum ?? "no macOS")")
    }
    let dayStart = Date(timeIntervalSince1970: 1_800_000_000)
    check(updateDue(now: dayStart, last: nil, retry: nil) && !updateDue(now: dayStart, last: dayStart.addingTimeInterval(-86_000), retry: nil)
          && updateDue(now: dayStart, last: dayStart.addingTimeInterval(-86_400), retry: nil),
          "updates are checked once a day from the last check")
    check(updateDue(now: dayStart, last: dayStart.addingTimeInterval(3600), retry: nil) && !updateDue(now: dayStart, last: dayStart.addingTimeInterval(60), retry: nil),
          "a clock moved back is no reason to wait a day, a small skew is")
    check(!updateDue(now: dayStart, last: nil, retry: dayStart.addingTimeInterval(60)) && updateDue(now: dayStart, last: nil, retry: dayStart),
          "after an error the next check waits for its retry time")
    check(trustedHop(URL(string: "https://github.com/a"), hops: 1) && trustedHop(URL(string: "https://objects.githubusercontent.com/b"), hops: 5)
          && !trustedHop(URL(string: "http://github.com/a"), hops: 1) && !trustedHop(URL(string: "https://example.com/a"), hops: 1)
          && !trustedHop(URL(string: "https://github.com/a"), hops: 6) && !trustedHop(nil, hops: 1),
          "downloads follow only secure redirects among GitHub's own hosts, and only a few")
    check(trustedHop(URL(string: "https://release-assets.githubusercontent.com/c"), hops: 1)
          && trustedHop(URL(string: "https://some-new-host.githubusercontent.com/d"), hops: 1),
          "a host GitHub adds under githubusercontent.com is followed, so a move there doesn't stop the updates")
    check(trustedHop(URL(string: "https://Release-Assets.GitHubUserContent.com/c"), hops: 1), "a host is compared whatever its case")
    for lookalike in ["githubusercontent.com.example.com", "evilgithubusercontent.com", "github.com.example.com", "githubusercontent.com"] {
        check(!trustedHop(URL(string: "https://\(lookalike)/a"), hops: 1), "\(lookalike) is not one of GitHub's hosts")
    }

    let updates = updatesFolder()

    // Image layout
    for (name, withLink) in [("plain", false), ("link", true)] {
        let root = updates + "/image-" + name
        makeApp(root + "/Allowance.app", marker: name)
        try? fm.createDirectory(atPath: root + "/.fseventsd", withIntermediateDirectories: true)
        if withLink { try! fm.createSymbolicLink(atPath: root + "/Applications", withDestinationPath: "/Applications") }
    }
    try! fm.createDirectory(atPath: updates + "/image-linked", withIntermediateDirectories: true)
    try! fm.createSymbolicLink(atPath: updates + "/image-linked/Allowance.app", withDestinationPath: updates + "/image-plain/Allowance.app")
    check(imageApp(in: URL(fileURLWithPath: updates + "/image-plain")) != nil && imageApp(in: URL(fileURLWithPath: updates + "/image-link")) != nil,
          "the app on an image is found by its name")
    check(imageApp(in: URL(fileURLWithPath: updates + "/image-linked")) == nil && imageApp(in: URL(fileURLWithPath: updates + "/missing")) == nil,
          "a link in place of the app, or no app, is refused")

    // Signatures
    let adhoc = updates + "/adhoc/Allowance.app"
    makeApp(adhoc, marker: "adhoc")
    check(!verified(URL(fileURLWithPath: adhoc), satisfying: requirement(appIdentifier)), "an unsigned app is refused")
    check(bundleMatches(URL(fileURLWithPath: adhoc), build: 5) && !bundleMatches(URL(fileURLWithPath: adhoc), build: 6)
          && !bundleMatches(URL(fileURLWithPath: updates + "/image-linked/missing.app"), build: 5),
          "the copy must carry our identifier and exactly the build announced")
    check(runSystemTool("/usr/bin/codesign", ["--force", "--sign", "-", adhoc])
          && verified(URL(fileURLWithPath: adhoc), satisfying: "identifier \"\(appIdentifier)\""),
          "the fake app carries a valid ad hoc signature")
    check(!verified(URL(fileURLWithPath: adhoc), satisfying: requirement(appIdentifier)) && !appMatches(URL(fileURLWithPath: adhoc), build: 5),
          "an app signed ad hoc, as a source build is, is refused")
    let calculator = URL(fileURLWithPath: "/System/Applications/Calculator.app")
    check(verified(calculator, satisfying: "anchor apple") && !verified(calculator, satisfying: requirement("com.apple.calculator")),
          "the check accepts a real signature and still demands our team")
    check(verdict(URL(fileURLWithPath: adhoc), satisfying: requirement(appIdentifier)) == .invalid
          && verdict(URL(fileURLWithPath: updates + "/adhoc/Missing.app"), satisfying: requirement(appIdentifier)) == .unknown,
          "a wrong signature is a verdict, a copy that cannot be read is not")

    // Replacing the app
    let mine = updates + "/mine/Allowance.app"
    makeApp(mine, marker: "old")
    try! fm.createSymbolicLink(atPath: updates + "/alias", withDestinationPath: updates + "/mine")
    check(replaceable(URL(fileURLWithPath: mine)) && !replaceable(URL(fileURLWithPath: updates + "/alias/Allowance.app")),
          "only the user's own copy, reached without links, is replaced on its own")
    try! fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: updates + "/mine")
    check(!replaceable(URL(fileURLWithPath: mine)), "a copy in a folder the user cannot write is left to the user")
    try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: updates + "/mine")
    // A disk that ignores ownership, as most external disks do by default
    let ownersOff = updates + "/owners-off", ownersOffImage = URL(fileURLWithPath: updates + "/owners-off.dmg")
    try! fm.createDirectory(atPath: ownersOff, withIntermediateDirectories: false)
    check(runSystemTool("/usr/bin/hdiutil", ["create", "-quiet", "-size", "4m", "-fs", "HFS+", "-volname", "Owners", ownersOffImage.path])
          && runSystemTool("/usr/sbin/diskutil", ["image", "attach", "--mountOptions", "nobrowse,noowners", "--mountPoint", ownersOff,
                                                  ownersOffImage.path]), "a disk that ignores ownership is attached")
    let external = ownersOff + "/Allowance.app"
    makeApp(external, marker: "external")
    var externalInfo = stat()
    check(physical(external) == external && lstat(external, &externalInfo) == 0 && externalInfo.st_uid == getuid()
          && access(external, W_OK) == 0 && access(ownersOff, W_OK) == 0,
          "a copy on that disk looks like the user's own and can be written")
    check(!replaceable(URL(fileURLWithPath: external)), "a copy on a disk that ignores ownership is left to the user")
    detachAll(ownersOffImage)
    let staged = updates + "/stage/Allowance.app"
    makeApp(staged, marker: "new")
    check(swapApps(URL(fileURLWithPath: staged), URL(fileURLWithPath: mine)) && marker(mine) == "new" && marker(staged) == "old",
          "the new app and the old one swap places in one step")
    check(!swapApps(URL(fileURLWithPath: updates + "/nothing/Allowance.app"), URL(fileURLWithPath: mine)) && marker(mine) == "new",
          "a failed swap leaves the app in place")

    // Staging folders
    let tidy = updates + "/tidy", crowded = updates + "/crowded"
    makeApp(tidy + "/Allowance.app", marker: "tidy")
    try! fm.createDirectory(atPath: tidy + "/image", withIntermediateDirectories: true)
    fm.createFile(atPath: tidy + "/Allowance.dmg", contents: Data())
    fm.createFile(atPath: tidy + "/launched", contents: Data("5".utf8))
    makeApp(crowded + "/Allowance.app", marker: "crowded")
    fm.createFile(atPath: crowded + "/notes.txt", contents: Data("keep".utf8))
    check(isStaging(URL(fileURLWithPath: tidy)) && !isStaging(URL(fileURLWithPath: crowded)) && !isStaging(URL(fileURLWithPath: updates + "/missing")),
          "a staging folder holds only the image, its mount folder and the app")
    clearStaging(URL(fileURLWithPath: crowded))
    clearStaging(URL(fileURLWithPath: tidy))
    check(!fm.fileExists(atPath: tidy) && marker(crowded + "/Allowance.app") == "crowded" && fm.fileExists(atPath: crowded + "/notes.txt"),
          "a staging folder is removed, a folder holding anything else is left as it is")
    let odd = updates + "/odd-kinds"
    try! fm.createDirectory(atPath: odd + "/Allowance.dmg", withIntermediateDirectories: true)
    fm.createFile(atPath: odd + "/Allowance.dmg/notes.txt", contents: Data("keep".utf8))
    clearStaging(URL(fileURLWithPath: odd))
    check(fm.fileExists(atPath: odd + "/Allowance.dmg/notes.txt"), "only the kind of thing I put there is removed: a folder named like the image stays")

    // A real disk image, mounted and detached as an update does
    let imageSource = makeImageSource(in: updates)
    let dmgStage = stagingFolder(for: URL(fileURLWithPath: updates))!, dmg = dmgStage.appendingPathComponent("Allowance.dmg")
    check(runSystemTool("/usr/bin/hdiutil", ["create", "-quiet", "-volname", "Allowance", "-srcfolder", imageSource, "-format", "UDZO", dmg.path]),
          "a test image is built")
    check(prepare(image: dmg, build: 5, in: dmgStage) == .rejected && !fm.fileExists(atPath: dmgStage.path + "/image"),
          "an image without our signature is rejected before it is attached")
    try! fm.createDirectory(at: dmgStage.appendingPathComponent("image"), withIntermediateDirectories: false)
    var seenOnImage: String?, survived = false, windowOnImage = false, hiddenOnImage = false
    let attachResult = attached(dmg, at: dmgStage.appendingPathComponent("image")) { root in
        windowOnImage = fm.fileExists(atPath: root.path + "/.DS_Store") && fm.fileExists(atPath: root.path + "/.background")
        var volume = statfs()
        hiddenOnImage = statfs(root.path, &volume) == 0 && volume.f_flags & UInt32(MNT_DONTBROWSE) != 0
        seenOnImage = imageApp(in: root).flatMap { marker($0.path) }
        clearStaging(dmgStage)
        survived = isMountPoint(root) && imageApp(in: root) != nil
        return .ready(root)
    }
    expect(attachResult, .ready(dmgStage.appendingPathComponent("image")), "an image is attached and its result returned")
    check(windowOnImage, "the attached image holds the hidden files of its window, as the published one does")
    check(hiddenOnImage, "the image of an update is mounted hidden, so it never shows up in the Finder")
    expect(seenOnImage, "dmg", "the app on an attached image can be read")
    check(survived, "clearing the staging folder never reaches through an attached image")
    check(!isMountPoint(dmgStage.appendingPathComponent("image")), "the image is detached once it has been read")
    check(attachedDevices(of: dmg) == [], "the image is no longer attached")
    clearStaging(dmgStage)
    check(!fm.fileExists(atPath: dmgStage.path), "the staging folder goes once the image is detached")
    let bare = stagingFolder(for: URL(fileURLWithPath: updates))!, bareImage = bare.appendingPathComponent("Allowance.dmg")
    check(runSystemTool("/usr/bin/hdiutil", ["create", "-quiet", "-volname", "Allowance", "-srcfolder", imageSource, "-format", "UDZO", bareImage.path]),
          "an image to attach without a volume is created")
    check(runSystemTool("/usr/sbin/diskutil", ["image", "attach", "--readOnly", "--noMount", bareImage.path]),
          "the image is attached without a volume")
    expect(attachedDevices(of: bareImage)?.count, 1, "an image attached without a volume is found by its device")
    check(detachAll(bareImage), "an image attached without a volume is detached by its device")
    expect(attachedDevices(of: bareImage), [], "an image detached by its device is no longer attached")
    clearStaging(bare)
    // On a macOS without `hdiutil`, with a file still open on the volume, so only the forced eject takes it away
    let toolless = stagingFolder(for: URL(fileURLWithPath: updates))!, toollessImage = toolless.appendingPathComponent("Allowance.dmg")
    check(runSystemTool("/usr/bin/hdiutil", ["create", "-quiet", "-volname", "Allowance", "-srcfolder", imageSource, "-format", "UDZO",
                                             toollessImage.path]), "an image for a Mac without hdiutil is created")
    try! fm.createDirectory(at: toolless.appendingPathComponent("image"), withIntermediateDirectories: false)
    var heldOnImage: FileHandle?
    hdiutilPath = updates + "/no-hdiutil"
    let toollessResult = attached(toollessImage, at: toolless.appendingPathComponent("image")) { root in
        heldOnImage = FileHandle(forReadingAtPath: root.path + "/Allowance.app/Contents/Info.plist")
        return .ready(root)
    }
    hdiutilPath = "/usr/bin/hdiutil"
    check(heldOnImage != nil && toollessResult == .ready(toolless.appendingPathComponent("image"))
          && attachedDevices(of: toollessImage) == [],
          "without hdiutil an image is detached by its mount point, even with a file open on it, and its result returned")
    try? heldOnImage?.close()
    // Something is left to detach only when the check above fails
    detachAll(toollessImage)
    clearStaging(toolless)
    let junkStage = stagingFolder(for: URL(fileURLWithPath: updates))!
    fm.createFile(atPath: junkStage.path + "/Allowance.dmg", contents: Data("not an image".utf8))
    try! fm.createDirectory(at: junkStage.appendingPathComponent("image"), withIntermediateDirectories: false)
    check(attached(junkStage.appendingPathComponent("Allowance.dmg"), at: junkStage.appendingPathComponent("image")) { _ in .ready(junkStage) } == .failed,
          "an image that does not attach counts as a failed attempt")
    clearStaging(junkStage)

    // Processes: copies of this test binary play the part of the apps
    let lingering = updates + "/lingering/Allowance"
    try! fm.createDirectory(atPath: updates + "/lingering", withIntermediateDirectories: true)
    try! fm.copyItem(atPath: CommandLine.arguments[0], toPath: lingering)
    func linger(_ seconds: Double) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: lingering)
        process.arguments = ["--linger", String(seconds)]
        try! process.run()
        return process
    }
    let sleeper = linger(10)
    expect(runningCopies(of: lingering), [sleeper.processIdentifier], "the running copies of an executable are found by its path")
    check(!runningCopies(of: CommandLine.arguments[0]).contains(getpid()), "the copy asking is never among the running copies it finds")
    sleeper.terminate()
    sleeper.waitUntilExit()
    let sessionFile = updates + "/session"
    check(spawnDetached(CommandLine.arguments[0], ["--report-session", sessionFile]), "the helper starts")
    waitFor("the detached helper to report its session") { fm.fileExists(atPath: sessionFile) }
    let session = ((try? String(contentsOfFile: sessionFile, encoding: .utf8)) ?? "").split(separator: " ").map(String.init)
    check(session.count == 2 && session[0] == session[1] && session[0] != String(getsid(0)),
          "the helper leads a session of its own, so ending the app does not end it")

    // The new app confirms its launch; the helper waits for it and tells a failure from a slow launch
    let confirmFolder = updates + "/confirm"
    makeApp(confirmFolder + "/Allowance.app", marker: "confirm")
    confirmUpdate(arguments: ["Allowance", "--updated", confirmFolder], build: 7)
    let confirmation = URL(fileURLWithPath: confirmFolder + "/launched")
    confirmUpdate(arguments: ["Allowance", "--updated", crowded], build: 7)
    confirmUpdate(arguments: ["Allowance"], build: 7)
    check(!fm.fileExists(atPath: crowded + "/launched"), "it writes nothing in a folder that is not a staging folder, or when not asked")
    check(awaitLaunch(confirmation: confirmation, build: 7, executable: lingering, grace: 0.5, deadline: 2) == .confirmed
          && awaitLaunch(confirmation: confirmation, build: 8, executable: lingering, grace: 0.5, deadline: 2) == .failed,
          "opened by an update, the new app confirms with its build, which counts only for the build expected; an app that never runs has failed")
    var lingerer = linger(1)
    check(awaitLaunch(confirmation: confirmation, build: 8, executable: lingering, grace: 5, deadline: 10) == .failed,
          "an app that runs and ends without confirming has failed")
    lingerer.waitUntilExit()
    lingerer = linger(10)
    check(awaitLaunch(confirmation: confirmation, build: 8, executable: lingering, grace: 0.5, deadline: 1) == .inconclusive,
          "an app still running unconfirmed at the deadline is not taken for a failure")
    lingerer.terminate()
    lingerer.waitUntilExit()
    // A version that fails while reading its saved numbers or drawing them must not have confirmed yet, so it's swapped back
    MainActor.assumeIsolated {
        let app = AppDelegate()
        defer { tearDown(app) }
        let launchFolder = updates + "/launch"
        makeApp(launchFolder + "/Allowance.app", marker: "launch")
        try? fm.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
        writeJSON(windows(30, 40).merging(["updated": now() - 10]) { $1 }, to: app.store.path(.codex))
        var atConfirmation: (loaded: Bool, drawn: String)?
        app.confirmLaunch = { arguments, build in
            atConfirmation = (app.store.usage[.codex] != nil, app.lastDrawn)
            confirmUpdate(arguments: arguments, build: build)
        }
        app.showSaved(arguments: ["Allowance", "--updated", launchFolder])
        check(fm.fileExists(atPath: launchFolder + "/launched"), "the app opened by an update confirms its launch")
        check(atConfirmation?.loaded == true && atConfirmation?.drawn == showing(.codex, 30, 40),
              "it confirms only after reading its saved numbers and drawing them")
        try? fm.removeItem(atPath: launchFolder)
        try? fm.removeItem(atPath: app.store.path(.codex))
    }

    // The last step, run by the old app after it has quit
    func exitedPid() -> pid_t {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try! p.run()
        p.waitUntilExit()
        return p.processIdentifier
    }
    struct Scene { let installed: URL, staged: URL, folder: URL, handoff: Handoff }
    func finishScene(_ name: String) -> Scene {
        let installed = URL(fileURLWithPath: updates + "/finish-\(name)/Applications/Allowance.app")
        let folder = URL(fileURLWithPath: updates + "/finish-\(name)/stage")
        makeApp(installed.path, marker: "old")
        makeApp(folder.path + "/Allowance.app", build: "9", marker: "new")
        return Scene(installed: installed, staged: folder.appendingPathComponent("Allowance.app"), folder: folder,
                     handoff: Handoff(folder: folder, build: 9, installed: installed, oldBuild: 5)!)
    }
    var events: [String] = []
    // The apps of these tests differ by identifier and build, as the real check does after the signature
    let bundleCheck: (URL, Int) -> Bool = { url, build in bundleMatches(url, build: build) }
    func finish(_ scene: Scene, pid: pid_t? = nil, wait: TimeInterval = 120, check: @escaping (URL, Int) -> Bool = bundleCheck,
                launch: @escaping (URL) -> Launch = { _ in .confirmed }) -> Bool {
        finishUpdate(scene.handoff, installed: scene.installed, pid: pid ?? exitedPid(), wait: wait, check: check,
                     open: { events.append("open " + (marker($0.path) ?? $0.lastPathComponent)); return true },
                     launch: { app, folder, build in
                         events.append("launch " + (marker(app.path) ?? "?"))
                         return folder.path == scene.folder.path && build == 9 ? launch(app) : .failed
                     },
                     reveal: { events.append("reveal " + $0.lastPathComponent) })
    }
    let record = finishScene("record").handoff
    check(Handoff(record: record.record) == record && Handoff(record: nil) == nil && Handoff(record: ["folder": "/tmp", "build": 9]) == nil,
          "the handoff survives the trip through the preferences, and a partial one is refused")
    check(Handoff(folder: URL(fileURLWithPath: updates + "/finish-record/Applications"), build: 9,
                  installed: URL(fileURLWithPath: updates + "/finish-record/Applications/Allowance.app"), oldBuild: 5) == nil,
          "the folder of the installed app can never be taken for a staging folder")
    forgetUpdates()
    events = []
    var scene = finishScene("ok")
    var finished = finish(scene)
    expect(events, ["launch new"], "an update launches the new app once")
    check(finished && marker(scene.installed.path) == "new" && !fm.fileExists(atPath: scene.folder.path)
          && prefs.object(forKey: "manualBuild") == nil,
          "an update swaps the apps, the new one confirms, and the old one is removed")
    events = []
    scene = finishScene("kept")
    let keptScene = scene
    finished = finish(scene, launch: { _ in
        try? fm.removeItem(at: keptScene.staged)
        makeApp(keptScene.staged.path, build: "12", marker: "user")
        return .confirmed
    })
    check(finished && marker(scene.installed.path) == "new", "an update confirmed while the old app was replaced still counts")
    expect(marker(scene.staged.path), "user", "an app put in place of the old one during the launch is not removed")
    events = []
    scene = finishScene("refused")
    finished = finish(scene, launch: { _ in .failed })
    expect(events, ["launch new", "open old"], "a new app that does not confirm is launched, then the old one opens")
    check(!finished && marker(scene.installed.path) == "old"
          && prefs.integer(forKey: "failedBuild") == 9 && prefs.integer(forKey: "manualBuild") == 9 && !fm.fileExists(atPath: scene.folder.path),
          "a new app that does not confirm is swapped back, the old one opens and that build is left to the user")
    forgetUpdates()
    events = []
    scene = finishScene("slow")
    finished = finish(scene, launch: { _ in .inconclusive })
    expect(events, ["launch new"], "a new app still starting is launched once")
    check(!finished && marker(scene.installed.path) == "new" && marker(scene.staged.path) == "old"
          && prefs.object(forKey: "manualBuild") == nil,
          "a new app still starting is left running, and nothing is swapped back or removed")
    events = []
    scene = finishScene("replaced")
    let replacedScene = scene
    finished = finish(scene, launch: { app in
        try? fm.removeItem(at: replacedScene.installed)
        makeApp(replacedScene.installed.path, build: "12", marker: "user")
        return .failed
    })
    expect(events, ["launch new", "reveal Allowance (previous).app"], "if another app took the place during the launch, the previous one is shown")
    check(!finished && marker(scene.installed.path) == "user"
          && marker(scene.installed.deletingLastPathComponent().path + "/Allowance (previous).app") == "old",
          "if another app took the place during the launch, it stays, and the previous one is kept beside it and shown")
    forgetUpdates()
    events = []
    scene = finishScene("unverified")
    finished = finish(scene, check: { url, build in url.path != scene.staged.path && bundleMatches(url, build: build) })
    expect(events, ["open old"], "a copy that fails its last check is never launched, and the old app opens again")
    check(!finished && marker(scene.installed.path) == "old" && prefs.integer(forKey: "manualBuild") == 9
          && !fm.fileExists(atPath: scene.folder.path),
          "a copy that fails its last check is never put in place, the old app opens again and the menu leads to the page")
    forgetUpdates()
    events = []
    scene = finishScene("substituted")
    makeApp(scene.folder.path + "/stranger.app", build: "9", marker: "stranger")
    try! fm.removeItem(at: scene.staged)
    try! fm.moveItem(atPath: scene.folder.path + "/stranger.app", toPath: scene.staged.path)
    finished = finish(scene)
    expect(events, ["open old"], "a copy replaced inside the prepared folder is never launched, and the old app opens again")
    check(!finished && marker(scene.installed.path) == "old" && marker(scene.staged.path) == "stranger",
          "a copy replaced inside the prepared folder, even with the right build, is never put in place nor removed")
    forgetUpdates()
    events = []
    scene = finishScene("newer")
    try! fm.removeItem(at: scene.installed)
    makeApp(scene.installed.path, build: "12", marker: "newer")
    check(!finish(scene) && marker(scene.installed.path) == "newer" && events == ["open newer"] && prefs.object(forKey: "manualBuild") == nil
          && !fm.fileExists(atPath: scene.folder.path),
          "an app installed meanwhile is never replaced, and is opened if it is a signed Allowance")
    events = []
    scene = finishScene("edited")
    let edited: NSDictionary = ["CFBundleIdentifier": appIdentifier, "CFBundleVersion": "12", "CFBundleExecutable": "Allowance"]
    edited.write(toFile: scene.installed.path + "/Contents/Info.plist", atomically: true)
    check(!finish(scene) && marker(scene.installed.path) == "old" && events == ["open old"],
          "the very folder I started from, changed meanwhile, is not replaced either")
    events = []
    scene = finishScene("twin")
    try! fm.removeItem(at: scene.installed)
    makeApp(scene.installed.path, marker: "twin")
    check(!finish(scene) && marker(scene.installed.path) == "twin" && events == ["open twin"] && !fm.fileExists(atPath: scene.folder.path),
          "an identical copy put in place of the app that started me is not replaced: only that very folder is")
    events = []
    scene = finishScene("moved")
    try! fm.moveItem(at: scene.folder, to: scene.folder.deletingLastPathComponent().appendingPathComponent("prepared"))
    try! fm.createDirectory(at: scene.folder, withIntermediateDirectories: false)
    try! fm.moveItem(at: scene.folder.deletingLastPathComponent().appendingPathComponent("prepared/Allowance.app"), to: scene.staged)
    check(!finish(scene) && marker(scene.installed.path) == "old" && marker(scene.staged.path) == "new" && events == ["open old"],
          "the prepared copy moved into another folder of the same name is neither used nor removed")
    forgetUpdates()
    events = []
    scene = finishScene("foreign")
    try! fm.removeItem(at: scene.installed)
    makeApp(scene.installed.path, identifier: "com.example.other", marker: "foreign")
    check(!finish(scene) && marker(scene.installed.path) == "foreign" && events.isEmpty,
          "another app found in place of mine is neither replaced nor opened")
    events = []
    scene = finishScene("crowded")
    fm.createFile(atPath: scene.folder.path + "/notes.txt", contents: Data("keep".utf8))
    check(!finish(scene) && marker(scene.installed.path) == "old" && marker(scene.staged.path) == "new" && events == ["open old"]
          && fm.fileExists(atPath: scene.folder.path + "/notes.txt") && prefs.integer(forKey: "manualBuild") == 9,
          "a folder holding something else is never touched, and the old app opens again")
    forgetUpdates()
    events = []
    scene = finishScene("swapped-folder")
    try! fm.removeItem(at: scene.folder)
    makeApp(scene.staged.path, build: "9", marker: "impostor")
    check(!finish(scene) && marker(scene.installed.path) == "old" && marker(scene.staged.path) == "impostor" && events == ["open old"],
          "a folder with the same name but not the one prepared is never used nor removed")
    forgetUpdates()
    events = []
    scene = finishScene("running")
    check(!finish(scene, pid: getpid(), wait: 0.3) && marker(scene.installed.path) == "old" && events.isEmpty
          && prefs.integer(forKey: "manualBuild") == 9 && !fm.fileExists(atPath: scene.folder.path),
          "nothing is replaced while the old app is still running, and the update is left to the user")
    forgetUpdates()


    let identifierScript = Process(), identifierOut = Pipe()
    identifierScript.executableURL = URL(fileURLWithPath: "/bin/sh")
    identifierScript.arguments = [URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().path + "/Tools/identifier.sh"]
    identifierScript.standardOutput = identifierOut
    try! identifierScript.run()
    let identifierRead = String(decoding: identifierOut.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    identifierScript.waitUntilExit()
    check(identifierScript.terminationStatus == 0 && identifierRead.trimmingCharacters(in: .newlines) == appIdentifier,
          "the build scripts read the same identifier as the app")
}

// MARK: - Downloading an update

// The real transfer, with GitHub replaced by answers built on the spot: nothing reaches the network
final class GitHubStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, url.path != "/hang" else { return }
        if url.path == "/announced" {
            // Announced as too large, then only a bit of it arrives: only the announcement can stop it
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                                  headerFields: ["Content-Length": "1000000"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(count: 70_000))
            return
        }
        let (status, body, headers): (Int, Data, [String: String]) = switch url.path {
        case "/ok": (200, Data("42\n".utf8), [:])
        case "/missing": (404, Data("Not Found".utf8), [:])
        default: (200, Data(count: 1000), [:])
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!,
                            cacheStoragePolicy: .notAllowed)
        for start in stride(from: 0, to: body.count, by: 100) { client?.urlProtocol(self, didLoad: body.subdata(in: start..<min(start + 100, body.count))) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
final class Completions: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Download] = []
    let first = DispatchSemaphore(value: 0)
    func add(_ result: Download) { lock.withLock { list.append(result) }; first.signal() }
    var all: [Download] { lock.withLock { list } }
}
func downloadsGroup() {
    let updates = updatesFolder()
    func transfer(_ path: String, limit: Int = 64, cancel: Bool = false, wait: Double = 10) -> (results: [Download], file: String?) {
        let destination = URL(fileURLWithPath: updates + "/transfer-\(UUID().uuidString)")
        let configuration = UpdateTransfer.configuration()
        configuration.protocolClasses = [GitHubStub.self]
        let completions = Completions()
        weak var gone: UpdateTransfer?
        autoreleasepool {
            let running = UpdateTransfer(URL(string: "https://github.com" + path)!, to: destination, limit: limit, configuration: configuration) {
                completions.add($0)
            }
            gone = running
            if cancel { running.cancel() }
            if completions.first.wait(timeout: .now() + wait) == .timedOut { check(false, "timed out waiting for the download of \(path) to end") }
            running.cancel()
        }
        // The session lets go of the transfer only after its last message, so from then on no other completion can arrive
        waitFor("the session to let go of the download of \(path)") { gone == nil }
        return (completions.all, try? String(contentsOf: destination, encoding: .utf8))
    }
    let fetched = transfer("/ok")
    check(fetched.results.count == 1 && fetched.results[0] != .failed && fetched.file == "42\n", "a download lands where it was asked, and ends once")
    for (path, cancel) in [("/missing", false), ("/hang", true)] {
        let ended = transfer(path, cancel: cancel)
        expect(ended.results, [.failed], "an error page and a cancelled download end once (\(path))")
        check(ended.file == nil, "an error page and a cancelled download save nothing (\(path))")
    }
    for (path, limit, wait) in [("/announced", 100_000, 3.0), ("/big", 64, 10)] {
        let stopped = transfer(path, limit: limit, wait: wait)
        expect(stopped.results, [.oversized], "a download above the limit, announced or written, stops as too large (\(path))")
        check(stopped.file == nil, "a download above the limit saves nothing (\(path))")
    }
    // The answers of a new download to a chain of redirects
    func redirects(_ targets: [String]) -> [Bool] {
        let configuration = UpdateTransfer.configuration()
        configuration.protocolClasses = [GitHubStub.self]
        let hopper = UpdateTransfer(URL(string: "https://github.com/hang")!, to: URL(fileURLWithPath: updates + "/hops-\(UUID().uuidString)"),
                                    limit: 64, configuration: configuration) { _ in }
        let task = URLSession.shared.dataTask(with: URL(string: "https://github.com/hang")!)
        let response = HTTPURLResponse(url: task.originalRequest!.url!, statusCode: 302, httpVersion: nil, headerFields: nil)!
        var answers: [Bool] = []
        for target in targets {
            hopper.urlSession(URLSession.shared, task: task, willPerformHTTPRedirection: response,
                              newRequest: URLRequest(url: URL(string: target)!)) { answers.append($0 != nil) }
        }
        hopper.cancel()
        return answers
    }
    expect(redirects(["https://example.com/a"]), [false], "a redirect to a host that is not GitHub is refused")
    expect(redirects(["https://objects.githubusercontent.com/b"] + (1...5).map { "https://github.com/\($0)" }), [true, true, true, true, true, false],
           "five redirects between GitHub hosts are followed, and a sixth is refused")
}

// MARK: - The update schedule

// A menu row found by what it does, so a change of wording can't hide it from the tests
func menuRow(_ menu: NSMenu, _ action: Selector) -> NSMenuItem? { menu.items.first { $0.action == action } }
let releasesRow = #selector(AppDelegate.openReleases), automaticRow = #selector(AppDelegate.toggleAutomaticUpdates)
func menuTexts(_ menu: NSMenu) -> [String] {
    menu.items.flatMap { item in [item.title] + (item.view?.subviews.compactMap { ($0 as? NSTextField)?.stringValue } ?? []) }
}

// The update schedule, with the network replaced by files written on the spot
func scheduleGroup() {
    let updates = updatesFolder(), imageSource = makeImageSource(in: updates)
    MainActor.assumeIsolated {
        let app = AppDelegate()
        app.idleSeconds = { 0 }
        defer { tearDown(app) }
        var spawned: [[String]] = [], quits = 0, spawnWorks = true, limits: [URL: Int] = [:]
        app.spawnHelper = { path, arguments in spawned.append([path] + arguments); return spawnWorks }
        app.quit = { quits += 1 }
        app.isPublished = true
        app.installedApp = URL(fileURLWithPath: updates + "/installed/Allowance.app")
        makeApp(app.installedApp.path, build: "3", marker: "installed")
        app.installedBuild = 3
        app.launchID = FileID(app.installedApp)
        var verifiedInstalled = true
        app.verifyApp = { url, build in url == app.installedApp && build == 3 && verifiedInstalled }
        var asked: [URL] = [], cancelled = 0, answer: String? = "3 14.0", pending: ((Download) -> Void)?, imageFails = false, imageTooLarge = false
        app.download = { url, destination, limit, done in
            asked.append(url)
            limits[url] = limit
            if url == Release.build, let answer {
                try? Data(answer.utf8).write(to: destination)
                done(.saved(destination))
            } else if url == Release.image, imageTooLarge {
                done(.oversized)
            } else if url == Release.image, answer != nil, !imageFails {
                try? Data("not an image".utf8).write(to: destination)
                done(.saved(destination))
            } else {
                pending = done
            }
            return { cancelled += 1 }
        }
        func spin(_ what: String = "the update step to settle", line: UInt = #line, until done: () -> Bool) { waitFor(what, line: line, until: done) }
        func settle(line: UInt = #line) { spin("the update request to end", line: line) { app.update.cancel == nil } }
        forgetUpdates()

        prefs.set(true, forKey: "automaticUpdatesOff")
        app.networkChanged(true)
        check(asked.isEmpty, "with automatic updates off nothing is asked")
        prefs.set(false, forKey: "automaticUpdatesOff")
        app.updateTick()
        settle()
        check(limits[Release.build] == Release.maxAnnouncement && Release.maxAnnouncement >= 1024,
              "the announcement may grow up to 1 KB, for the fields later versions add")
        check(asked == [Release.build] && prefs.object(forKey: "lastUpdateCheck") != nil && !app.manualUpdate,
              "the same build as the installed one ends the check for the day")
        app.optionHeld = { false }
        let quiet = NSMenu()
        app.menuNeedsUpdate(quiet)
        check(menuRow(quiet, releasesRow) == nil, "with nothing to do the menu has no update row")
        app.updateTick()
        check(asked.count == 1, "a second check waits a day")

        prefs.removeObject(forKey: "lastUpdateCheck")
        answer = nil
        app.updateTick()
        pending?(.failed)
        settle()
        check(abs((app.update.retry?.timeIntervalSinceNow ?? 0) - 3600) < 5 && prefs.object(forKey: "lastUpdateCheck") == nil,
              "a network error waits an hour and does not count as the day's check")
        app.updateTick()
        check(asked.count == 2, "nothing is asked again before the hour")
        let retry = app.update.retry
        app.clockReference = (wall: Date().addingTimeInterval(3 * 86_400), steady: ContinuousClock.now)
        app.update.retry = retry?.addingTimeInterval(3 * 86_400)
        app.clockChanged()
        check(abs((app.update.retry?.timeIntervalSinceNow ?? 0) - 3600) < 5, "a clock set back days does not stretch the hour before the retry")

        app.update.retry = nil
        // Days behind: the failed check above counted today, and the dates after it stand for the days with a check that follow
        check(app.behindDays == 1 && !app.manualUpdate, "a failed check counts its day as one without confirming the app is up to date")
        let firstDay = Calendar.current.startOfDay(for: Date()).addingTimeInterval(10 * 3600)
        func behindOn(_ days: Range<Int>, twice: Bool = false) {
            for n in days {
                let date = Calendar.current.date(byAdding: .day, value: n, to: firstDay)!
                app.noteBehind(at: date)
                if twice { app.noteBehind(at: date.addingTimeInterval(3600)) }
            }
        }
        app.clearBehind()
        behindOn(0..<13, twice: true)
        check(app.behindDays == 13 && !app.manualUpdate, "13 days behind, each counted once however many checks fail on it, leave no row")
        let shownUsage = app.store.usage, shownChecking = app.checking, shownNeutral = app.neutralUntil
        app.store.usage = [:]
        app.checking.removeAll()
        app.neutralUntil = .distantPast
        app.redraw(at: Date())
        let drawnBefore = app.lastDrawn
        behindOn(13..<14)
        check(app.manualUpdate && app.behindDays == 14, "the 14th day behind brings the row to update by hand")
        check(drawnBefore == "" && app.lastDrawn == "neutral", "and the item comes back to the bar at once, even with nothing else to show")
        app.store.usage = shownUsage
        app.checking = shownChecking
        app.neutralUntil = shownNeutral
        app.installedBuild = 4
        check(app.behindDays == 0 && !app.manualUpdate, "a new version, installed by hand or by itself, starts from zero")
        app.installedBuild = 3
        app.clearBehind()
        behindOn(0..<1)
        behindOn(20..<21)
        check(app.behindDays == 2 && !app.manualUpdate,
              "days with the Mac off or asleep don't count, so two failures 20 days apart are 2 days")
        app.clearBehind()
        behindOn(0..<14)
        var opened: [URL] = []
        app.openPage = { opened.append($0) }
        app.openReleases()
        check(opened == [Release.page] && app.behindDays == 0 && !app.manualUpdate,
              "clicking the row opens the releases page and starts the count again")
        app.clearBehind()
        app.update.cancel = {}
        app.updateTick()
        check(app.behindDays == 1, "a check or a preparation that never ends counts its day as one behind")
        app.update.cancel = nil
        behindOn(0..<14)
        answer = "3 14.0"
        app.updateTick()
        settle()
        check(app.behindDays == 0 && !app.manualUpdate, "a check that finds no newer version clears the days behind and the row")
        prefs.removeObject(forKey: "lastUpdateCheck")
        answer = "4 14.0"
        try! fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: updates + "/installed")
        app.updateTick()
        settle()
        check(app.manualUpdate && prefs.integer(forKey: "manualBuild") == 4 && asked.last == Release.build,
              "a newer build the user's copy cannot take on its own becomes the menu row, without downloading it")
        check(app.behindDays == 1, "a newer version not installed yet counts its day as one behind")
        try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: updates + "/installed")
        app.optionHeld = { false }
        let menu = NSMenu()
        app.menuNeedsUpdate(menu)
        check(menu.items.first?.action == releasesRow && menuRow(menu, automaticRow) == nil,
              "the menu leads to the release page at the top, and hides the switch without Option")
        app.store.usage = [:]
        app.checking.removeAll()
        app.neutralUntil = .distantPast
        check(kind(app.state(at: Date())) == "noData", "while the row waits the item stays in the bar, even with nothing to show")
        app.installedBuild = 4
        check(!app.manualUpdate && kind(app.state(at: Date())) == "hidden", "once that build is installed the row and the item go")
        app.installedBuild = 3

        prefs.removeObject(forKey: "lastUpdateCheck")
        prefs.removeObject(forKey: "manualBuild")
        imageFails = true
        for attempt in 1...3 {
            app.update.retry = nil
            pending = nil
            let askedBefore = asked.count
            app.updateTick()
            spin("attempt \(attempt) to ask for a new image") {
                asked.count > askedBefore && asked.last == Release.image && app.update.cancel != nil && pending != nil
            }
            pending?(.failed)
            pending = nil
            settle()
            if attempt == 1 {
                check(asked.suffix(2) == [Release.build, Release.image] && abs((app.update.retry?.timeIntervalSinceNow ?? 0) - 3600) < 5
                      && prefs.integer(forKey: "failedBuild") == 0 && prefs.object(forKey: "lastUpdateCheck") == nil && !app.manualUpdate,
                      "a download cut short is tried again in an hour, without giving up on that build")
            }
        }
        check(app.manualUpdate && prefs.object(forKey: "lastUpdateCheck") != nil && prefs.integer(forKey: "failedBuild") == 0 && app.update.attempts == nil,
              "the third attempt that comes to nothing leaves the build to the user until the next day")
        imageFails = false
        app.update.retry = nil
        // The build the third attempt left to the user is taken back, so only the rejected image can hand it over again
        for key in ["lastUpdateCheck", "manualBuild"] { prefs.removeObject(forKey: key) }
        app.idleSeconds = { 700 }
        let beforeIdle = asked.count
        app.liveTick()
        check(asked.count == beforeIdle + 1, "updates are checked even while the Mac is idle, when live checks are not")
        app.idleSeconds = { 0 }
        spin { app.update.cancel == nil && prefs.integer(forKey: "failedBuild") == 4 }
        check(asked.suffix(2) == [Release.build, Release.image] && prefs.integer(forKey: "failedBuild") == 4 && app.manualUpdate && app.update.staged == nil,
              "an image that fails its checks is never installed, and that build is left to the user")
        prefs.removeObject(forKey: "lastUpdateCheck")
        let before = asked.count
        app.updateTick()
        settle()
        check(asked.count == before + 1 && app.manualUpdate, "a build that failed once is not downloaded again")
        forgetUpdates()
        imageTooLarge = true
        app.updateTick()
        spin { app.update.cancel == nil && prefs.integer(forKey: "failedBuild") == 4 }
        check(prefs.integer(forKey: "failedBuild") == 4 && app.manualUpdate && prefs.object(forKey: "lastUpdateCheck") != nil && app.update.retry == nil,
              "an image larger than any release is left to the user at once, not downloaded again and again")
        imageTooLarge = false
        let noted = NSMenu(), ordinary = NSMenu()
        app.store.usage = [:]
        app.checking.removeAll()
        app.neutralUntil = .distantPast
        app.menuNeedsUpdate(noted)
        let manualBuild = prefs.integer(forKey: "manualBuild")
        prefs.removeObject(forKey: "manualBuild")
        app.menuNeedsUpdate(ordinary)
        prefs.set(manualBuild, forKey: "manualBuild")
        check(menuRow(noted, releasesRow) != nil && !Set(menuTexts(ordinary)).isSubset(of: menuTexts(noted)),
              "while the row waits the menu does not say the item will hide")
        forgetUpdates()
        app.update.ended = true
        let beforeEnd = asked.count
        app.updateTick()
        check(asked.count == beforeEnd, "once uninstall has begun, nothing is asked any more")
        app.update.ended = false

        // A build for a newer macOS than this Mac has, announced as such
        let thisMac = app.macOS
        func macOS(_ major: Int, _ minor: Int) -> OperatingSystemVersion { OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0) }
        app.macOS = macOS(15, 0)
        answer = "4 15.1"
        prefs.set(4, forKey: "manualBuild")
        prefs.set(2, forKey: "failedBuild")
        behindOn(0..<14)
        let beforeNewer = asked.count
        app.updateTick()
        settle()
        check(asked.count == beforeNewer + 1 && asked.last == Release.build, "a build announced for a newer macOS is not downloaded")
        check(!app.manualUpdate && prefs.object(forKey: "lastUpdateCheck") != nil && prefs.integer(forKey: "failedBuild") == 2,
              "it ends the day's check like an installed build, with no row and without being marked as failed")
        check(app.behindDays == 0, "a newer version for a newer macOS counts as up to date, so it clears the days behind")
        app.macOS = macOS(15, 1)
        prefs.removeObject(forKey: "lastUpdateCheck")
        app.updateTick()
        spin { app.update.cancel == nil && prefs.integer(forKey: "failedBuild") == 4 }
        check(asked.suffix(2) == [Release.build, Release.image], "once the Mac has that macOS, the same build is downloaded")

        // A build whose own app asks for a newer macOS than its announcement
        forgetUpdates()
        func prepared(minimum: String?) -> URL {
            let folder = stagingFolder(for: app.installedApp)!
            makeApp(folder.path + "/Allowance.app", build: "4", marker: "prepared", minimum: minimum)
            app.prepared(.ready(folder.appendingPathComponent("Allowance.app")), build: 4, folder: folder, run: app.update.run.current)
            return folder
        }
        prefs.set(4, forKey: "manualBuild")
        prefs.set(2, forKey: "failedBuild")
        let asking = prepared(minimum: "15.2")
        check(app.update.staged == nil && !fm.fileExists(atPath: asking.path), "a build whose app asks for a newer macOS than announced is not installed")
        check(!app.manualUpdate && prefs.integer(forKey: "failedBuild") == 2, "and it leaves no row, without being marked as failed")
        expect(prefs.string(forKey: "unsupportedRelease"), "4 15.2", "the build and the macOS its app asked for are kept for the next checks")
        let beforeTick = asked.count
        app.updateTick()
        check(prefs.object(forKey: "lastUpdateCheck") != nil && asked.count == beforeTick, "and the day's check is over")
        prefs.removeObject(forKey: "lastUpdateCheck")
        let beforeAsking = asked.count
        app.updateTick()
        settle()
        check(asked.count == beforeAsking + 1 && !app.manualUpdate,
              "it is not downloaded again while the Mac has an older macOS than its app asked for")
        expect(prefs.string(forKey: "unsupportedRelease"), "4 15.2", "and the macOS its app asked for is still kept after that check")
        answer = "5 15.0"
        prefs.removeObject(forKey: "lastUpdateCheck")
        app.updateTick()
        spin { app.update.cancel == nil && prefs.integer(forKey: "failedBuild") == 5 }
        check(asked.suffix(2) == [Release.build, Release.image], "a later build is not held back by the macOS an earlier one asked for")
        expect(prefs.string(forKey: "unsupportedRelease"), "4 15.2", "and the macOS asked for by the earlier one is still kept")
        answer = "4 15.0"
        app.macOS = macOS(15, 2)
        prefs.removeObject(forKey: "lastUpdateCheck")
        app.updateTick()
        spin { app.update.cancel == nil && prefs.integer(forKey: "failedBuild") == 4 }
        check(asked.suffix(2) == [Release.build, Release.image], "once the Mac has the macOS its app asked for, the build is downloaded again")
        forgetUpdates()
        for minimum in ["15.2", "14.0", "15.x", nil] {
            _ = prepared(minimum: minimum)
            check(app.update.staged?.build == 4, "on macOS 15.2 a build whose app asks for \(minimum ?? "no macOS in particular") is prepared")
            app.dropStaged()
        }
        forgetUpdates()
        app.macOS = thisMac
        answer = "4 14.0"

        // A prepared candidate
        let candidate = stagingFolder(for: app.installedApp)!
        makeApp(candidate.path + "/Allowance.app", build: "4", marker: "candidate")
        app.update.staged = (candidate.appendingPathComponent("Allowance.app"), 4)
        prefs.set(Date().timeIntervalSince1970, forKey: "lastUpdateCheck")
        let quietCount = asked.count
        app.updateTick()
        check(app.update.staged != nil && asked.count == quietCount, "a prepared update waits while the Mac is in use")
        prefs.set(Date().addingTimeInterval(-86_400).timeIntervalSince1970, forKey: "lastUpdateCheck")
        app.update.retry = nil
        app.updateTick()
        check(app.update.staged == nil && !fm.fileExists(atPath: candidate.path) && asked.count == quietCount + 1,
              "a day later the prepared update makes way for a new check")
        settle()
        let leftover = stagingFolder(for: app.installedApp)!
        makeApp(leftover.path + "/Allowance.app", build: "4", marker: "leftover")
        app.update.staged = (leftover.appendingPathComponent("Allowance.app"), 4)
        app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        check(app.update.staged == nil && !fm.fileExists(atPath: leftover.path) && prefs.object(forKey: "lastUpdateCheck") == nil,
              "quitting with an update not yet installed leaves nothing behind, and the next launch checks again")
        let vanished = stagingFolder(for: app.installedApp)!
        makeApp(vanished.path + "/Allowance.app", build: "4", marker: "vanished")
        app.update.staged = (vanished.appendingPathComponent("Allowance.app"), 4)
        try! fm.removeItem(atPath: vanished.path + "/Allowance.app")
        prefs.set(Date().timeIntervalSince1970, forKey: "lastUpdateCheck")
        let idleBefore = app.idleSeconds
        app.idleSeconds = { 400 }
        app.updateTick()
        app.idleSeconds = idleBefore
        check(app.update.staged == nil && !fm.fileExists(atPath: vanished.path), "a prepared copy that has gone is simply dropped")
        let unsigned = stagingFolder(for: app.installedApp)!
        makeApp(unsigned.path + "/Allowance.app", build: "4", marker: "unsigned")
        // The row left by the image rejected above is set aside, so each failure here shows only what it leaves itself
        let rowBefore = prefs.object(forKey: "manualBuild"), checkedBefore = prefs.object(forKey: "lastUpdateCheck")
        prefs.removeObject(forKey: "manualBuild")
        verifiedInstalled = false
        app.install((unsigned.appendingPathComponent("Allowance.app"), 4))
        verifiedInstalled = true
        check(!fm.fileExists(atPath: unsigned.path), "the helper never starts from an installed copy that is not my own signed one")
        check(app.manualUpdate && prefs.integer(forKey: "manualBuild") == 4,
              "a copy that fails its own check offers the download page, since it can't update itself")
        prefs.removeObject(forKey: "manualBuild")
        let moved = stagingFolder(for: app.installedApp)!
        makeApp(moved.path + "/Allowance.app", build: "4", marker: "moved")
        let launchedFrom = app.launchID
        app.launchID = FileID(device: 0, inode: 0)
        app.install((moved.appendingPathComponent("Allowance.app"), 4))
        app.launchID = launchedFrom
        check(!fm.fileExists(atPath: moved.path), "an app replaced on disk while running is not replaced again")
        check(prefs.object(forKey: "manualBuild") == nil, "an app replaced on disk shows no download row, since the copy now there looks for updates on its own")
        prefs.set(rowBefore, forKey: "manualBuild")
        prefs.set(checkedBefore, forKey: "lastUpdateCheck")
        check(spawned.isEmpty && quits == 0 && prefs.object(forKey: "handoff") == nil, "a candidate that is dropped starts no helper and does not quit")

        // The install, with the helper and the quit only recorded
        let ready = stagingFolder(for: app.installedApp)!
        makeApp(ready.path + "/Allowance.app", build: "4", marker: "ready")
        app.update.staged = (ready.appendingPathComponent("Allowance.app"), 4)
        prefs.set(Date().timeIntervalSince1970, forKey: "lastUpdateCheck")
        app.idleSeconds = { 400 }
        app.updateTick()
        let handed = Handoff(record: prefs.dictionary(forKey: "handoff"))
        check(spawned == [[app.installedApp.path + "/Contents/MacOS/Allowance", "--finish-update", String(getpid())]] && quits == 1
              && handed == Handoff(folder: ready, build: 4, installed: app.installedApp, oldBuild: 3) && app.update.staged == nil
              && fm.fileExists(atPath: ready.path + "/Allowance.app"),
              "on an idle Mac the handoff is written down, the helper starts from the installed app with my pid only, and the app quits")
        // Nothing left to the user yet, so only the helper that cannot start can hand the update over
        for key in ["handoff", "manualBuild"] { prefs.removeObject(forKey: key) }
        spawnWorks = false
        let unstarted = stagingFolder(for: app.installedApp)!
        makeApp(unstarted.path + "/Allowance.app", build: "4", marker: "unstarted")
        app.update.staged = (unstarted.appendingPathComponent("Allowance.app"), 4)
        app.updateTick()
        check(spawned.count == 2 && quits == 1 && !fm.fileExists(atPath: unstarted.path) && app.manualUpdate && prefs.object(forKey: "handoff") == nil,
              "a helper that cannot start leaves the app running, and the update to the user")
        app.idleSeconds = { 0 }
        clearStaging(ready)

        // Quitting while an image is mounted, also on a macOS without `hdiutil`, where the volume is ejected by its mount point
        for (tool, how) in [("/usr/bin/hdiutil", ""), (updates + "/no-hdiutil", ", without hdiutil too")] {
            let preparing = stagingFolder(for: app.installedApp)!, preparingImage = preparing.appendingPathComponent("Allowance.dmg")
            check(runSystemTool("/usr/bin/hdiutil", ["create", "-quiet", "-volname", "Allowance", "-srcfolder", imageSource,
                                                     "-format", "UDZO", preparingImage.path]), "an image to prepare is created")
            try! fm.createDirectory(at: preparing.appendingPathComponent("image"), withIntermediateDirectories: false)
            check(mountImage(preparingImage, at: preparing.appendingPathComponent("image")), "the image to prepare is mounted")
            app.update.preparing = preparing
            expect(attachedDevices(of: preparingImage)?.count, 1, "the image being prepared is attached before quitting")
            // A file still open on the volume, as while the app is copied from it, turns down the plain detach
            let held = FileHandle(forReadingAtPath: preparing.path + "/image/Allowance.app/Contents/Info.plist")
            check(held != nil, "a file on the image being prepared is held open")
            hdiutilPath = tool
            app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            hdiutilPath = "/usr/bin/hdiutil"
            check(attachedDevices(of: preparingImage) == [] && !fm.fileExists(atPath: preparing.path),
                  "quitting while an image is being prepared detaches it, even with a file open on it, and removes its folder" + how)
            try? held?.close()
            // Something is left to detach only when the check above fails
            detachAll(preparingImage)
            clearStaging(preparing)
            app.update.preparing = nil
        }

        // Quitting during the download, before the image has a folder to be mounted in
        let realDetach = app.detachImage
        var detaches = 0
        app.detachImage = { _, _ in detaches += 1; return true }
        let downloading = stagingFolder(for: app.installedApp)!
        app.update.preparing = downloading
        app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        check(detaches == 0 && !fm.fileExists(atPath: downloading.path),
              "quitting during the download asks nothing of the disk tools, since no image is attached yet")
        app.update.preparing = nil

        // Quitting while a disk tool hangs
        let release = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
        app.detachImage = { _, _ in
            _ = release.wait(timeout: .now() + 30)
            finished.signal()
            return false
        }
        let hanging = stagingFolder(for: app.installedApp)!
        try! fm.createDirectory(at: hanging.appendingPathComponent("image"), withIntermediateDirectories: false)
        app.update.preparing = hanging
        app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        check(finished.wait(timeout: .now()) == .timedOut, "a detach that hangs doesn't hold up the quit, so it can't hold up a log out")
        release.signal()
        _ = finished.wait(timeout: .now() + 30)
        app.update.preparing = nil
        clearStaging(hanging)
        app.detachImage = realDetach

        // Turning updates off
        forgetUpdates()
        answer = nil
        app.updateTick()
        let late = pending
        app.optionHeld = { true }
        app.menuNeedsUpdate(menu)
        let toggle = menuRow(menu, automaticRow)
        check(toggle?.state == .on, "with Option held the menu shows the switch, on by default")
        let beforeOff = asked.count
        app.toggleAutomaticUpdates()
        let lateFile = URL(fileURLWithPath: updates + "/late-build")
        try! Data("4 14.0\n".utf8).write(to: lateFile)
        late?(.saved(lateFile))
        drainMain()
        check(prefs.bool(forKey: "automaticUpdatesOff") && cancelled > 0 && app.update.cancel == nil && app.update.retry == nil
              && !app.manualUpdate && asked.count == beforeOff,
              "switching updates off stops what is in flight, and a newer build announced late downloads nothing")
        behindOn(0..<20)
        check(!app.manualUpdate, "with automatic updates off there is no row, whatever the days behind")
        app.menuNeedsUpdate(menu)
        check(menuRow(menu, automaticRow)?.state == .off && menuRow(menu, releasesRow) == nil,
              "switched off, the menu shows the switch off and no update row")
        app.toggleAutomaticUpdates()
        check(app.behindDays == 0, "switching updates back on starts the days behind from zero")
        let afterOn = asked.count
        let again = pending
        try! Data("4 14.0\n".utf8).write(to: lateFile)
        late?(.saved(lateFile))
        drainMain()
        check(asked.count == afterOn && app.update.cancel != nil, "switched off and on again, an answer to the earlier request is still dropped")
        again?(.failed)
        settle()

        app.idleSeconds = { 400 }
        check(app.readyToInstall, "an idle Mac with the menu closed is ready to install")
        app.menuOpen = true
        check(!app.readyToInstall, "an open menu postpones the installation")
        app.menuOpen = false
        app.idleSeconds = { 30 }
        check(!app.readyToInstall, "a Mac in use postpones the installation")
        app.stopUpdates()
        forgetUpdates()
    }
}

// MARK: - The window of the release image

/*
 * The records of a .DS_Store, read as the people who decoded the format
 * describe it: a buddy allocator whose blocks hold a tree of records. Only a
 * tree of a single leaf is read, the shape dmgwindow.swift writes, and any
 * other shape reads as nil.
 */
func storeRecords(_ path: String) -> [String: [String: Data]]? {
    guard let file = fm.contents(atPath: path) else { return nil }
    let bytes = [UInt8](file)
    func number(_ at: Int, size: Int = 4) -> Int? {
        at >= 0 && at + size <= bytes.count ? bytes[at..<at + size].reduce(0) { $0 << 8 | Int($1) } : nil
    }
    func text(_ at: Int, _ count: Int) -> String? {
        at >= 0 && at + count <= bytes.count ? String(decoding: bytes[at..<at + count], as: UTF8.self) : nil
    }
    // Offsets skip the first 4 bytes of the file, and an address keeps the power of 2 of its block's size in its 5 low bits
    func block(_ address: Int) -> Int { 4 + (address & ~0x1f) }
    guard number(0) == 1, text(4, 4) == "Bud1", let offset = number(8), number(16) == offset, let blocks = number(4 + offset) else {
        return nil
    }
    let root = 4 + offset, addresses = (0..<blocks).compactMap { number(root + 8 + 4 * $0) }
    // The names of the trees follow the room for the addresses, kept in steps of 256
    var at = root + 8 + 4 * ((blocks + 255) / 256 * 256), tree: Int?
    guard addresses.count == blocks, let names = number(at) else { return nil }
    at += 4
    for _ in 0..<names {
        guard let length = number(at, size: 1), let name = text(at + 1, length), let value = number(at + 1 + length) else { return nil }
        if name == "DSDB" { tree = value }
        at += 5 + length
    }
    // The description of the tree starts with its root node and the number of levels above the leaves
    guard let tree, tree < blocks, let node = number(block(addresses[tree])), node < blocks,
          number(block(addresses[tree]) + 4) == 0 else { return nil }
    at = block(addresses[node])
    guard number(at) == 0, let count = number(at + 4) else { return nil }
    at += 8
    var records: [String: [String: Data]] = [:]
    for _ in 0..<count {
        guard let units = number(at), at + 4 + 2 * units + 8 <= bytes.count else { return nil }
        let name = String(decoding: (0..<units).map { UInt16(bytes[at + 4 + 2 * $0]) << 8 | UInt16(bytes[at + 5 + 2 * $0]) },
                          as: UTF16.self)
        at += 4 + 2 * units
        let code = text(at, 4)!, type = text(at + 4, 4)!
        at += 8
        var length = 4
        if type == "blob" {
            guard let size = number(at) else { return nil }
            at += 4
            length = size
        } else if !["long", "shor", "type"].contains(type) {
            return nil
        }
        guard at + length <= bytes.count else { return nil }
        records[name, default: [:]][code] = Data(bytes[at..<at + length])
        at += length
    }
    return records
}

// The script release.sh runs, run the way it runs it, so a script that no longer compiles fails the tests too
func layOutWindow(_ folder: String, volume: String) -> Int32 {
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().path + "/Tools/dmgwindow.swift"
    let run = Process()
    run.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
    run.arguments = [script, folder, volume]
    run.standardError = FileHandle.nullDevice
    try! run.run()
    run.waitUntilExit()
    return run.terminationStatus
}

func windowGroup() {
    // A folder as release.sh prepares it for the image: the app and the link to Applications
    func imageFolder(_ name: String) -> String {
        let folder = home + "/window/" + name
        makeApp(folder + "/Allowance.app", marker: name)
        try! fm.createSymbolicLink(atPath: folder + "/Applications", withDestinationPath: "/Applications")
        return folder
    }
    let image = imageFolder("image")
    expect(layOutWindow(image, volume: "Allowance"), 0, "the window of the image is laid out")
    expect((try? fm.contentsOfDirectory(atPath: image))?.sorted(), [".DS_Store", ".background", "Allowance.app", "Applications"],
           "the window adds only its 2 hidden items to the image")
    check(marker(image + "/Allowance.app") == "image"
          && (try? fm.destinationOfSymbolicLink(atPath: image + "/Applications")) == "/Applications",
          "the app and the link stay as they were")

    let layout = storeRecords(image + "/.DS_Store")
    check(layout != nil, "the layout reads as a .DS_Store")
    func settings(_ code: String) -> [String: Any] {
        layout?["."]?[code].flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] } ?? [:]
    }
    // Where an icon stands: its center, from the top left corner of the area under the title bar
    func place(_ name: String) -> CGPoint? {
        guard let value = layout?[name]?["Iloc"], value.count >= 8 else { return nil }
        let bytes = [UInt8](value)
        return CGPoint(x: bytes[0..<4].reduce(0) { $0 << 8 | Int($1) }, y: bytes[4..<8].reduce(0) { $0 << 8 | Int($1) })
    }
    let window = settings("bwsp"), icons = settings("icvp"), bounds = NSRectFromString(window["WindowBounds"] as? String ?? "")
    expect(layout?["."]?["icvl"].map { String(decoding: $0, as: UTF8.self) }, "icnv", "Finder shows the image as icons")
    check(["ShowToolbar", "ShowSidebar", "ShowStatusBar", "ShowPathbar"].allSatisfy { window[$0] as? Bool == false },
          "the window has no toolbar, sidebar or bars")
    let app = place("Allowance.app"), folder = place("Applications")
    if let app, let folder, let icon = icons["iconSize"] as? Double, let label = icons["textSize"] as? Double, bounds.width > 0 {
        check(app.x == bounds.width / 2 && folder.x == app.x, "both icons stand in the middle of the window")
        check(app.y + icon <= folder.y, "the app stands above the Applications folder")
        // A whole title bar of 32 points, the tallest measured, taken out of the height leaves less room than Finder gives
        check(folder.y + icon / 2 + 2 * label <= bounds.height - 32, "the folder and its name stay inside the window")
    } else {
        check(false, "the layout places both icons in a window of a known size")
    }

    // The tagged fields of an alias, version 2: they start after 150 bytes, each padded to an even length
    let alias = [UInt8](icons["backgroundImageAlias"] as? Data ?? Data())
    var tags: [Int: String] = [:], at = 150
    while at + 4 <= alias.count, alias[at] != 0xff || alias[at + 1] != 0xff {
        let tag = Int(alias[at]) << 8 | Int(alias[at + 1]), length = Int(alias[at + 2]) << 8 | Int(alias[at + 3])
        guard at + 4 + length <= alias.count else { break }
        tags[tag] = String(decoding: alias[(at + 4)..<(at + 4 + length)], as: UTF8.self)
        at += 4 + length + length % 2
    }
    // What Finder needs: a picture as background, an alias as long as it says, the volume's mount point and the path inside it
    check(icons["backgroundType"] as? Int == 2 && alias.count > 6 && Int(alias[4]) << 8 | Int(alias[5]) == alias.count
          && tags[19] == "/Volumes/Allowance" && tags[18].map { fm.fileExists(atPath: image + $0) } == true,
          "the background is the picture inside the image, found through the volume's name")
    let picture = NSImage(contentsOfFile: image + "/.background/background.tiff")?.representations ?? []
    check(picture.count == 2 && picture.allSatisfy { $0.size == bounds.size }
          && Set(picture.map { $0.pixelsWide / max(Int($0.size.width), 1) }) == [1, 2],
          "the picture covers the whole window, with a sharp version for Retina screens")
    if let small = picture.first(where: { $0.pixelsWide == Int(bounds.width) }) as? NSBitmapImageRep, let pixels = small.cgImage,
       let app, let folder,
       let context = CGContext(data: nil, width: pixels.width, height: pixels.height, bitsPerComponent: 8, bytesPerRow: pixels.width * 4,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
        context.draw(pixels, in: CGRect(x: 0, y: 0, width: pixels.width, height: pixels.height))
        let rgba = context.data!.assumingMemoryBound(to: UInt8.self)
        // The rows come from the top, as the icon places count them, and the arrow may lie only in the column between the icons
        var stray = 0, warm = false, blueWidths: [Int: Int] = [:]
        for y in 0..<pixels.height {
            for x in 0..<pixels.width {
                let i = (y * pixels.width + x) * 4, r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
                if abs(CGFloat(x) - app.x) <= 20 && CGFloat(y) > app.y && CGFloat(y) < folder.y {
                    warm = warm || r > b + 100
                    if b > r + 100 { blueWidths[y, default: 0] += 1 }
                } else if (r, g, b) != (255, 255, 255) {
                    stray += 1
                }
            }
        }
        expect(stray, 0, "the picture is white everywhere but the arrow, so the black names stay readable")
        check(warm && !blueWidths.isEmpty, "the arrow between the icons has a terracotta line and a blue one, as the rings of the icon")
        // The head is where the blue is widest, so it must lie in the half of the arrow nearer the folder
        let blueRows = blueWidths.keys, head = blueWidths.max { $0.value < $1.value }?.key
        check(head.map { 2 * $0 > blueRows.min()! + blueRows.max()! } == true, "the arrow points down, from the app to the folder")
    } else {
        check(false, "the picture can be read at its 1x size")
    }

    let accented = imageFolder("accented")
    check(layOutWindow(accented, volume: "Allowance più") != 0 && !fm.fileExists(atPath: accented + "/.DS_Store")
          && !fm.fileExists(atPath: accented + "/.background"),
          "a volume name the alias can't carry is refused before anything is written")
}

// MARK: - Running the chosen group

// A group stuck somewhere no wait above covers ends here, naming itself, instead of holding up the whole run
let groupLimit = 120.0
DispatchQueue.global().asyncAfter(deadline: .now() + groupLimit) {
    print("FAILED: the group \(group.key) did not end within \(Int(groupLimit)) seconds")
    exit(3)
}
group.value()
prefs.removePersistentDomain(forName: prefsDomain)
check(prefs.persistentDomain(forName: prefsDomain)?.isEmpty != false, "the test suite leaves no preferences")
print("\(passed) tests passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
