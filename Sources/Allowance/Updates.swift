/* DESIGN ------------------------------------------------------------------
 * This file decides when to ask for the numbers. I chose that Allowance listens
 * with FSEvents (the service macOS uses to report that a file changed) to the
 * files the tools write, and makes a live check at these moments:
 * - when the numbers turn 1 minute old and 1 minute has passed since the last
 *   answer, while the Mac is in use and the network is there
 * - right away when the network comes back
 *
 * A reading started for folders Allowance no longer follows is dropped when it
 * arrives, and a second request for a service doesn't start while the first one
 * is running.
 * ------------------------------------------------------------------------- */

import Cocoa

extension AppDelegate {
    // The shell is asked again every 6 hours, so a change in its profile arrives without a restart; after an incomplete
    // answer, in 15 minutes.
    func resolve() {
        guard !resolving, !update.ended else { return }
        resolving = true
        findTools { found in
            MainActor.assumeIsolated {
                self.resolving = false
                // An answer that arrives after the uninstall would save, watch and link again what it removed
                guard !self.update.ended else { return }
                var tools = found
                if tools.answered { saveHomes(tools.homes) } else { tools.homes = savedHomes() ?? Homes() }
                self.nextResolve = Date().addingTimeInterval(tools.answered ? 6 * 3600 : 900)
                self.resolved(tools)
                if tools.answered { self.linkBundledStatusLine() }
            }
        }
    }

    /*
     * At the first discovery of the tools the folders may already be known
     * (saved from an earlier answer), and either way the request for the
     * numbers starts only from here, so a synchronous answer, like the one from
     * a missing tool, is handled only once.
     */
    func resolved(_ found: Tools) {
        let ask = tools == nil || following != found.homes
        tools = found
        follow(found.homes)
        if ask && eligible() { refreshAll() }
    }

    // Where Claude Code and Codex live; a change moves everything with them, the history of the checks included
    func follow(_ new: Homes) {
        guard following != new else {
            // An FSEvents watch that failed to start is tried again at every discovery, and when it starts it reads
            // once what it missed in the meantime.
            if stream == nil {
                watch()
                if stream != nil { store.reloadClaude(); rescanCodex(); render() }
            }
            return
        }
        following = new
        homes = new
        // A request still running keeps its place, so a second one doesn't start next to it, and its answer is dropped when it ends
        generation += 1
        lastAutoRefresh = .distantPast
        store.noLimitsBefore.removeAll()
        watch()
        let previous = store.usage, now = Date()
        store.reloadClaude()
        // A saved reading that stays on screen after the discovery must keep its dashes
        for s in Service.allCases {
            let same = previous[s] != nil && previous[s]?.updated(at: now) == store.usage[s]?.updated(at: now)
            let keep = same ? checks[s] : nil
            checks[s] = Checks(doubted: keep?.doubted ?? savedDoubt(s), beforeCorrection: keep?.beforeCorrection)
            // A doubt left ahead of a clock that went back while Allowance was closed would keep the dashes on every new reading
            checks[s]?.clockChanged(at: now)
        }
        rescanCodex()
        render()
    }

    // Only for folders known from a complete answer of the shell
    func linkBundledStatusLine() {
        if let script = Bundle.main.path(forResource: "statusline", ofType: "sh") { linkStatusLine(script) }
    }

    @objc func screensSlept() { screensAsleep = true }
    // Waking up redraws at once, because a reset may have passed or a reading grown old while the Mac was asleep, even
    // when no check can start.
    @objc func screensWoke() { screensAsleep = false; render(); refreshIfEligible() }
    @objc func woke() { render(); refreshIfEligible(); updateTick() }

    @objc func clockChanged() {
        // The rings and the neutral minute count the seconds that really passed, even when the time of the Mac is
        // corrected, and that's why the comparison uses `ContinuousClock`, which doesn't move with the clock.
        let now = Date(), steady = ContinuousClock.now
        let shift = now.timeIntervalSince(clockReference.wall) - (steady - clockReference.steady) / .seconds(1)
        clockReference = (now, steady)
        checkingUntil.addTimeInterval(shift)
        neutralUntil.addTimeInterval(shift)
        nextResolve.addTimeInterval(shift)
        update.retry?.addTimeInterval(shift)
        for s in Service.allCases { checks[s, default: Checks()].clockChanged(at: now) }
        lastAutoRefresh = .distantPast
        store.load()
        render()
        refreshIfEligible()
    }

    @objc func reopened() {
        // A tool installed since the last search is looked for at once, instead of at the next scheduled one
        if tools?.claude == nil || tools?.codex == nil { resolve() }
        if store.visibleServices().isEmpty { neutralUntil = Date().addingTimeInterval(60) }
        render()
        item?.button?.performClick(nil)
    }

    // macOS says when the network goes and when it comes back, so there's nothing to poll and a check starts the moment it returns
    func networkChanged(_ up: Bool) {
        guard networkUp != up else { return }
        let returning = offline
        networkUp = up
        if up {
            // While the Mac was asleep, the very moment the numbers grew old may have been missed
            let now = Date()
            for s in Service.allCases where returning && store.age(s, at: now) > staleAfter {
                checks[s, default: Checks()].doubt(store.doubtful(s, at: now))
            }
            if eligible() { refreshAll() }
            updateTick()
        } else {
            for service in checking { checked(service) }
        }
        render()
    }

    // The launch is over when every service has answered, and if there's nothing to show the rings explain why for a minute
    func checked(_ service: Service) {
        guard checking.remove(service) != nil, checking.isEmpty, store.visibleServices().isEmpty else { return }
        neutralUntil = Date().addingTimeInterval(60)
    }

    // While the live check of Claude is off for the week nothing can confirm its numbers, as when offline
    func unchecked(_ service: Service) -> Bool { offline || (service == .claude && !claudeLiveAllowed()) }

    func current(_ service: Service, at now: Date) -> Bool {
        let reading = store.usage[service]?.updated(at: now)
        let current = (checks[service] ?? Checks()).current(reading: reading, age: store.age(service, at: now), offline: unchecked(service))
        if !current { checks[service, default: Checks()].doubt(store.doubtful(service, at: now), at: now) }
        return current
    }

    // If the screen is off or the Mac has been idle for 10 minutes, nobody is looking at the bar
    func eligible() -> Bool {
        !screensAsleep && idleSeconds() < 600
    }

    func refreshIfEligible() {
        // At most one check every 30 seconds; a clock moved back leaves the last time in the future, and that's no reason to wait
        guard eligible(), !(0...30).contains(Date().timeIntervalSince(lastAutoRefresh)) else { return }
        lastAutoRefresh = Date()
        refreshAll()
    }

    // While you use a service the reading already arrives "free" from its files, so here the numbers are asked for only when they grow old
    @objc func liveTick() {
        // Updates install precisely while the Mac is idle, so they come before the check that skips an idle Mac
        updateTick()
        if Date().timeIntervalSince(pruned) >= 86400 {
            store.pruneSessions()
            pruned = Date()
        }
        guard eligible() else { return }
        if Date() >= nextResolve { resolve() }
        let now = Date()
        // A window the numbers lack, or one already reset, was renewed by no file, so they can't put off the check that would bring it
        refresh { service in
            let whole = store.usage[service]?.limits.filter { !$0.expired(at: now) }.count == 2
            return (checks[service] ?? Checks()).due(age: whole ? store.age(service, at: now) : .infinity, at: now)
        }
    }

    @objc func refreshAll() { refresh { _ in true } }

    func refresh(where needed: (Service) -> Bool) {
        for service in Service.allCases where needed(service) { refresh(service) }
    }

    func refresh(_ service: Service) {
        guard !update.ended, let tools, networkUp == true, !fetching.contains(service) else { return }
        // A tool that moved since it was found is looked for again, instead of failing for good
        if let exe = service == .codex ? tools.codex : tools.claude, !FileManager.default.isExecutableFile(atPath: exe) {
            resolve()
            return
        }
        checks[service, default: Checks()].start(at: Date())
        fetching.insert(service)
        let fetch = service == .codex ? fetchCodexLive : fetchClaudeLive, current = generation
        fetch(tools) { live in
            MainActor.assumeIsolated { self.received(live, for: service, generation: current) }
        }
    }

    func received(_ live: Live, for service: Service, generation: Int) {
        fetching.remove(service)
        guard self.generation == generation else { return }
        let settled = store.apply(live, to: service)
        let now = Date(), reading = store.doubtful(service, at: now)
        checks[service, default: Checks()].finish(settled: settled, reading: reading, age: store.age(of: reading, at: now), at: now)
        checked(service)
        render()
    }

    // The dashes survive a restart, because the doubted reading is saved per service and per configuration
    func doubtKey(_ service: Service) -> String {
        "doubted." + service.rawValue + ":" + canonical(service == .claude ? claudeHome : codexDir)
    }

    func savedDoubt(_ service: Service) -> Date? {
        (prefs.object(forKey: doubtKey(service)) as? Double).map { Date(timeIntervalSince1970: $0) }
    }

    func saveDoubts() {
        guard !update.ended else { return }
        for s in Service.allCases {
            let key = doubtKey(s), value = checks[s]?.doubted?.timeIntervalSince1970
            if prefs.object(forKey: key) as? Double != value { prefs.set(value, forKey: key) }
        }
    }

    func rescanCodex() {
        let dir = codexDir, since = store.cutoff(.codex), excluded = store.excluded(.codex)
        readCodex { latestCodex(in: dir, after: since, excluding: excluded).map { [$0] } ?? [] }
    }

    // The logs are read off the main thread
    func readCodex(_ read: @escaping () -> [(file: String, json: [String: Any])]) {
        let current = generation
        work.async {
            let found = read()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.generation == current else { return }
                    for (file, json) in found { self.store.storeCodex(json, from: file) }
                    self.render()
                }
            }
        }
    }

    func stopWatching() {
        if let old = stream {
            FSEventStreamStop(old)
            FSEventStreamInvalidate(old)
            FSEventStreamRelease(old)
            stream = nil
        }
    }

    func watch() {
        stopWatching()
        try? FileManager.default.createDirectory(atPath: claudeSessionsDir, withIntermediateDirectories: true)
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            let me = Unmanaged<AppDelegate>.fromOpaque(info!).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            let lost = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged)
            let rescan = (0..<count).contains { flags[$0] & lost != 0 }
            MainActor.assumeIsolated { me.changed(list, rescan: rescan) }
        }
        // `WatchRoot` reports that a watched folder was moved or replaced, and the full rescan further down relies on it
        let flags = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagIgnoreSelf
            | kFSEventStreamCreateFlagWatchRoot
        guard let s = FSEventStreamCreate(nil, callback, &ctx, [cacheDir, codexDir] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 5,
                                          FSEventStreamCreateFlags(flags)) else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        guard FSEventStreamStart(s) else { FSEventStreamInvalidate(s); FSEventStreamRelease(s); return }
        stream = s
    }

    func changed(_ paths: [String], rescan: Bool) {
        // FSEvents reports physical paths, so a snapshots folder reached through a symbolic link is compared by its physical path
        let sessions = canonical(claudeSessionsDir)
        // Some events were lost or a folder was replaced, so everything is read again
        if rescan {
            store.load()
            rescanCodex()
        } else if paths.contains(where: { $0.hasPrefix(sessions) || $0.hasSuffix("/claude.json") }) {
            store.reloadClaude()
        }
        // Of the two watched folders, only the Codex one holds `.jsonl` files, wherever `CODEX_HOME` puts it
        let logs = Set(paths.filter { $0.hasSuffix(".jsonl") })
        if !logs.isEmpty { readCodex { logs.compactMap { file in codexLimits(in: file).map { (file, $0) } } } }
        render()
    }
}
