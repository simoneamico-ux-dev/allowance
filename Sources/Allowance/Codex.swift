/* DESIGN ------------------------------------------------------------------
 * The numbers of Codex come from the `rate_limits` events in the session logs,
 * "free" while you work, and from `codex app-server`, which Allowance asks with
 * JSON-RPC (a protocol in which each request and its answer are JSON messages
 * with the same `id`). Allowance uses only the `codex` bucket, that is the
 * group of limits Codex calls by that name, and its 5-hour and weekly windows.
 * A readable window of another length, like the 30 days of the free plan,
 * counts as no window, so a plan with neither of the two has no limits to
 * show. I chose to treat anything Allowance can't read as a temporary error
 * and never as a sign-out.
 * ------------------------------------------------------------------------- */

import Foundation

// A window as it's saved, named after its length or unnamed for a length Allowance doesn't show; nil when it's not a window to trust
func codexWindow(percent: Any?, minutes: Any?, resets: Any?) -> (name: String?, entry: [String: Any])? {
    guard let percent, let m = number(minutes)?.doubleValue, m.isFinite, m > 0 else { return nil }
    let entry: [String: Any] = ["used_percentage": percent, "resets_at": resets ?? NSNull()]
    return Limit(entry) == nil ? nil : (window(m), entry)
}

func codexLimits(in path: String) -> [String: Any]? {
    guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? fh.close() }
    // The tail of the file is enough, the last million bytes: the latest event is at the end and a session can go past 400 MB
    let size = (try? fh.seekToEnd()) ?? 0
    try? fh.seek(toOffset: size > 1_000_000 ? size - 1_000_000 : 0)
    guard let data = try? fh.readToEnd() else { return nil }
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n").reversed()
    where line.contains("\"rate_limits\"") {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let rl = (obj["payload"] as? [String: Any])?["rate_limits"] as? [String: Any],
              (rl["limit_id"] as? String ?? "codex") == "codex" else { continue }
        var out: [String: Any] = [:]
        // From a log, a window that's unreadable or of another length is skipped and the other one kept
        for key in ["primary", "secondary"] {
            guard let w = rl[key] as? [String: Any],
                  let found = codexWindow(percent: w["used_percent"], minutes: w["window_minutes"], resets: w["resets_at"]),
                  let name = found.name else { continue }
            out[name] = found.entry
        }
        // The time of the event gives the reading its age: without it there's no knowing whether it's old, and a time
        // in the future, beyond the 5 minutes of drift, is a clock that ran fast.
        guard !out.isEmpty, let seen = parseDate(obj["timestamp"] as? String), seen.timeIntervalSince1970 <= now() + 300 else { continue }
        out["updated"] = seen.timeIntervalSince1970
        return out
    }
    return nil
}

func codexLogs(in dir: String) -> [URL] {
    guard let e = FileManager.default.enumerator(at: URL(fileURLWithPath: dir),
                                                 includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
    return e.compactMap { $0 as? URL }.filter { $0.pathExtension == "jsonl" }
}

// An old session picked up again can be the most recently modified file and still hold an older event, so the times of
// the events are compared.
func latestCodex(in dir: String, after cutoff: Double, excluding names: Set<String> = []) -> (file: String, json: [String: Any])? {
    var files: [(Date, String)] = []
    // Logs of the previous account picked up again after the switch would otherwise take the places of the 10 read
    for url in codexLogs(in: dir) where !names.contains(url.lastPathComponent) && creationDate(url.path) >= cutoff {
        files.append(((try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast, url.path))
    }
    return files.sorted { $0.0 > $1.0 }.prefix(10)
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

// Reads the replies as the output of a server grows, only the lines completed since the last read, so a chatty server
// costs no more than a quiet one.
struct ReplyReader {
    private(set) var found: [Int: [String: Any]] = [:]
    private var parsed = 0

    mutating func read(_ buffer: Data) {
        let start = buffer.startIndex + parsed
        guard start < buffer.endIndex, let end = buffer[start...].lastIndex(of: 0x0A) else { return }
        found.merge(replies(in: buffer[start...end])) { $1 }
        parsed = end + 1 - buffer.startIndex
    }
}

func fetchCodexLive(_ tools: Tools, _ done: @escaping (Live) -> Void) {
    // Nothing of the default configuration is read while the one in use is unknown (see `Homes.unclear`)
    guard !tools.homes.unclear.contains(.codex) else { done(.noLimits(account: nil)); return }
    guard let exe = tools.codex else { done(.failed); return }
    let run = ToolRun(exe, ["app-server"], environment: tools.environment, interactive: true) { data, _ in
        let r = replies(in: data)
        done(r[1]?["error"] == nil ? parseLive(r) : .failed)
    }
    var reader = ReplyReader(), sentRequests = false
    run.onOutput = { run, buffer in
        reader.read(buffer)
        let r = reader.found
        if r[1]?["error"] != nil { run.closeInput(); return }
        // The protocol wants the answer to `initialize` before anything else
        if r[1] != nil && !sentRequests {
            sentRequests = true
            run.write([#"{"jsonrpc":"2.0","method":"initialized"}"#,
                       #"{"jsonrpc":"2.0","id":2,"method":"account/read","params":{}}"#,
                       #"{"jsonrpc":"2.0","id":3,"method":"account/rateLimits/read"}"#].joined(separator: "\n") + "\n")
        }
        // `app-server` quits on its own when its standard input closes, so the input is closed as soon as both answers arrive
        if r[2] != nil && r[3] != nil { run.closeInput() }
    }
    guard run.start(deadline: 20, patience: renewalPatience) else { done(.failed); return }
    run.write(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"allowance","version":"1"}}}"# + "\n")
}

func parseLive(_ r: [Int: [String: Any]]) -> Live {
    guard let acc = r[2]?["result"] as? [String: Any], acc.keys.contains("account") else { return .failed }
    if acc["account"] is NSNull { return .noLimits(account: nil) }
    guard let a = acc["account"] as? [String: Any], let type = a["type"] as? String else { return .failed }
    // These sign-in methods have no plan limits, while an unknown type is a format change and not a sign-out
    if ["apiKey", "amazonBedrock", "gcp"].contains(type) { return .noLimits(account: nil) }
    guard type == "chatgpt" else { return .failed }
    guard let id = [acc["userId"], a["email"]].compactMap({ $0 as? String }).first(where: {
        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }) else { return .failed }
    // From here the account is known, so whatever goes wrong with the limits, an account switch is still noticed
    let unknown = Live.accountOnly(id)
    guard let res = r[3]?["result"] as? [String: Any] else { return unknown }
    let bucket = (res["rateLimitsByLimitId"] as? [String: Any])?["codex"] as? [String: Any]
        ?? (res["rateLimits"] as? [String: Any]).flatMap { ($0["limitId"] as? String ?? "codex") == "codex" ? $0 : nil }
    guard let rl = bucket else { return unknown }
    var out: [String: Any] = [:]
    // Unlike a log, a direct answer with an unreadable window is a format change, and no part of it can be trusted
    for key in ["primary", "secondary"] {
        guard let value = rl[key], !(value is NSNull) else { continue }
        guard let w = value as? [String: Any],
              let found = codexWindow(percent: w["usedPercent"], minutes: w["windowDurationMins"], resets: w["resetsAt"]) else { return unknown }
        if let name = found.name { out[name] = found.entry }
    }
    // "No limits" needs both windows present, each empty or of another length, for a known account: without one of
    // the two it isn't a sign-out.
    let both = rl.keys.contains("primary") && rl.keys.contains("secondary")
    if out.isEmpty { return both ? .noLimits(account: id) : unknown }
    // A plan with only the week, as Pro has, sends it with the other window empty or of another length
    if both, out["session"] == nil, out["weekly"] != nil { out["session"] = NSNull() }
    out["updated"] = now()
    return .limits(out, account: id)
}
