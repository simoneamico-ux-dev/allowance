/* DESIGN ------------------------------------------------------------------
 * Linking the Claude Code status line means editing a file that belongs to the
 * user, their `settings.json`. I chose to add or remove only the entry of
 * Allowance, to check that the result changes nothing else, to write only if
 * nobody changed the file in the meantime, and to put back what was already
 * written when a later step fails.
 * ------------------------------------------------------------------------- */

import Foundation

// Claude Code runs the status line through a shell, so the path goes in quotes and spaces can't break it
func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }

// A single quoted word: `'/bin/sh' '/path'` is two words, and it's someone else's command
func unquoted(_ s: String) -> String {
    guard s.count >= 2, s.hasPrefix("'"), s.hasSuffix("'") else { return s }
    let inner = String(s.dropFirst().dropLast())
    guard !inner.replacingOccurrences(of: #"'\''"#, with: "").contains("'") else { return s }
    return inner.replacingOccurrences(of: #"'\''"#, with: "'")
}

/*
 * Only a command made of nothing but the path of the script inside the app
 * belongs to Allowance, in any copy of the app (even "Allowance 2.app"): a
 * wrapper, that is a command that calls it and adds something, or anything
 * around it belongs to someone else, so an unquoted path can't contain any
 * shell syntax.
 */
func isOurScript(_ command: String) -> Bool {
    let path = unquoted(command)
    let shell = CharacterSet(charactersIn: ";&|<>()$`\\\"'*?[]{}!#~").union(.whitespacesAndNewlines)
    guard path.hasPrefix("/"), command.hasPrefix("'") || path.rangeOfCharacter(from: shell) == nil else { return false }
    return path.range(of: #"/Allowance[^/]*\.app/Contents/Resources/statusline\.sh$"#, options: .regularExpression) != nil
}

// The commands of renamed copies, which the path alone doesn't recognize, so any copy can still move or remove them
func writtenCommands() -> [String] { prefs.stringArray(forKey: "statusLineCommands") ?? [] }
func isOurs(_ command: String) -> Bool { isOurScript(command) || writtenCommands().contains(command) }

func jsonString(_ s: String) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: [s], options: .withoutEscapingSlashes)) ?? Data()
    return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
}

/*
 * A settings file kept as a symbolic link, as dotfile managers do (tools that
 * keep configuration files in a repository and link them into the home folder),
 * stays one because the change goes to the file it points to. A link that leads
 * nowhere is treated as an unreadable file.
 */
func settingsTarget(_ path: String) -> String? {
    (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) == nil ? path : physical(path)
}

// A missing file means empty settings, while an unreadable file is never replaced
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

// The text is edited instead of being serialized again, so the order and formatting of the user stay as they were, and
// the write happens only if nobody changed the file in the meantime.
@discardableResult
func writeSettings(_ text: String, replacing original: String, in path: String = claudeSettings) -> Bool {
    guard (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil, let target = settingsTarget(path) else { return false }
    // An unreadable file that appeared in the meantime isn't the empty settings this started from
    let fm = FileManager.default
    let current = fm.fileExists(atPath: target) ? fm.contents(atPath: target).map { String(decoding: $0, as: UTF8.self) } : "{}\n"
    guard current == original else { return false }
    return (try? text.write(toFile: target, atomically: true, encoding: .utf8)) != nil
}

// Every settings file that has held the status line of Allowance, plus the file a symbolic link pointed to: there the
// removal made by the user is respected, and the uninstall finds them all.
func linkedSettings() -> [String] { prefs.stringArray(forKey: "statusLineSettings") ?? [] }

func rememberLinked(_ path: String) {
    var list = linkedSettings()
    for file in [path, settingsTarget(path)].compactMap({ $0 }) where !list.contains(file) { list.append(file) }
    prefs.set(list, forKey: "statusLineSettings")
}

// The text must differ only by the intended change: any other change, like one in a Claude Code hook (a command the
// settings run on certain events) that contains the same text, is refused.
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
        // Someone else's status line, or one in an unknown form, stays as it is
        guard var line = existing as? [String: Any], let current = line["command"] as? String, isOurs(current) else { return }
        rememberLinked(path)
        guard current != command else { return }
        line["command"] = command
        expected["statusLine"] = line
        // The file may write slashes escaped (`\/`), so both spellings are tried and the one that changes only the entry of Allowance wins
        for old in [jsonString(current), jsonString(current).replacingOccurrences(of: "/", with: #"\/"#)]
        where settings.text.components(separatedBy: old).count == 2 {
            let new = settings.text.replacingOccurrences(of: old, with: jsonString(command))
            if onlyChange(new, expected: expected) { text = new; break }
        }
    } else {
        // Nothing is added to a configuration that may not be the one in use (see `Homes.unclear`)
        guard !homes.unclear.contains(.claude) else { return }
        // The user removed it after Allowance had added it to this file, by any of the names links give it, and their choice wins
        let file = canonical(path)
        guard !linkedSettings().contains(where: { canonical($0) == file }), let end = settings.text.lastIndex(of: "}") else { return }
        let body = String(settings.text[..<end]).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        let entry = "\n  \"statusLine\": {\n    \"type\": \"command\",\n    \"command\": \(jsonString(command))\n  }\n"
        expected["statusLine"] = ["type": "command", "command": command]
        let new = body + (body.hasSuffix("{") ? "" : ",") + entry + settings.text[end...]
        if onlyChange(new, expected: expected) { text = new }
    }
    guard let text else { return }
    // Saved before the write, so a command of a renamed copy found in a file is always one the list knows
    if !isOurScript(command), !writtenCommands().contains(command) { prefs.set(writtenCommands() + [command], forKey: "statusLineCommands") }
    if writeSettings(text, replacing: settings.text, in: path) { rememberLinked(path) }
}

enum Unlink {
    case clean, blocked
    case edit(target: String, original: String, new: String)
}

// What removing the entry of Allowance from a file would write; `blocked` when it can't be done safely
func unlinkPlan(_ path: String) -> Unlink {
    guard FileManager.default.fileExists(atPath: path) else { return .clean }
    guard let target = settingsTarget(path), let (text, json) = settingsText(path) else {
        // Only a file that has held the status line can still hold it, so an unreadable one never linked stays out of the way
        let linked = linkedSettings()
        return linked.contains(path) || linked.contains(settingsTarget(path) ?? path) ? .blocked : .clean
    }
    guard let current = (json["statusLine"] as? [String: Any])?["command"] as? String, isOurs(current) else { return .clean }
    var expected = json
    expected["statusLine"] = nil
    for pattern in [#",\s*"statusLine"\s*:\s*\{[^{}]*\}"#, #""statusLine"\s*:\s*\{[^{}]*\}\s*,?"#] {
        let new = text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        if new != text, onlyChange(new, expected: expected) { return .edit(target: target, original: text, new: new) }
    }
    return .blocked
}

/*
 * Every change is prepared before the first one is written, and a failed write
 * puts back the ones already made, so the settings are never left half cleaned
 * and the uninstall error message ("nothing was removed") stays true.
 */
func unlink(_ files: [String], write: (String, String, String) -> Bool = { writeSettings($0, replacing: $1, in: $2) }) -> Bool {
    var edits: [(target: String, original: String, new: String)] = []
    for file in files {
        switch unlinkPlan(file) {
        case .blocked: return false
        case .clean: continue
        case let .edit(target, original, new):
            // A linked folder gives the same file two names, and a second edit of it would find it already changed
            if !edits.contains(where: { canonical($0.target) == canonical(target) }) { edits.append((target, original, new)) }
        }
    }
    for (i, edit) in edits.enumerated() {
        guard write(edit.new, edit.original, edit.target) else {
            for done in edits[..<i].reversed() { _ = write(done.original, done.new, done.target) }
            return false
        }
    }
    return true
}

// The linked files, plus the followed one and the default one; true when no status line of Allowance is left
@discardableResult
func unlinkEverywhere() -> Bool {
    var files = linkedSettings()
    for path in [claudeSettings, home + "/.claude/settings.json"] where !files.contains(path) { files.append(path) }
    return unlink(files)
}
