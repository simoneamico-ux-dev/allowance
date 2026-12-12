/* DESIGN ------------------------------------------------------------------
 * Where Allowance reads and writes. Tests point ALLOWANCE_HOME at a temporary
 * folder, so they never touch real data; CLAUDE_CONFIG_DIR and CODEX_HOME move
 * the folders of the tools, and I follow the ones a new terminal would use.
 * ------------------------------------------------------------------------- */

import Foundation

// Tests point ALLOWANCE_HOME at a temporary folder
let home = ProcessInfo.processInfo.environment["ALLOWANCE_HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
let cacheDir = home + "/.cache/allowance"
let claudeSessionsDir = cacheDir + "/claude"
let claudeLiveOff = cacheDir + "/claude-live-off"
let legacyLaunchAgent = home + "/Library/LaunchAgents/local.allowance.plist"
let maxFileSize = 5_000_000
let maxToolOutput = 4_000_000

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

// The path with every symlink resolved; nil when it leads nowhere
func physical(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
}

// Physical path, so a folder reached through a symlink still matches; one that does not exist stays as written
func canonical(_ path: String) -> String { physical(path) ?? path }

// Tests swap in a suite of their own, so they never touch the app's real preferences
var prefs = UserDefaults.standard
