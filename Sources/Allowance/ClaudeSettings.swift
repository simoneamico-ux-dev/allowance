/* DESIGN ------------------------------------------------------------------
 * Linking the Claude Code status line edits a file that belongs to the user. I
 * add or remove only my own entry, check that the result changes nothing else,
 * write only if nobody changed the file meanwhile, and put back what I already
 * wrote when a later step fails.
 * ------------------------------------------------------------------------- */

import Foundation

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
