/* DESIGN ------------------------------------------------------------------
 * This file finds `claude` and `codex` the way a new terminal would. I chose to
 * ask the login shell for them (the shell started as in a new terminal, which
 * reads the user's profile), which answers every search in a single run and
 * within a time limit, and to fill the gaps with the usual folders that nobody
 * but the user, macOS or an administrator can change. An interrupted answer
 * never moves Allowance to other folders, because the last complete one stays
 * valid.
 * ------------------------------------------------------------------------- */

import Foundation

struct Tools {
    var path = "/usr/bin:/bin:/usr/sbin:/sbin"
    var claude: String?
    var codex: String?
    var homes = Homes()
    var answered = false

    // Folders that aren't set are removed instead of inherited, so the tools see exactly what a new terminal would give them
    var environment: [String: String?] { ["PATH": path, "CLAUDE_CONFIG_DIR": homes.claude, "CODEX_HOME": homes.codex] }
}

#if arch(arm64)
let codexPlatform = "darwin-arm64/vendor/aarch64-apple-darwin"
#else
let codexPlatform = "darwin-x64/vendor/x86_64-apple-darwin"
#endif

// `command -v` usually answers with the path of the tool, but for an alias it prints the definition of the alias.
// Either way only the path of an executable is accepted, with nothing else around it.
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

// The folder set inside the alias itself, which the shell doesn't export, so the probe can't tell which configuration is in use
func setsOwnHome<S: StringProtocol>(_ answer: S, _ variable: String) -> Bool {
    let value = answer.trimmingCharacters(in: .whitespaces)
    guard value.hasPrefix("alias "), let eq = value.firstIndex(of: "=") else { return false }
    return value[value.index(after: eq)...].split(whereSeparator: { $0.isWhitespace || $0 == ";" }).contains {
        $0.drop { $0 == "'" || $0 == "\"" }.hasPrefix(variable + "=")
    }
}

// The npm package starts Node only to launch the native binary inside it, and calling that binary directly "costs" half as much
func nativeCodex(for wrapper: String) -> String? {
    let real = canonical(wrapper)
    guard real.hasSuffix("/@openai/codex/bin/codex.js") else { return nil }
    let package = URL(fileURLWithPath: real).deletingLastPathComponent().deletingLastPathComponent().path
    let native = package + "/node_modules/@openai/codex-\(codexPlatform)/bin/codex"
    return FileManager.default.isExecutableFile(atPath: native) ? native : nil
}

// One "@name=value" line per answer, and the last one wins; anything the shell prints at startup is ignored
func toolsFromShell(_ output: String, status: Int32? = 0, folders: [String] = ownToolFolders()) -> Tools {
    let names: Set<Substring> = ["@path", "@claude", "@codex", "@claudehome", "@codexhome"]
    var answers: [Substring: Substring] = [:]
    var ended = false
    for line in output.split(separator: "\n") {
        if line == "@end=" { ended = true; continue }
        guard let eq = line.firstIndex(of: "="), names.contains(line[..<eq]) else { continue }
        answers[line[..<eq]] = line[line.index(after: eq)...]
        ended = false
    }
    // Claude Code refuses a relative configuration folder, so only an absolute one is accepted
    let folder = { (name: Substring) in answers[name].flatMap { $0.hasPrefix("/") ? String($0) : nil } }
    // Without a PATH from the shell the tools get the usual folders, but not `~/.claude/local`, which holds only Claude Code
    var tools = Tools(path: (folders.filter { $0 != home + "/.claude/local" } + ["/usr/bin", "/bin"]).joined(separator: ":"))
    // A relative entry would make the tools depend on the folder they start from, so only the absolute ones are kept
    let absolute = answers["@path"].map { $0.split(separator: ":").filter { $0.hasPrefix("/") }.joined(separator: ":") } ?? ""
    if !absolute.isEmpty { tools.path = absolute }
    tools.claude = answers["@claude"].flatMap { toolPath($0) }
    tools.codex = answers["@codex"].flatMap { toolPath($0) }
    tools.homes = Homes(claude: folder("@claudehome"), codex: folder("@codexhome"))
    if answers["@claude"].map({ setsOwnHome($0, "CLAUDE_CONFIG_DIR") }) == true { tools.homes.unclear.insert(.claude) }
    if answers["@codex"].map({ setsOwnHome($0, "CODEX_HOME") }) == true { tools.homes.unclear.insert(.codex) }
    // If the shell is cut off when the time limit runs out, the folders stay unknown, and unknown doesn't mean default.
    // So the answer is valid only if it reaches its last line (`@end=`), which the shell writes after every value.
    tools.answered = status != nil && ended && answers.count == names.count
    return tools
}

func savedHomes() -> Homes? {
    guard prefs.bool(forKey: "homesKnown") else { return nil }
    let unclear = Set((prefs.stringArray(forKey: "unclearHomes") ?? []).compactMap(Service.init(rawValue:)))
    return Homes(claude: prefs.string(forKey: "claudeHome"), codex: prefs.string(forKey: "codexHome"), unclear: unclear)
}

func saveHomes(_ homes: Homes) {
    prefs.set(true, forKey: "homesKnown")
    prefs.set(homes.claude, forKey: "claudeHome")
    prefs.set(homes.codex, forKey: "codexHome")
    prefs.set(homes.unclear.map(\.rawValue).sorted(), forKey: "unclearHomes")
}

/*
 * A login item (an app macOS starts at login) launches with a minimal `PATH`,
 * so tools installed with Homebrew, npm or a version manager wouldn't be found.
 * The probe uses no variables and no command substitution, so fish answers like
 * bash and zsh: `printenv` gives the exported values the tools inherit, while
 * fish would join a quoted `PATH` with spaces.
 */
let shellProbe = #"printf '\n@path='; /usr/bin/printenv PATH; echo; printf '@claude='; command -v claude; echo; "#
    + #"printf '@codex='; command -v codex; echo; printf '@claudehome='; /usr/bin/printenv CLAUDE_CONFIG_DIR; echo; "#
    + #"printf '@codexhome='; /usr/bin/printenv CODEX_HOME; echo; printf '@end=\n'"#

// `~/.claude/local` is the folder where the local installer of Claude Code puts the binary
var usualToolFolders: [String] { [home + "/.claude/local", home + "/.local/bin", home + "/.npm-global/bin", "/opt/homebrew/bin", "/usr/local/bin"] }

/*
 * Another account on the same Mac could put a program in a folder it can
 * change, and Allowance would run it as this user. So a usual folder serves,
 * for the tools and for their PATH, only if it exists and nobody but the user,
 * macOS or an administrator can change it: it belongs to the user or to root,
 * others can't write to it, and its group can only if it's wheel or admin,
 * whose members can already act as anyone. A missing folder is still watched,
 * and the folders of the shell's own PATH are the user's choice.
 */
func ownToolFolders(user: uid_t = getuid()) -> [String] {
    usualToolFolders.filter { folder in
        var info = stat()
        guard stat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
        let groupWrites = info.st_mode & S_IWGRP != 0
        return (info.st_uid == user || info.st_uid == 0) && info.st_mode & S_IWOTH == 0
            && (!groupWrites || info.st_gid == 0 || info.st_gid == 80)
    }
}

// FSEvents can't follow a symbolic link to a folder that doesn't exist yet, so such a folder is named from the
// nearest one that exists, and a dangling link is followed here, up to 8 links in a row, since links can loop.
func physicalFolder(_ folder: String, links: Int = 0) -> String {
    if let found = physical(folder) { return found }
    let parent = (folder as NSString).deletingLastPathComponent
    if links < 8, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: folder) {
        return physicalFolder(tidy(target.hasPrefix("/") ? target : physicalFolder(parent, links: links) + "/" + target), links: links + 1)
    }
    return parent == folder ? folder : (physicalFolder(parent, links: links) as NSString).appendingPathComponent((folder as NSString).lastPathComponent)
}

// Not the root, the home folder or one above it, since every change under them would be reported
func watchable(_ folder: String) -> String? {
    let found = physicalFolder(tidy(folder))
    return found == "/" || (canonical(home) + "/").hasPrefix(found + "/") ? nil : found
}

// Where a new tool can appear
func watchedToolFolders(path: String) -> Set<String> {
    Set((path.split(separator: ":").map(String.init) + usualToolFolders).compactMap(watchable))
}

/*
 * A tool the shell didn't find is looked for in the usual folders. Found
 * there, it may need what else they hold, such as Node for an npm wrapper,
 * so those folders follow the PATH of the shell, which a tool the shell found
 * runs with alone.
 */
func withUsualFolders(_ answer: Tools, folders: [String] = ownToolFolders()) -> Tools {
    var tools = answer
    let fm = FileManager.default
    if tools.claude == nil { tools.claude = folders.map { $0 + "/claude" }.first { fm.isExecutableFile(atPath: $0) } }
    if tools.codex == nil { tools.codex = folders.map { $0 + "/codex" }.first { fm.isExecutableFile(atPath: $0) } }
    if (answer.claude == nil && tools.claude != nil) || (answer.codex == nil && tools.codex != nil) {
        let entries = tools.path.split(separator: ":").map(String.init)
        tools.path = (entries + folders.filter { !entries.contains($0) }).joined(separator: ":")
    }
    return tools
}

func resolveTools(_ done: @escaping (Tools) -> Void) {
    let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    let finish = { (data: Data, status: Int32?) in
        // One look at the folders, for both the tools and their PATH
        let folders = ownToolFolders()
        var tools = withUsualFolders(toolsFromShell(String(decoding: data, as: UTF8.self), status: status, folders: folders),
                                     folders: folders)
        if let found = tools.codex, let native = nativeCodex(for: found) { tools.codex = native }
        done(tools)
    }
    let run = ToolRun(shell, ["-ilc", shellProbe], environment: ["PATH": "/usr/bin:/bin"], done: finish)
    if !run.start(deadline: 15) { finish(Data(), nil) }
}
