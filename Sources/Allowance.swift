/* DESIGN ------------------------------------------------------------------
 * Allowance shows the Claude and Codex usage limits in the menu bar: for each
 * service its logo, the 5 hour session on top and the week below, each with a
 * small bar and the percentage, in red from 90% up.
 *
 * I chose never to touch tokens. I ask the tools themselves for the numbers
 * (`claude -p "/usage"` and `codex app-server`), which also see usage from other
 * devices and resets granted by the provider, and I collect them for free from
 * the files they write while you use them (the Claude Code status line and the
 * Codex sessions). Everything ends up in two files in ~/.cache/ai-usage, and
 * between two readings the most recently observed one always wins, so a session
 * idle for hours cannot write old numbers over new ones.
 *
 * The cost follows a single rule: I listen where I can (FSEvents, no work while
 * idle), I ask only where I must (every 2 minutes while the screen is on and the
 * Mac is in use, plus when the menu opens) and I redraw only when a visible
 * number changes.
 *
 * The app looks after itself: it installs on first launch, follows account
 * switches, hides a service when its plan ends and shows it again when it comes
 * back.
 * ------------------------------------------------------------------------- */

import Cocoa

// MARK: - Paths

// Tests point ALLOWANCE_HOME at a temporary folder
let home = ProcessInfo.processInfo.environment["ALLOWANCE_HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
let cacheDir = home + "/.cache/ai-usage"
let codexDir = home + "/.codex/sessions"
let claudeBin = home + "/.local/bin/claude"
let claudeSettings = home + "/.claude/settings.json"
let launchAgent = home + "/Library/LaunchAgents/local.allowance.plist"
let claudeLiveOff = cacheDir + "/claude-live-off"
let searchPath = "\(home)/.local/bin:\(home)/.npm-global/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"

// The native binary costs half as much as the Node wrapper; without it I fall back to `codex` from PATH
#if arch(arm64)
let codexPlatform = "darwin-arm64/vendor/aarch64-apple-darwin"
#else
let codexPlatform = "darwin-x64/vendor/x86_64-apple-darwin"
#endif
let codexNative = home + "/.npm-global/lib/node_modules/@openai/codex/node_modules/@openai/codex-\(codexPlatform)/bin/codex"

let sources = [(key: "claude", name: "Claude", symbol: "✳︎"), (key: "codex", name: "Codex", symbol: "◎")]

// MARK: - Model

struct Limit {
    let percent: Double
    let resets: Date?
    var expired: Bool { resets.map { $0 <= Date() } ?? false }
    var used: Double { expired ? 0 : percent }

    init?(_ any: Any?) {
        guard let d = any as? [String: Any], let p = d["used_percentage"] as? Double else { return nil }
        percent = p
        resets = (d["resets_at"] as? Double).map { Date(timeIntervalSince1970: $0) }
    }
}

struct Usage {
    let session: Limit?, weekly: Limit?, updated: Date?

    init(_ json: [String: Any]) {
        session = Limit(json["session"])
        weekly = Limit(json["weekly"])
        updated = (json["updated"] as? Double).map { Date(timeIntervalSince1970: $0) }
    }

    var limits: [Limit] { [session, weekly].compactMap { $0 } }
    var visible: Bool { limits.contains { !$0.expired } }
}

// The account is an opaque identifier, never a token: it only tells me whether it changed
enum Live {
    case limits([String: Any], account: String?)
    case noLimits(account: String?)
    case failed
}

func readJSON(_ path: String) -> [String: Any]? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

func parseDate(_ s: String?) -> Date? {
    guard let s else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: s)
}

func window(_ minutes: Double) -> String { minutes > 1440 ? "weekly" : "session" }

// MARK: - Codex

func codexLimits(in path: String) -> [String: Any]? {
    guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? fh.close() }
    // The tail is enough: the latest event is at the end and a session can grow past 400 MB
    let size = (try? fh.seekToEnd()) ?? 0
    try? fh.seek(toOffset: size > 1_000_000 ? size - 1_000_000 : 0)
    guard let data = try? fh.readToEnd() else { return nil }
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed()
    where line.contains("\"rate_limits\"") {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let rl = (obj["payload"] as? [String: Any])?["rate_limits"] as? [String: Any] else { continue }
        var out: [String: Any] = [:]
        for key in ["primary", "secondary"] {
            guard let w = rl[key] as? [String: Any], let p = w["used_percent"] as? Double else { continue }
            let minutes = w["window_minutes"] as? Double ?? (key == "primary" ? 300 : 10080)
            out[window(minutes)] = ["used_percentage": p, "resets_at": w["resets_at"] ?? NSNull()]
        }
        // The event time is the age of the reading: without it I cannot tell whether it is old
        guard !out.isEmpty, let seen = parseDate(obj["timestamp"] as? String) else { continue }
        out["updated"] = seen.timeIntervalSince1970
        return out
    }
    return nil
}

func latestCodex() -> [String: Any]? {
    guard let e = FileManager.default.enumerator(at: URL(fileURLWithPath: codexDir),
                                                 includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
    var files: [(Date, String)] = []
    for case let url as URL in e where url.pathExtension == "jsonl" {
        files.append(((try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast, url.path))
    }
    for (_, path) in files.sorted(by: { $0.0 > $1.0 }).prefix(10) {
        if let r = codexLimits(in: path) { return r }
    }
    return nil
}

func fetchCodexLive(_ done: @escaping (Live) -> Void) {
    let p = Process()
    p.qualityOfService = .utility
    if FileManager.default.isExecutableFile(atPath: codexNative) {
        p.executableURL = URL(fileURLWithPath: codexNative)
        p.arguments = ["app-server"]
    } else {
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["codex", "app-server"]
    }
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = searchPath
    p.environment = env
    let input = Pipe(), output = Pipe()
    p.standardInput = input
    p.standardOutput = output
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { done(.failed); return }
    let requests = [
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"allowance","version":"1"}}}"#,
        #"{"jsonrpc":"2.0","method":"initialized"}"#,
        #"{"jsonrpc":"2.0","id":2,"method":"account/read","params":{}}"#,
        #"{"jsonrpc":"2.0","id":3,"method":"account/rateLimits/read"}"#,
    ].joined(separator: "\n") + "\n"
    input.fileHandleForWriting.write(Data(requests.utf8))
    DispatchQueue.global().asyncAfter(deadline: .now() + 20) { if p.isRunning { p.terminate() } }
    DispatchQueue.global().async {
        var buffer = Data(), replies: [Int: [String: Any]] = [:]
        while replies.count < 2 {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<nl)
                buffer.removeSubrange(buffer.startIndex...nl)
                guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      let id = (obj["id"] as? NSNumber)?.intValue, id == 2 || id == 3 else { continue }
                replies[id] = obj
            }
        }
        // app-server exits on its own once stdin closes; terminate is only the safety net
        try? input.fileHandleForWriting.close()
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if p.isRunning { p.terminate() } }
        done(parseLive(account: replies[2], limits: replies[3]))
    }
}

func parseLive(account: [String: Any]?, limits: [String: Any]?) -> Live {
    guard let acc = account?["result"] as? [String: Any] else { return .failed }
    // With no account, or with an API key, there are no plan limits to show
    guard let a = acc["account"] as? [String: Any], a["type"] as? String == "chatgpt" else { return .noLimits(account: nil) }
    let id = acc["userId"] as? String ?? a["email"] as? String
    guard let res = limits?["result"] as? [String: Any] else { return .failed }
    var out: [String: Any] = [:]
    let rl = res["rateLimits"] as? [String: Any] ?? [:]
    for key in ["primary", "secondary"] {
        guard let w = rl[key] as? [String: Any], let p = (w["usedPercent"] as? NSNumber)?.doubleValue else { continue }
        let minutes = (w["windowDurationMins"] as? NSNumber)?.doubleValue ?? (key == "primary" ? 300 : 10080)
        out[window(minutes)] = ["used_percentage": p, "resets_at": w["resetsAt"] ?? NSNull()]
    }
    if out.isEmpty { return .noLimits(account: id) }
    out["updated"] = Date().timeIntervalSince1970
    return .limits(out, account: id)
}

// MARK: - Claude

// readable is false while Claude Code is rewriting the file: that must not look like a sign out
func claudeAccount() -> (readable: Bool, id: String?) {
    guard let j = readJSON(home + "/.claude.json") else { return (false, nil) }
    return (true, (j["oauthAccount"] as? [String: Any])?["accountUuid"] as? String)
}

func fetchClaudeLive(_ done: @escaping (Live) -> Void) {
    let account = claudeAccount()
    if !account.readable { done(.failed); return }
    guard let id = account.id else { done(.noLimits(account: nil)); return }
    let p = Process()
    p.qualityOfService = .utility
    /*
     * --no-session-persistence keeps every request out of the --resume list.
     * --bare would be lighter but does not read the subscription login, and
     * --disable-slash-commands would turn off /usage itself.
     */
    let args = ["-p", "/usage", "--output-format", "json", "--no-session-persistence",
                "--strict-mcp-config", "--setting-sources", "project"]
    if FileManager.default.isExecutableFile(atPath: claudeBin) {
        p.executableURL = URL(fileURLWithPath: claudeBin)
        p.arguments = args
    } else {
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["claude"] + args
    }
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = searchPath
    p.environment = env
    p.currentDirectoryURL = URL(fileURLWithPath: cacheDir)
    let output = Pipe()
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = output
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { done(.failed); return }
    DispatchQueue.global().asyncAfter(deadline: .now() + 30) { if p.isRunning { p.terminate() } }
    DispatchQueue.global().async {
        let data = output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let text = obj["result"] as? String else { done(.failed); return }
        // /usage is a local command: if it ever went through the model it would spend the limits, so I stop
        if ((obj["num_turns"] as? NSNumber)?.intValue ?? 0) != 0 {
            FileManager.default.createFile(atPath: claudeLiveOff, contents: nil)
            done(.failed)
            return
        }
        if let limits = parseClaudeUsage(text) { done(.limits(limits, account: id)) } else { done(.noLimits(account: id)) }
    }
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
        out[key] = w
    }
    if out.isEmpty { return nil }
    out["updated"] = Date().timeIntervalSince1970
    return out
}

// "Dec 16 at 2pm" has no year: in late December a January reset falls in the next year
func parseReset(_ s: String, zone: String) -> Date? {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: zone) ?? .current
    f.amSymbol = "am"
    f.pmSymbol = "pm"
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = f.timeZone
    let now = Date(), year = cal.component(.year, from: now)
    for fmt in ["MMM d 'at' h:mma yyyy", "MMM d 'at' ha yyyy"] {
        f.dateFormat = fmt
        if let d = f.date(from: "\(s) \(year)") {
            return d < now.addingTimeInterval(-86400) ? cal.date(byAdding: .year, value: 1, to: d) : d
        }
    }
    for fmt in ["h:mma", "ha"] {
        f.dateFormat = fmt
        if let t = f.date(from: s) {
            let hm = cal.dateComponents([.hour, .minute], from: t)
            if let d = cal.nextDate(after: now.addingTimeInterval(-60), matching: hm, matchingPolicy: .nextTime) { return d }
        }
    }
    return nil
}

// MARK: - State

final class Store {
    var usage: [String: Usage] = [:]
    var noLimitStreak: [String: Int] = [:]

    func load() {
        for s in sources { if let j = readJSON(path(s.key)) { usage[s.key] = Usage(j) } }
    }

    func path(_ key: String) -> String { cacheDir + "/\(key).json" }

    func age(_ key: String) -> TimeInterval {
        usage[key]?.updated.map { Date().timeIntervalSince($0) } ?? .infinity
    }

    func visibleServices() -> [String] { sources.map(\.key).filter { usage[$0]?.visible ?? false } }

    func apply(_ live: Live, to key: String) {
        let stored = readJSON(path(key))?["account"] as? String
        switch live {
        case .failed:
            return
        case let .limits(data, account):
            noLimitStreak[key] = 0
            var data = data
            if let account { data["account"] = account }
            if key == "claude" && stored == account { data = mergedClaude(data) }
            // A live reading is as recent as it gets: no idle status line can beat it
            data["observed"] = Date().timeIntervalSince1970
            save(data, as: key)
        case let .noLimits(account):
            // A temporary error is not a change: I hide on the second confirmation, or at once if the account changed
            noLimitStreak[key, default: 0] += 1
            guard account == nil || stored != account || noLimitStreak[key, default: 0] >= 2 else { return }
            let now = Date().timeIntervalSince1970
            var empty: [String: Any] = ["updated": now, "observed": now]
            if let account { empty["account"] = account }
            save(empty, as: key)
        }
    }

    // The status line writes the same file: I merge and keep the known reset time when this reading lacks it
    func mergedClaude(_ json: [String: Any]) -> [String: Any] {
        var merged = readJSON(path("claude")) ?? [:]
        for (k, v) in json {
            if var w = v as? [String: Any], w["resets_at"] == nil,
               let r = (merged[k] as? [String: Any])?["resets_at"] { w["resets_at"] = r; merged[k] = w } else { merged[k] = v }
        }
        return merged
    }

    func storeCodex(_ json: [String: Any]) {
        var json = json
        if let old = usage["codex"]?.updated, let upd = Usage(json).updated, upd <= old { return }
        if let account = readJSON(path("codex"))?["account"] { json["account"] = account }
        save(json, as: "codex")
    }

    func save(_ json: [String: Any], as key: String) {
        usage[key] = Usage(json)
        if let data = try? JSONSerialization.data(withJSONObject: json) {
            try? data.write(to: URL(fileURLWithPath: path(key)), options: .atomic)
        }
    }
}

// MARK: - Language

// Terms come from Localizations/<lang>.lproj, matched by macOS to the Mac's language; English is the fallback
func L(_ key: String) -> String { Bundle.main.localizedString(forKey: key, value: key, table: nil) }
let uiLocale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")

// Claude and ChatGPT both say how long until a reset, not at what time: I do the same
func resetPhrase(until date: Date, from now: Date = Date(), locale: Locale = uiLocale) -> String {
    var cal = Calendar(identifier: .gregorian)
    cal.locale = locale
    let f = DateComponentsFormatter()
    f.calendar = cal
    f.unitsStyle = .abbreviated
    f.allowedUnits = [.day, .hour, .minute]
    f.maximumUnitCount = 2
    return String(format: L("resets in %@"), f.string(from: max(60, date.timeIntervalSince(now))) ?? "")
}

// MARK: - Drawing

func pct(_ l: Limit?) -> String { l.map { "\(Int($0.used.rounded()))%" } ?? "–" }
func color(_ l: Limit?) -> NSColor { (l?.used ?? 0) >= 90 ? .systemRed : .labelColor }
func str(_ s: String, _ f: NSFont, _ c: NSColor = .labelColor) -> NSAttributedString {
    NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: c])
}

// The official Claude icon has a transparent margin: without trimming it looks smaller than the Codex one
func trimmed(_ img: NSImage) -> NSImage {
    guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return img }
    let w = cg.width, h = cg.height
    var px = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    var minX = w, minY = h, maxX = -1, maxY = -1
    for y in 0..<h { for x in 0..<w where px[(y * w + x) * 4 + 3] > 20 {
        minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
    } }
    guard maxX >= minX else { return img }
    let side = max(maxX - minX, maxY - minY) + 1
    let r = CGRect(x: minX - (side - (maxX - minX + 1)) / 2, y: minY - (side - (maxY - minY + 1)) / 2, width: side, height: side)
    guard let crop = ctx.makeImage()?.cropping(to: r) else { return img }
    return NSImage(cgImage: crop, size: NSSize(width: side, height: side))
}

// Colors resolve on every draw, so the item follows a light or dark menu bar on its own
func barImage(_ list: [(icon: NSImage?, symbol: String, usage: Usage)]) -> NSImage {
    let H: CGFloat = 22, iconSize: CGFloat = 15, barW: CGFloat = 20, gap: CGFloat = 9
    let font = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .medium)
    let lineH = str("0", font).size().height
    let numW = list.map { x in [x.usage.session, x.usage.weekly].map { str(pct($0), font).size().width }.max() ?? 0 }
    let colW = numW.map { iconSize + 3 + barW + 3 + $0 }
    let width = ceil(colW.reduce(0, +) + CGFloat(max(list.count - 1, 0)) * gap)

    return NSImage(size: NSSize(width: width, height: H), flipped: true) { _ in
        var x0: CGFloat = 0
        for (i, s) in list.enumerated() {
            let iconRect = NSRect(x: x0, y: (H - iconSize) / 2, width: iconSize, height: iconSize)
            if let icon = s.icon {
                NSImage(size: iconRect.size, flipped: false) { b in
                    icon.draw(in: b)
                    NSColor.labelColor.set()
                    b.fill(using: .sourceAtop)
                    return true
                }.draw(in: iconRect)
            } else {
                str(s.symbol, .systemFont(ofSize: 13)).draw(at: NSPoint(x: x0, y: (H - 16) / 2))
            }
            for (row, l) in [s.usage.session, s.usage.weekly].enumerated() {
                let y = row == 0 ? H / 2 - lineH + 0.5 : H / 2 - 0.5
                let track = NSRect(x: x0 + iconSize + 3, y: y + (lineH - 4) / 2, width: barW, height: 4)
                NSColor.labelColor.withAlphaComponent(0.25).setFill()
                NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
                if let used = l?.used, used > 0 {
                    var fill = track
                    fill.size.width = max(track.height, barW * CGFloat(min(used, 100)) / 100)
                    color(l).setFill()
                    NSBezierPath(roundedRect: fill, xRadius: 2, yRadius: 2).fill()
                }
                let t = str(pct(l), font, color(l))
                t.draw(at: NSPoint(x: x0 + colW[i] - t.size().width, y: y))
            }
            x0 += colW[i] + gap
        }
        return true
    }
}

// MARK: - Installation

func jsonString(_ s: String) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: [s], options: .withoutEscapingSlashes)) ?? Data()
    return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
}

// Also recognizes the script of an earlier copy in another folder, so the path gets updated
func isAllowanceScript(_ command: String) -> Bool {
    let path = (command as NSString).expandingTildeInPath
    return (path as NSString).lastPathComponent == "statusline.sh" && path.lowercased().contains("allowance")
}

func settingsText() -> (text: String, json: [String: Any])? {
    let text = (try? String(contentsOfFile: claudeSettings, encoding: .utf8)) ?? "{}\n"
    guard let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return nil }
    return (text, json)
}

// I edit the text instead of reserializing, so the order and spacing of the file stay the user's
func writeSettings(_ text: String) {
    guard (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil else { return }
    try? text.write(toFile: claudeSettings, atomically: true, encoding: .utf8)
}

func linkStatusLine(_ script: String) {
    guard FileManager.default.fileExists(atPath: home + "/.claude"), let settings = settingsText() else { return }
    var text = settings.text
    if let current = (settings.json["statusLine"] as? [String: Any])?["command"] as? String {
        // Someone else's status line is left alone
        guard (current as NSString).expandingTildeInPath != script, isAllowanceScript(current) else { return }
        let old = jsonString(current)
        guard text.components(separatedBy: old).count == 2 else { return }
        text = text.replacingOccurrences(of: old, with: jsonString(script))
    } else {
        guard let end = text.lastIndex(of: "}") else { return }
        let body = String(text[..<end]).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        let entry = "\n  \"statusLine\": {\n    \"type\": \"command\",\n    \"command\": \(jsonString(script))\n  }\n"
        text = body + (body.hasSuffix("{") ? "" : ",") + entry + text[end...]
    }
    writeSettings(text)
}

func unlinkStatusLine() {
    guard let (text, json) = settingsText(),
          let current = (json["statusLine"] as? [String: Any])?["command"] as? String, isAllowanceScript(current) else { return }
    for pattern in [#",\s*"statusLine"\s*:\s*\{[^{}]*\}"#, #""statusLine"\s*:\s*\{[^{}]*\}\s*,?"#] {
        let new = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        if new != text, (try? JSONSerialization.jsonObject(with: Data(new.utf8))) as? [String: Any] != nil {
            writeSettings(new)
            return
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let store = Store()
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var icons: [String: NSImage] = [:]
    var stream: FSEventStreamRef?
    var resetTimer: Timer?
    var lastDrawn = ""
    var fetching: Set<String> = []
    var screensAsleep = false
    var menuOpen = false
    var menuServices: [String] = []
    var rows: [String: (session: NSTextField, weekly: NSTextField)] = [:]
    // Measured inside the menu on macOS 27: where the text of "Quit Allowance" starts
    let rowInset: CGFloat = 14

    func applicationDidFinishLaunching(_ note: Notification) {
        // Started at login and then double clicked: one instance is enough
        if NSRunningApplication.runningApplications(withBundleIdentifier: "local.allowance").contains(where: { $0 != .current }) {
            NSApp.terminate(nil)
            return
        }
        // A downloaded app opened in place runs from a temporary copy: registering it for login would be useless
        if Bundle.main.bundlePath.contains("/AppTranslocation/") {
            message(String(format: L("Move %@ to the Applications folder"), "Allowance"),
                    String(format: L("Drag %@.app to Applications and open it from there, so it can start on its own at every login."), "Allowance"))
            NSApp.terminate(nil)
            return
        }
        selfInstall()
        try? FileManager.default.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
        for s in sources {
            if let url = Bundle.main.url(forResource: s.key, withExtension: "png"), let img = NSImage(contentsOf: url) {
                icons[s.key] = trimmed(img)
            }
        }
        item.autosaveName = "allowance"
        item.button?.imagePosition = .imageOnly
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        item.isVisible = false

        store.load()
        if let scanned = latestCodex() { store.storeCodex(scanned) }
        render()
        watch()
        refreshAll()
        let live = Timer(timeInterval: 120, target: self, selector: #selector(liveTick), userInfo: nil, repeats: true)
        live.tolerance = 20
        RunLoop.main.add(live, forMode: .common)
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(refreshAll), name: NSWorkspace.didWakeNotification, object: nil)
        nc.addObserver(self, selector: #selector(screensSlept), name: NSWorkspace.screensDidSleepNotification, object: nil)
        nc.addObserver(self, selector: #selector(screensWoke), name: NSWorkspace.screensDidWakeNotification, object: nil)
    }

    func selfInstall() {
        if let exe = Bundle.main.executablePath,
           (NSDictionary(contentsOfFile: launchAgent)?["ProgramArguments"] as? [String]) != [exe] {
            try? FileManager.default.createDirectory(atPath: home + "/Library/LaunchAgents", withIntermediateDirectories: true)
            let plist: NSDictionary = ["Label": "local.allowance", "ProgramArguments": [exe], "RunAtLoad": true]
            plist.write(toFile: launchAgent, atomically: true)
        }
        if let script = Bundle.main.path(forResource: "statusline", ofType: "sh") { linkStatusLine(script) }
    }

    @discardableResult
    func message(_ title: String, _ text: String, confirm: String? = nil) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        if let confirm {
            alert.addButton(withTitle: confirm)
            alert.addButton(withTitle: L("Cancel"))
        }
        return alert.runModal() == .alertFirstButtonReturn
    }

    @objc func uninstall() {
        guard message(String(format: L("Uninstall %@?"), "Allowance"),
                      String(format: L("This removes the login item, the Claude Code status line linked by %@ and the cached data, then moves the app to the Trash."), "Allowance"),
                      confirm: L("Uninstall")) else { return }
        try? FileManager.default.removeItem(atPath: launchAgent)
        unlinkStatusLine()
        try? FileManager.default.removeItem(atPath: cacheDir)
        NSWorkspace.shared.recycle([Bundle.main.bundleURL]) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    // MARK: Updates

    @objc func screensSlept() { screensAsleep = true }
    @objc func screensWoke() { screensAsleep = false; refreshAll() }

    // With the screen off or the Mac idle nobody looks at the bar, and while you use a service the reading already arrives for free
    @objc func liveTick() {
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        guard !screensAsleep && idle < 600 else { return }
        if store.age("codex") >= 100 { refresh("codex") }
        if store.age("claude") >= 100 { refresh("claude") }
    }

    @objc func refreshAll() {
        refresh("codex")
        refresh("claude")
    }

    func refresh(_ key: String) {
        guard !fetching.contains(key) else { return }
        if key == "claude" && FileManager.default.fileExists(atPath: claudeLiveOff) { return }
        fetching.insert(key)
        let fetch = key == "codex" ? fetchCodexLive : fetchClaudeLive
        fetch { live in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.fetching.remove(key)
                    self.store.apply(live, to: key)
                    self.render()
                    self.updateOpenMenu()
                }
            }
        }
    }

    func watch() {
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, paths, _, _ in
            let me = Unmanaged<AppDelegate>.fromOpaque(info!).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            MainActor.assumeIsolated { me.changed(list) }
        }
        let flags = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagIgnoreSelf
        guard let s = FSEventStreamCreate(nil, callback, &ctx, [cacheDir, codexDir] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 5,
                                          FSEventStreamCreateFlags(flags)) else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
        stream = s
    }

    func changed(_ paths: [String]) {
        if paths.contains(where: { $0.hasSuffix("/claude.json") }), let c = readJSON(store.path("claude")) {
            store.usage["claude"] = Usage(c)
        }
        for file in Set(paths.filter { $0.hasSuffix(".jsonl") && $0.contains("/.codex/sessions/") }) {
            if let r = codexLimits(in: file) { store.storeCodex(r) }
        }
        render()
    }

    // MARK: Menu bar item

    @objc func render() {
        let shown = sources.compactMap { s in
            store.usage[s.key].flatMap { $0.visible ? (icon: icons[s.key], symbol: s.symbol, usage: $0) : nil }
        }
        // The status line rewrites the file often: I redraw only when what you see changes
        let signature = shown.map { "\($0.symbol)\(pct($0.usage.session))\(pct($0.usage.weekly))" }.joined()
        if signature != lastDrawn {
            lastDrawn = signature
            if shown.isEmpty {
                item.isVisible = false
            } else {
                item.button?.image = barImage(shown)
                item.isVisible = true
            }
        }
        // A single wake-up at the next reset, to zero the percentage or hide the service
        resetTimer?.invalidate()
        resetTimer = nil
        if let next = store.usage.values.flatMap(\.limits).compactMap(\.resets).filter({ $0 > Date() }).min() {
            let t = Timer(fireAt: next.addingTimeInterval(1), interval: 0, target: self,
                          selector: #selector(render), userInfo: nil, repeats: false)
            t.tolerance = 30
            RunLoop.main.add(t, forMode: .common)
            resetTimer = t
        }
    }

    // MARK: Menu

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        if store.age("codex") > 15 { refresh("codex") }
        if store.age("claude") > 15 { refresh("claude") }
    }

    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        rows = [:]
        menuServices = store.visibleServices()
        for key in menuServices {
            guard let s = sources.first(where: { $0.key == key }), let u = store.usage[key] else { continue }
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            menu.addItem(textRow(str(s.name, .systemFont(ofSize: 11, weight: .semibold), .secondaryLabelColor), top: 5, bottom: 3).item)
            let session = textRow(info("5-hour limit", u.session)), weekly = textRow(info("Weekly", u.weekly))
            menu.addItem(session.item)
            menu.addItem(weekly.item)
            rows[key] = (session.label, weekly.label)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: String(format: L("Quit %@"), "Allowance"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        // Alternate item: it replaces "Quit" while Option is held
        let remove = NSMenuItem(title: String(format: L("Uninstall %@…"), "Allowance"), action: #selector(uninstall), keyEquivalent: "q")
        remove.keyEquivalentModifierMask = [.command, .option]
        remove.isAlternate = true
        remove.target = self
        menu.addItem(remove)
    }

    // Rebuilding the open menu left a blank gap under "Quit": I only change the text of the rows
    func updateOpenMenu() {
        guard menuOpen, store.visibleServices() == menuServices else { return }
        for (key, r) in rows {
            guard let u = store.usage[key] else { continue }
            r.session.attributedStringValue = info("5-hour limit", u.session)
            r.weekly.attributedStringValue = info("Weekly", u.weekly)
        }
    }

    func info(_ label: String, _ l: Limit?) -> NSAttributedString {
        var text = "\(L(label)): \(pct(l))"
        if let r = l?.resets, r > Date() { text += " (\(resetPhrase(until: r)))" }
        return str(text, .monospacedDigitSystemFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .regular))
    }

    // On macOS 27 disabled items are dimmed even with an explicit color: a view does not highlight and stays readable
    func textRow(_ text: NSAttributedString, top: CGFloat = 4, bottom: CGFloat = 4) -> (item: NSMenuItem, label: NSTextField) {
        let label = NSTextField(labelWithAttributedString: text)
        label.sizeToFit()
        let view = NSView(frame: NSRect(x: 0, y: 0, width: label.frame.width + rowInset * 2, height: label.frame.height + top + bottom))
        label.frame.origin = NSPoint(x: rowInset, y: bottom)
        label.autoresizingMask = [.width]
        view.autoresizingMask = [.width]
        view.addSubview(label)
        let item = NSMenuItem()
        item.view = view
        return (item, label)
    }
}
