/* DESIGN ------------------------------------------------------------------
 * Finding claude and codex the way a new terminal would: the login shell answers
 * once, with a deadline, and the usual folders fill the gaps. An answer cut short
 * never moves Allowance to other folders: the last complete one is kept.
 * ------------------------------------------------------------------------- */

import Foundation

struct Tools {
    var path = "/usr/bin:/bin:/usr/sbin:/sbin"
    var claude: String?
    var codex: String?
    var homes = Homes()
    var answered = false

    // Unset folders are removed rather than inherited, so the tools see exactly what a new terminal gives them
    var environment: [String: String?] { ["PATH": path, "CLAUDE_CONFIG_DIR": homes.claude, "CODEX_HOME": homes.codex] }
}

#if arch(arm64)
let codexPlatform = "darwin-arm64/vendor/aarch64-apple-darwin"
#else
let codexPlatform = "darwin-x64/vendor/x86_64-apple-darwin"
#endif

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
