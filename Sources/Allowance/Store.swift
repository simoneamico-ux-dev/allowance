/* DESIGN ------------------------------------------------------------------
 * This is what Allowance knows, on disk and in memory, in particular a live
 * reading per service, a Claude snapshot per session and the cutoff set when
 * the account changes. I chose that for each window the most recent usable
 * observation wins, and that among the sources still running the oldest one
 * gives the pair of windows its age.
 * ------------------------------------------------------------------------- */

import Foundation

final class Store {
    // Two readings that reset less than 10 minutes apart are considered the same window
    static let sameWindow: TimeInterval = 600

    var usage: [Service: Usage] = [:]
    // The account of the last answer, when that answer reported no limits
    var noLimitsBefore: [Service: String] = [:]
    // A record the disk refused, kept so a full disk or a locked folder can't bring back the numbers of an account just left
    private var unsaved: [Service: [String: Any]] = [:]

    func path(_ service: Service) -> String { cacheDir + "/\(service.rawValue).json" }

    // The record of a service, with one the disk refused in place of the older one still on it
    func record(_ service: Service) -> [String: Any]? { unsaved[service] ?? readJSON(path(service)) }

    func load() {
        makeCacheDir(claudeSessionsDir)
        settleFutureTimes()
        pruneSessions()
        reloadClaude()
        usage[.codex] = record(.codex).flatMap(codexUsage)
    }

    private func codexUsage(_ json: [String: Any]) -> Usage? {
        guard let seen = number(json["updated"])?.doubleValue, seen <= now() + 300 else { return nil }
        return Usage(json)
    }

    func age(_ service: Service, at now: Date = Date()) -> TimeInterval { age(of: usage[service]?.updated(at: now), at: now) }

    // A clock moved back can leave readings dated in the future, which are treated as old and not as recent
    func age(of reading: Date?, at now: Date = Date()) -> TimeInterval {
        guard let reading else { return .infinity }
        let a = now.timeIntervalSince(reading)
        return a < -300 ? .infinity : a
    }

    // A doubt reaches the newest window past `staleAfter`, so each number already old keeps its dashes until it's
    // replaced. With no window that old the date is the oldest one, which a check must renew to confirm them all.
    func doubtful(_ service: Service, at now: Date = Date()) -> Date? {
        let dates = usage[service]?.limits.filter { !$0.expired(at: now) }.compactMap(\.observed) ?? []
        return dates.filter { now.timeIntervalSince($0) > staleAfter }.max() ?? usage[service]?.updated(at: now)
    }

    func visibleServices(at now: Date = Date()) -> [Service] { Service.allCases.filter { usage[$0]?.visible(at: now) ?? false } }

    func cutoff(_ service: Service) -> Double { record(service)?["accountSince"] as? Double ?? 0 }

    // The record left by the configuration in use, which alone says anything of its account: numbers on screen may
    // still be those of the configuration followed before.
    func ownRecord(_ service: Service) -> [String: Any]? {
        guard let stored = record(service), stored["config"] as? String == canonical(service == .claude ? claudeHome : codexDir)
        else { return nil }
        return stored
    }

    // Not known to be signed out: the configuration in use left numbers, rather than the empty record that hides the service
    func mayBeSignedIn(_ service: Service) -> Bool { ownRecord(service).map { $0["empty"] as? Bool != true } ?? false }

    func excluded(_ service: Service) -> Set<String> { Set(record(service)?["excluded"] as? [String] ?? []) }

    /*
     * A clock moved back can leave in the future the cutoff of an account
     * switch and the moment a service was hidden. Brought to the present once,
     * they stop moving with the clock. The names the old cutoff excluded stay
     * excluded, because those sessions may now look more recent than the
     * switch.
     */
    func settleFutureTimes(at time: Double = now()) {
        for service in Service.allCases {
            guard var json = record(service) else { continue }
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

    private struct Observation {
        let json: [String: Any]
        let live: Bool
        var seen: Double { number(json["observed"])?.doubleValue ?? 0 }
        var hidden: Bool { json["empty"] as? Bool == true }
    }

    // Nothing that arrived before the service was hidden can fill a gap
    func reloadClaude() {
        let live = record(.claude), followed = canonical(claudeHome)
        // `stat` gives whole seconds, so the cutoff is rounded down and a session started in the very second of the switch stays included
        let since = (live?["accountSince"] as? Double ?? 0).rounded(.down)
        let ignored = Set(live?["excluded"] as? [String] ?? [])
        let now = Date(), latest = now.timeIntervalSince1970 + 300
        var readings = live.map { [Observation(json: $0, live: true)] } ?? []
        // Nothing of the default configuration is read while the one in use is unknown (see `Homes.unclear`)
        for file in (homes.unclear.contains(.claude) ? [] : snapshots()) where !ignored.contains((file as NSString).lastPathComponent) {
            guard let json = readJSON(file), json["empty"] == nil, (json["started"] as? Double ?? 0) >= since,
                  belongs(json, to: followed) else { continue }
            readings.append(Observation(json: json, live: false))
        }
        readings.removeAll {
            $0.seen > latest || (!$0.hidden && Limit($0.json["session"]) == nil && Limit($0.json["weekly"]) == nil)
        }
        readings.sort { $0.seen > $1.seen }
        guard let newest = readings.first else { usage[.claude] = nil; return }
        if newest.hidden { usage[.claude] = Usage(newest.json); return }
        let visible = readings.prefix { !$0.hidden }
        let comparable = live?["config"] as? String == followed

        /*
         * Rounding can explain one point of difference between the live check
         * and the status line. The search stops at the first reading of the
         * other source, or sooner if a larger change came between the two in
         * the same window.
         */
        func window(_ key: String) -> Limit? {
            guard let first = visible.firstIndex(where: { Limit($0.json[key]) != nil }),
                  var shown = Limit(visible[first].json[key], window: key) else { return nil }
            let source = visible[first]
            shown.observed = Date(timeIntervalSince1970: source.seen)
            guard comparable, let reset = shown.resets, reset > now else { return shown }
            for reading in visible.dropFirst(first + 1) where reading.seen > 0 {
                guard let other = Limit(reading.json[key]), let end = other.resets, end > now,
                      abs(reset.timeIntervalSince(end)) < Store.sameWindow else { continue }
                if abs(other.percent - shown.percent) > 1 { break }
                if reading.live != source.live {
                    shown.percent = max(shown.percent, other.percent)
                    break
                }
            }
            return shown
        }
        // The newest reading that speaks of the session decides whether the plan has it. Only the live check of the
        // configuration followed can deny it, since a snapshot without the session only means none is running.
        let speaker = visible.first { Limit($0.json["session"]) != nil || ($0.live && comparable && $0.json["session"] is NSNull) }
        usage[.claude] = Usage(session: window("session"), weekly: window("weekly"), noSession: speaker?.json["session"] is NSNull)
    }

    /*
     * A copied configuration with the status line of Allowance inside also
     * writes here, so a snapshot is used only when the configuration its
     * session runs with is exactly the followed one; failing that, when its
     * transcript (the `.jsonl` file where Claude Code records the conversation)
     * is inside that folder; failing both, that is when an earlier build wrote
     * it, only for the default configuration.
     */
    func belongs(_ snapshot: [String: Any], to followed: String) -> Bool {
        switch (snapshot["config"] as? String, snapshot["folder"] as? String) {
        case let (config?, _): return config == followed
        case let (nil, folder?): return (folder + "/").hasPrefix(followed + "/")
        case (nil, nil): return homes.claude == nil
        }
    }

    func snapshots() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: claudeSessionsDir)) ?? []
        return names.filter { $0.hasSuffix(".json") }.map { claudeSessionsDir + "/" + $0 }
    }

    // A redirected folder may hold unrelated JSON, so a file is deleted only if it's a regular file with a readable and
    // dated window, and only after 8 days or if it's dated more than a day in the future.
    func pruneSessions() {
        for file in snapshots() {
            guard (try? FileManager.default.attributesOfItem(atPath: file))?[.type] as? FileAttributeType == .typeRegular,
                  let json = readJSON(file), let observed = number(json["observed"])?.doubleValue,
                  Limit(json["session"]) != nil || Limit(json["weekly"]) != nil else { continue }
            if observed < now() - 8 * 86400 || observed > now() + 86400 { try? FileManager.default.removeItem(atPath: file) }
        }
    }

    // Only new numbers or a decision that hides the service settle a check, that is count it as done, and a bar already
    // empty proves neither.
    @discardableResult
    func apply(_ live: Live, to service: Service) -> Bool {
        let stored = record(service)
        let storedAccount = stored?["account"] as? String
        // Only a known account that's replaced or signed out of is a switch, so the first launch keeps its sessions
        let changed = { (account: String?) -> Bool in storedAccount != nil && storedAccount != account }
        let since = { (account: String?) -> Double in changed(account) ? now() : self.cutoff(service) }
        // What hides a service: no numbers, and the account they would belong to
        let empty = { (account: String?) -> [String: Any] in
            var json: [String: Any] = ["updated": now(), "observed": now(), "empty": true, "accountSince": since(account)]
            json["excluded"] = stored?["excluded"]
            if let account { json["account"] = account }
            return json
        }
        // Any other outcome between two answers starts the count again
        let before = noLimitsBefore.removeValue(forKey: service)
        switch live {
        case .failed:
            return false
        case let .limits(data, account):
            var data = data
            if let account { data["account"] = account }
            data["config"] = canonical(service == .claude ? claudeHome : codexDir)
            data["accountSince"] = since(account)
            data["excluded"] = stored?["excluded"]
            data["observed"] = now()
            save(data, as: service)
            return true
        case let .noLimits(account):
            // A provider can be wrong once, so the service hides at the second answer in a row, or at once after a
            // sign-out or an account switch.
            noLimitsBefore[service] = account
            guard account == nil || changed(account) || account == before else { return false }
            save(empty(account), as: service)
        case let .accountOnly(account):
            guard account != storedAccount else { return false }
            // A switch removes the old numbers until those of the new account arrive, while a first account is only remembered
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
        // Nothing of the default configuration is read while the one in use is unknown (see `Homes.unclear`)
        guard !homes.unclear.contains(.codex) else { return }
        let stored = record(.codex) ?? [:]
        guard creationDate(file) >= (stored["accountSince"] as? Double ?? 0),
              !(stored["excluded"] as? [String] ?? []).contains((file as NSString).lastPathComponent) else { return }
        let old = stored["updated"] as? Double ?? 0, seen = json["updated"] as? Double ?? 0
        let hiddenSince = stored["empty"] as? Bool == true ? stored["observed"] as? Double ?? 0 : 0
        // 5 minutes of clock drift do no harm, while past that threshold a cached event gives way to the present
        guard seen > old || old > now() + 300, seen > hiddenSince, seen <= now() + 300 else { return }
        var json = json
        for k in ["account", "accountSince", "excluded"] { if let v = stored[k] { json[k] = v } }
        let config = canonical(codexDir)
        json["config"] = config
        /*
         * For a window the log lacks, the one already known stays with its own
         * date, which makes the pair as old as that window, so the check that
         * renews it isn't put off. A window of another configuration doesn't
         * stay, because it may belong to another account. A plan the live
         * check found without the 5-hour window stays so until a reading
         * brings that window, because a log can lack it on any plan.
         */
        for key in ["session", "weekly"] where json[key] == nil && old <= now() + 300 && stored["config"] as? String == config {
            if stored[key] is NSNull {
                json[key] = NSNull()
                continue
            }
            guard var kept = stored[key] as? [String: Any] else { continue }
            kept["observed"] = kept["observed"] ?? old
            json[key] = kept
        }
        json["observed"] = seen
        save(json, as: .codex)
    }

    func save(_ json: [String: Any], as service: Service) {
        makeCacheDir()
        do {
            try JSONSerialization.data(withJSONObject: json).write(to: URL(fileURLWithPath: path(service)), options: .atomic)
            unsaved[service] = nil
        } catch {
            unsaved[service] = json
        }
        if service == .claude { reloadClaude() } else { usage[.codex] = codexUsage(json) }
    }
}
