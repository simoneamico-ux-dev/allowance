/* DESIGN ------------------------------------------------------------------
 * This file decides where Allowance reads and writes. Tests point
 * `ALLOWANCE_HOME` at a temporary folder, so they never touch the real data.
 * `CLAUDE_CONFIG_DIR` and `CODEX_HOME` move the folders of the tools, and I
 * chose to follow the ones a new terminal would use.
 * ------------------------------------------------------------------------- */

import Foundation

let home = ProcessInfo.processInfo.environment["ALLOWANCE_HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
let cacheDir = home + "/.cache/allowance"
let claudeSessionsDir = cacheDir + "/claude"
let claudeLiveOff = cacheDir + "/claude-live-off"
let maxFileSize = 5_000_000
let maxToolOutput = 4_000_000

/*
 * `CLAUDE_CONFIG_DIR` and `CODEX_HOME` move settings, sign-in and logs
 * elsewhere. Allowance follows the folders a new terminal would use, read from
 * the login shell (the shell started as in a new terminal, which reads the
 * user's profile) together with `PATH`; nil means the default one. The tools
 * get each value exactly as the shell has it, because a tool may derive names
 * from that very string, while the paths of Allowance use it cleaned up.
 */
struct Homes: Equatable {
    var claude: String?
    var codex: String?
    // The tools an alias sends to a folder it sets itself. The default configuration may then belong to another
    // account, so their service hides and Claude Code gets no status line.
    var unclear: Set<Service> = []
}
var homes = Homes()
func tidy(_ path: String) -> String { URL(fileURLWithPath: path).standardized.path }
var claudeHome: String { homes.claude.map(tidy) ?? home + "/.claude" }
var claudeConfig: String { homes.claude.map { tidy($0) + "/.claude.json" } ?? home + "/.claude.json" }
var claudeSettings: String { claudeHome + "/settings.json" }
var codexHome: String { homes.codex.map(tidy) ?? home + "/.codex" }
var codexDir: String { codexHome + "/sessions" }

// The path with every symbolic link resolved; nil when it leads nowhere
func physical(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
}

// The physical path, so a folder reached through a symbolic link still matches; one that doesn't exist stays as written
func canonical(_ path: String) -> String { physical(path) ?? path }

// Tests put a preferences store of their own here, so they never touch the real preferences of the app
var prefs = UserDefaults.standard
