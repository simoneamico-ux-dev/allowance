/* DESIGN ------------------------------------------------------------------
 * Allowance shows the Claude and Codex usage limits in the menu bar: for each
 * service its logo, the 5 hour window on top and the weekly window below, each
 * with a small bar and the percentage; a bar in its last tenth takes the color
 * of its service in the app icon.
 *
 * I chose never to handle credentials. I ask the tools themselves for the
 * numbers (`claude -p "/usage"` and `codex app-server`), which also see usage
 * from other devices and resets granted by the provider, and I collect them for
 * free from the files they write while you use them: the Claude Code status
 * line, one snapshot file per session, and the Codex session logs. Between two
 * readings the most recently observed usable window wins. On an account change I set
 * a cutoff, so readings from sessions started before it are ignored. I follow
 * the configuration a new terminal would use, a folder moved with
 * CLAUDE_CONFIG_DIR or CODEX_HOME included.
 *
 * Anything unexpected is a temporary failure, never a change: an error or an
 * unknown format keeps the numbers I already have. Once they are over three
 * minutes old a failed check, a missing connection or the weekly suspension of
 * the Claude check replaces them with dashes until new numbers arrive, even
 * across a restart. A failure on fresh numbers gets one more try a minute later.
 * Checks.swift keeps those rules and the schedule. A service disappears only when
 * its account is gone, when the provider explicitly reports no limits twice in a
 * row, or when all its windows have expired.
 *
 * The cost follows a single rule: I listen where I can (FSEvents, no work while
 * idle), I ask only where I must (when the numbers turn two minutes old while the
 * screen is on and the Mac is in use, and on opening the menu) and I redraw only
 * when what you see changes. Each tool has a deadline and answers on the main queue.
 *
 * The app looks after itself: it registers as a login item on first launch and
 * links the Claude Code status line only if none is set, editing nothing it
 * does not own and respecting later choices made by the user.
 * ------------------------------------------------------------------------- */

import Cocoa
import Network
import ServiceManagement

let reopenNotification = Notification.Name("com.simoneamico.allowance.reopen")

final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = Store()
    var item: NSStatusItem?
    let work = DispatchQueue(label: "com.simoneamico.allowance.work", qos: .utility)
    var tools: Tools?
    var resolving = false
    var nextResolve = Date.distantFuture
    var icons: [Service: NSImage] = [:]
    var stream: FSEventStreamRef?
    var following: Homes?
    // Bumped when the followed folders change: a reading begun before is dropped on arrival
    var generation = 0
    var resetTimer: Timer?
    var retryTimers: [Service: Timer] = [:]
    var update = UpdateState()
    lazy var isPublished = publishedCopy()
    var installedApp = Bundle.main.bundleURL
    var installedBuild = currentBuild
    var download: (URL, URL, Int, @escaping (Download) -> Void) -> () -> Void = { url, destination, limit, done in
        let transfer = UpdateTransfer(url, to: destination, limit: limit, done: done)
        return { transfer.cancel() }
    }
    var optionHeld = { NSEvent.modifierFlags.contains(.option) }
    // Starting the helper and quitting, replaced in the tests so that they never do either
    var spawnHelper: (String, [String]) -> Bool = spawnDetached
    var quit: () -> Void = { NSApp.terminate(nil) }
    var verifyApp: (URL, Int) -> Bool = appMatches
    // The app on disk I was started from: the helper starts only while it is still there
    lazy var launchID = FileID(installedApp)
    var lastDrawn = ""
    var fetching: Set<Service> = []
    var lastAutoRefresh = Date.distantPast
    var screensAsleep = false
    var idleSeconds = { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) }
    var neutralUntil = Date.distantPast
    var hiding = false
    let network = NWPathMonitor()
    var networkUp: Bool?
    var offline: Bool { networkUp == false }
    // When each service was checked, how it went, and whether its numbers are shown as dashes
    var checks: [Service: Checks] = [:]
    // At launch the rings wait up to 30 seconds for the first answers
    var checking = Set(Service.allCases)
    var checkingUntil = Date().addingTimeInterval(30)
    var clockReference = (wall: Date(), steady: ContinuousClock.now)
    var menuOpen = false
    var menuTimer: Timer?
    var menuComposition = ""
    var rows: [Service: (session: NSTextField, weekly: NSTextField)] = [:]
    var notes: [Service: NSTextField] = [:]
    // Measured inside the menu on macOS 27: where the text of "Quit Allowance" starts
    let rowInset: CGFloat = 14

    func applicationDidFinishLaunching(_ note: Notification) {
        // Started at login and then double clicked: the running copy shows itself and this one leaves
        if NSRunningApplication.runningApplications(withBundleIdentifier: appIdentifier).contains(where: { $0 != .current }) {
            DistributedNotificationCenter.default().postNotificationName(reopenNotification, object: nil, deliverImmediately: true)
            NSApp.terminate(nil)
            return
        }
        // A downloaded app opened in place runs from a temporary copy: registering it for login would be useless
        if Bundle.main.bundlePath.contains("/AppTranslocation/") {
            message(String(format: L("Move %@ to the Applications folder"), "Allowance"),
                    String(format: L("Drag %@.app to Applications and open it from there, so it can start on its own at every login."), "Allowance"))
            NSApp.terminate(nil)
            return
        }
        setupLoginItem()
        _ = launchID
        prefs.removeObject(forKey: "handoff")
        for service in Service.allCases { icons[service] = serviceLogo(service) }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.item = item
        item.autosaveName = "allowance"
        item.button?.imagePosition = .imageOnly
        item.button?.setAccessibilityLabel("Allowance")
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        item.isVisible = false
        // Opened by an update: the helper waits for this to keep the new version
        confirmUpdate(arguments: CommandLine.arguments, build: installedBuild)

        // The network state comes first and on a queue of its own, so no check starts offline behind a long scan
        network.pathUpdateHandler = { path in
            let up = path.status == .satisfied
            DispatchQueue.main.async { MainActor.assumeIsolated { self.networkChanged(up) } }
        }
        network.start(queue: DispatchQueue(label: "com.simoneamico.allowance.network", qos: .utility))
        let saved = savedHomes()
        homes = saved ?? Homes()
        store.load()
        if let saved {
            follow(saved)
            linkBundledStatusLine()
        }
        render()
        resolve()

        // Every half minute I only look at the clock: a check runs when the numbers turn two minutes old
        let live = Timer(timeInterval: 30, target: self, selector: #selector(liveTick), userInfo: nil, repeats: true)
        live.tolerance = 10
        RunLoop.main.add(live, forMode: .common)
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(woke), name: NSWorkspace.didWakeNotification, object: nil)
        nc.addObserver(self, selector: #selector(screensSlept), name: NSWorkspace.screensDidSleepNotification, object: nil)
        nc.addObserver(self, selector: #selector(screensWoke), name: NSWorkspace.screensDidWakeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(clockChanged), name: .NSSystemClockDidChange, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(reopened), name: reopenNotification, object: nil)
    }

    // Registered once; afterwards the switch in System Settings > Login Items belongs to the user
    func setupLoginItem() {
        if !prefs.bool(forKey: "loginItemRegistered"),
           (try? SMAppService.mainApp.register()) != nil || SMAppService.mainApp.status == .enabled {
            prefs.set(true, forKey: "loginItemRegistered")
        }
    }

    // A double click on the running app in Finder arrives here rather than as a second launch
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        reopened()
        return false
    }

    @discardableResult
    func message(_ title: String, _ text: String, confirm: String? = nil) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        if let confirm {
            alert.addButton(withTitle: confirm)
            alert.addButton(withTitle: L("Cancel"))
        }
        return alert.runModal() == .alertFirstButtonReturn
    }

    @objc func uninstall() {
        guard message(String(format: L("Uninstall %@?"), "Allowance"),
                      String(format: L("This removes the login item, the Claude Code status line linked by %@ and the cached data, then moves the app to the Trash."), "Allowance"),
                      confirm: L("Uninstall")) else { return }
        update.ended = true
        stopUpdates()
        guard uninstallEverything() else {
            message(L("Uninstall failed"), L("The Claude Code settings could not be updated, so nothing was removed."))
            return
        }
        NSWorkspace.shared.recycle([Bundle.main.bundleURL]) { _, error in
            DispatchQueue.main.async {
                // The Trash can refuse, on a locked volume say: the app is shown in Finder to drag it there by hand
                if error != nil { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                NSApp.terminate(nil)
            }
        }
    }

    // MARK: Menu bar item

    // The state of the item now; the menu forces the neutral minute on, since it only opens while the item shows
    func state(at now: Date, neutralShown: Bool? = nil) -> ItemState {
        let list = readings(store.usage, at: now) { self.current($0, at: now) }
        // An update left to the user keeps the item in the bar, so its row can be reached
        return itemState(list, offline: offline, checking: !checking.isEmpty && now < checkingUntil,
                         neutralShown: neutralShown ?? (neutralUntil > now || manualUpdate))
    }

    @objc func render() { redraw(at: Date()) }

    func redraw(at now: Date) {
        if !checking.isEmpty && now >= checkingUntil {
            checking.removeAll()
            if store.visibleServices(at: now).isEmpty { neutralUntil = now.addingTimeInterval(60) }
        }
        let state = state(at: now)
        // The status line rewrites its files often: I redraw only when what you see changes
        let signature = barSignature(state, at: now)
        if signature != lastDrawn {
            lastDrawn = signature
            switch state {
            case .hidden: hide()
            case .neutral: show(ringsImage())
            case let .services(readings): show(barImage(readings, icons: icons, at: now))
            }
        }
        item?.button?.setAccessibilityValue(spoken(state, now: now))
        resetTimer?.invalidate()
        resetTimer = nil
        let watched = Service.allCases.filter { unchecked($0) || (checks[$0]?.failures ?? 0) >= 2 }
        var dashed: [Service] = []
        if case let .services(readings) = state { dashed = readings.filter { !$0.current }.map(\.service) }
        if let next = nextRender(after: now, usage: store.usage, neutralUntil: neutralUntil,
                                 checkingUntil: checking.isEmpty ? nil : checkingUntil, watched: watched, dashed: dashed) {
            let t = Timer(fireAt: next, interval: 0, target: self, selector: #selector(render), userInfo: nil, repeats: false)
            // A long tolerance here delays the dashes and keeps the rings waiting for another half minute
            t.tolerance = 2
            RunLoop.main.add(t, forMode: .common)
            resetTimer = t
        }
        updateOpenMenu(at: now)
        saveDoubts()
    }

    // A dissolve, the transition Apple keeps even with Reduce Motion: the item fades in, fades out and changes picture softly
    func show(_ image: NSImage) {
        guard let item, let button = item.button else { return }
        hiding = false
        button.wantsLayer = true
        if item.isVisible {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.25
            button.layer?.add(fade, forKey: "fade")
            button.image = image
            NSAnimationContext.runAnimationGroup { $0.duration = 0.25; button.animator().alphaValue = 1 }
        } else {
            button.image = image
            button.alphaValue = 0
            item.isVisible = true
            NSAnimationContext.runAnimationGroup { $0.duration = 0.3; button.animator().alphaValue = 1 }
        }
    }

    func hide() {
        guard let item, item.isVisible, !hiding, let button = item.button else { return }
        hiding = true
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; button.animator().alphaValue = 0 }) {
            MainActor.assumeIsolated {
                guard self.hiding else { return }
                self.hiding = false
                self.item?.isVisible = false
                button.alphaValue = 1
            }
        }
    }
}

// Shared by the menu and by `Allowance --uninstall`; false when the status line could not be removed, so the app stays
func uninstallEverything() -> Bool {
    guard unlinkEverywhere() else { return false }
    try? SMAppService.mainApp.unregister()
    try? FileManager.default.removeItem(atPath: cacheDir)
    prefs.removePersistentDomain(forName: appIdentifier)
    return true
}
