/* DESIGN ------------------------------------------------------------------
 * Tests for the Allowance logic: parsing /usage, Codex replies, session files,
 * snapshots per session, account switches, edits to the Claude Code settings and
 * configurations moved with CLAUDE_CONFIG_DIR or CODEX_HOME.
 *
 * I chose dependency-free tests compiled together with the app's sources. They
 * create a fresh temporary home (ALLOWANCE_HOME, set by run.sh), so a link
 * planted in a folder used before cannot lead them to real files. Preferences
 * live in a suite stored inside that home, so they go with it.
 * ------------------------------------------------------------------------- */

import Foundation
import AppKit

// One line at a time, so a crash cannot swallow the failures printed before it
setvbuf(stdout, nil, _IOLBF, 0)

// Two modes of this binary, for the update tests that need another process: report its session, or wait and end
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--report-session" {
    try? "\(getsid(0)) \(getpid())".write(toFile: CommandLine.arguments[2], atomically: true, encoding: .utf8)
    exit(0)
}
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--linger", let seconds = Double(CommandLine.arguments[2]) {
    Thread.sleep(forTimeInterval: seconds)
    exit(0)
}

// Symlinks and "/." spellings are resolved first, so only a real temporary folder passes.
// Resolving drops "/private" from a path that exists, so both spellings of /tmp count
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
func check(_ ok: Bool, _ name: String) {
    if ok { passed += 1 } else { failed += 1; print("FAILED: \(name)") }
}

let t0 = now()
let fm = FileManager.default
try? fm.createDirectory(atPath: claudeSessionsDir, withIntermediateDirectories: true)
try? fm.createDirectory(atPath: home + "/.claude", withIntermediateDirectories: true)
try? fm.createDirectory(atPath: codexDir, withIntermediateDirectories: true)
check(!allowedHome("/private/tmp-other/missing-\(UUID())") && !allowedHome("/tmp-other/missing-\(UUID())") && allowedHome(home),
      "even a nonexistent home needs a real temporary parent")
// A suite named by a path lives in that file: inside the fresh test home, each run has its own and leaves nothing behind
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
    check(d.timeIntervalSince1970 > t0 - 86400 && d.timeIntervalSince1970 < t0 + 367 * 86400, "a reset without a year falls within the next twelve months")
    check(rome.component(.month, from: d) == 1 && rome.component(.hour, from: d) == 10, "reset on January 2 at 10")
} else {
    check(false, "reset with date and hour without minutes")
}
if let d = parseReset("11:05pm", zone: "Europe/Rome") {
    check(d.timeIntervalSince1970 > t0 - 60 && d.timeIntervalSince1970 < t0 + 86400, "a reset with only the time falls within a day")
} else {
    check(false, "reset with only the time")
}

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
if case .accountOnly("A") = claudeLive(from: claudeReply([:]), status: 1, account: "A") { check(true, "") } else { check(false, "a non-zero exit gives the account without numbers") }
if case .accountOnly("A") = claudeLive(from: claudeReply(["result": "Something new"]), status: 0, account: "A") { check(true, "") } else { check(false, "unknown wording keeps the numbers, it does not hide the service") }
check(parseClaudeUsage("Current session: 5000% used") == nil, "an absurd percentage from /usage is never saved")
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
check(!claudeLiveAllowed(), "a switch just set keeps the live check off")
try! fm.setAttributes([.modificationDate: Date().addingTimeInterval(-8 * 86400)], ofItemAtPath: claudeLiveOff)
check(claudeLiveAllowed() && !fm.fileExists(atPath: claudeLiveOff), "after a week the live check gets one more try")
check(claudeLiveAllowed(), "without the switch the live check runs")
fm.createFile(atPath: claudeLiveOff, contents: nil)
try! fm.setAttributes([.modificationDate: Date().addingTimeInterval(3600)], ofItemAtPath: claudeLiveOff)
check(claudeLiveAllowed(), "a switch dated in the future, after the clock moved back, does not wait longer")
try? fm.removeItem(atPath: claudeLiveOff)
try! fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: cacheDir)
_ = claudeLive(from: claudeReply(["num_turns": 1]), status: 0, account: "A")
check(!fm.fileExists(atPath: claudeLiveOff) && !claudeLiveAllowed(), "a switch that cannot be written to disk still holds in memory")
try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cacheDir)
claudeLiveOffInMemory = nil

// MARK: - Numbers and words

let english = Locale(identifier: "en_US")
let start = Date(timeIntervalSince1970: t0)
check(resetPhrase(until: start.addingTimeInterval(4 * 3600 + 20 * 60 + 30), from: start, locale: english) == "resets in 4h 20m", "reset in hours and minutes")
check(resetPhrase(until: start.addingTimeInterval(3 * 86400 + 21 * 3600), from: start, locale: english) == "resets in 3d 21h", "reset in days and hours")
check(resetPhrase(until: start.addingTimeInterval(10), from: start, locale: english) == "resets in 1m", "a reset under a minute away still reads one minute")
check(Limit(["used_percentage": true, "resets_at": t0 + 3600]) == nil && Limit(["used_percentage": 1, "resets_at": t0 + 3600]) != nil,
      "a true or false is never read as a percentage")
check(Limit(["used_percentage": 1e30]) == nil, "an absurd percentage is rejected instead of crashing")
check(Limit(["used_percentage": -5]) == nil, "a negative percentage is rejected")
check(Limit(["used_percentage": 42, "resets_at": t0 + 1000 * 86400])?.resets == nil, "a reset years away is ignored")
check(fillWidth(16, track: 20) == 3.2 && fillWidth(40, track: 20) == 8 && fillWidth(72, track: 20) == 14.4, "the bar fill is proportional to the percentage")
check(fillWidth(0, track: 20) == 0 && fillWidth(0.5, track: 20) == 1.5 && fillWidth(250, track: 20) == 20, "an empty bar stays empty, a tiny value stays visible, overflow is capped")
let almost = Limit(["used_percentage": 89.6, "resets_at": t0 + 3600]), below = Limit(["used_percentage": 89.4, "resets_at": t0 + 3600])
let claudeColor = Service.claude.color
check(pct(almost) == "90%" && fillColor(almost, service: claudeColor) == claudeColor && fillColor(below, service: claudeColor) == .labelColor,
      "a bar takes its service color from the rounded 90%, so the color matches the digits")
func alpha(of color: NSColor, in name: NSAppearance.Name) -> CGFloat {
    var alpha: CGFloat = 0
    NSAppearance(named: name)!.performAsCurrentDrawingAppearance { alpha = color.usingColorSpace(.sRGB)!.alphaComponent }
    return alpha
}
check(abs(alpha(of: trackColor, in: .darkAqua) - 0.45) < 0.01 && abs(alpha(of: trackColor, in: .aqua) - 0.25) < 0.01,
      "the empty part is 45% on a dark bar and 25% on a light one")
let sample: [String: Any] = ["session": ["used_percentage": 27], "weekly": ["used_percentage": 72], "updated": t0]
let currentItem = barImage([Reading(service: .claude, usage: Usage(sample))])
let staleItem = barImage([Reading(service: .claude, usage: Usage(sample), current: false)])
check(staleItem.size.width < currentItem.size.width - 15, "a reading that is not current shows dashes in place of bars and numbers")
let pixels = NSBitmapImageRep(data: staleItem.tiffRepresentation!)!
let ink = (0..<pixels.pixelsHigh).filter {
    (pixels.colorAt(x: pixels.pixelsWide - 4, y: $0)?.alphaComponent ?? 0) > 0
}
let middle = pixels.pixelsHigh / 2
check(ink.contains { $0 < middle } && ink.contains { $0 > middle } && !ink.contains(middle),
      "the dashed image draws a separate stroke in each row")
let delegateMethods = [#selector(NSMenuDelegate.menuNeedsUpdate(_:)), #selector(NSMenuDelegate.menuWillOpen(_:)),
                       #selector(NSMenuDelegate.menuDidClose(_:)),
                       #selector(NSApplicationDelegate.applicationShouldHandleReopen(_:hasVisibleWindows:))]
check(delegateMethods.allSatisfy { AppDelegate.instancesRespond(to: $0) }, "the delegate methods in every file still reach AppKit")
let failedTwice = Checks(failures: 2)
check(failedTwice.current(reading: nil, age: 100, offline: true), "a reading under three minutes old stays, whatever happens")
check(failedTwice.current(reading: nil, age: 180, offline: true) && !Checks().current(reading: nil, age: 180.5, offline: true),
      "three minutes exactly is still current, a moment more is not")
let oneExpired = Usage(["session": ["used_percentage": 50, "resets_at": t0 - 10], "weekly": ["used_percentage": 30, "resets_at": t0 + 86400]])
check(oneExpired.visible(at: Date()) && pct(oneExpired.session) == "0%" && pct(oneExpired.weekly) == "30%",
      "an expired window reads 0% while the other keeps its value")
let bothExpired = Usage(["session": ["used_percentage": 50, "resets_at": t0 - 10], "weekly": ["used_percentage": 30, "resets_at": t0 - 10]])
check(!bothExpired.visible(at: Date()), "with every window expired the service hides")
let weekMissing = Usage(["session": ["used_percentage": 0, "resets_at": t0 + 3600]])
check(weekMissing.visible(at: Date()) && pct(weekMissing.session) == "0%" && pct(weekMissing.weekly) == "–", "a zero reads 0%, a missing window reads as a dash")
check(Checks().current(reading: nil, age: 3600, offline: false) && Checks().current(reading: nil, age: .infinity, offline: false),
      "an old reading stays until a check fails or cannot run: a Mac left idle shows no dashes")
check(!Checks().current(reading: nil, age: 400, offline: true) && !failedTwice.current(reading: nil, age: 400, offline: false),
      "old, and two checks in a row failed or the network is gone: it turns to dashes")
check(duration(14 * 60 + 20, locale: english) == "14m" && duration(3 * 3600 + 5 * 60, locale: english) == "3h 5m",
      "the age of a reading reads like the reset times")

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

check(menuShape(bar(claudeNow), offline: false) == menuShape(bar(Reading(service: .claude, usage: reading(60, 80))), offline: false),
      "new numbers keep the open menu's shape, so its rows update in place")
check(menuShape(bar(claudeNow), offline: false) != menuShape(bar(claudeStale), offline: false) &&
      menuShape(bar(claudeStale), offline: false) != menuShape(bar(claudeStale), offline: true),
      "a reading turning stale or the network going changes the shape, so the menu waits for the next opening")
check(menuShape(.neutral(.checking), offline: false) != menuShape(.neutral(.noData), offline: false), "each neutral case has its own menu")

check(spoken(bar(claudeNow)) == "Claude: 5-hour limit 27%, Weekly 72%", "VoiceOver reads both limits of a current reading")
let codexStale = Reading(service: .codex, usage: reading(3, 10, updated: t0 - 860), current: false)
let at = Date(timeIntervalSince1970: t0)
check(staleness(codexStale.usage, now: at) == String(format: "Not updated for %@", duration(860)), "the age of a stale reading counts from its last update")
check(spoken(bar(claudeNow, codexStale), now: at) == "Claude: 5-hour limit 27%, Weekly 72%. Codex: Not available, " + staleness(codexStale.usage, now: at),
      "VoiceOver says a stale reading is not available, and since when")
check(spoken(.neutral(.checking)) == "Checking usage limits…" && spoken(.neutral(.offline)) == "No Internet connection" &&
      spoken(.neutral(.noData)) == "No usage data" && spoken(.hidden) == "", "the rings speak their state, a hidden item says nothing")

let soon = [Service.claude: Usage(["session": ["used_percentage": 10, "resets_at": t0 + 600], "weekly": ["used_percentage": 10, "resets_at": t0 - 10],
                                   "updated": t0 - 100])]
func wake(_ usage: [Service: Usage], neutral: Double = -1, checking: Double? = nil, watched: [Service] = [], dashed: [Service] = []) -> Double? {
    nextRender(after: at, usage: usage, neutralUntil: at.addingTimeInterval(neutral),
               checkingUntil: checking.map { at.addingTimeInterval($0) }, watched: watched, dashed: dashed)?.timeIntervalSince(at).rounded()
}
check(wake(soon) == 600, "the item wakes at the next reset, an expired one ignored")
check(wake(soon, watched: [.claude]) == 81 && wake(soon, watched: [.codex]) == 600,
      "a reading turning stale wakes the item only while its service is watched")
check(wake(soon, neutral: 60, checking: 30, watched: [.claude]) == 30 && wake(soon, neutral: 60) == 60,
      "the end of the start or of the neutral minute wakes the item when it comes first")
check(wake([.claude: bothExpired], neutral: -5, checking: -1, watched: [.claude]) == nil, "nothing in the past wakes the item")
let longStale = [Service.codex: Usage(["session": ["used_percentage": 3, "resets_at": t0 + 7200], "updated": t0 - 200])]
check(wake(longStale, dashed: [.codex]) == 40 && wake(longStale) == 7200,
      "a reading shown as dashes wakes the item at the next minute of its age, so VoiceOver hears it grow")
check(wake([.codex: reading(1, 2, updated: t0 - 180)], watched: [.codex]) == 1,
      "at exactly three minutes a current reading still has a wake-up for dashes")
check(wake([.codex: reading(1, 2, updated: t0 + 100)], dashed: [.codex]) == 160,
      "after a rollback past the observation VoiceOver still wakes when its age starts advancing")

// The checks of one service, second by second from numbers taken at `at`
func moment(_ s: Double) -> Date { at.addingTimeInterval(s) }
var c = Checks()
check(c.due(age: 30, at: moment(30)), "a service never checked is asked at once")
c.start(at: moment(-1))
c.finish(settled: true, reading: moment(0), age: 0, at: moment(0))
check(!c.due(age: 119, at: moment(119)) && c.due(age: 120, at: moment(120)), "a service is asked again when its numbers turn two minutes old")
var files = Checks()
files.start(at: moment(-400))
files.finish(settled: true, reading: moment(-400), age: 0, at: moment(-399))
check(!files.due(age: 110, at: moment(110)) && files.due(age: 120, at: moment(120)),
      "numbers from the files are checked when they turn two minutes old, however long ago the last check answered")
check(!c.due(age: 30, at: moment(598)) && c.due(age: 30, at: moment(599)),
      "fresh numbers from the files skip the check, but every ten minutes it runs anyway, for an account switch")
// Asked at two minutes and failed: the numbers stay, and one more try comes a minute after the answer
c.start(at: moment(120))
c.finish(settled: false, reading: moment(0), age: 121.5, at: moment(121.5))
check(c.current(reading: moment(0), age: 121.5, offline: false) && c.current(reading: moment(0), age: 181, offline: false),
      "one failed check on fresh numbers shows no dashes, even once they pass three minutes")
check(!c.due(age: 181, at: moment(181)) && c.due(age: 181.5, at: moment(181.5)), "a minute after the answer of a first failed check it is asked again")
c.start(at: moment(181.5))
c.finish(settled: false, reading: moment(0), age: 183, at: moment(183))
check(!c.current(reading: moment(0), age: 183, offline: false), "the second failure in a row turns numbers over three minutes old to dashes")
check(!c.due(age: 302, at: moment(302)) && c.due(age: 303, at: moment(303)),
      "after a second failure the checks go back to every two minutes, so a lasting breakage never doubles them")
c.start(at: moment(303))
c.finish(settled: true, reading: moment(304), age: 0, at: moment(304))
check(c.current(reading: moment(304), age: 0, offline: false) && c.failures == 0, "new numbers end the dashes and the count")

// Offline the numbers turn to dashes at three minutes; back online they stay so until new ones arrive
var n = Checks()
n.start(at: moment(-1))
n.finish(settled: true, reading: moment(0), age: 0, at: moment(0))
check(n.current(reading: moment(0), age: 180, offline: true) && !n.current(reading: moment(0), age: 181, offline: true),
      "offline, numbers turn to dashes once past three minutes")
n.doubt(moment(0))
check(!n.current(reading: moment(0), age: 400, offline: false), "the network coming back is not enough: the dashes wait for new numbers")
check(n.current(reading: moment(401.5), age: 0, offline: false), "the first new numbers end the dashes")
var stillFailing = n
stillFailing.start(at: moment(400))
stillFailing.finish(settled: false, reading: moment(0), age: 401.5, at: moment(401.5))
check(!stillFailing.current(reading: moment(0), age: 401.5, offline: false), "back online with a failed check, the dashes stay")

// Numbers already old when a check fails give way to dashes at once: the second try is a grace only for fresh ones
var w = Checks()
w.start(at: moment(-3601))
w.finish(settled: true, reading: moment(-3600), age: 0, at: moment(-3600))
check(w.current(reading: moment(-3600), age: 3600, offline: false) && w.due(age: 3600, at: moment(0)),
      "a Mac left idle keeps its last numbers, and checks them as soon as it is used again")
w.start(at: moment(0))
w.finish(settled: false, reading: moment(-3600), age: 3601.5, at: moment(1.5))
check(!w.current(reading: moment(-3600), age: 3601.5, offline: false) && w.failures == 1,
      "a failed check on numbers over three minutes old shows dashes at once")
var exact = Checks(), past = Checks()
exact.finish(settled: false, reading: at, age: 180, at: moment(180))
past.finish(settled: false, reading: at, age: 180.1, at: moment(180.1))
check(exact.current(reading: at, age: 181, offline: false) && !past.current(reading: at, age: 181, offline: false),
      "the first failure gets a grace period at exactly three minutes and none a moment later")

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
check(!early.due(age: 82, at: moment(82)) && early.due(age: 120, at: moment(120)),
      "even after a menu failure a retry waits for the numbers to turn two minutes old")
early.start(at: moment(120))
early.clockChanged(at: moment(123))
early.finish(settled: true, reading: moment(125), age: 0, at: moment(125))
check(!early.due(age: 0, at: moment(126)) && early.due(age: 0, at: moment(725)),
      "an answer in flight across a clock change starts a new ten minute interval")
var opened = Checks()
opened.start(at: moment(0))
check(!opened.dueOnOpen(age: 20, at: moment(14)) && opened.dueOnOpen(age: 20, at: moment(15)) && !opened.dueOnOpen(age: 15, at: moment(60)),
      "opening the menu asks for numbers over 15 seconds old, at most once every 15 seconds")

// MARK: - Claude account

func config(_ text: String) { try! text.write(toFile: claudeConfig, atomically: true, encoding: .utf8) }
config(#"{"a":1,"oauthAccount":{"accountUuid":"U1","x":{"y":"}"}},"b":[1,{"c":"{"}]}"#)
check(claudeAccount().readable && claudeAccount().id == "U1", "the account is read from the top level object, braces inside strings included")
config(#"{"note":"say \"oauthAccount\": {\"accountUuid\":\"FAKE\"}","oauthAccount":{"accountUuid":"REAL"}}"#)
check(claudeAccount().id == "REAL", "the same text inside another string is not mistaken for the key")
config(#"{"path":"C:\\","oauthAccount":{"accountUuid":"U2"}}"#)
check(claudeAccount().id == "U2", "an escaped backslash before a closing quote ends the string")
config(#"{"projects":{"p":{"oauthAccount":{"accountUuid":"NESTED"}}}}"#)
check(claudeAccount() == (true, nil), "a nested key with the same name is not the account")
config(#"{"oauthAccount":null,"x":1}"#)
check(claudeAccount() == (true, nil), "a null account means signed out")
config(#"{"x":1,"oauthAccount":null"#)
check(claudeAccount().readable == false, "a null in a file still being written is not a sign out")
config("[]")
check(claudeAccount().readable == false, "a configuration that is not an object is unreadable, not empty")
config(#"{"oauthAccount":{"uuid":"renamed"}}"#)
check(claudeAccount().readable == false, "an account without the identifier I know is a format change, not a sign out")
config(#"{"a":1,"projects":{"x":"y""#)
check(claudeAccount().readable == false, "a document that does not close is being rewritten, not signed out")
config("{\"history\":\"" + String(repeating: "x", count: 6_000_000) + "\",\"oauthAccount\":{\"accountUuid\":\"BIG\"}}")
check(claudeAccount().id == "BIG", "a configuration larger than the old 5 MB limit is still read")
config(#"{"oauthAccount":{"accountUuid":"OFF"}}"#)
let fakeClaude = home + "/fake-claude"
fm.createFile(atPath: fakeClaude, contents: Data(#"""
#!/bin/sh
: > called
[ -z "$CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC" ] && shown=7 || shown=0
printf '{"type":"result","is_error":false,"num_turns":0,"result":"Current session: %s%% used"}' "$shown"
"""#.utf8), attributes: [.posixPermissions: 0o755])
func askClaude() -> Live? {
    var asked: Live?
    fetchClaudeLive(Tools(claude: fakeClaude)) { asked = $0 }
    let askedAt = Date()
    while asked == nil && Date().timeIntervalSince(askedAt) < 10 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    return asked
}
fm.createFile(atPath: claudeLiveOff, contents: nil)
if case .accountOnly("OFF")? = askClaude() { check(true, "") } else { check(false, "with the live check off the account is still followed") }
config(#"{"oauthAccount":null}"#)
if case .noLimits(nil)? = askClaude() { check(true, "") } else { check(false, "with the live check off a sign out is still noticed") }
check(!fm.fileExists(atPath: cacheDir + "/called"), "with the live check off the tool never runs")
try? fm.removeItem(atPath: claudeLiveOff)
config(#"{"oauthAccount":{"accountUuid":"LIVE"}}"#)
if case let .limits(d, account)? = askClaude() {
    check(fm.fileExists(atPath: cacheDir + "/called") && account == "LIVE" && percent(d, "session") == 7,
          "the live check runs claude with its traffic untouched, or /usage loses the limits")
} else {
    check(false, "the live check runs claude and reads its reply")
}
try? fm.removeItem(atPath: claudeConfig)
check(claudeAccount() == (true, nil), "no configuration at all means signed out")

// MARK: - Finding the tools

let localClaude = home + "/.claude/local/claude"
try? fm.createDirectory(atPath: home + "/.claude/local", withIntermediateDirectories: true)
fm.createFile(atPath: localClaude, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
check(toolPath(localClaude) == localClaude, "a plain path to an executable is accepted")
check(toolPath("alias claude='\(localClaude)'") == localClaude && toolPath("alias claude=\(localClaude)") == localClaude, "an alias to an executable is followed, quoted or not")
check(toolPath("~/.claude/local/claude") == localClaude, "a path starting with the home folder is expanded")
check(toolPath("alias claude='claude --model opus'") == nil && toolPath("") == nil && toolPath("claude: not found") == nil, "an alias with arguments or an empty answer is not a tool")
let answer = toolsFromShell("Welcome!\n@path=/opt/bin:/usr/bin\n@claude=\n@codex=\n@claudehome=/Users/x/.claude-work/\n@codexhome=work/codex\n@end=\n")
check(answer.path == "/opt/bin:/usr/bin" && answer.homes.claude == "/Users/x/.claude-work/" && answer.homes.codex == nil,
      "the shell's configuration folders are read as written, and a relative folder is ignored")
check(toolsFromShell("@claudehome=\n@codexhome=\n").homes == Homes(), "unset configuration folders mean the default ones")
check(answer.answered && !toolsFromShell("@path=/usr/bin\n@claude=\n@codex=\n@claudehome=\n").answered,
      "an answer cut off before the last line is incomplete")
let cutShort = "@path=/usr/bin\n@claude=\n@codex=\n@claudehome=\n@codexhome="
check(!toolsFromShell(cutShort).answered && !toolsFromShell("@end=\n" + cutShort).answered
      && !toolsFromShell(cutShort + "\n@end=other\n").answered,
      "only the closing line after the last value completes the answer")
check(!toolsFromShell(cutShort + "\n@end=\n", status: nil).answered && !toolsFromShell("@path=/bin\n@end=\n").answered,
      "neither a timeout nor a missing value can change the followed folders")
check(toolsFromShell("@path=/usr/bin\n@foo=bar\n@claude=\n@codex=\n@claudehome=\n@codexhome=\n@end=\n").answered,
      "a line of the user's own profile that looks like mine does not spoil the answer")
let twice = toolsFromShell("@path=bin\n@claudehome=/first\n@claudehome=/x/a=b\n")
check(twice.path.hasPrefix(home + "/.local/bin:") && twice.homes.claude == "/x/a=b",
      "a relative PATH keeps the usual folders, and the last answer wins, an equals sign in it included")
prefs.removeObject(forKey: "homesKnown")
check(savedHomes() == nil, "no folders are known before a complete answer")
saveHomes(Homes(claude: "/x/work/", codex: nil))
check(savedHomes() == Homes(claude: "/x/work/", codex: nil), "the folders of a complete answer are kept for the next start")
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

// MARK: - Running tools

func runTool(_ exe: String, _ args: [String], deadline: TimeInterval,
             environment: [String: String?] = ["PATH": "/usr/bin:/bin"]) -> (data: Data, status: Int32?, seconds: Double)? {
    var result: (Data, Int32?)?
    let started = Date()
    let run = ToolRun(exe, args, environment: environment) { data, status in result = (data, status) }
    guard run.start(deadline: deadline) else { return nil }
    while result == nil && Date().timeIntervalSince(started) < deadline + 5 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    return result.map { ($0.0, $0.1, Date().timeIntervalSince(started)) }
}
let echoed = runTool("/bin/echo", ["hello"], deadline: 5)
check(echoed.map { String(decoding: $0.data, as: UTF8.self) == "hello\n" && $0.status == 0 } ?? false, "a tool's output and exit status come back")
let flood = runTool("/usr/bin/yes", [], deadline: 10)
check(flood.map { $0.status == nil && $0.data.count > maxToolOutput } ?? false, "endless output stops at the cap without crashing")
let stuck = runTool("/bin/sleep", ["30"], deadline: 0.5)
check(stuck.map { $0.status == nil && $0.seconds < 2 } ?? false, "a tool that hangs is cut off at the deadline")
let broken = Pipe()
try? broken.fileHandleForReading.close()
check((try? broken.fileHandleForWriting.write(contentsOf: Data("x".utf8))) == nil, "a write to a tool that already exited fails instead of killing the app")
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

// MARK: - Codex replies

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
func fakeCodex(_ name: String, _ script: String) -> String {
    let path = home + "/" + name
    fm.createFile(atPath: path, contents: Data(("#!/bin/sh\n" + script).utf8), attributes: [.posixPermissions: 0o755])
    return path
}
func askCodex(_ exe: String) -> (live: Live?, seconds: Double) {
    var result: Live?
    let started = Date()
    fetchCodexLive(Tools(codex: exe)) { result = $0 }
    while result == nil && Date().timeIntervalSince(started) < 30 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    return (result, Date().timeIntervalSince(started))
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
"""#)
let flooded = askCodex(flooding)
// Measured 0.7 s reading only new lines, 8.5 s parsing everything again for every chunk
if case .failed? = flooded.live { check(flooded.seconds < 4, "a server that floods its output is cut off quickly") } else { check(false, "a flooding server gives no reading") }
let replyLines: [String] = [#"{"id":1,"result":{}}"#, #"{"method":"note"}"#, #"{"id":3,"result":{"x":1}}"#]
let lines = Data((replyLines.joined(separator: "\n") + "\n").utf8)
check(Set(replies(in: lines).keys) == [1, 3], "replies are matched by id")

// MARK: - Codex session files

func event(_ time: String?, _ pct: Double, minutes: Int = 300, limit: String? = "codex") -> String {
    var line = "{"
    if let time { line += #""timestamp":"\#(time)","# }
    line += #""type":"event_msg","payload":{"type":"token_count","rate_limits":{"#
    if let limit { line += #""limit_id":"\#(limit)","# }
    line += #""primary":{"used_percent":\#(pct),"window_minutes":\#(minutes),"resets_at":\#(Int(t0) + 3600)}}}}"#
    return line
}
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
let iso = ISO8601DateFormatter()
iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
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

// MARK: - Snapshots and accounts

let store = Store()
func session(_ name: String, _ s: Double, _ w: Double?, observed: Double, started: Double) {
    var j: [String: Any] = ["session": ["used_percentage": s, "resets_at": t0 + 3600], "updated": observed, "observed": observed, "started": started]
    if let w { j["weekly"] = ["used_percentage": w, "resets_at": t0 + 86400] }
    writeJSON(j, to: claudeSessionsDir + "/\(name).json")
}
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

// A session of the same account, older than the reports, still holds numbers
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
// Limits can only reach a session that is signed in, so a snapshot newer than the sign out means a new sign in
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
    defer { app.resetTimer?.invalidate() }
    app.store.load()
    app.received(.accountOnly("A"), for: .codex, generation: 0)
    let remembered = readJSON(app.store.path(.codex))
    check(app.store.usage[.codex] == nil && remembered?["account"] as? String == "A" && remembered?["session"] == nil,
          "remembering the first account saves only metadata for a rejected record")
    app.received(.limits(windows(21, 22).merging(["updated": now()]) { $1 }, account: "A"), for: .codex, generation: 0)
    check(app.lastDrawn.contains("codex21%+22%+"), "a live reading immediately recovers from a rejected future record")
}
writeJSON(windows(1, 2).merging(["updated": now() + 3600]) { $1 }, to: store.path(.codex))
store.storeCodex(windows(8, 9).merging(["updated": now() + 299]) { $1 }, from: rollout)
check(store.usage[.codex]?.session?.percent == 8, "a small clock difference still allows a usable event to replace a future one")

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

// MARK: - Claude Code settings

let script = "/Applications/Allowance.app/Contents/Resources/statusline.sh"
let quoted = shellQuote(script)
func settings() -> String { (try? String(contentsOfFile: claudeSettings, encoding: .utf8)) ?? "" }
func statusCommand() -> String? { ((readJSON(claudeSettings) ?? [:])["statusLine"] as? [String: Any])?["command"] as? String }
func write(_ text: String) { try! text.write(toFile: claudeSettings, atomically: true, encoding: .utf8) }
func fresh() { prefs.removeObject(forKey: "statusLineSettings") }
// The app only ever unlinks everywhere at once; one file at a time keeps these cases apart
@discardableResult
func unlinkStatusLine(_ path: String = claudeSettings) -> Bool { unlink([path]) }

try? fm.removeItem(atPath: claudeSettings)
fresh(); linkStatusLine(script)
check(statusCommand() == quoted, "missing file: status line added with a quoted path")

let original = "{\n  \"model\": \"opus\",\n  \"theme\": \"dark\"\n}\n"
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
check(!unlinkStatusLine() && !linkedSettings().contains(claudeSettings), "an unreadable file reports a failed uninstall and is not marked as linked")

write("{\n  \"statusLine\": {\n    \"type\": \"command\",\n    \"command\": \"/Users/x/Desktop/Allowance.app/Contents/Resources/statusline.sh\"\n  },\n  \"model\": \"opus\"\n}\n")
fresh(); linkStatusLine(script)
check(statusCommand() == quoted && (readJSON(claudeSettings)?["model"] as? String) == "opus", "an earlier copy of the app: path updated")
unlinkStatusLine()
check(statusCommand() == nil && (readJSON(claudeSettings)?["model"] as? String) == "opus", "uninstall with the status line as the first key")

let spaced = "/Users/x/My Apps/Allowance.app/Contents/Resources/statusline.sh"
write("{}"); fresh(); linkStatusLine(spaced)
check(statusCommand() == "'/Users/x/My Apps/Allowance.app/Contents/Resources/statusline.sh'" && isOurScript(statusCommand() ?? ""), "a path with spaces is quoted and still recognized")
check(isOurScript(shellQuote("/Users/x/Downloads/Allowance 2.app/Contents/Resources/statusline.sh"))
      && !isOurScript(shellQuote("/Users/x/MyAllowance.app/Contents/Resources/statusline.sh")), "any copy of the app is recognized, another app is not")
for separator in [";", "|", "&&", ">", "\n", "$HOME", "`pwd`", "\\", "*", "?", "[ab]", "(x)", "{a,b}", "'", "\""] {
    let compound = "/bin/echo" + separator + script
    check(!isOurScript(compound) && isOurScript(shellQuote(compound)), "shell syntax belongs to a path only inside quotes (\(separator))")
}
let compoundEntry = #"{"statusLine":{"command":"/bin/x;\#(script)"}}"#
write(compoundEntry); fresh(); linkStatusLine(script)
check(settings() == compoundEntry && unlinkStatusLine() && settings() == compoundEntry, "a compound command survives linking and removal")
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
check(linkedSettings().contains(canonical(dotfiles + "/settings.json")), "the file behind the symlink is remembered too")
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

write(original)
writeSettings("{\"changed\": true}", replacing: "{\"someone\": \"else\"}")
check(settings() == original, "a file changed by someone else meanwhile is not overwritten")
try! fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: claudeSettings)
check(!writeSettings("{\"changed\": true}", replacing: "{}\n"), "a file that cannot be read is not taken for missing settings")
try! fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: claudeSettings)

// MARK: - Moved configurations

let moved = home + "/claude-work"
let defaultSettings = home + "/.claude/settings.json", movedSettings = moved + "/settings.json"
try! fm.createDirectory(atPath: moved + "/projects/p", withIntermediateDirectories: true)
homes = Homes(claude: moved + "/", codex: home + "/codex-work/")
check(claudeConfig == moved + "/.claude.json" && claudeSettings == movedSettings && codexDir == home + "/codex-work/sessions",
      "a moved configuration takes the account file, the settings and the Codex logs with it, written tidily")
config(#"{"oauthAccount":{"accountUuid":"WORK"}}"#)
check(claudeAccount().id == "WORK", "the account is read from the moved configuration")

fresh()
homes = Homes()
try! original.write(toFile: defaultSettings, atomically: true, encoding: .utf8)
linkStatusLine(script)
try! fm.moveItem(atPath: home + "/.claude", toPath: home + "/.claude-away")
homes = Homes(claude: moved)
try! original.write(toFile: movedSettings, atomically: true, encoding: .utf8)
linkStatusLine(script)
check(statusCommand() == quoted && linkedSettings() == [defaultSettings, movedSettings],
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
// What a folder redirected elsewhere could hold: someone else's file, a link, a folder, a file I cannot read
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
check(foreign.indices.allSatisfy { fm.fileExists(atPath: claudeSessionsDir + "/foreign\($0).json") },
      "pruning requires a numeric observation and a readable window")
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
// An earlier status line stamped its idle session with the time it ran, ten minutes after its last reply
writeJSON(["session": ["used_percentage": 30.0, "resets_at": t0 + 3600], "updated": now(), "observed": now() - 600, "started": now() - 900,
           "config": baseHome], to: claudeSessionsDir + "/idle.json")
store.reloadClaude()
check(store.usage[.claude]?.session?.percent == 30 && store.age(.claude) > 590 && store.age(.claude) < 610,
      "a status line run alone does not make old numbers fresh: their age is when they were seen")

// MARK: - From a check to the item

// No application or status item is launched. Only the files in the test home and the synchronous answers of missing tools are used
MainActor.assumeIsolated {
    let app = AppDelegate()
    app.idleSeconds = { 0 }
    defer { app.resetTimer?.invalidate() }
    let end = app.checkingUntil
    app.redraw(at: end.addingTimeInterval(-1))
    check(kind(app.state(at: end.addingTimeInterval(-1))) == "checking" && app.resetTimer?.fireDate == end
          && app.resetTimer?.tolerance == 2, "the first checks have a short timer even when discovery stalls")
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
    app.redraw(at: moment(780))
    check(app.lastDrawn == "codex6%+8%+" && app.resetTimer?.fireDate == moment(781),
          "the picture and the next wake-up agree at exactly three minutes")
    app.redraw(at: moment(781))
    check(app.lastDrawn == "codex-" && app.resetTimer?.fireDate == moment(840),
          "dashes wake VoiceOver at the next minute of the reading")
    app.redraw(at: moment(840))
    check(app.resetTimer?.fireDate == moment(900), "at the minute itself the next minute is scheduled")
    app.networkUp = true
    app.redraw(at: moment(700))
    check(app.lastDrawn == "codex-", "a clock change cannot restore the numbers behind dashes")
    app.store.usage[.codex] = reading(6, 8, updated: moment(701).timeIntervalSince1970)
    app.redraw(at: moment(701))
    check(app.lastDrawn == "codex6%+8%+", "a new file observation ends the dashes without a live reply")
    app.redraw(at: moment(3600))
    check(app.lastDrawn == "codex0%8%+" && spoken(app.state(at: moment(3600)), now: moment(3600)).contains("0%")
          && app.resetTimer?.fireDate == moment(86400), "the bar and VoiceOver use the same reset instant")
    app.redraw(at: moment(86400))
    check(app.lastDrawn.isEmpty, "expiration of the final window hides the service at the render time")
}

MainActor.assumeIsolated {
    let app = AppDelegate()
    app.idleSeconds = { 0 }
    defer { app.resetTimer?.invalidate() }
    app.store.usage[.codex] = reading(2, 4, updated: now() - 181)
    app.networkChanged(true)
    check(app.lastDrawn == "codex2%+4%+", "the initial online path is not a reconnection")
    app.store.usage[.codex] = reading(2, 4)
    app.fetching.insert(.codex)
    app.networkChanged(false)
    app.networkChanged(true)
    check(app.lastDrawn == "codex2%+4%+", "a short interruption on fresh numbers does not start dashes")
    app.networkChanged(false)
    app.store.usage[.codex] = reading(2, 4, updated: now() - 181)
    app.networkChanged(true)
    app.received(.failed, for: .codex, generation: app.generation)
    check(app.lastDrawn == "codex-" && app.checks[.codex]?.failures == 1, "an outstanding request failing after reconnection cannot lift dashes")
}

MainActor.assumeIsolated {
    let app = AppDelegate()
    app.idleSeconds = { 0 }
    defer { app.resetTimer?.invalidate() }
    app.tools = Tools()
    app.refreshAll()
    check(app.checks.isEmpty, "discovery cannot launch a check until the first network path arrives")
    app.networkChanged(false)
    check(app.checking.isEmpty && kind(app.state(at: Date())) == "offline", "starting offline ends the wait for answers")
    app.screensSlept()
    app.store.usage[.codex] = reading(3, 5, updated: now() - 181)
    app.networkChanged(true)
    check(app.lastDrawn == "codex-" && app.checks[.codex]?.started == nil,
          "reconnection in sleep remembers numbers that went stale without a render")
    app.fetching.insert(.claude)
    app.screensWoke()
    check(app.lastDrawn == "codex-" && app.checks[.codex]?.failures == 1, "a failed wake check keeps the dashes")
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
    check(app.checks[.codex]?.started == nil && app.checks[.codex]?.answered == nil && app.lastAutoRefresh == .distantPast,
          "a clock correction clears both schedules even in sleep")
}

MainActor.assumeIsolated {
    let app = AppDelegate()
    app.idleSeconds = { 0 }
    defer { app.resetTimer?.invalidate(); app.stopWatching(); homes = Homes() }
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
    check(app.checks[.codex]?.failures == 3 && app.lastDrawn == "codex-",
          "a single report without limits cannot undo two failed checks")
    app.fetching.insert(.codex)
    app.screensSlept()
    app.lastAutoRefresh = Date()
    app.resolved(new)
    check(app.checks[.codex]?.started == nil && app.checks[.codex]?.answered == nil && app.checks[.codex]?.failures == 0
          && app.store.noLimitsBefore.isEmpty && app.lastAutoRefresh == .distantPast && app.lastDrawn == "codex-",
          "switching folders forgets the old checks but cannot revive the very same saved numbers")
    check(app.fetching == [.codex], "a request still running keeps its place, so no second one starts beside it")
    app.received(.noLimits(account: nil), for: .codex, generation: previous)
    check(app.lastDrawn == "codex-" && app.store.usage[.codex]?.session?.percent == 5 && app.fetching.isEmpty,
          "a reply for the previous configuration cannot sign out the new one, and frees the place for the next check")
    try? fm.removeItem(atPath: app.store.path(.claude))
    writeJSON(["config": workHome, "started": t0 - 500, "observed": t0 - 300, "session": ["used_percentage": 42]],
              to: claudeSessionsDir + "/work.json")
    app.store.reloadClaude()
    app.screensWoke()
    check(app.checks[.claude]?.doubted != nil, "an account without a live check leaves old file numbers unconfirmed")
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
    check(app.checks[.codex]?.failures == 0 && app.lastDrawn == "codex9%+10%+", "new live numbers end the failures and the dashes")
}

MainActor.assumeIsolated {
    let app = AppDelegate()
    app.idleSeconds = { 0 }
    defer { app.resetTimer?.invalidate(); app.retryTimers.values.forEach { $0.invalidate() } }
    app.networkChanged(true)
    // Decision C: with the live check off for the week, Claude numbers past three minutes are dashes, as offline
    fm.createFile(atPath: claudeLiveOff, contents: nil)
    let suspendedAt = now() - 170
    app.store.usage[.claude] = reading(2, 4, updated: suspendedAt)
    app.redraw(at: Date())
    check(app.current(.claude, at: Date()) && !app.current(.claude, at: Date().addingTimeInterval(15)),
          "while the live check is suspended, Claude numbers turn to dashes past three minutes")
    check(abs((app.resetTimer?.fireDate.timeIntervalSince1970 ?? 0) - (suspendedAt + 181)) < 2,
          "while the live check is suspended, the bar wakes at the three minute boundary")
    try? fm.removeItem(atPath: claudeLiveOff)
    app.store.usage[.claude] = nil
    app.checks[.claude] = nil

    // A first failure is retried exactly a minute after its answer; a second one waits for the usual schedule
    app.store.save(windows(6, 7).merging(["updated": now() - 600, "account": "R"]) { $1 }, as: .codex)
    app.received(.failed, for: .codex, generation: app.generation)
    check(abs((app.retryTimers[.codex]?.fireDate.timeIntervalSinceNow ?? 0) - 60) < 2 && app.lastDrawn == "codex-",
          "a first failure schedules its retry a minute after the answer")
    app.received(.failed, for: .codex, generation: app.generation)
    check(app.retryTimers[.codex] == nil, "a second failure leaves the retry to the two minute schedule")

    // The dashes survive a restart: a new delegate restores the doubt for the same configuration
    let again = AppDelegate()
    again.idleSeconds = { 0 }
    defer { again.resetTimer?.invalidate() }
    again.store.load()
    again.resolved(Tools(homes: homes))
    again.redraw(at: Date())
    check(again.checks[.codex]?.doubted != nil && again.lastDrawn == "codex-", "dashes outlive a restart of the app")
    app.store.save(windows(6, 7).merging(["updated": now(), "account": "R"]) { $1 }, as: .codex)
    again.store.load()
    again.redraw(at: Date())
    check(again.lastDrawn == "codex6%+7%+", "newer numbers end the restored dashes")

    // A wake redraws at once, and the next discovery moves with a clock correction
    again.store.usage[.codex] = reading(8, 9, updated: now())
    again.screensSlept()
    again.woke()
    check(again.lastDrawn == "codex8%+9%+", "a wake redraws even when no check may start")
    again.nextResolve = Date().addingTimeInterval(3600)
    let planned = again.nextResolve
    again.clockReference = (wall: Date().addingTimeInterval(-600), steady: ContinuousClock.now)
    again.clockChanged()
    check(abs(again.nextResolve.timeIntervalSince(planned) - 600) < 2, "the next discovery moves with a clock correction")
    for key in prefs.dictionaryRepresentation().keys where key.hasPrefix("doubted.") { prefs.removeObject(forKey: key) }
}
check(!shellProbe.contains("; printenv"), "the probe reads the environment with /usr/bin/printenv, whatever PATH the profile leaves")

// A Claude session dated a little ahead keeps the bar visible after a sign out is saved, so the check is not settled
for file in (try? fm.contentsOfDirectory(atPath: claudeSessionsDir)) ?? [] { try? fm.removeItem(atPath: claudeSessionsDir + "/" + file) }
homes = Homes()
writeJSON(windows(10, 20).merging(["account": "Z", "updated": now() - 10, "observed": now() - 10]) { $1 }, to: store.path(.claude))
writeJSON(["session": ["used_percentage": 12.0, "resets_at": t0 + 3600], "updated": now() + 100, "observed": now() + 100,
           "started": now() + 50, "config": canonical(home + "/.claude")], to: claudeSessionsDir + "/ahead.json")
check(!store.apply(.noLimits(account: nil), to: .claude) && store.usage[.claude]?.visible(at: Date()) == true,
      "a sign out saved while a session still shows numbers does not settle the check")
try? fm.removeItem(atPath: claudeSessionsDir + "/ahead.json")
try? fm.removeItem(atPath: store.path(.claude))

// One point can be rounding only across sources reporting the same window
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
for gap in [599.0, 600, 601] {
    observation("live", 84, t0 - 10, reset: t0 + 3600 + gap)
    check(store.usage[.claude]?.session?.percent == (gap == 599 ? 85 : 84),
          "session resets \(gap) seconds apart use a strict ten minute tolerance")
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
    check(store.usage[.claude]?.session?.percent == 84, "an unknown or different live configuration cannot raise a snapshot")
    observation("shot", 85, t0 - 50)
    observation("live", 84, t0 - 10, config: other)
    check(store.usage[.claude]?.session?.percent == 84, "a live reading of uncertain origin cannot be raised either")
    observation("shot", 84, t0 - 10)
}
observation("live", 84, t0 - 10)
observation("shot", 85, t0 - 50, config: home + "/elsewhere")
check(store.usage[.claude]?.session?.percent == 84, "a snapshot from another configuration cannot supply the extra point")
for time: Any? in [nil, true, "yesterday", t0 + 3600] {
    observation("shot", 85, time)
    check(store.usage[.claude]?.session?.percent == 84, "a comparison needs a valid observation on the snapshot")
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

// Only an active fallback can age the pair, even without a new file event
observation("shot", 45, t0 - 400, reset: t0 + 60)
writeJSON(["weekly": ["used_percentage": 21, "resets_at": t0 + 7200], "observed": t0, "started": t0 - 600],
          to: middleShot)
MainActor.assumeIsolated {
    let app = AppDelegate()
    defer { app.resetTimer?.invalidate() }
    app.networkUp = false
    app.checking = []
    app.store.reloadClaude()
    app.redraw(at: at)
    check(app.lastDrawn == "claude-" && app.store.age(.claude, at: at) == 400 && app.resetTimer?.fireDate == moment(20),
          "two active windows take the age of the older one")
    app.redraw(at: moment(60))
    check(app.lastDrawn == "claude0%21%+" && app.store.age(.claude, at: moment(60)) == 60 && app.resetTimer?.fireDate == moment(181),
          "the reset alone lifts dashes and moves the next stale deadline to the remaining window")
    app.redraw(at: moment(181))
    check(app.lastDrawn == "claude-" && app.resetTimer?.fireDate == moment(240)
          && spoken(app.state(at: moment(181)), now: moment(181)).contains(duration(181)),
          "the menu and VoiceOver age the surviving window alone")
}
observation("shot", 45, t0 - 400, reset: t0 - 60)
check(store.age(.claude, at: at) == 0, "a fallback already expired at load contributes no age")
try! fm.removeItem(atPath: shot)
try! fm.removeItem(atPath: middleShot)

// A sign out followed by a clock correction can put an old session ahead of the new cutoff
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

// MARK: Updates of the published copies

check(secRequirement(requirement(appIdentifier)) != nil && secRequirement(requirement(appIdentifier + ".dmg")) != nil,
      "the signing requirements are valid, exactly as the app and the image are checked")
check(!Release.built && !publishedCopy(), "a copy built without the release flag never checks for updates")
check(buildNumber("12\n") == 12 && buildNumber(" 7 ") == 7 && buildNumber("0") == nil && buildNumber("-3") == nil
      && buildNumber("12a") == nil && buildNumber("") == nil && buildNumber("99999999999999999999999") == nil && buildNumber(nil) == nil,
      "a build number is a positive integer and nothing else")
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

// The physical path: /var is a link to /private/var, and a copy reached through a link is not replaced on its own
try! fm.createDirectory(atPath: home + "/updates", withIntermediateDirectories: true)
let updates = physical(home + "/updates")!
// A real executable, so the fake apps can carry a real signature; the marker tells the copies apart
func makeApp(_ path: String, build: String = "5", identifier: String = appIdentifier, marker: String) {
    try! fm.createDirectory(atPath: path + "/Contents/MacOS", withIntermediateDirectories: true)
    try! fm.createDirectory(atPath: path + "/Contents/Resources", withIntermediateDirectories: true)
    let info: NSDictionary = ["CFBundleIdentifier": identifier, "CFBundleVersion": build, "CFBundleExecutable": "Allowance", "CFBundlePackageType": "APPL"]
    info.write(toFile: path + "/Contents/Info.plist", atomically: true)
    try! fm.copyItem(atPath: "/usr/bin/true", toPath: path + "/Contents/MacOS/Allowance")
    fm.createFile(atPath: path + "/Contents/Resources/marker", contents: Data(marker.utf8))
}
func marker(_ path: String) -> String? { try? String(contentsOfFile: path + "/Contents/Resources/marker", encoding: .utf8) }

// Image layout
for (name, extra) in [("plain", ""), ("link", "Applications"), ("odd", "Extra.txt"), ("elsewhere", "Applications-elsewhere")] {
    let root = updates + "/image-" + name
    makeApp(root + "/Allowance.app", marker: name)
    try? fm.createDirectory(atPath: root + "/.fseventsd", withIntermediateDirectories: true)
    if extra == "Applications" { try! fm.createSymbolicLink(atPath: root + "/Applications", withDestinationPath: "/Applications") }
    if extra == "Applications-elsewhere" { try! fm.createSymbolicLink(atPath: root + "/Applications", withDestinationPath: "/tmp") }
    if extra == "Extra.txt" { fm.createFile(atPath: root + "/Extra.txt", contents: Data()) }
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

// A real disk image, attached and detached as an update does
let imageSource = updates + "/dmg-source"
makeApp(imageSource + "/Allowance.app", marker: "dmg")
try! fm.createSymbolicLink(atPath: imageSource + "/Applications", withDestinationPath: "/Applications")
let dmgStage = stagingFolder(for: URL(fileURLWithPath: updates))!, dmg = dmgStage.appendingPathComponent("Allowance.dmg")
check(runSystemTool("/usr/bin/hdiutil", ["create", "-quiet", "-volname", "Allowance", "-srcfolder", imageSource, "-format", "UDZO", dmg.path]),
      "a test image is built")
check(prepare(image: dmg, build: 5, in: dmgStage) == .rejected && !fm.fileExists(atPath: dmgStage.path + "/image"),
      "an image without our signature is rejected before it is attached")
try! fm.createDirectory(at: dmgStage.appendingPathComponent("image"), withIntermediateDirectories: false)
var seenOnImage: String?, survived = false
let attachResult = attached(dmg, at: dmgStage.appendingPathComponent("image")) { root in
    seenOnImage = imageApp(in: root).flatMap { marker($0.path) }
    clearStaging(dmgStage)
    survived = isMountPoint(root) && imageApp(in: root) != nil
    return .ready(root)
}
check(attachResult == .ready(dmgStage.appendingPathComponent("image")) && seenOnImage == "dmg" && survived
      && !isMountPoint(dmgStage.appendingPathComponent("image")),
      "an image is attached, read, never cleared through, and detached")
check(attachedDevices(of: dmg) == [], "the image is no longer attached")
clearStaging(dmgStage)
check(!fm.fileExists(atPath: dmgStage.path), "the staging folder goes once the image is detached")
let bare = stagingFolder(for: URL(fileURLWithPath: updates))!, bareImage = bare.appendingPathComponent("Allowance.dmg")
runSystemTool("/usr/bin/hdiutil", ["create", "-quiet", "-volname", "Allowance", "-srcfolder", imageSource, "-format", "UDZO", bareImage.path])
runSystemTool("/usr/bin/hdiutil", ["attach", bareImage.path, "-readonly", "-nomount", "-quiet"])
check(attachedDevices(of: bareImage)?.count == 1 && detachAll(bareImage) && attachedDevices(of: bareImage) == [],
      "an image attached without a volume is found and detached by its device")
clearStaging(bare)
let junkStage = stagingFolder(for: URL(fileURLWithPath: updates))!
fm.createFile(atPath: junkStage.path + "/Allowance.dmg", contents: Data("not an image".utf8))
try! fm.createDirectory(at: junkStage.appendingPathComponent("image"), withIntermediateDirectories: false)
check(attached(junkStage.appendingPathComponent("Allowance.dmg"), at: junkStage.appendingPathComponent("image")) { _ in .ready(junkStage) } == .failed,
      "an image that does not attach counts as a failed attempt")
clearStaging(junkStage)

// Processes: copies of this test binary stand in for the apps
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
check(runningCopies(of: lingering) == [sleeper.processIdentifier] && runningCopies(of: CommandLine.arguments[0]).isEmpty,
      "the running copies of an executable are found by path, leaving me out")
sleeper.terminate()
sleeper.waitUntilExit()
let sessionFile = updates + "/session"
check(spawnDetached(CommandLine.arguments[0], ["--report-session", sessionFile]), "the helper starts")
let spawnStart = Date()
while !fm.fileExists(atPath: sessionFile) && Date().timeIntervalSince(spawnStart) < 10 { usleep(50_000) }
let session = ((try? String(contentsOfFile: sessionFile, encoding: .utf8)) ?? "").split(separator: " ").map(String.init)
check(session.count == 2 && session[0] == session[1] && session[0] != String(getsid(0)),
      "the helper leads a session of its own, so ending the app does not end it")

// The new app confirms its launch; the helper waits for that, and tells a failure from a slow start
let confirmFolder = updates + "/confirm"
makeApp(confirmFolder + "/Allowance.app", marker: "confirm")
confirmUpdate(arguments: ["Allowance", "--updated", confirmFolder], build: 7)
let confirmation = URL(fileURLWithPath: confirmFolder + "/launched")
check((try? String(contentsOf: confirmation, encoding: .utf8)) == "7", "opened by an update, the new app writes its build where it was asked")
confirmUpdate(arguments: ["Allowance", "--updated", crowded], build: 7)
confirmUpdate(arguments: ["Allowance"], build: 7)
check(!fm.fileExists(atPath: crowded + "/launched"), "it writes nothing in a folder that is not a staging folder, or when not asked")
check(awaitLaunch(confirmation: confirmation, build: 7, executable: lingering, grace: 0.5, deadline: 2) == .confirmed
      && awaitLaunch(confirmation: confirmation, build: 8, executable: lingering, grace: 0.5, deadline: 2) == .failed,
      "a confirmation counts only with the build expected, and an app that never runs has failed")
var lingerer = linger(1)
check(awaitLaunch(confirmation: confirmation, build: 8, executable: lingering, grace: 5, deadline: 10) == .failed,
      "an app that runs and ends without confirming has failed")
lingerer.waitUntilExit()
lingerer = linger(10)
check(awaitLaunch(confirmation: confirmation, build: 8, executable: lingering, grace: 0.5, deadline: 1) == .inconclusive,
      "an app still running unconfirmed at the deadline is not taken for a failure")
lingerer.terminate()
lingerer.waitUntilExit()

// The last step, run from the old app once it has quit
func exitedPid() -> pid_t {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try! p.run()
    p.waitUntilExit()
    return p.processIdentifier
}
func forgetUpdates() { for key in ["lastUpdateCheck", "automaticUpdatesOff", "manualBuild", "failedBuild", "handoff"] { prefs.removeObject(forKey: key) } }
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
// Our apps are told apart by identifier and build, as the real check does after the signature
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
check(finish(scene) && marker(scene.installed.path) == "new" && events == ["launch new"] && !fm.fileExists(atPath: scene.folder.path)
      && prefs.object(forKey: "manualBuild") == nil,
      "an update swaps the apps, the new one confirms, and the old one is removed")
events = []
scene = finishScene("refused")
check(!finish(scene, launch: { _ in .failed }) && marker(scene.installed.path) == "old" && events == ["launch new", "open old"]
      && prefs.integer(forKey: "failedBuild") == 9 && prefs.integer(forKey: "manualBuild") == 9 && !fm.fileExists(atPath: scene.folder.path),
      "a new app that does not confirm is swapped back, the old one opens and that build is left to the user")
forgetUpdates()
events = []
scene = finishScene("slow")
check(!finish(scene, launch: { _ in .inconclusive }) && marker(scene.installed.path) == "new" && marker(scene.staged.path) == "old"
      && events == ["launch new"] && prefs.object(forKey: "manualBuild") == nil,
      "a new app still starting is left running, and nothing is swapped back or removed")
events = []
scene = finishScene("replaced")
let replacedScene = scene
check(!finish(scene, launch: { app in
        try? fm.removeItem(at: replacedScene.installed)
        makeApp(replacedScene.installed.path, build: "12", marker: "user")
        return .failed
      })
      && marker(scene.installed.path) == "user" && marker(scene.installed.deletingLastPathComponent().path + "/Allowance (previous).app") == "old"
      && events == ["launch new", "reveal Allowance (previous).app"],
      "if another app took the place during the launch, it stays, and the previous one is kept beside it and shown")
forgetUpdates()
events = []
scene = finishScene("unverified")
check(!finish(scene, check: { url, build in url.path != scene.staged.path && bundleMatches(url, build: build) })
      && marker(scene.installed.path) == "old" && events == ["open old"] && prefs.integer(forKey: "manualBuild") == 9
      && !fm.fileExists(atPath: scene.folder.path),
      "a copy that fails its last check is never put in place, the old app opens again and the menu leads to the page")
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

// The real transfer, with GitHub replaced by answers made on the spot: nothing reaches the network
final class GitHubStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, url.path != "/hang" else { return }
        if url.path == "/announced" {
            // Announced too large, then only a little arrives: only the announcement can stop it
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
func transfer(_ path: String, limit: Int = 64, cancel: Bool = false, wait: Double = 10) -> (results: [Download], file: String?) {
    let destination = URL(fileURLWithPath: updates + "/transfer-\(UUID().uuidString)")
    let configuration = UpdateTransfer.configuration()
    configuration.protocolClasses = [GitHubStub.self]
    let completions = Completions()
    let running = UpdateTransfer(URL(string: "https://github.com" + path)!, to: destination, limit: limit, configuration: configuration) { completions.add($0) }
    if cancel { running.cancel() }
    _ = completions.first.wait(timeout: .now() + wait)
    running.cancel()
    usleep(200_000)
    return (completions.all, try? String(contentsOf: destination, encoding: .utf8))
}
let fetched = transfer("/ok")
check(fetched.results.count == 1 && fetched.results[0] != .failed && fetched.file == "42\n", "a download lands where it was asked, and ends once")
let failedTransfers = [transfer("/missing"), transfer("/hang", cancel: true)]
check(failedTransfers.allSatisfy { $0.results == [.failed] && $0.file == nil }, "an error page and a cancelled download end once, saving nothing")
let oversized = [transfer("/announced", limit: 100_000, wait: 3), transfer("/big")]
check(oversized.allSatisfy { $0.results == [.oversized] && $0.file == nil },
      "a download above the limit, announced or written, stops as too large and saves nothing")
let hopper = UpdateTransfer(URL(string: "https://github.com/hang")!, to: URL(fileURLWithPath: updates + "/hops"), limit: 64,
                            configuration: { let c = UpdateTransfer.configuration(); c.protocolClasses = [GitHubStub.self]; return c }()) { _ in }
let hopTask = URLSession.shared.dataTask(with: URL(string: "https://github.com/hang")!)
var hops: [Bool] = []
for target in ["https://example.com/a", "https://objects.githubusercontent.com/b", "https://github.com/c", "https://github.com/d", "https://github.com/e", "https://github.com/f"] {
    hopper.urlSession(URLSession.shared, task: hopTask, willPerformHTTPRedirection: HTTPURLResponse(url: hopTask.originalRequest!.url!, statusCode: 302, httpVersion: nil, headerFields: nil)!,
                      newRequest: URLRequest(url: URL(string: target)!)) { hops.append($0 != nil) }
}
hopper.cancel()
check(hops == [false, true, true, true, true, false], "a redirect elsewhere is refused, and so is a sixth one")

// The texts of a menu, its titles and the labels of its rows
func menuTexts(_ menu: NSMenu) -> [String] {
    menu.items.flatMap { item in [item.title] + (item.view?.subviews.compactMap { ($0 as? NSTextField)?.stringValue } ?? []) }
}

// The schedule, with the network replaced by files written on the spot
MainActor.assumeIsolated {
    let app = AppDelegate()
    app.idleSeconds = { 0 }
    defer { app.resetTimer?.invalidate() }
    var spawned: [[String]] = [], quits = 0, spawnWorks = true
    app.spawnHelper = { path, arguments in spawned.append([path] + arguments); return spawnWorks }
    app.quit = { quits += 1 }
    app.isPublished = true
    app.installedApp = URL(fileURLWithPath: updates + "/installed/Allowance.app")
    makeApp(app.installedApp.path, build: "3", marker: "installed")
    app.installedBuild = 3
    app.launchID = FileID(app.installedApp)
    var verifiedInstalled = true
    app.verifyApp = { url, build in url == app.installedApp && build == 3 && verifiedInstalled }
    var asked: [URL] = [], cancelled = 0, answer: String? = "3", pending: ((Download) -> Void)?, imageFails = false, imageTooLarge = false
    app.download = { url, destination, _, done in
        asked.append(url)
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
    func spin(until done: () -> Bool) {
        let start = Date()
        while !done() && Date().timeIntervalSince(start) < 10 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }
    func settle() { spin { app.update.cancel == nil } }
    let rowTitle = String(format: L("Update %@ Manually…"), "Allowance")
    forgetUpdates()

    prefs.set(true, forKey: "automaticUpdatesOff")
    app.networkChanged(true)
    check(asked.isEmpty, "with automatic updates off nothing is asked")
    prefs.set(false, forKey: "automaticUpdatesOff")
    app.updateTick()
    settle()
    check(asked == [Release.build] && prefs.object(forKey: "lastUpdateCheck") != nil && !app.manualUpdate,
          "the same build as the installed one ends the check for the day")
    app.optionHeld = { false }
    let quiet = NSMenu()
    app.menuNeedsUpdate(quiet)
    check(quiet.items.first?.title != rowTitle, "with nothing to do the menu has no update row")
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
    answer = "4"
    try! fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: updates + "/installed")
    app.updateTick()
    settle()
    check(app.manualUpdate && prefs.integer(forKey: "manualBuild") == 4 && asked.last == Release.build,
          "a newer build the user's copy cannot take on its own becomes the menu row, without downloading it")
    try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: updates + "/installed")
    app.optionHeld = { false }
    let menu = NSMenu()
    app.menuNeedsUpdate(menu)
    check(menu.items.first?.title == rowTitle && !menu.items.contains { $0.title == L("Automatic Updates") },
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
        app.updateTick()
        spin { asked.last == Release.image && app.update.cancel != nil }
        pending?(.failed)
        spin { app.update.cancel == nil }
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
    prefs.removeObject(forKey: "lastUpdateCheck")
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
    let noted = NSMenu()
    app.store.usage = [:]
    app.checking.removeAll()
    app.neutralUntil = .distantPast
    app.menuNeedsUpdate(noted)
    check(!menuTexts(noted).contains(L("This item hides in a minute.")) && menuTexts(noted).contains(String(format: L("Update %@ Manually…"), "Allowance")),
          "while the row waits the menu does not say the item will hide")
    forgetUpdates()
    app.update.ended = true
    let beforeEnd = asked.count
    app.updateTick()
    check(asked.count == beforeEnd, "once uninstall has begun, nothing is asked any more")
    app.update.ended = false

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
    app.install((URL(fileURLWithPath: updates + "/gone/Allowance.app"), 4))
    check(app.update.staged == nil, "a prepared copy that has gone is simply dropped")
    let unsigned = stagingFolder(for: app.installedApp)!
    makeApp(unsigned.path + "/Allowance.app", build: "4", marker: "unsigned")
    verifiedInstalled = false
    app.install((unsigned.appendingPathComponent("Allowance.app"), 4))
    verifiedInstalled = true
    check(!fm.fileExists(atPath: unsigned.path), "the helper never starts from an installed copy that is not my own signed one")
    let moved = stagingFolder(for: app.installedApp)!
    makeApp(moved.path + "/Allowance.app", build: "4", marker: "moved")
    let launchedFrom = app.launchID
    app.launchID = FileID(device: 0, inode: 0)
    app.install((moved.appendingPathComponent("Allowance.app"), 4))
    app.launchID = launchedFrom
    check(!fm.fileExists(atPath: moved.path), "an app replaced on disk while running is not replaced again")
    check(spawned.isEmpty && quits == 0 && prefs.object(forKey: "handoff") == nil, "a candidate that is dropped starts no helper and does not quit")

    // Installing, with the helper and the quit only recorded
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
    prefs.removeObject(forKey: "handoff")
    spawnWorks = false
    let unstarted = stagingFolder(for: app.installedApp)!
    makeApp(unstarted.path + "/Allowance.app", build: "4", marker: "unstarted")
    app.update.staged = (unstarted.appendingPathComponent("Allowance.app"), 4)
    app.updateTick()
    check(spawned.count == 2 && quits == 1 && !fm.fileExists(atPath: unstarted.path) && app.manualUpdate && prefs.object(forKey: "handoff") == nil,
          "a helper that cannot start leaves the app running, and the update to the user")
    app.idleSeconds = { 0 }
    clearStaging(ready)

    // Quitting while an image is attached
    let preparing = stagingFolder(for: app.installedApp)!, preparingImage = preparing.appendingPathComponent("Allowance.dmg")
    runSystemTool("/usr/bin/hdiutil", ["create", "-quiet", "-volname", "Allowance", "-srcfolder", imageSource, "-format", "UDZO", preparingImage.path])
    try! fm.createDirectory(at: preparing.appendingPathComponent("image"), withIntermediateDirectories: false)
    runSystemTool("/usr/bin/hdiutil", ["attach", preparingImage.path, "-readonly", "-nobrowse", "-noautoopen",
                                       "-mountpoint", preparing.path + "/image", "-quiet"])
    app.update.preparing = preparing
    let wasAttached = attachedDevices(of: preparingImage)?.count == 1
    app.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
    check(wasAttached && attachedDevices(of: preparingImage) == [] && !fm.fileExists(atPath: preparing.path),
          "quitting while an image is being prepared detaches it and removes its folder")
    app.update.preparing = nil

    // Switching off
    forgetUpdates()
    answer = nil
    app.updateTick()
    let late = pending
    app.optionHeld = { true }
    app.menuNeedsUpdate(menu)
    let toggle = menu.items.first { $0.title == L("Automatic Updates") }
    check(toggle?.state == .on, "with Option held the menu shows the switch, on by default")
    let beforeOff = asked.count
    app.toggleAutomaticUpdates()
    let lateFile = URL(fileURLWithPath: updates + "/late-build")
    try! Data("4".utf8).write(to: lateFile)
    late?(.saved(lateFile))
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    check(prefs.bool(forKey: "automaticUpdatesOff") && cancelled > 0 && app.update.cancel == nil && app.update.retry == nil
          && !app.manualUpdate && asked.count == beforeOff,
          "switching updates off stops what is in flight, and a newer build announced late downloads nothing")
    app.menuNeedsUpdate(menu)
    check(menu.items.first { $0.title == L("Automatic Updates") }?.state == .off && menu.items.first?.title != rowTitle,
          "switched off, the menu shows the switch off and no update row")
    app.toggleAutomaticUpdates()
    let afterOn = asked.count
    let again = pending
    try! Data("4".utf8).write(to: lateFile)
    late?(.saved(lateFile))
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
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
let identifierScript = Process(), identifierOut = Pipe()
identifierScript.executableURL = URL(fileURLWithPath: "/bin/sh")
identifierScript.arguments = [URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().path + "/Tools/identifier.sh"]
identifierScript.standardOutput = identifierOut
try! identifierScript.run()
identifierScript.waitUntilExit()
check(String(data: identifierOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) == appIdentifier + "\n",
      "the build scripts read the same identifier as the app")

// Logos come from the installed apps at launch: fake apps in the test home stand in for Claude.app and ChatGPT.app
func writePNG(_ path: String, side: Int, _ draw: (CGContext) -> Void) {
    let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    draw(ctx)
    try! fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try! NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}
func alpha(_ image: CGImage, _ x: Int, _ y: Int) -> UInt8 {
    let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return ctx.data!.bindMemory(to: UInt8.self, capacity: image.width * image.height * 4)[(y * image.width + x) * 4 + 3]
}
let apps = home + "/apps"
let claudeFile = "/Contents/Resources/TrayIconTemplate@3x.png", codexFile = "/Contents/Resources/icon-codex-light.png"
try? fm.createDirectory(atPath: apps + "/Empty.app/Contents/Resources", withIntermediateDirectories: true)
writePNG(apps + "/Claude.app" + claudeFile, side: 72) { $0.setFillColor(.black); $0.fill(CGRect(x: 10, y: 20, width: 40, height: 30)) }
let claudeLogo = logo(.claude, in: [URL(fileURLWithPath: apps + "/Empty.app"), URL(fileURLWithPath: apps + "/Claude.app")])
check(claudeLogo?.size == NSSize(width: 40, height: 40), "the Claude logo comes from the first app that has it, trimmed to its shape")
writePNG(apps + "/ChatGPT.app" + codexFile, side: 256) { c in
    c.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
    c.setFillColor(CGColor(srgbRed: 0.2, green: 0.3, blue: 1, alpha: 1)); c.fill(CGRect(x: 100, y: 100, width: 100, height: 100))
    c.setFillColor(CGColor(srgbRed: 0.9, green: 0.9, blue: 0.92, alpha: 1)); c.fill(CGRect(x: 130, y: 140, width: 40, height: 20))
}
let codexColor = NSImage(contentsOfFile: apps + "/ChatGPT.app" + codexFile)!.cgImage(forProposedRect: nil, context: nil, hints: nil)!
let mark = codexMark(codexColor)
check(mark?.width == 64 && mark.map { alpha($0, 4, 4) > 200 && alpha($0, 32, 32) < 40 } == true,
      "the Codex logo keeps the blue cloud and drops the light mark inside it")
check(logo(.codex, in: [URL(fileURLWithPath: apps + "/ChatGPT.app")]) != nil, "an installed ChatGPT.app gives the Codex logo")
writePNG(apps + "/Plain.app" + codexFile, side: 64) { c in
    c.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
    c.setFillColor(.black); c.fill(CGRect(x: 16, y: 16, width: 32, height: 32))
}
check(logo(.codex, in: [URL(fileURLWithPath: apps + "/Plain.app"), URL(fileURLWithPath: apps + "/ChatGPT.app")]) == nil,
      "a redesigned monochrome icon shows the symbol rather than a wrong logo")
check(logo(.claude, in: [URL(fileURLWithPath: apps + "/Empty.app")]) == nil && logo(.codex, in: []) == nil,
      "without the apps the bar shows the symbols")
check(installedApps(.claude).first?.path == "/Applications/Claude.app" && installedApps(.codex).first?.path == "/Applications/ChatGPT.app",
      "the usual place of each app is tried first")

prefs.removePersistentDomain(forName: prefsDomain)
check(prefs.persistentDomain(forName: prefsDomain)?.isEmpty != false, "the test suite leaves no preferences")
print("\(passed) tests passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
