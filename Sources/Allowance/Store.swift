/* DESIGN ------------------------------------------------------------------
 * What Allowance knows, on disk and in memory: one live reading per service, one
 * Claude snapshot per session, and the cutoff set when the account changes. The
 * newest usable observation wins for each window, with five minutes of clock
 * skew allowed. The older contributor gives the pair its age. A service hides
 * on sign out or a switch, or after two reports of no limits for one account.
 * ------------------------------------------------------------------------- */

import Foundation

final class Store {
    var usage: [Service: Usage] = [:]
    // The account of the last answer, when that answer reported no limits
    var noLimitsBefore: [Service: String] = [:]

    func path(_ service: Service) -> String { cacheDir + "/\(service.rawValue).json" }

    func load() {
        try? FileManager.default.createDirectory(atPath: claudeSessionsDir, withIntermediateDirectories: true)
        settleFutureTimes()
        pruneSessions()
        reloadClaude()
        usage[.codex] = readJSON(path(.codex)).flatMap(codexUsage)
    }

    private func codexUsage(_ json: [String: Any]) -> Usage? {
        guard let seen = number(json["updated"])?.doubleValue, seen <= now() + 300 else { return nil }
        return Usage(json)
    }

    // A clock moved backwards can leave future dated readings: they count as stale, not as fresh
    func age(_ service: Service, at now: Date = Date()) -> TimeInterval {
        guard let t = usage[service]?.updated else { return .infinity }
        let a = now.timeIntervalSince(t)
        return a < -300 ? .infinity : a
    }

    func visibleServices(at now: Date = Date()) -> [Service] { Service.allCases.filter { usage[$0]?.visible(at: now) ?? false } }

    func cutoff(_ service: Service) -> Double { readJSON(path(service))?["accountSince"] as? Double ?? 0 }

    func excluded(_ service: Service) -> Set<String> { Set(readJSON(path(service))?["excluded"] as? [String] ?? []) }

    /*
     * A clock moved back leaves times in the future: the cutoff of an account switch
     * and the moment a service hid. Brought to the present once, they stop moving
     * with the clock. I keep the names the old cutoff ruled out, since those
     * sessions can now look newer than the switch.
     */
    func settleFutureTimes(at time: Double = now()) {
        for service in Service.allCases {
            guard var json = readJSON(path(service)) else { continue }
            if let since = json["accountSince"] as? Double, since > time {
                var names = Set(json["excluded"] as? [String] ?? [])
                if service == .claude {
                    for file in snapshots() where (readJSON(file)?["started"] as? Double ?? 0) < since.rounded(.down) {
                        names.insert((file as NSString).lastPathComponent)
                    }
                } else {
                    for url in codexLogs(in: codexDir) where creationDate(url.path) < since { names.insert(url.lastPathComponent) }
                }
                json["excluded"] = names.sorted()
            }
            var moved = false
            let keys = json["empty"] as? Bool == true ? ["accountSince", "observed", "updated"] : ["accountSince"]
            for key in keys where (json[key] as? Double ?? 0) > time {
                json[key] = time
                moved = true
            }
            if moved { save(json, as: service) }
        }
    }

    /*
     * Claude readings come from my live file and from one snapshot per Claude Code
     * session. The newest observation wins, and a window it lacks comes from the
     * next newest reading that has it, but never from before the service hid.
     * The live check and the status line can tell the same usage one point apart,
     * as 85 and 84: usage never falls within a window, so a reading one point
     * below an earlier one of the same window is rounding, and the higher stays.
     */
    func reloadClaude() {
        // stat gives whole seconds, so a session started in the very second of a switch still counts
        let since = cutoff(.claude).rounded(.down), latest = now() + 300
        let followed = canonical(claudeHome)
        var readings = readJSON(path(.claude)).map { [$0] } ?? []
        let ignored = excluded(.claude)
        readings += snapshots().filter { !ignored.contains(($0 as NSString).lastPathComponent) }.compactMap(readJSON).filter {
            $0["empty"] == nil && ($0["started"] as? Double ?? 0) >= since && belongs($0, to: followed)
        }
        // A reading with no window I can read says nothing, and must not make older numbers look fresh
        readings.removeAll {
            ($0["observed"] as? Double ?? 0) > latest ||
                ($0["empty"] as? Bool != true && Limit($0["session"]) == nil && Limit($0["weekly"]) == nil)
        }
        readings.sort { ($0["observed"] as? Double ?? 0) > ($1["observed"] as? Double ?? 0) }
        guard let newest = readings.first else { usage[.claude] = nil; return }
        if newest["empty"] as? Bool == true { usage[.claude] = Usage(newest); return }
        let visible = readings.prefix { $0["empty"] as? Bool != true }
        // Each window comes from the newest reading that has it, and the numbers are as old as the older of the two
        var merged: [String: Any] = [:]
        var seen: [Double] = []
        for key in ["session", "weekly"] {
            if let r = visible.first(where: { Limit($0[key]) != nil }), var window = r[key] as? [String: Any], let shown = Limit(window) {
                let higher = visible.compactMap { Limit($0[key]) }.filter { other in
                    guard let a = other.resets, let b = shown.resets, abs(a.timeIntervalSince(b)) < 600 else { return false }
                    return other.percent > shown.percent && other.percent - shown.percent <= 1
                }
                if let top = higher.map(\.percent).max() { window["used_percentage"] = top }
                merged[key] = window
                seen.append(r["observed"] as? Double ?? 0)
            }
        }
        merged["updated"] = seen.min() ?? 0
        usage[.claude] = Usage(merged)
    }

    /*
     * A configuration copied with my status line inside writes here too, so a
     * snapshot counts only when the configuration its session runs with is exactly
     * the followed one; without that, when its transcript lives inside it; without
     * either, written by an earlier build, only for the default configuration.
     */
    func belongs(_ snapshot: [String: Any], to followed: String) -> Bool {
        switch (snapshot["config"] as? String, snapshot["folder"] as? String) {
        case let (config?, _): return config == followed
        case let (nil, folder?): return (folder + "/").hasPrefix(followed + "/")
        case (nil, nil): return homes.claude == nil
        }
    }

    // One file per Claude Code session, written by my status line
    func snapshots() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: claudeSessionsDir)) ?? []
        return names.filter { $0.hasSuffix(".json") }.map { claudeSessionsDir + "/" + $0 }
    }

    // A redirected folder can hold unrelated JSON, so I require a dated, readable window in a regular file
    func pruneSessions() {
        for file in snapshots() {
            guard (try? FileManager.default.attributesOfItem(atPath: file))?[.type] as? FileAttributeType == .typeRegular,
                  let json = readJSON(file), let observed = number(json["observed"])?.doubleValue,
                  Limit(json["session"]) != nil || Limit(json["weekly"]) != nil else { continue }
            if observed < now() - 8 * 86400 || observed > now() + 86400 { try? FileManager.default.removeItem(atPath: file) }
        }
    }

    // Only new numbers or a decision that hides the service settle a check. An already empty bar proves neither
    @discardableResult
    func apply(_ live: Live, to service: Service) -> Bool {
        let stored = readJSON(path(service))
        let storedAccount = stored?["account"] as? String
        // Only a known account replaced or signed out is a change, so the first run keeps its sessions
        let changed = { (account: String?) -> Bool in storedAccount != nil && storedAccount != account }
        let since = { (account: String?) -> Double in changed(account) ? now() : self.cutoff(service) }
        // What hides a service: no numbers, and the account they would belong to
        let empty = { (account: String?) -> [String: Any] in
            var json: [String: Any] = ["updated": now(), "observed": now(), "empty": true, "accountSince": since(account)]
            json["excluded"] = stored?["excluded"]
            if let account { json["account"] = account }
            return json
        }
        // Any other outcome in between starts the count over
        let before = noLimitsBefore.removeValue(forKey: service)
        switch live {
        case .failed:
            return false
        case let .limits(data, account):
            var data = data
            if let account { data["account"] = account }
            data["accountSince"] = since(account)
            data["excluded"] = stored?["excluded"]
            data["observed"] = now()
            save(data, as: service)
            return true
        case let .noLimits(account):
            // A provider can misreport once: I hide on the second report in a row, or at once when signed out or the account changed
            noLimitsBefore[service] = account
            guard account == nil || changed(account) || account == before else { return false }
            save(empty(account), as: service)
        case let .accountOnly(account):
            guard account != storedAccount else { return false }
            // A switch drops the old numbers until the new account's arrive; a first account is only remembered
            if changed(account) {
                save(empty(account), as: service)
            } else {
                var data = stored ?? [:]
                if service == .codex && codexUsage(data) == nil {
                    data = data.filter { ["accountSince", "excluded"].contains($0.key) }
                }
                data["account"] = account
                save(data, as: service)
                return false
            }
        }
        return usage[service]?.visible(at: Date()) != true
    }

    func storeCodex(_ json: [String: Any], from file: String) {
        let stored = readJSON(path(.codex)) ?? [:]
        guard creationDate(file) >= (stored["accountSince"] as? Double ?? 0),
              !(stored["excluded"] as? [String] ?? []).contains((file as NSString).lastPathComponent) else { return }
        let old = stored["updated"] as? Double ?? 0, seen = json["updated"] as? Double ?? 0
        let hiddenSince = stored["empty"] as? Bool == true ? stored["observed"] as? Double ?? 0 : 0
        // Five minutes of clock skew are harmless. Beyond that a cached event gives way to the present
        guard seen > old || old > now() + 300, seen > hiddenSince, seen <= now() + 300 else { return }
        var json = json
        for k in ["account", "accountSince", "excluded"] { if let v = stored[k] { json[k] = v } }
        json["observed"] = seen
        save(json, as: .codex)
    }

    func save(_ json: [String: Any], as service: Service) {
        try? FileManager.default.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: json) {
            try? data.write(to: URL(fileURLWithPath: path(service)), options: .atomic)
        }
        if service == .claude { reloadClaude() } else { usage[.codex] = codexUsage(json) }
    }
}
