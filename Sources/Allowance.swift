/* DESIGN ------------------------------------------------------------------
 * Allowance shows the Claude and Codex usage limits in the menu bar: for each
 * service its logo, the 5 hour window on top and the weekly window below, each
 * with a small bar and the percentage; a bar in its last tenth takes the color
 * of its service in the app icon.
 *
 * I chose never to handle credentials. I ask the tools themselves for the
 * numbers (`claude -p "/usage"` and `codex app-server`), which also see usage
 * from other devices and resets granted by the provider, and I collect them for
 * free from the files they write while you use them: the Claude Code status
 * line, one snapshot file per session, and the Codex session logs. Between two
 * readings the most recently observed one wins. When the account changes I set
 * a cutoff, so readings from sessions started before it are ignored. I follow
 * the configuration a new terminal would use, a folder moved with
 * CLAUDE_CONFIG_DIR or CODEX_HOME included, and never mix in another one.
 *
 * Anything unexpected is a temporary failure, never a change: an error or an
 * unknown format keeps the numbers I already have, and once they are over five
 * minutes old the bar shows a dash in their place while the menu says why and
 * how old they are, so an old number never passes for a current one. A service
 * disappears only
 * when its account is gone, when the provider explicitly reports no limits
 * twice in a row, or when all its windows have expired.
 *
 * The cost follows a single rule: I listen where I can (FSEvents, no work while
 * idle), I ask only where I must (every 2 minutes while the screen is on and the
 * Mac is in use, plus when the menu opens) and I redraw only when what you see
 * changes. Every tool runs with a hard deadline, off the main thread.
 *
 * The app looks after itself: it registers as a login item on first launch and
 * links the Claude Code status line only if none is set, editing nothing it
 * does not own and respecting later choices made by the user.
 * ------------------------------------------------------------------------- */

import Cocoa
import Network
import ServiceManagement

// MARK: - Paths

// Tests point ALLOWANCE_HOME at a temporary folder
let home = ProcessInfo.processInfo.environment["ALLOWANCE_HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
let cacheDir = home + "/.cache/allowance"
let claudeSessionsDir = cacheDir + "/claude"
let claudeLiveOff = cacheDir + "/claude-live-off"
let legacyLaunchAgent = home + "/Library/LaunchAgents/local.allowance.plist"
let maxFileSize = 5_000_000
let maxToolOutput = 4_000_000

#if arch(arm64)
let codexPlatform = "darwin-arm64/vendor/aarch64-apple-darwin"
#else
let codexPlatform = "darwin-x64/vendor/x86_64-apple-darwin"
#endif

/*
 * CLAUDE_CONFIG_DIR and CODEX_HOME move settings, login and logs elsewhere. I
 * follow the folders a new terminal would use, read from the login shell with
 * PATH; nil means the default one. The tools get each value exactly as the shell
 * has it, since a tool may derive names from the very string; my own paths use
 * it tidied up.
 */
struct Homes: Equatable {
    var claude: String?
    var codex: String?
}
var homes = Homes()
func tidy(_ path: String) -> String { URL(fileURLWithPath: path).standardized.path }
var claudeHome: String { homes.claude.map(tidy) ?? home + "/.claude" }
var claudeConfig: String { homes.claude.map { tidy($0) + "/.claude.json" } ?? home + "/.claude.json" }
var claudeSettings: String { claudeHome + "/settings.json" }
var codexDir: String { (homes.codex.map(tidy) ?? home + "/.codex") + "/sessions" }

// Physical path, so a folder reached through a symlink still matches; one that does not exist stays as written
func canonical(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

// The colors of the two rings of the app icon (Tools/appicon.swift): Claude outside in terracotta, Codex inside in blue
let sources = [(key: "claude", name: "Claude", symbol: "✳︎", color: NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1)),
               (key: "codex", name: "Codex", symbol: "◎", color: NSColor(srgbRed: 0.33, green: 0.38, blue: 1.0, alpha: 1))]

// Tests swap in a suite of their own, so they never touch the app's real preferences
var prefs = UserDefaults.standard

// MARK: - Model

struct Limit {
    let percent: Double
    let resets: Date?
    var expired: Bool { resets.map { $0 <= Date() } ?? false }
    var used: Double { expired ? 0 : percent }

    // A damaged file must never reach Int(): out of range values count as missing
    init?(_ any: Any?) {
        guard let d = any as? [String: Any], let p = (d["used_percentage"] as? NSNumber)?.doubleValue,
              p.isFinite, p >= 0, p <= 1000 else { return nil }
        percent = p
        if let r = (d["resets_at"] as? NSNumber)?.doubleValue, r.isFinite, abs(r - Date().timeIntervalSince1970) < 400 * 86400 {
            resets = Date(timeIntervalSince1970: r)
        } else {
            resets = nil
        }
    }
}

struct Usage {
    let session: Limit?, weekly: Limit?, updated: Date?

    init(_ json: [String: Any]) {
        session = Limit(json["session"])
        weekly = Limit(json["weekly"])
        updated = (json["updated"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
    }

    var limits: [Limit] { [session, weekly].compactMap { $0 } }
    var visible: Bool { limits.contains { !$0.expired } }
}

// The account is an opaque identifier, never a token: it only tells me whether it changed
enum Live {
    case limits([String: Any], account: String?)
    case noLimits(account: String?)
    // An account with no numbers, as when the Claude live check is off: a switch or a sign out still counts
    case accountOnly(String)
    case failed
}

func readJSON(_ path: String) -> [String: Any]? {
    guard let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber,
          size.intValue <= maxFileSize, let data = FileManager.default.contents(atPath: path) else { return nil }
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

/*
 * Only the two windows the providers document, 300 and 10 080 minutes. A server
 * may round them, so 5% either way still counts; another bucket, a daily one say,
 * is ignored rather than mislabeled.
 */
func window(_ minutes: Double) -> String? {
    if abs(minutes - 300) <= 15 { return "session" }
    if abs(minutes - 10080) <= 504 { return "weekly" }
    return nil
}

func creationDate(_ path: String) -> Double {
    (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.creationDateKey]))?.creationDate?.timeIntervalSince1970 ?? 0
}

func now() -> Double { Date().timeIntervalSince1970 }

// MARK: - Tools

struct Tools {
    var path = "/usr/bin:/bin:/usr/sbin:/sbin"
    var claude: String?
    var codex: String?
    var homes = Homes()
    var answered = false

    // Unset folders are removed rather than inherited, so the tools see exactly what a new terminal gives them
    var environment: [String: String?] { ["PATH": path, "CLAUDE_CONFIG_DIR": homes.claude, "CODEX_HOME": homes.codex] }
}

// Runs a command line tool with a hard deadline; done runs once, on the main queue, even if the tool hangs
final class ToolRun: @unchecked Sendable {
    // A write to a tool that already exited must fail as an error instead of killing the app with SIGPIPE
    private static let ignoreBrokenPipes: Void = { signal(SIGPIPE, SIG_IGN) }()
    private let process = Process(), input = Pipe(), output = Pipe()
    private let queue = DispatchQueue(label: "local.allowance.tool")
    private var buffer = Data(), eof = false, status: Int32?, over = false
    private let done: (Data, Int32?) -> Void
    private var timedOut = false
    var onOutput: ((ToolRun, Data) -> Void)?

    init(_ executable: String, _ arguments: [String], environment: [String: String?], cwd: String? = nil,
         interactive: Bool = false, done: @escaping (Data, Int32?) -> Void) {
        _ = ToolRun.ignoreBrokenPipes
        self.done = done
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        for (key, value) in environment { env[key] = value }
        process.environment = env
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        process.qualityOfService = .utility
        process.standardInput = interactive ? input : FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
    }

    func start(deadline: TimeInterval) -> Bool {
        /*
         * availableData raises an Objective-C exception, which Swift cannot catch,
         * when the descriptor fails under it. read() reports the same condition as a
         * return value, and the descriptor is never closed while a read can run: it
         * closes with the pipe, when the runner goes away.
         */
        let fd = output.fileHandleForReading.fileDescriptor
        var total = 0
        output.fileHandleForReading.readabilityHandler = { handle in
            var bytes = [UInt8](repeating: 0, count: 65_536)
            let n = read(fd, &bytes, bytes.count)
            if n < 0 && (errno == EINTR || errno == EAGAIN) { return }
            // Reading stops here at the end or past the cap, so a flood never piles up behind the deadline
            total += max(n, 0)
            if n <= 0 || total > maxToolOutput { handle.readabilityHandler = nil }
            let chunk = n > 0 ? Data(bytes[0..<n]) : Data()
            self.queue.async { self.received(chunk) }
        }
        process.terminationHandler = { p in self.queue.async { self.status = p.terminationStatus; self.check() } }
        do { try process.run() } catch {
            output.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            return false
        }
        queue.asyncAfter(deadline: .now() + deadline) { self.timedOut = true; self.end() }
        return true
    }

    func write(_ text: String) { try? input.fileHandleForWriting.write(contentsOf: Data(text.utf8)) }
    func closeInput() { try? input.fileHandleForWriting.close() }

    private func received(_ chunk: Data) {
        guard !over else { return }
        if chunk.isEmpty {
            eof = true
            output.fileHandleForReading.readabilityHandler = nil
            check()
            return
        }
        buffer.append(chunk)
        if buffer.count > maxToolOutput { timedOut = true; end(); return }
        onOutput?(self, buffer)
    }

    private func check() { if eof && status != nil { end() } }

    private func end() {
        guard !over else { return }
        over = true
        output.fileHandleForReading.readabilityHandler = nil
        process.terminationHandler = nil
        onOutput = nil
        closeInput()
        // A tool that ignores SIGTERM gets SIGKILL after a short grace, so nothing piles up
        if process.isRunning {
            process.terminate()
            let pid = process.processIdentifier
            queue.asyncAfter(deadline: .now() + 2) { if self.process.isRunning { kill(pid, SIGKILL) } }
        }
        let data = buffer, code = timedOut ? nil : status
        DispatchQueue.main.async { self.done(data, code) }
    }
}

// `command -v` answers with a path, or for an alias with its definition: only a plain path to an executable counts
func toolPath<S: StringProtocol>(_ answer: S) -> String? {
    var value = String(answer).trimmingCharacters(in: .whitespaces)
    if value.hasPrefix("alias ") {
        guard let eq = value.firstIndex(of: "=") else { return nil }
        value = String(value[value.index(after: eq)...])
        if value.count >= 2, let quote = value.first, quote == "'" || quote == "\"", value.last == quote {
            value = String(value.dropFirst().dropLast())
        }
    }
    if value.hasPrefix("~/") { value = home + value.dropFirst(1) }
    return value.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: value) ? value : nil
}

// The npm package starts Node only to launch the native binary it ships: calling that binary costs half as much
func nativeCodex(for wrapper: String) -> String? {
    let real = canonical(wrapper)
    guard real.hasSuffix("/@openai/codex/bin/codex.js") else { return nil }
    let package = URL(fileURLWithPath: real).deletingLastPathComponent().deletingLastPathComponent().path
    let native = package + "/node_modules/@openai/codex-\(codexPlatform)/bin/codex"
    return FileManager.default.isExecutableFile(atPath: native) ? native : nil
}

// One "@name=value" line per answer; whatever else the shell prints on startup is ignored
func toolsFromShell(_ output: String) -> Tools {
    var tools = Tools(path: "\(home)/.local/bin:\(home)/.npm-global/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
    // Claude Code refuses a relative configuration folder, so only an absolute one counts
    let folder = { (s: Substring) in s.hasPrefix("/") ? String(s) : nil }
    let markers: Set<Substring> = ["@path", "@claude", "@codex", "@claudehome", "@codexhome"]
    var seen = Set<Substring>()
    for line in output.split(separator: "\n") {
        if let eq = line.firstIndex(of: "="), markers.contains(line[..<eq]) { seen.insert(line[..<eq]) }
        if line.hasPrefix("@path=/") { tools.path = String(line.dropFirst(6)) }
        if line.hasPrefix("@claude=") { tools.claude = toolPath(line.dropFirst(8)) }
        if line.hasPrefix("@codex=") { tools.codex = toolPath(line.dropFirst(7)) }
        if line.hasPrefix("@claudehome=") { tools.homes.claude = folder(line.dropFirst(12)) }
        if line.hasPrefix("@codexhome=") { tools.homes.codex = folder(line.dropFirst(11)) }
    }
    // A shell cut off by the deadline leaves the folders unknown, which is not the same as the default ones
    tools.answered = seen == markers
    return tools
}

// The last complete answer of the shell, so a slow or failed start never moves Allowance to other folders
func savedHomes() -> Homes? {
    guard prefs.bool(forKey: "homesKnown") else { return nil }
    return Homes(claude: prefs.string(forKey: "claudeHome"), codex: prefs.string(forKey: "codexHome"))
}

func saveHomes(_ homes: Homes) {
    prefs.set(true, forKey: "homesKnown")
    prefs.set(homes.claude, forKey: "claudeHome")
    prefs.set(homes.codex, forKey: "codexHome")
}

/*
 * A login item starts with a bare PATH, so tools installed through Homebrew, npm
 * or a version manager would not be found. I ask the user's shell once, with a
 * deadline, and fall back to the usual locations. The probe uses no variables and
 * no command substitution, so fish answers like bash and zsh: printenv gives the
 * exported values the tools inherit, where fish would join a quoted PATH with spaces.
 */
let shellProbe = #"printf '\n@path='; printenv PATH; echo; printf '@claude='; command -v claude; echo; "#
    + #"printf '@codex='; command -v codex; echo; printf '@claudehome='; printenv CLAUDE_CONFIG_DIR; echo; "#
    + #"printf '@codexhome='; printenv CODEX_HOME; echo"#

func resolveTools(_ done: @escaping (Tools) -> Void) {
    let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    let finish = { (data: Data) in
        var tools = toolsFromShell(String(decoding: data, as: UTF8.self))
        let fm = FileManager.default
        // ~/.claude/local is where Claude Code's own local installer puts the binary
        let folders = [home + "/.claude/local", home + "/.local/bin", home + "/.npm-global/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        if tools.claude == nil { tools.claude = folders.map { $0 + "/claude" }.first { fm.isExecutableFile(atPath: $0) } }
        if tools.codex == nil { tools.codex = folders.map { $0 + "/codex" }.first { fm.isExecutableFile(atPath: $0) } }
        if let found = tools.codex, let native = nativeCodex(for: found) { tools.codex = native }
        done(tools)
    }
    let run = ToolRun(shell, ["-ilc", shellProbe], environment: ["PATH": "/usr/bin:/bin"]) { data, _ in finish(data) }
    if !run.start(deadline: 15) { finish(Data()) }
}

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
              let rl = (obj["payload"] as? [String: Any])?["rate_limits"] as? [String: Any],
              (rl["limit_id"] as? String ?? "codex") == "codex" else { continue }
        var out: [String: Any] = [:]
        for key in ["primary", "secondary"] {
            guard let w = rl[key] as? [String: Any], let p = w["used_percent"] as? NSNumber,
                  let minutes = (w["window_minutes"] as? NSNumber)?.doubleValue, let name = window(minutes) else { continue }
            let entry: [String: Any] = ["used_percentage": p, "resets_at": w["resets_at"] ?? NSNull()]
            if Limit(entry) != nil { out[name] = entry }
        }
        // The event time is the age of the reading: without it I cannot tell whether it is old
        guard !out.isEmpty, let seen = parseDate(obj["timestamp"] as? String) else { continue }
        out["updated"] = seen.timeIntervalSince1970
        return out
    }
    return nil
}

// A resumed old session can be the most recently modified file and still hold an older event: I compare event times
func latestCodex(in dir: String, after cutoff: Double) -> (file: String, json: [String: Any])? {
    guard let e = FileManager.default.enumerator(at: URL(fileURLWithPath: dir),
                                                 includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
    var files: [(Date, String)] = []
    for case let url as URL in e where url.pathExtension == "jsonl" {
        files.append(((try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast, url.path))
    }
    return files.sorted { $0.0 > $1.0 }.prefix(10)
        .filter { creationDate($0.1) >= cutoff }
        .compactMap { f in codexLimits(in: f.1).map { (file: f.1, json: $0) } }
        .max { ($0.json["updated"] as? Double ?? 0) < ($1.json["updated"] as? Double ?? 0) }
}

func replies(in data: Data) -> [Int: [String: Any]] {
    var out: [Int: [String: Any]] = [:]
    for line in data.split(separator: 0x0A) {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
              let id = (obj["id"] as? NSNumber)?.intValue else { continue }
        out[id] = obj
    }
    return out
}

func fetchCodexLive(_ tools: Tools, _ done: @escaping (Live) -> Void) {
    guard let exe = tools.codex else { done(.failed); return }
    let run = ToolRun(exe, ["app-server"], environment: tools.environment, interactive: true) { data, _ in
        let r = replies(in: data)
        done(r[1]?["error"] == nil ? parseLive(r) : .failed)
    }
    var r: [Int: [String: Any]] = [:], parsed = 0, sentRequests = false
    // Only the lines completed since the last call, so a chatty server costs no more than a quiet one
    run.onOutput = { run, buffer in
        let start = buffer.startIndex + parsed
        guard start < buffer.endIndex, let end = buffer[start...].lastIndex(of: 0x0A) else { return }
        r.merge(replies(in: buffer[start...end])) { $1 }
        parsed = end + 1 - buffer.startIndex
        if r[1]?["error"] != nil { run.closeInput(); return }
        // The protocol wants the initialize reply before anything else
        if r[1] != nil && !sentRequests {
            sentRequests = true
            run.write([#"{"jsonrpc":"2.0","method":"initialized"}"#,
                       #"{"jsonrpc":"2.0","id":2,"method":"account/read","params":{}}"#,
                       #"{"jsonrpc":"2.0","id":3,"method":"account/rateLimits/read"}"#].joined(separator: "\n") + "\n")
        }
        // app-server exits on its own once stdin closes
        if r[2] != nil && r[3] != nil { run.closeInput() }
    }
    guard run.start(deadline: 20) else { done(.failed); return }
    run.write(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"allowance","version":"1"}}}"# + "\n")
}

func parseLive(_ r: [Int: [String: Any]]) -> Live {
    guard let acc = r[2]?["result"] as? [String: Any], acc.keys.contains("account") else { return .failed }
    if acc["account"] is NSNull { return .noLimits(account: nil) }
    guard let a = acc["account"] as? [String: Any], let type = a["type"] as? String else { return .failed }
    // These sign-in methods have no plan limits; an unknown type is a format change, not a sign out
    if ["apiKey", "amazonBedrock", "gcp"].contains(type) { return .noLimits(account: nil) }
    guard type == "chatgpt" else { return .failed }
    let id = acc["userId"] as? String ?? a["email"] as? String
    // From here the account is known: whatever goes wrong with the limits, a switch still counts
    let unknown = id.map(Live.accountOnly) ?? .failed
    guard let res = r[3]?["result"] as? [String: Any] else { return unknown }
    let bucket = (res["rateLimitsByLimitId"] as? [String: Any])?["codex"] as? [String: Any]
        ?? (res["rateLimits"] as? [String: Any]).flatMap { ($0["limitId"] as? String ?? "codex") == "codex" ? $0 : nil }
    guard let rl = bucket else { return unknown }
    // "No limits" needs both windows present and explicitly empty; anything else I cannot read is a format change
    if rl["primary"] is NSNull && rl["secondary"] is NSNull { return .noLimits(account: id) }
    var out: [String: Any] = [:]
    for key in ["primary", "secondary"] {
        guard let w = rl[key] as? [String: Any] else { continue }
        guard let p = w["usedPercent"] as? NSNumber, let minutes = (w["windowDurationMins"] as? NSNumber)?.doubleValue,
              let name = window(minutes) else { return unknown }
        let entry: [String: Any] = ["used_percentage": p, "resets_at": w["resetsAt"] ?? NSNull()]
        guard Limit(entry) != nil else { return unknown }
        out[name] = entry
    }
    if out.isEmpty { return unknown }
    out["updated"] = now()
    return .limits(out, account: id)
}

// MARK: - Claude

// A missing key and a null one both mean no account
enum ConfigValue {
    case object([String: Any]), absent, unreadable
}

/*
 * ~/.claude.json grows with project history and can pass 10 MB, so I do not
 * build the whole tree: one pass tracks strings and nesting, finds the key at the
 * top level and parses only its value. A document that does not close is being
 * rewritten, so a key it lacks is unreadable rather than missing.
 */
func topLevelValue(_ key: String, in data: Data) -> ConfigValue {
    let needle = Array(key.utf8)
    return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> ConfigValue in
        let b = raw.bindMemory(to: UInt8.self), n = b.count
        func blank(_ c: UInt8) -> Bool { c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 }
        // From an opening quote to just past its closing quote, stepping over escapes
        func skipString(_ start: Int) -> Int {
            var j = start + 1
            while j < n {
                if b[j] == 0x5C { j += 2; continue }
                if b[j] == 0x22 { return j + 1 }
                j += 1
            }
            return n
        }
        var i = 0, depth = 0, sawRoot = false
        while i < n, blank(b[i]) { i += 1 }
        // Only an object can be the configuration; anything else is a file being written or replaced
        guard i < n, b[i] == 0x7B else { return .unreadable }
        while i < n {
            let c = b[i]
            if c == 0x22 {
                let end = skipString(i)
                if depth == 1, end - i - 2 == needle.count, (0..<needle.count).allSatisfy({ b[i + 1 + $0] == needle[$0] }) {
                    var j = end
                    while j < n, blank(b[j]) { j += 1 }
                    // Only a string followed by a colon is a key; the same text as a value is not
                    if j < n, b[j] == 0x3A {
                        j += 1
                        while j < n, blank(b[j]) { j += 1 }
                        // A null counts only once the document closes, so a half written file is no sign out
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
            if c == 0x7B || c == 0x5B { depth += 1; sawRoot = true } else if c == 0x7D || c == 0x5D { depth -= 1 }
            i += 1
        }
        return sawRoot && depth == 0 ? .absent : .unreadable
    }
}

// readable is false while Claude Code is rewriting the file: that must not look like a sign out
func claudeAccount() -> (readable: Bool, id: String?) {
    let fm = FileManager.default
    guard fm.fileExists(atPath: claudeConfig) else { return (true, nil) }
    guard let size = (try? fm.attributesOfItem(atPath: claudeConfig))?[.size] as? NSNumber, size.intValue <= 64_000_000,
          let data = fm.contents(atPath: claudeConfig) else { return (false, nil) }
    switch topLevelValue("oauthAccount", in: data) {
    // An account without the identifier I know is a format change, not a sign out
    case let .object(account): return (account["accountUuid"] is String, account["accountUuid"] as? String)
    case .absent: return (true, nil)
    case .unreadable: return (false, nil)
    }
}

func fetchClaudeLive(_ tools: Tools, _ done: @escaping (Live) -> Void) {
    let account = claudeAccount()
    guard account.readable else { done(.failed); return }
    guard let id = account.id else { done(.noLimits(account: nil)); return }
    guard claudeLiveAllowed(), let exe = tools.claude else { done(.accountOnly(id)); return }
    try? FileManager.default.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
    /*
     * --no-session-persistence keeps every request out of the --resume list.
     * --bare would be lighter but does not read the subscription login, and
     * --disable-slash-commands would turn off /usage itself.
     */
    let args = ["-p", "/usage", "--output-format", "json", "--no-session-persistence",
                "--strict-mcp-config", "--setting-sources", "project"]
    // CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC looks like a saving, but it stops /usage from fetching the limits
    let run = ToolRun(exe, args, environment: tools.environment, cwd: cacheDir) { data, status in
        done(claudeLive(from: data, status: status, account: id))
    }
    if !run.start(deadline: 30) { done(.accountOnly(id)) }
}

// Whatever goes wrong, the account read from the configuration is still news: a switch counts even without numbers
func claudeLive(from data: Data, status: Int32?, account: String) -> Live {
    let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    // /usage is a local command: if a reply, even a failed one, shows model turns, I stop asking for a week
    if let turns = (obj?["num_turns"] as? NSNumber)?.intValue, turns != 0 {
        try? FileManager.default.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
        if !FileManager.default.createFile(atPath: claudeLiveOff, contents: nil) { claudeLiveOffInMemory = Date() }
        return .accountOnly(account)
    }
    guard status == 0, let obj, obj["is_error"] as? Bool == false, let text = obj["result"] as? String,
          (obj["num_turns"] as? NSNumber)?.intValue == 0 else { return .accountOnly(account) }
    // Wording I do not recognize keeps the numbers I have; a lapsed plan shows up as its windows expire
    guard let limits = parseClaudeUsage(text) else { return .accountOnly(account) }
    return .limits(limits, account: account)
}

// Only when the switch could not be written to disk, so a full or locked disk cannot turn it into a retry every 2 minutes
var claudeLiveOffInMemory: Date?

// A fixed Claude Code gets the live check back at the cost of one try a week at most; a clock moved back ends the wait
func claudeLiveAllowed() -> Bool {
    if let set = claudeLiveOffInMemory, (0..<7 * 86400).contains(Date().timeIntervalSince(set)) { return false }
    guard let set = (try? FileManager.default.attributesOfItem(atPath: claudeLiveOff))?[.modificationDate] as? Date else { return true }
    if (0..<7 * 86400).contains(Date().timeIntervalSince(set)) { return false }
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

// "Dec 16 at 2pm" has no year: in late December a January reset falls in the next year
func parseReset(_ s: String, zone: String) -> Date? {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: zone) ?? .current
    f.amSymbol = "am"
    f.pmSymbol = "pm"
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = f.timeZone
    let current = Date(), year = cal.component(.year, from: current)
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

// MARK: - State

final class Store {
    var usage: [String: Usage] = [:]
    // Reports in a row for one account: any other outcome, or another account, starts over
    var noLimitStreak: [String: (account: String?, count: Int)] = [:]

    func path(_ key: String) -> String { cacheDir + "/\(key).json" }

    func load() {
        try? FileManager.default.createDirectory(atPath: claudeSessionsDir, withIntermediateDirectories: true)
        pruneSessions()
        reloadClaude()
        usage["codex"] = readJSON(path("codex")).map(Usage.init)
    }

    // A clock moved backwards can leave future dated readings: they count as stale, not as fresh
    func age(_ key: String) -> TimeInterval {
        guard let t = usage[key]?.updated else { return .infinity }
        let a = Date().timeIntervalSince(t)
        return a < -300 ? .infinity : a
    }

    func visibleServices() -> [String] { sources.map(\.key).filter { usage[$0]?.visible ?? false } }

    // A cutoff set while the clock ran ahead would reject every new session until the clock caught up
    func cutoff(_ key: String) -> Double { min(readJSON(path(key))?["accountSince"] as? Double ?? 0, now()) }

    /*
     * Claude readings come from my live file and from one snapshot per Claude Code
     * session. The newest observation wins, and a window it lacks comes from the
     * next newest reading that has it. An explicit "no limits" from the live check
     * wins outright, so a signed out service stays hidden. A configuration copied
     * with my status line inside writes here too, so a snapshot counts only when
     * the configuration its session runs with is exactly the followed one; without
     * that, when its transcript lives inside it; without either, written by an
     * earlier build, only for the default configuration. A reading dated in the
     * future, left by a clock that ran ahead, never outranks the present.
     */
    func reloadClaude() {
        let live = readJSON(path("claude"))
        // stat gives whole seconds, so a session started in the very second of a switch still counts
        let since = cutoff("claude").rounded(.down), latest = now() + 300
        let followed = canonical(claudeHome)
        var readings = live.map { [$0] } ?? []
        let files = (try? FileManager.default.contentsOfDirectory(atPath: claudeSessionsDir)) ?? []
        for file in files where file.hasSuffix(".json") {
            guard let j = readJSON(claudeSessionsDir + "/" + file), (j["started"] as? Double ?? 0) >= since else { continue }
            let belongs: Bool
            switch (j["config"] as? String, j["folder"] as? String) {
            case let (config?, _): belongs = config == followed
            case let (nil, folder?): belongs = (folder + "/").hasPrefix(followed + "/")
            case (nil, nil): belongs = homes.claude == nil
            }
            if belongs { readings.append(j) }
        }
        readings.removeAll { ($0["observed"] as? Double ?? 0) > latest }
        readings.sort { ($0["observed"] as? Double ?? 0) > ($1["observed"] as? Double ?? 0) }
        guard let newest = readings.first else { usage["claude"] = nil; return }
        if newest["empty"] as? Bool == true { usage["claude"] = Usage(newest); return }
        var merged: [String: Any] = ["updated": readings.compactMap { $0["updated"] as? Double }.max() ?? 0]
        for key in ["session", "weekly"] {
            if let w = readings.first(where: { Limit($0[key]) != nil })?[key] { merged[key] = w }
        }
        usage["claude"] = Usage(merged)
    }

    func pruneSessions() {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: claudeSessionsDir)) ?? []
        for file in files where file.hasSuffix(".json") {
            let p = claudeSessionsDir + "/" + file
            let observed = readJSON(p)?["observed"] as? Double ?? 0
            if observed < now() - 8 * 86400 || observed > now() + 86400 { try? FileManager.default.removeItem(atPath: p) }
        }
    }

    func apply(_ live: Live, to key: String) {
        let stored = readJSON(path(key))
        let storedAccount = stored?["account"] as? String
        // Only a known account replaced or signed out is a change, so the first run keeps its sessions
        let changed = { (account: String?) -> Bool in storedAccount != nil && storedAccount != account }
        let since = { (account: String?) -> Double in changed(account) ? now() : self.cutoff(key) }
        var streak = 0
        if case let .noLimits(account) = live, let last = noLimitStreak[key], last.account == account { streak = last.count }
        noLimitStreak[key] = nil
        switch live {
        case .failed:
            return
        case let .limits(data, account):
            var data = data
            if let account { data["account"] = account }
            data["accountSince"] = since(account)
            data["observed"] = now()
            save(data, as: key)
        case let .noLimits(account):
            // A provider can misreport once: I hide on the second report in a row, or at once when signed out or the account changed
            noLimitStreak[key] = (account, streak + 1)
            guard account == nil || changed(account) || streak + 1 >= 2 else { return }
            var empty: [String: Any] = ["updated": now(), "observed": now(), "empty": true, "accountSince": since(account)]
            if let account { empty["account"] = account }
            save(empty, as: key)
        case let .accountOnly(account):
            guard account != storedAccount else { return }
            // A switch drops the old numbers until the new account's arrive; a first account is only remembered
            if changed(account) {
                save(["updated": now(), "observed": now(), "empty": true, "account": account, "accountSince": since(account)], as: key)
            } else {
                var data = stored ?? [:]
                data["account"] = account
                save(data, as: key)
            }
        }
    }

    func storeCodex(_ json: [String: Any], from file: String) {
        let stored = readJSON(path("codex")) ?? [:]
        guard creationDate(file) >= cutoff("codex") else { return }
        let old = stored["updated"] as? Double ?? 0, seen = json["updated"] as? Double ?? 0
        let hiddenSince = stored["empty"] as? Bool == true ? stored["observed"] as? Double ?? 0 : 0
        guard seen > old || old > now() + 300, seen > hiddenSince else { return }
        var json = json
        for k in ["account", "accountSince"] { if let v = stored[k] { json[k] = v } }
        json["observed"] = seen
        save(json, as: "codex")
    }

    func save(_ json: [String: Any], as key: String) {
        try? FileManager.default.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: json) {
            try? data.write(to: URL(fileURLWithPath: path(key)), options: .atomic)
        }
        if key == "claude" { reloadClaude() } else { usage[key] = Usage(json) }
    }
}

// MARK: - Language

// Terms come from Localizations/<lang>.lproj, matched by macOS to the Mac's language; English is the fallback
func L(_ key: String) -> String { Bundle.main.localizedString(forKey: key, value: key, table: nil) }
let uiLocale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")

func duration(_ seconds: TimeInterval, locale: Locale = uiLocale) -> String {
    var cal = Calendar(identifier: .gregorian)
    cal.locale = locale
    let f = DateComponentsFormatter()
    f.calendar = cal
    f.unitsStyle = .abbreviated
    f.allowedUnits = [.day, .hour, .minute]
    f.maximumUnitCount = 2
    return f.string(from: max(60, seconds)) ?? ""
}

// Claude and ChatGPT both say how long until a reset, not at what time: I do the same
func resetPhrase(until date: Date, from start: Date = Date(), locale: Locale = uiLocale) -> String {
    String(format: L("resets in %@"), duration(date.timeIntervalSince(start), locale: locale))
}

// MARK: - States

/*
 * A percentage in the menu bar must be one the user can trust. A reading stays
 * while it is fresh, or while nothing says it went stale: it turns to dashes only
 * when it is over five minutes old and a check has failed or could not run for
 * lack of network, so a hiccup never flips it. The last values and their age stay
 * in the menu.
 */
func isCurrent(age: TimeInterval, offline: Bool, failed: Bool) -> Bool { age <= 300 || !(offline || failed) }

// What the rings say when no service has numbers to show
enum Neutral { case checking, offline, noData }

// MARK: - Drawing

func rounded(_ l: Limit?) -> Int? { l.map { Int(min($0.used, 999).rounded()) } }
func pct(_ l: Limit?) -> String { rounded(l).map { "\($0)%" } ?? "–" }

/*
 * A bar in its last tenth takes the color of its service in the app icon, so the
 * menu bar speaks the language of the icon and tells at a glance which service is
 * close to its limit: a calm cue rather than an alarm. The digits stay black or
 * white, readable on any bar. The threshold reads the rounded number, so the cue
 * always matches the digits.
 */
func fillColor(_ l: Limit?, service color: NSColor) -> NSColor { (rounded(l) ?? 0) >= 90 ? color : .labelColor }

// The empty part reads like the body of the battery: a white veil needs more weight on a dark bar than a black one on a light bar
let trackColor = NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .white.withAlphaComponent(0.45) : .black.withAlphaComponent(0.25)
}
func str(_ s: String, _ f: NSFont, _ c: NSColor = .labelColor) -> NSAttributedString {
    NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: c])
}

// The official Claude icon has a transparent margin: without trimming it looks smaller than the Codex one
func trimmed(_ img: NSImage) -> NSImage {
    guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return img }
    let w = cg.width, h = cg.height
    var px = [UInt8](repeating: 0, count: w * h * 4)
    guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return img }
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

// Strictly proportional, so 16% never looks like 20%; a hair of 1.5 points keeps any usage above zero visible
func fillWidth(_ used: Double, track: CGFloat) -> CGFloat {
    used <= 0 ? 0 : max(1.5, track * CGFloat(min(used, 100)) / 100)
}

// What the item shows for one service; a reading that is not current gets dashes instead of bars
struct Shown {
    let icon: NSImage?, symbol: String, usage: Usage
    var current = true
    var color: NSColor = .labelColor
}

// Colors resolve on every draw, so the item follows a light or dark menu bar on its own
func barImage(_ list: [Shown]) -> NSImage {
    let H: CGFloat = 22, iconSize: CGFloat = 15, barW: CGFloat = 16, gap: CGFloat = 9
    let font = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .medium)
    let lineH = str("0", font).size().height
    // An empty bar already means 0%: a value I cannot vouch for has no bar at all, only a short dash in its place
    let dashW: CGFloat = 7
    let colW = list.map { s in
        s.current ? iconSize + 3 + barW + 3 + [s.usage.session, s.usage.weekly].map { str(pct($0), font).size().width }.max()!
                  : iconSize + 3 + dashW
    }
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
                guard s.current else {
                    NSColor.secondaryLabelColor.setFill()
                    NSBezierPath(roundedRect: NSRect(x: x0 + iconSize + 3, y: y + lineH / 2 - 0.6, width: dashW, height: 1.2),
                                 xRadius: 0.6, yRadius: 0.6).fill()
                    continue
                }
                let track = NSRect(x: x0 + iconSize + 3, y: y + (lineH - 4) / 2, width: barW, height: 4)
                trackColor.setFill()
                NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
                if let used = l?.used, used > 0 {
                    var fill = track
                    fill.size.width = fillWidth(used, track: barW)
                    let radius = min(2, fill.width / 2)
                    fillColor(l, service: s.color).setFill()
                    NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius).fill()
                }
                let t = str(pct(l), font)
                t.draw(at: NSPoint(x: x0 + colW[i] - t.size().width, y: y))
            }
            x0 += colW[i] + gap
        }
        return true
    }
}

// The app icon in miniature, shown while there is nothing to report
func ringsImage() -> NSImage {
    let img = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { r in
        for inset in [1.5, 5.0] as [CGFloat] {
            let p = NSBezierPath(ovalIn: r.insetBy(dx: inset, dy: inset))
            p.lineWidth = 2
            NSColor.black.setStroke()
            p.stroke()
        }
        return true
    }
    img.isTemplate = true
    return img
}

// MARK: - Installation

// Claude Code runs the status line through a shell: the path is quoted so spaces cannot break it
func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }

// One quoted word only: '/bin/sh' '/path' is two words, and a command of someone else's
func unquoted(_ s: String) -> String {
    guard s.count >= 2, s.hasPrefix("'"), s.hasSuffix("'") else { return s }
    let inner = String(s.dropFirst().dropLast())
    guard !inner.replacingOccurrences(of: #"'\''"#, with: "").contains("'") else { return s }
    return inner.replacingOccurrences(of: #"'\''"#, with: "'")
}

// Ownership is a command made only of the bundled script's path, in any copy of the app ("Allowance 2.app" too):
// a wrapper or anything around it belongs to someone else
func isOurScript(_ command: String) -> Bool {
    let path = unquoted(command)
    guard path.hasPrefix("/"), command.hasPrefix("'") || !path.contains(" ") else { return false }
    return path.range(of: #"/Allowance[^/]*\.app/Contents/Resources/statusline\.sh$"#, options: .regularExpression) != nil
}

func jsonString(_ s: String) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: [s], options: .withoutEscapingSlashes)) ?? Data()
    return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
}

// A settings file kept as a symlink, as dotfile managers do, stays one: I work on the file it points to.
// A link that points nowhere counts as a file I cannot read
func settingsTarget(_ path: String) -> String? {
    guard (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil else { return path }
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
}

// A missing file means empty settings; a file I cannot read must never be replaced
func settingsText(_ path: String = claudeSettings) -> (text: String, json: [String: Any])? {
    guard let target = settingsTarget(path) else { return nil }
    var text = "{}\n"
    if FileManager.default.fileExists(atPath: target) {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: target))?[.size] as? NSNumber,
              size.intValue <= maxFileSize, let data = FileManager.default.contents(atPath: target),
              let t = String(data: data, encoding: .utf8) else { return nil }
        text = t
    }
    guard let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return nil }
    return (text, json)
}

// I edit the text instead of reserializing, and write only if nobody changed the file meanwhile
@discardableResult
func writeSettings(_ text: String, replacing original: String, in path: String = claudeSettings) -> Bool {
    guard (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil, let target = settingsTarget(path) else { return false }
    // A file that appeared meanwhile and cannot be read is not the empty settings I started from
    let fm = FileManager.default
    let current = fm.fileExists(atPath: target) ? fm.contents(atPath: target).map { String(decoding: $0, as: UTF8.self) } : "{}\n"
    guard current == original else { return false }
    return (try? text.write(toFile: target, atomically: true, encoding: .utf8)) != nil
}

// Every settings file that held my status line, and the file a symlink pointed to: a removal by the user is respected
// there, and the uninstall finds them all
func linkedSettings() -> [String] { prefs.stringArray(forKey: "statusLineSettings") ?? [] }

func rememberLinked(_ path: String) {
    var list = linkedSettings()
    for file in [path, settingsTarget(path)].compactMap({ $0 }) where !list.contains(file) { list.append(file) }
    prefs.set(list, forKey: "statusLineSettings")
}

// The text minus nothing but the edit I meant: anything else changed, as by a hook holding the same text, is refused
func onlyChange(_ text: String, expected: [String: Any]) -> Bool {
    guard let parsed = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return false }
    return NSDictionary(dictionary: parsed).isEqual(to: expected)
}

func linkStatusLine(_ script: String) {
    let path = claudeSettings
    guard FileManager.default.fileExists(atPath: claudeHome), let settings = settingsText(path) else { return }
    let command = shellQuote(script)
    var expected = settings.json, text: String?
    if let existing = settings.json["statusLine"] {
        // Someone else's status line, or one in a shape I do not know, is left alone
        guard var line = existing as? [String: Any], let current = line["command"] as? String, isOurScript(current) else { return }
        rememberLinked(path)
        guard current != command else { return }
        line["command"] = command
        expected["statusLine"] = line
        // The file may spell slashes escaped: I try both spellings and keep the one that changes my entry alone
        for old in [jsonString(current), jsonString(current).replacingOccurrences(of: "/", with: #"\/"#)]
        where settings.text.components(separatedBy: old).count == 2 {
            let new = settings.text.replacingOccurrences(of: old, with: jsonString(command))
            if onlyChange(new, expected: expected) { text = new; break }
        }
    } else {
        // The user removed it after I added it here: that choice wins
        guard !linkedSettings().contains(path), let end = settings.text.lastIndex(of: "}") else { return }
        let body = String(settings.text[..<end]).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        let entry = "\n  \"statusLine\": {\n    \"type\": \"command\",\n    \"command\": \(jsonString(command))\n  }\n"
        expected["statusLine"] = ["type": "command", "command": command]
        let new = body + (body.hasSuffix("{") ? "" : ",") + entry + settings.text[end...]
        if onlyChange(new, expected: expected) { text = new }
    }
    if let text, writeSettings(text, replacing: settings.text, in: path) { rememberLinked(path) }
}

enum Unlink {
    case clean, blocked
    case edit(target: String, original: String, new: String)
}

// What removing my entry from one file would write; blocked when it cannot be done safely
func unlinkPlan(_ path: String) -> Unlink {
    guard FileManager.default.fileExists(atPath: path) else { return .clean }
    guard let target = settingsTarget(path), let (text, json) = settingsText(path) else { return .blocked }
    guard let current = (json["statusLine"] as? [String: Any])?["command"] as? String, isOurScript(current) else { return .clean }
    var expected = json
    expected["statusLine"] = nil
    for pattern in [#",\s*"statusLine"\s*:\s*\{[^{}]*\}"#, #""statusLine"\s*:\s*\{[^{}]*\}\s*,?"#] {
        let new = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        if new != text, onlyChange(new, expected: expected) { return .edit(target: target, original: text, new: new) }
    }
    return .blocked
}

/*
 * Every edit is prepared before the first is written, and a write that fails
 * puts back the ones already made, so the settings never end half cleaned and
 * "nothing was removed" stays true.
 */
func unlink(_ files: [String]) -> Bool {
    var edits: [(target: String, original: String, new: String)] = []
    for file in files {
        switch unlinkPlan(file) {
        case .blocked: return false
        case .clean: continue
        case let .edit(target, original, new):
            if !edits.contains(where: { $0.target == target }) { edits.append((target, original, new)) }
        }
    }
    for (i, edit) in edits.enumerated() {
        guard writeSettings(edit.new, replacing: edit.original, in: edit.target) else {
            for done in edits[..<i].reversed() { writeSettings(done.original, replacing: done.new, in: done.target) }
            return false
        }
    }
    return true
}

// True when no status line of mine is left in the settings
@discardableResult
func unlinkStatusLine(_ path: String = claudeSettings) -> Bool { unlink([path]) }

// The files I linked, plus the followed and the default ones
@discardableResult
func unlinkEverywhere() -> Bool {
    var files = linkedSettings()
    for path in [claudeSettings, home + "/.claude/settings.json"] where !files.contains(path) { files.append(path) }
    return unlink(files)
}

// Shared by the menu and by `Allowance --uninstall`; false when the status line could not be removed, so the app stays
func uninstallEverything() -> Bool {
    guard unlinkEverywhere() else { return false }
    try? SMAppService.mainApp.unregister()
    if NSDictionary(contentsOfFile: legacyLaunchAgent)?["Label"] as? String == "local.allowance" {
        try? FileManager.default.removeItem(atPath: legacyLaunchAgent)
    }
    try? FileManager.default.removeItem(atPath: cacheDir)
    prefs.removePersistentDomain(forName: "local.allowance")
    return true
}

// MARK: - App

let reopenNotification = Notification.Name("local.allowance.reopen")

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let store = Store()
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let work = DispatchQueue(label: "local.allowance.work", qos: .utility)
    var tools: Tools?
    var resolving = false
    var nextResolve = Date.distantFuture
    var icons: [String: NSImage] = [:]
    var stream: FSEventStreamRef?
    var following: Homes?
    // Bumped when the followed folders change: a reading begun before is dropped on arrival
    var generation = 0
    var resetTimer: Timer?
    var lastDrawn = ""
    var fetching: Set<String> = []
    var lastAutoRefresh = Date.distantPast
    var lastLive: [String: Date] = [:]
    var screensAsleep = false
    var neutralUntil = Date.distantPast
    var hiding = false
    let network = NWPathMonitor()
    var offline = false
    // Services whose last live check brought no numbers: once their reading is old, it turns to dashes
    var failed: Set<String> = []
    // Every start shows the rings while the first answers arrive, for 30 seconds at most
    var checking: Set<String> = ["claude", "codex"]
    let checkingUntil = Date().addingTimeInterval(30)
    var menuOpen = false
    var menuTimer: Timer?
    var menuComposition = ""
    var rows: [String: (session: NSTextField, weekly: NSTextField)] = [:]
    var notes: [String: NSTextField] = [:]
    // Measured inside the menu on macOS 27: where the text of "Quit Allowance" starts
    let rowInset: CGFloat = 14

    func applicationDidFinishLaunching(_ note: Notification) {
        // Started at login and then double clicked: the running copy shows itself and this one leaves
        if NSRunningApplication.runningApplications(withBundleIdentifier: "local.allowance").contains(where: { $0 != .current }) {
            DistributedNotificationCenter.default().postNotificationName(reopenNotification, object: nil, deliverImmediately: true)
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
        setupLoginItem()
        for s in sources {
            if let url = Bundle.main.url(forResource: s.key, withExtension: "png"), let img = NSImage(contentsOf: url) {
                icons[s.key] = trimmed(img)
            }
        }
        item.autosaveName = "allowance"
        item.button?.imagePosition = .imageOnly
        item.button?.setAccessibilityLabel("Allowance")
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        item.isVisible = false

        store.load()
        if let saved = savedHomes() {
            follow(saved)
            linkBundledStatusLine()
        }
        render()
        resolve { self.refreshAll() }
        network.pathUpdateHandler = { path in
            let up = path.status == .satisfied
            DispatchQueue.main.async { MainActor.assumeIsolated { self.networkChanged(up) } }
        }
        network.start(queue: work)

        let live = Timer(timeInterval: 120, target: self, selector: #selector(liveTick), userInfo: nil, repeats: true)
        live.tolerance = 20
        RunLoop.main.add(live, forMode: .common)
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(woke), name: NSWorkspace.didWakeNotification, object: nil)
        nc.addObserver(self, selector: #selector(screensSlept), name: NSWorkspace.screensDidSleepNotification, object: nil)
        nc.addObserver(self, selector: #selector(screensWoke), name: NSWorkspace.screensDidWakeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(clockChanged), name: .NSSystemClockDidChange, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(reopened), name: reopenNotification, object: nil)
    }

    // Registered once; afterwards the switch in System Settings > Login Items belongs to the user
    func setupLoginItem() {
        if !prefs.bool(forKey: "loginItemRegistered"),
           (try? SMAppService.mainApp.register()) != nil || SMAppService.mainApp.status == .enabled {
            prefs.set(true, forKey: "loginItemRegistered")
        }
        // The agent of earlier builds goes only once the new login item is in place
        if prefs.bool(forKey: "loginItemRegistered"),
           NSDictionary(contentsOfFile: legacyLaunchAgent)?["Label"] as? String == "local.allowance" {
            try? FileManager.default.removeItem(atPath: legacyLaunchAgent)
        }
    }

    // A double click on the running app in Finder arrives here rather than as a second launch
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        reopened()
        return false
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
        guard uninstallEverything() else {
            message(L("Uninstall failed"), L("The Claude Code settings could not be updated, so nothing was removed."))
            return
        }
        NSWorkspace.shared.recycle([Bundle.main.bundleURL]) { _, error in
            DispatchQueue.main.async {
                // The Trash can refuse, on a locked volume say: the app is shown in Finder to drag it there by hand
                if error != nil { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                NSApp.terminate(nil)
            }
        }
    }

    // MARK: Updates

    // Asked again every 6 hours, so a change in the shell profile arrives without a restart; an incomplete answer in 15 minutes
    func resolve(_ then: @escaping () -> Void = {}) {
        guard !resolving else { return }
        resolving = true
        resolveTools { found in
            MainActor.assumeIsolated {
                self.resolving = false
                var tools = found
                if tools.answered { saveHomes(tools.homes) } else { tools.homes = savedHomes() ?? Homes() }
                self.nextResolve = Date().addingTimeInterval(tools.answered ? 6 * 3600 : 900)
                self.tools = tools
                self.follow(tools.homes)
                if tools.answered { self.linkBundledStatusLine() }
                then()
            }
        }
    }

    // Where Claude Code and Codex live; a change moves everything with them
    func follow(_ new: Homes) {
        guard following != new else { return }
        following = new
        homes = new
        generation += 1
        fetching.removeAll()
        watch()
        store.reloadClaude()
        rescanCodex()
        render()
    }

    // Only for folders known from a complete answer of the shell, never for a guess
    func linkBundledStatusLine() {
        if let script = Bundle.main.path(forResource: "statusline", ofType: "sh") { linkStatusLine(script) }
    }

    @objc func screensSlept() { screensAsleep = true }
    @objc func screensWoke() { screensAsleep = false; refreshIfEligible() }
    @objc func woke() { refreshIfEligible() }

    @objc func clockChanged() {
        store.load()
        render()
        refreshIfEligible()
    }

    @objc func reopened() {
        if store.visibleServices().isEmpty { neutralUntil = Date().addingTimeInterval(60) }
        render()
        item.button?.performClick(nil)
    }

    // macOS says when the network goes and when it comes back: nothing to poll, and a check the moment it returns
    func networkChanged(_ up: Bool) {
        guard offline == up else { return }
        offline = !up
        if up {
            if eligible() { refreshAll() }
        } else {
            for key in checking { checked(key) }
        }
        render()
    }

    // The start is over once every service has answered; with nothing to show, the rings explain why for a minute
    func checked(_ key: String) {
        guard checking.remove(key) != nil, checking.isEmpty, store.visibleServices().isEmpty else { return }
        neutralUntil = Date().addingTimeInterval(60)
    }

    var isChecking: Bool { !checking.isEmpty && !offline && Date() < checkingUntil }
    var neutralKind: Neutral { offline ? .offline : isChecking ? .checking : .noData }

    func current(_ key: String) -> Bool { isCurrent(age: store.age(key), offline: offline, failed: failed.contains(key)) }

    // How old the last numbers are, for the menu and VoiceOver
    func staleness(_ key: String) -> String {
        String(format: L("Not updated for %@"), duration(Date().timeIntervalSince(store.usage[key]?.updated ?? Date())))
    }

    // With the screen off or the Mac idle nobody looks at the bar
    func eligible() -> Bool {
        !screensAsleep && CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) < 600
    }

    func refreshIfEligible() {
        guard eligible(), Date().timeIntervalSince(lastAutoRefresh) > 30 else { return }
        lastAutoRefresh = Date()
        refreshAll()
    }

    // While you use a service the reading already arrives for free
    @objc func liveTick() {
        guard eligible() else { return }
        if Date() >= nextResolve { resolve() }
        // Fresh readings from files skip the live check, but an account switch must still be noticed within 10 minutes
        for key in ["codex", "claude"] where store.age(key) >= 100 || Date().timeIntervalSince(lastLive[key] ?? .distantPast) >= 600 {
            refresh(key)
        }
    }

    @objc func refreshAll() {
        refresh("codex")
        refresh("claude")
    }

    func refresh(_ key: String) {
        guard let tools, !offline, !fetching.contains(key) else { return }
        // A tool that moved since I found it: I look for it again instead of failing forever
        if let exe = key == "codex" ? tools.codex : tools.claude, !FileManager.default.isExecutableFile(atPath: exe) {
            resolve()
            return
        }
        lastLive[key] = Date()
        fetching.insert(key)
        let fetch = key == "codex" ? fetchCodexLive : fetchClaudeLive, current = generation
        fetch(tools) { live in
            MainActor.assumeIsolated {
                guard self.generation == current else { return }
                self.fetching.remove(key)
                switch live {
                case .limits, .noLimits: self.failed.remove(key)
                case .accountOnly, .failed: self.failed.insert(key)
                }
                self.store.apply(live, to: key)
                self.checked(key)
                self.render()
            }
        }
    }

    func rescanCodex() {
        let dir = codexDir, since = store.cutoff("codex"), current = generation
        work.async {
            let found = latestCodex(in: dir, after: since)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.generation == current else { return }
                    if let found { self.store.storeCodex(found.json, from: found.file) }
                    self.render()
                }
            }
        }
    }

    func watch() {
        if let old = stream {
            FSEventStreamStop(old)
            FSEventStreamInvalidate(old)
            FSEventStreamRelease(old)
            stream = nil
        }
        try? FileManager.default.createDirectory(atPath: claudeSessionsDir, withIntermediateDirectories: true)
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            let me = Unmanaged<AppDelegate>.fromOpaque(info!).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            let lost = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged)
            let rescan = (0..<count).contains { flags[$0] & lost != 0 }
            MainActor.assumeIsolated { me.changed(list, rescan: rescan) }
        }
        // WatchRoot reports a watched folder moved or replaced, which the rescan below relies on
        let flags = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagIgnoreSelf
            | kFSEventStreamCreateFlagWatchRoot
        guard let s = FSEventStreamCreate(nil, callback, &ctx, [cacheDir, codexDir] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 5,
                                          FSEventStreamCreateFlags(flags)) else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        guard FSEventStreamStart(s) else { FSEventStreamInvalidate(s); FSEventStreamRelease(s); return }
        stream = s
    }

    func changed(_ paths: [String], rescan: Bool) {
        // Events were dropped or a folder was replaced: I read everything again
        if rescan {
            store.load()
            rescanCodex()
        } else if paths.contains(where: { $0.hasPrefix(claudeSessionsDir) || $0.hasSuffix("/claude.json") }) {
            store.reloadClaude()
        }
        // Of the two folders I watch, only the Codex one holds .jsonl files, wherever CODEX_HOME puts it
        let logs = Set(paths.filter { $0.hasSuffix(".jsonl") }), current = generation
        if !logs.isEmpty {
            work.async {
                let found = logs.compactMap { file in codexLimits(in: file).map { (file, $0) } }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard self.generation == current else { return }
                        for (file, json) in found { self.store.storeCodex(json, from: file) }
                        self.render()
                    }
                }
            }
        }
        render()
    }

    // MARK: Menu bar item

    @objc func render() {
        if !checking.isEmpty && Date() >= checkingUntil {
            checking.removeAll()
            if store.visibleServices().isEmpty { neutralUntil = Date().addingTimeInterval(60) }
        }
        let shown = sources.compactMap { s in
            store.usage[s.key].flatMap {
                $0.visible ? Shown(icon: icons[s.key], symbol: s.symbol, usage: $0, current: current(s.key), color: s.color) : nil
            }
        }
        let neutral = shown.isEmpty && (isChecking || neutralUntil > Date())
        // The status line rewrites its files often: I redraw only when what you see changes
        // A bar going from empty to a hair changes the picture even when the digits still read 0%
        let signature = neutral ? "neutral" : shown.map { s in
            s.symbol + (s.current ? [s.usage.session, s.usage.weekly].map { pct($0) + (($0?.used ?? 0) > 0 ? "+" : "") }.joined() : "-")
        }.joined()
        if signature != lastDrawn {
            lastDrawn = signature
            if neutral { show(ringsImage()) } else if shown.isEmpty { hide() } else { show(barImage(shown)) }
        }
        item.button?.setAccessibilityValue(neutral ? spoken(neutralKind) : shown.map(spoken).joined(separator: ". "))
        // A single wake-up: the next reset, the end of the start or of the neutral item, or a reading turning stale
        resetTimer?.invalidate()
        resetTimer = nil
        var next = store.usage.values.flatMap(\.limits).compactMap(\.resets).filter { $0 > Date() }
        if neutralUntil > Date() { next.append(neutralUntil) }
        if isChecking { next.append(checkingUntil) }
        for key in sources.map(\.key) where offline || failed.contains(key) {
            if let stale = store.usage[key]?.updated?.addingTimeInterval(300), stale > Date() { next.append(stale) }
        }
        if let soonest = next.min() {
            let t = Timer(fireAt: soonest.addingTimeInterval(1), interval: 0, target: self,
                          selector: #selector(render), userInfo: nil, repeats: false)
            t.tolerance = 30
            RunLoop.main.add(t, forMode: .common)
            resetTimer = t
        }
        updateOpenMenu()
    }

    // A dissolve, the transition Apple keeps even with Reduce Motion: the item fades in, fades out and changes picture softly
    func show(_ image: NSImage) {
        guard let button = item.button else { return }
        hiding = false
        button.wantsLayer = true
        if item.isVisible {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.25
            button.layer?.add(fade, forKey: "fade")
            button.image = image
            NSAnimationContext.runAnimationGroup { $0.duration = 0.25; button.animator().alphaValue = 1 }
        } else {
            button.image = image
            button.alphaValue = 0
            item.isVisible = true
            NSAnimationContext.runAnimationGroup { $0.duration = 0.3; button.animator().alphaValue = 1 }
        }
    }

    func hide() {
        guard item.isVisible, !hiding, let button = item.button else { return }
        hiding = true
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; button.animator().alphaValue = 0 }) {
            MainActor.assumeIsolated {
                guard self.hiding else { return }
                self.hiding = false
                self.item.isVisible = false
                button.alphaValue = 1
            }
        }
    }

    func spoken(_ neutral: Neutral) -> String {
        switch neutral {
        case .checking: return L("Checking usage limits…")
        case .offline: return L("No Internet connection")
        case .noData: return L("No usage data")
        }
    }

    func spoken(_ s: Shown) -> String {
        guard let source = sources.first(where: { $0.symbol == s.symbol }) else { return "" }
        guard s.current else { return "\(source.name): \(L("Not available")), \(staleness(source.key))" }
        return "\(source.name): \(L("5-hour limit")) \(pct(s.usage.session)), \(L("Weekly")) \(pct(s.usage.weekly))"
    }

    // MARK: Menu

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        if store.age("codex") > 15 { refresh("codex") }
        if store.age("claude") > 15 { refresh("claude") }
        // While the menu stays open, ages and reset times move with the clock
        let t = Timer(timeInterval: 60, repeats: true) { _ in MainActor.assumeIsolated { self.updateOpenMenu() } }
        RunLoop.main.add(t, forMode: .common)
        menuTimer = t
    }

    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
        menuTimer?.invalidate()
        menuTimer = nil
    }

    var rowFont: NSFont { .monospacedDigitSystemFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .regular) }

    // The shape of the menu: an open menu cannot be rebuilt, so when this changes the rows wait for the next opening
    func composition() -> String {
        let keys = store.visibleServices()
        guard !keys.isEmpty else { return "\(neutralKind)" }
        return keys.map { $0 + (current($0) ? "" : "-") }.joined(separator: ",") + (offline ? " offline" : "")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        rows = [:]
        notes = [:]
        menuComposition = composition()
        func header(_ text: String) {
            menu.addItem(textRow(str(text, .systemFont(ofSize: 11, weight: .semibold), .secondaryLabelColor), top: 5, bottom: 3).item)
        }
        func note(_ text: String) -> NSTextField {
            let row = textRow(str(text, .systemFont(ofSize: 11), .secondaryLabelColor), top: 1, bottom: 3)
            menu.addItem(row.item)
            return row.label
        }
        let keys = store.visibleServices()
        if keys.isEmpty {
            header(spoken(neutralKind))
            switch neutralKind {
            case .checking: break
            case .offline: menu.addItem(textRow(str(L("Limits will appear when the connection is back."), rowFont)).item)
            case .noData:
                menu.addItem(textRow(str(L("Open Claude Code or Codex with a plan to see the limits here."), rowFont)).item)
                menu.addItem(textRow(str(L("This item hides in a minute."), rowFont)).item)
            }
        }
        // Offline, the cause comes first and a reminder last: other devices may have used the same quota meanwhile
        let offlineNote = offline && keys.contains { !current($0) }
        if offlineNote {
            header(L("No Internet connection"))
            menu.addItem(.separator())
        }
        for (i, key) in keys.enumerated() {
            guard let s = sources.first(where: { $0.key == key }), let u = store.usage[key] else { continue }
            if i > 0 { menu.addItem(.separator()) }
            header(s.name)
            if !current(key) { notes[key] = note(staleness(key)) }
            let session = textRow(info("5-hour limit", u.session)), weekly = textRow(info("Weekly", u.weekly))
            menu.addItem(session.item)
            menu.addItem(weekly.item)
            rows[key] = (session.label, weekly.label)
        }
        if offlineNote {
            menu.addItem(.separator())
            _ = note(L("Usage on other devices may be higher."))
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
        guard menuOpen, composition() == menuComposition else { return }
        for (key, r) in rows {
            guard let u = store.usage[key] else { continue }
            r.session.attributedStringValue = info("5-hour limit", u.session)
            r.weekly.attributedStringValue = info("Weekly", u.weekly)
        }
        for (key, label) in notes { label.attributedStringValue = str(staleness(key), .systemFont(ofSize: 11), .secondaryLabelColor) }
    }

    func info(_ label: String, _ l: Limit?) -> NSAttributedString {
        var text = "\(L(label)): \(pct(l))"
        if let r = l?.resets, r > Date() { text += " (\(resetPhrase(until: r)))" }
        return str(text, rowFont)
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
