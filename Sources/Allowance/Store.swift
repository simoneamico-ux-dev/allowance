/* DESIGN ------------------------------------------------------------------
 * What Allowance knows, on disk and in memory: one live reading per service, one
 * Claude snapshot per session, and the cutoff set when the account changes. The
 * newest observation wins, readings from before a switch are ignored, and a
 * provider must report no limits twice in a row before a service hides.
 * ------------------------------------------------------------------------- */

import Foundation

final class Store {
    var usage: [Service: Usage] = [:]
    // Reports in a row for one account: any other outcome, or another account, starts over
    var noLimitStreak: [Service: (account: String?, count: Int)] = [:]

    func path(_ service: Service) -> String { cacheDir + "/\(service.rawValue).json" }

    func load() {
        try? FileManager.default.createDirectory(atPath: claudeSessionsDir, withIntermediateDirectories: true)
        pruneSessions()
        reloadClaude()
        usage[.codex] = readJSON(path(.codex)).map(Usage.init)
    }

    // A clock moved backwards can leave future dated readings: they count as stale, not as fresh
    func age(_ service: Service) -> TimeInterval {
        guard let t = usage[service]?.updated else { return .infinity }
        let a = Date().timeIntervalSince(t)
        return a < -300 ? .infinity : a
    }

    func visibleServices() -> [Service] { Service.allCases.filter { usage[$0]?.visible ?? false } }

    // A cutoff set while the clock ran ahead would reject every new session until the clock caught up
    func cutoff(_ service: Service) -> Double { min(readJSON(path(service))?["accountSince"] as? Double ?? 0, now()) }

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
        let live = readJSON(path(.claude))
        // stat gives whole seconds, so a session started in the very second of a switch still counts
        let since = cutoff(.claude).rounded(.down), latest = now() + 300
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
        guard let newest = readings.first else { usage[.claude] = nil; return }
        if newest["empty"] as? Bool == true { usage[.claude] = Usage(newest); return }
        var merged: [String: Any] = ["updated": readings.compactMap { $0["updated"] as? Double }.max() ?? 0]
        for key in ["session", "weekly"] {
            if let w = readings.first(where: { Limit($0[key]) != nil })?[key] { merged[key] = w }
        }
        usage[.claude] = Usage(merged)
    }

    func pruneSessions() {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: claudeSessionsDir)) ?? []
        for file in files where file.hasSuffix(".json") {
            let p = claudeSessionsDir + "/" + file
            let observed = readJSON(p)?["observed"] as? Double ?? 0
            if observed < now() - 8 * 86400 || observed > now() + 86400 { try? FileManager.default.removeItem(atPath: p) }
        }
    }

    func apply(_ live: Live, to service: Service) {
        let stored = readJSON(path(service))
        let storedAccount = stored?["account"] as? String
        // Only a known account replaced or signed out is a change, so the first run keeps its sessions
        let changed = { (account: String?) -> Bool in storedAccount != nil && storedAccount != account }
        let since = { (account: String?) -> Double in changed(account) ? now() : self.cutoff(service) }
        var streak = 0
        if case let .noLimits(account) = live, let last = noLimitStreak[service], last.account == account { streak = last.count }
        noLimitStreak[service] = nil
        switch live {
        case .failed:
            return
        case let .limits(data, account):
            var data = data
            if let account { data["account"] = account }
            data["accountSince"] = since(account)
            data["observed"] = now()
            save(data, as: service)
        case let .noLimits(account):
            // A provider can misreport once: I hide on the second report in a row, or at once when signed out or the account changed
            noLimitStreak[service] = (account, streak + 1)
            guard account == nil || changed(account) || streak + 1 >= 2 else { return }
            var empty: [String: Any] = ["updated": now(), "observed": now(), "empty": true, "accountSince": since(account)]
            if let account { empty["account"] = account }
            save(empty, as: service)
        case let .accountOnly(account):
            guard account != storedAccount else { return }
            // A switch drops the old numbers until the new account's arrive; a first account is only remembered
            if changed(account) {
                save(["updated": now(), "observed": now(), "empty": true, "account": account, "accountSince": since(account)], as: service)
            } else {
                var data = stored ?? [:]
                data["account"] = account
                save(data, as: service)
            }
        }
    }

    func storeCodex(_ json: [String: Any], from file: String) {
        let stored = readJSON(path(.codex)) ?? [:]
        guard creationDate(file) >= cutoff(.codex) else { return }
        let old = stored["updated"] as? Double ?? 0, seen = json["updated"] as? Double ?? 0
        let hiddenSince = stored["empty"] as? Bool == true ? stored["observed"] as? Double ?? 0 : 0
        guard seen > old || old > now() + 300, seen > hiddenSince else { return }
        var json = json
        for k in ["account", "accountSince"] { if let v = stored[k] { json[k] = v } }
        json["observed"] = seen
        save(json, as: .codex)
    }

    func save(_ json: [String: Any], as service: Service) {
        try? FileManager.default.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: json) {
            try? data.write(to: URL(fileURLWithPath: path(service)), options: .atomic)
        }
        if service == .claude { reloadClaude() } else { usage[service] = Usage(json) }
    }
}
