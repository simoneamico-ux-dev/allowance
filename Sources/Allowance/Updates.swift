/* DESIGN ------------------------------------------------------------------
 * When to ask: FSEvents for the files the tools write, a live check every two
 * minutes while the Mac is in use and the network is there, and right away when
 * the network comes back. A reading begun for folders no longer followed is
 * dropped when it arrives.
 * ------------------------------------------------------------------------- */

import Cocoa

extension AppDelegate {
    // Asked again every 6 hours, so a change in the shell profile arrives without a restart; an incomplete answer in 15 minutes
    func resolve(_ then: @escaping () -> Void = {}) {
        guard !resolving else { return }
        resolving = true
        resolveTools { found in
            MainActor.assumeIsolated {
                self.resolving = false
                var tools = found
                if tools.answered { saveHomes(tools.homes) } else { tools.homes = savedHomes() ?? Homes() }
                self.nextResolve = Date().addingTimeInterval(tools.answered ? 6 * 3600 : 900)
                self.tools = tools
                self.follow(tools.homes)
                if tools.answered { self.linkBundledStatusLine() }
                then()
            }
        }
    }

    // Where Claude Code and Codex live; a change moves everything with them
    func follow(_ new: Homes) {
        guard following != new else { return }
        following = new
        homes = new
        generation += 1
        fetching.removeAll()
        watch()
        store.reloadClaude()
        rescanCodex()
        render()
    }

    // Only for folders known from a complete answer of the shell, never for a guess
    func linkBundledStatusLine() {
        if let script = Bundle.main.path(forResource: "statusline", ofType: "sh") { linkStatusLine(script) }
    }

    @objc func screensSlept() { screensAsleep = true }
    @objc func screensWoke() { screensAsleep = false; refreshIfEligible() }
    @objc func woke() { refreshIfEligible() }

    @objc func clockChanged() {
        store.load()
        render()
        refreshIfEligible()
    }

    @objc func reopened() {
        if store.visibleServices().isEmpty { neutralUntil = Date().addingTimeInterval(60) }
        render()
        item.button?.performClick(nil)
    }

    // macOS says when the network goes and when it comes back: nothing to poll, and a check the moment it returns
    func networkChanged(_ up: Bool) {
        guard offline == up else { return }
        offline = !up
        if up {
            if eligible() { refreshAll() }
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

    var isChecking: Bool { !checking.isEmpty && !offline && Date() < checkingUntil }
    var neutralKind: Neutral { offline ? .offline : isChecking ? .checking : .noData }

    func current(_ service: Service) -> Bool { isCurrent(age: store.age(service), offline: offline, failed: failed.contains(service)) }

    // How old the last numbers are, for the menu and VoiceOver
    func staleness(_ service: Service) -> String {
        String(format: L("Not updated for %@"), duration(Date().timeIntervalSince(store.usage[service]?.updated ?? Date())))
    }

    // With the screen off or the Mac idle nobody looks at the bar
    func eligible() -> Bool {
        !screensAsleep && CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) < 600
    }

    func refreshIfEligible() {
        guard eligible(), Date().timeIntervalSince(lastAutoRefresh) > 30 else { return }
        lastAutoRefresh = Date()
        refreshAll()
    }

    // While you use a service the reading already arrives for free
    @objc func liveTick() {
        guard eligible() else { return }
        if Date() >= nextResolve { resolve() }
        // Fresh readings from files skip the live check, but an account switch must still be noticed within 10 minutes
        for service in [Service.codex, .claude] where store.age(service) >= 100 || Date().timeIntervalSince(lastLive[service] ?? .distantPast) >= 600 {
            refresh(service)
        }
    }

    @objc func refreshAll() {
        refresh(.codex)
        refresh(.claude)
    }

    func refresh(_ service: Service) {
        guard let tools, !offline, !fetching.contains(service) else { return }
        // A tool that moved since I found it: I look for it again instead of failing forever
        if let exe = service == .codex ? tools.codex : tools.claude, !FileManager.default.isExecutableFile(atPath: exe) {
            resolve()
            return
        }
        lastLive[service] = Date()
        fetching.insert(service)
        let fetch = service == .codex ? fetchCodexLive : fetchClaudeLive, current = generation
        fetch(tools) { live in
            MainActor.assumeIsolated {
                guard self.generation == current else { return }
                self.fetching.remove(service)
                switch live {
                case .limits, .noLimits: self.failed.remove(service)
                case .accountOnly, .failed: self.failed.insert(service)
                }
                self.store.apply(live, to: service)
                self.checked(service)
                self.render()
            }
        }
    }

    func rescanCodex() {
        let dir = codexDir, since = store.cutoff(.codex), current = generation
        work.async {
            let found = latestCodex(in: dir, after: since)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.generation == current else { return }
                    if let found { self.store.storeCodex(found.json, from: found.file) }
                    self.render()
                }
            }
        }
    }

    func watch() {
        if let old = stream {
            FSEventStreamStop(old)
            FSEventStreamInvalidate(old)
            FSEventStreamRelease(old)
            stream = nil
        }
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
        let logs = Set(paths.filter { $0.hasSuffix(".jsonl") }), current = generation
        if !logs.isEmpty {
            work.async {
                let found = logs.compactMap { file in codexLimits(in: file).map { (file, $0) } }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard self.generation == current else { return }
                        for (file, json) in found { self.store.storeCodex(json, from: file) }
                        self.render()
                    }
                }
            }
        }
        render()
    }
}
