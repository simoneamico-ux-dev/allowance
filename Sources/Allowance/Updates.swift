/* DESIGN ------------------------------------------------------------------
 * When to ask: FSEvents for the files the tools write, a live check when the
 * numbers turn two minutes old while the Mac is in use and the network is there,
 * a minute after the answer of a first failure, and right away when the network
 * comes back. A reading begun for folders no longer followed is dropped when it
 * arrives, and no second request for a service starts while one is running.
 * ------------------------------------------------------------------------- */

import Cocoa

extension AppDelegate {
    // Asked again every 6 hours, so a change in the shell profile arrives without a restart; an incomplete answer in 15 minutes
    func resolve() {
        guard !resolving else { return }
        resolving = true
        resolveTools { found in
            MainActor.assumeIsolated {
                self.resolving = false
                var tools = found
                if tools.answered { saveHomes(tools.homes) } else { tools.homes = savedHomes() ?? Homes() }
                self.nextResolve = Date().addingTimeInterval(tools.answered ? 6 * 3600 : 900)
                self.resolved(tools)
                if tools.answered { self.linkBundledStatusLine() }
            }
        }
    }

    // On the first discovery the folders may already be known. Either way a synchronous answer counts just once
    func resolved(_ found: Tools) {
        let ask = tools == nil || following != found.homes
        tools = found
        follow(found.homes)
        if ask && eligible() { refreshAll() }
    }

    // Where Claude Code and Codex live; a change moves everything with them, the history of the checks included
    func follow(_ new: Homes) {
        guard following != new else {
            // A watch that could not start is tried again at every discovery, and reads once what it missed meanwhile
            if stream == nil {
                watch()
                if stream != nil { store.reloadClaude(); rescanCodex(); render() }
            }
            return
        }
        following = new
        homes = new
        // A request still running keeps its place, so no second one starts beside it: its answer is dropped when it ends
        generation += 1
        lastAutoRefresh = .distantPast
        store.noLimitsBefore.removeAll()
        watch()
        let previous = store.usage, now = Date()
        store.reloadClaude()
        // A saved reading still on screen after discovery must keep its dashes
        for s in Service.allCases {
            let same = previous[s] != nil && previous[s]?.updated(at: now) == store.usage[s]?.updated(at: now)
            let keep = same ? checks[s] : nil
            checks[s] = Checks(doubted: keep?.doubted ?? savedDoubt(s), beforeCorrection: keep?.beforeCorrection)
        }
        rescanCodex()
        render()
    }

    // Only for folders known from a complete answer of the shell, never for a guess
    func linkBundledStatusLine() {
        if let script = Bundle.main.path(forResource: "statusline", ofType: "sh") { linkStatusLine(script) }
    }

    @objc func screensSlept() { screensAsleep = true }
    // A wake redraws at once: a reset or a stale reading passed while asleep, even when no check may start
    @objc func screensWoke() { screensAsleep = false; render(); refreshIfEligible() }
    @objc func woke() { render(); refreshIfEligible(); updateTick() }

    @objc func clockChanged() {
        // The rings and the neutral minute count elapsed seconds, even across a correction of the wall clock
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
        if store.visibleServices().isEmpty { neutralUntil = Date().addingTimeInterval(60) }
        render()
        item?.button?.performClick(nil)
    }

    // macOS says when the network goes and when it comes back: nothing to poll, and a check the moment it returns
    func networkChanged(_ up: Bool) {
        guard networkUp != up else { return }
        let returning = offline
        networkUp = up
        if up {
            // While asleep we may have missed the very moment the numbers went stale
            let now = Date()
            for s in Service.allCases where returning && store.age(s, at: now) > staleAfter {
                checks[s, default: Checks()].doubt(store.usage[s]?.updated(at: now))
            }
            if eligible() { refreshAll() }
            updateTick()
        } else {
            for service in checking { checked(service) }
        }
        render()
    }

    // The start is over once every service has answered; with nothing to show, the rings explain why for a minute
    func checked(_ service: Service) {
        guard checking.remove(service) != nil, checking.isEmpty, store.visibleServices().isEmpty else { return }
        neutralUntil = Date().addingTimeInterval(60)
    }

    // While the Claude live check is off for the week nothing can confirm its numbers, as when offline
    func unchecked(_ service: Service) -> Bool { offline || (service == .claude && !claudeLiveAllowed()) }

    func current(_ service: Service, at now: Date) -> Bool {
        let reading = store.usage[service]?.updated(at: now)
        let current = (checks[service] ?? Checks()).current(reading: reading, age: store.age(service, at: now), offline: unchecked(service))
        if !current { checks[service, default: Checks()].doubt(reading, at: now) }
        return current
    }

    // With the screen off or the Mac idle nobody looks at the bar
    func eligible() -> Bool {
        !screensAsleep && idleSeconds() < 600
    }

    func refreshIfEligible() {
        // A clock moved back leaves the last time in the future: that is no reason to wait
        guard eligible(), !(0...30).contains(Date().timeIntervalSince(lastAutoRefresh)) else { return }
        lastAutoRefresh = Date()
        refreshAll()
    }

    // While you use a service the reading already arrives for free
    @objc func liveTick() {
        // Updates install precisely while the Mac is idle, so they come before the check that skips an idle Mac
        updateTick()
        guard eligible() else { return }
        if Date() >= nextResolve { resolve() }
        let now = Date()
        refresh { (checks[$0] ?? Checks()).due(age: store.age($0, at: now), at: now) }
    }

    @objc func refreshAll() { refresh { _ in true } }

    // A check for each service that needs one; the order they start in is not the order of the bar
    func refresh(where needed: (Service) -> Bool) {
        for service in [Service.codex, .claude] where needed(service) { refresh(service) }
    }

    func refresh(_ service: Service) {
        guard let tools, networkUp == true, !fetching.contains(service) else { return }
        // A tool that moved since I found it: I look for it again instead of failing forever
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
        let usage = store.usage[service], now = Date()
        checks[service, default: Checks()].finish(settled: settled, reading: usage?.updated(at: now), age: store.age(service, at: now), at: now)
        // A first failure gets its second try a minute after the answer, not at the next half-minute tick
        retryTimers[service]?.invalidate()
        retryTimers[service] = nil
        if checks[service]?.failures == 1 {
            let t = Timer(fireAt: now.addingTimeInterval(60), interval: 0, target: self, selector: #selector(liveTick), userInfo: nil, repeats: false)
            t.tolerance = 1
            RunLoop.main.add(t, forMode: .common)
            retryTimers[service] = t
        }
        checked(service)
        render()
    }

    // Dashes outlive a restart: the doubted reading is kept per service and configuration
    func doubtKey(_ service: Service) -> String {
        "doubted." + service.rawValue + ":" + canonical(service == .claude ? claudeHome : codexDir)
    }

    func savedDoubt(_ service: Service) -> Date? {
        (prefs.object(forKey: doubtKey(service)) as? Double).map { Date(timeIntervalSince1970: $0) }
    }

    func saveDoubts() {
        for s in Service.allCases {
            let key = doubtKey(s), value = checks[s]?.doubted?.timeIntervalSince1970
            if prefs.object(forKey: key) as? Double != value { prefs.set(value, forKey: key) }
        }
    }

    func rescanCodex() {
        let dir = codexDir, since = store.cutoff(.codex), excluded = store.excluded(.codex)
        readCodex { latestCodex(in: dir, after: since, excluding: excluded).map { [$0] } ?? [] }
    }

    // Logs are read off the main thread; what arrives for folders no longer followed is dropped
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
        // WatchRoot reports a watched folder moved or replaced, which the rescan below relies on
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
        // Events were dropped or a folder was replaced: I read everything again
        if rescan {
            store.load()
            rescanCodex()
        } else if paths.contains(where: { $0.hasPrefix(claudeSessionsDir) || $0.hasSuffix("/claude.json") }) {
            store.reloadClaude()
        }
        // Of the two folders I watch, only the Codex one holds .jsonl files, wherever CODEX_HOME puts it
        let logs = Set(paths.filter { $0.hasSuffix(".jsonl") })
        if !logs.isEmpty { readCodex { logs.compactMap { file in codexLimits(in: file).map { (file, $0) } } } }
        render()
    }
}
