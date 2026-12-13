/* DESIGN ------------------------------------------------------------------
 * Codex numbers come from two places: the rate_limits events in its session logs,
 * free while you work, and `codex app-server`, asked over JSON-RPC. Only the codex
 * bucket and the 5 hour and weekly windows count; anything I cannot read is a
 * temporary failure, never a sign out.
 * ------------------------------------------------------------------------- */

import Foundation

// One window as I store it, named by its length; nil when it is not a window I can trust
func codexWindow(percent: Any?, minutes: Any?, resets: Any?) -> (name: String, entry: [String: Any])? {
    guard let percent, let m = number(minutes)?.doubleValue, let name = window(m) else { return nil }
    let entry: [String: Any] = ["used_percentage": percent, "resets_at": resets ?? NSNull()]
    return Limit(entry) == nil ? nil : (name, entry)
}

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
        // A log skips a window it cannot read and keeps the other
        for key in ["primary", "secondary"] {
            guard let w = rl[key] as? [String: Any],
                  let found = codexWindow(percent: w["used_percent"], minutes: w["window_minutes"], resets: w["resets_at"]) else { continue }
            out[found.name] = found.entry
        }
        // The event time is the age of the reading: without it I cannot tell whether it is old, and a future one is a clock that ran ahead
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

// A resumed old session can be the most recently modified file and still hold an older event: I compare event times
func latestCodex(in dir: String, after cutoff: Double, excluding names: Set<String> = []) -> (file: String, json: [String: Any])? {
    var files: [(Date, String)] = []
    for url in codexLogs(in: dir) where !names.contains(url.lastPathComponent) {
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
    guard let id = [acc["userId"], a["email"]].compactMap({ $0 as? String }).first(where: {
        !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }) else { return .failed }
    // From here the account is known: whatever goes wrong with the limits, a switch still counts
    let unknown = Live.accountOnly(id)
    guard let res = r[3]?["result"] as? [String: Any] else { return unknown }
    let bucket = (res["rateLimitsByLimitId"] as? [String: Any])?["codex"] as? [String: Any]
        ?? (res["rateLimits"] as? [String: Any]).flatMap { ($0["limitId"] as? String ?? "codex") == "codex" ? $0 : nil }
    guard let rl = bucket else { return unknown }
    // "No limits" needs both windows present and explicitly empty, for an account I know: without one it is no sign out
    if rl["primary"] is NSNull && rl["secondary"] is NSNull { return .noLimits(account: id) }
    var out: [String: Any] = [:]
    // Unlike a log, a live reply with a window I cannot read is a format change: none of it is trusted
    for key in ["primary", "secondary"] {
        guard let value = rl[key], !(value is NSNull) else { continue }
        guard let w = value as? [String: Any],
              let found = codexWindow(percent: w["usedPercent"], minutes: w["windowDurationMins"], resets: w["resetsAt"]) else { return unknown }
        out[found.name] = found.entry
    }
    if out.isEmpty { return unknown }
    out["updated"] = now()
    return .limits(out, account: id)
}
