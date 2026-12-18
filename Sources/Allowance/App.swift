/* DESIGN ------------------------------------------------------------------
 * Allowance shows the Claude and Codex usage limits in the menu bar, the 5-hour
 * window on top and the weekly one below. This file starts it, keeps its menu
 * bar item up to date and uninstalls it.
 *
 * I chose never to handle credentials, so Allowance asks the tools themselves
 * for the numbers (`claude -p "/usage"` and `codex app-server`) and picks them
 * up from the files the tools write while you use them. I chose to listen
 * wherever possible, with FSEvents (the service macOS uses to report that a
 * file changed), and to ask only where needed. I also chose that the app looks
 * after itself: it registers as a login item and links the Claude Code status
 * line only if there isn't one already.
 *
 * The rules live where the code applies them:
 * - checks and dashes in Checks.swift and Updates.swift
 * - snapshots and account switches in Store.swift
 * - Claude Code settings in ClaudeSettings.swift
 * - updates in AppUpdate.swift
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
    // A test replaces the search through the login shell, which would find the tools installed on this Mac
    var findTools: (@escaping (Tools) -> Void) -> Void = resolveTools
    var nextResolve = Date.distantFuture
    var lastResolve = Date.distantPast
    // The launch removes the old snapshots, and the clock removes them again every day, since the app can stay open for weeks
    var pruned = Date()
    var stream: FSEventStreamRef?
    var toolsStream: FSEventStreamRef?
    var toolFolders: Set<String> = []
    var awaitedFolders: Set<String> = []
    var absentAtSearch: Set<String> = []
    var toolsSince = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
    var following: Homes?
    // Goes up when the followed folders change, so a reading started before is dropped when it arrives
    var generation = 0
    var resetTimer: Timer?
    // The timer only looks at the clock, every 15 seconds, so a check starts within 20 seconds of being due
    lazy var clock: Timer = {
        let t = Timer(timeInterval: 15, target: self, selector: #selector(liveTick), userInfo: nil, repeats: true)
        t.tolerance = 5
        return t
    }()
    var update = UpdateState()
    lazy var isPublished = publishedCopy()
    var installedApp = Bundle.main.bundleURL
    var installedBuild = currentBuild
    // The macOS of this Mac, which a new build has to be for
    var macOS = ProcessInfo.processInfo.operatingSystemVersion
    var download: (URL, URL, Int, @escaping (Download) -> Void) -> () -> Void = { url, destination, limit, done in
        let transfer = UpdateTransfer(url, to: destination, limit: limit, done: done)
        return { transfer.cancel() }
    }
    var optionHeld = { NSEvent.modifierFlags.contains(.option) }
    // Starting the helper (the copy of the app that finishes an update after the app quits) and quitting: tests replace
    // them, so they never happen.
    var spawnHelper: (String, [String]) -> Bool = spawnDetached
    var quit: () -> Void = { NSApp.terminate(nil) }
    // Opening a page in the browser, which tests replace so it never happens
    var openPage: (URL) -> Void = { _ = NSWorkspace.shared.open($0) }
    var verifyApp: (URL, Int) -> Bool = appMatches
    // A test replaces it with a detach that hangs, as the disk tools do while the service macOS uses for disk images is stuck
    var detachImage: (URL, URL?) -> Bool = { detachAll($0, mount: $1) }
    // A test replaces it to look at what the app had already read and drawn at the moment it confirms
    var confirmLaunch: ([String], Int) -> Void = { confirmUpdate(arguments: $0, build: $1) }
    // The app on disk this run started from: the helper starts only while it's still there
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
    var checks: [Service: Checks] = [:]
    // At launch the rings (the small icon the item shows when it has no numbers) wait up to 30 seconds for the first answers
    var checking = Set(Service.allCases)
    var checkingUntil = Date().addingTimeInterval(30)
    var clockReference = (wall: Date(), steady: ContinuousClock.now)
    var menuOpen = false
    var menuTimer: Timer?
    // The labels of the open menu whose texts change while it stays open
    var rows: [Service: ServiceLabels] = [:]
    var neutralHeading: NSTextField?
    // Measured inside the menu on macOS 27, it's where the text of "Quit Allowance" starts
    let rowInset: CGFloat = 14

    func applicationDidFinishLaunching(_ note: Notification) {
        // Launched at login and then opened with a double-click: the copy already running shows itself and this one quits
        if NSRunningApplication.runningApplications(withBundleIdentifier: appIdentifier).contains(where: { $0 != .current }) {
            DistributedNotificationCenter.default().postNotificationName(reopenNotification, object: nil, deliverImmediately: true)
            NSApp.terminate(nil)
            return
        }
        /*
         * An app downloaded and opened without moving it runs from a temporary
         * copy (macOS calls this App Translocation, and it's the name the app
         * looks for in the path), so registering it as a login item would be
         * useless.
         */
        if Bundle.main.bundlePath.contains("/AppTranslocation/") {
            message(String(format: L("Move %@ to the Applications folder"), "Allowance"),
                    String(format: L("Drag %@.app to Applications and open it from there, so it can start on its own at every login."), "Allowance"))
            NSApp.terminate(nil)
            return
        }
        setupLoginItem()
        _ = launchID
        prefs.removeObject(forKey: "handoff")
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

        // The network state is asked first and on a queue of its own, so the answer doesn't wait behind a long file
        // read and the first check can start right away.
        network.pathUpdateHandler = { path in
            let up = path.status == .satisfied
            DispatchQueue.main.async { MainActor.assumeIsolated { self.networkChanged(up) } }
        }
        network.start(queue: DispatchQueue(label: "com.simoneamico.allowance.network", qos: .utility))
        showSaved(arguments: CommandLine.arguments)
        resolve()

        RunLoop.main.add(clock, forMode: .common)
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(woke), name: NSWorkspace.didWakeNotification, object: nil)
        nc.addObserver(self, selector: #selector(screensSlept), name: NSWorkspace.screensDidSleepNotification, object: nil)
        nc.addObserver(self, selector: #selector(screensWoke), name: NSWorkspace.screensDidWakeNotification, object: nil)
        nc.addObserver(self, selector: #selector(displayOptionsChanged),
                       name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(clockChanged), name: .NSSystemClockDidChange, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(reopened), name: reopenNotification, object: nil)
    }

    // The login item is registered only once, and from then on its switch in the login items of System Settings belongs to the user
    func setupLoginItem() {
        if !prefs.bool(forKey: "loginItemRegistered"),
           (try? SMAppService.mainApp.register()) != nil || SMAppService.mainApp.status == .enabled {
            prefs.set(true, forKey: "loginItemRegistered")
        }
    }

    /*
     * The numbers saved by the last run are shown before the first check. A
     * copy opened by an update confirms its launch only after reading them and
     * drawing them, so a version that fails there is swapped back for the
     * previous one.
     */
    func showSaved(arguments: [String]) {
        let saved = savedHomes()
        homes = saved ?? Homes()
        store.load()
        if let saved {
            follow(saved)
            linkBundledStatusLine()
        }
        render()
        confirmLaunch(arguments, installedBuild)
    }

    // A double-click in the Finder on the app already open arrives here instead of as a second launch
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

    @objc func quitFromMenu() { quit() }

    @objc func uninstall() {
        guard message(String(format: L("Uninstall %@?"), "Allowance"),
                      String(format: L("This removes the login item, the Claude Code status line linked by %@ and the cached data, then moves the app to the Trash."), "Allowance"),
                      confirm: L("Uninstall")) else { return }
        guard removeEverything() else {
            message(L("Uninstall failed"), L("The Claude Code settings could not be updated, so nothing was removed."))
            return
        }
        NSWorkspace.shared.recycle([Bundle.main.bundleURL]) { _, error in
            DispatchQueue.main.async {
                // The Trash can refuse, for example on a locked volume, and in that case the app is shown in the Finder
                // so it can be dragged by hand.
                if error != nil { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
                NSApp.terminate(nil)
            }
        }
    }

    /*
     * The watch on the files would create the cache again as soon as it
     * noticed it was gone, a reading still under way would save it, and an
     * update could put the app back, so all three stop in the same turn of the
     * main thread as the removal, before any of their events can arrive. From
     * then on no check or search for the tools starts and no doubt is saved,
     * since each of them would write again. When nothing was removed,
     * everything keeps going.
     */
    func removeEverything(_ remove: () -> Bool = uninstallEverything) -> Bool {
        guard remove() else { return false }
        stopWatching()
        generation += 1
        update.ended = true
        stopUpdates()
        return true
    }

    // MARK: Menu bar item

    // The menu forces the neutral minute (the one in which the rings stay to explain why there are no numbers), since
    // it opens only while the item is visible.
    func state(at now: Date, neutralShown: Bool? = nil) -> ItemState {
        let list = readings(store.usage, at: now) { self.current($0, at: now) }
        // An update left to the user keeps the item in the bar, so its row in the menu stays within reach
        return itemState(list, offline: offline, checking: !checking.isEmpty && now < checkingUntil,
                         neutralShown: neutralShown ?? (neutralUntil > now || manualUpdate))
    }

    @objc func render() { redraw(at: Date()) }

    func redraw(at now: Date, force: Bool = false) {
        if !checking.isEmpty && now >= checkingUntil {
            checking.removeAll()
            if store.visibleServices(at: now).isEmpty { neutralUntil = now.addingTimeInterval(60) }
        }
        // An open menu keeps the neutral minute, as the menu itself does, so old numbers give way to the rings and the
        // item hides once the menu closes.
        let state = state(at: now, neutralShown: menuOpen ? true : nil)
        // The status line rewrites its files often, so the item is redrawn only when what you see changes, or its colors do
        let signature = barSignature(state, at: now)
        if force || signature != lastDrawn {
            lastDrawn = signature
            switch state {
            case .hidden: hide()
            case .neutral: show(ringsImage())
            case let .services(readings): show(barImage(readings, at: now))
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
            // A long tolerance here would delay the dashes and keep the rings waiting another half minute, so I kept it at 2 seconds
            t.tolerance = 2
            RunLoop.main.add(t, forMode: .common)
            resetTimer = t
        }
        updateOpenMenu(at: now)
        saveDoubts()
    }

    // A dissolve, the transition macOS keeps even with Reduce Motion, so the item appears, disappears and changes image smoothly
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

// Shared by the menu and `Allowance --uninstall`; returns false when the status line couldn't be removed, and in that case the app stays
func uninstallEverything() -> Bool {
    guard unlinkEverywhere() else { return false }
    try? SMAppService.mainApp.unregister()
    try? FileManager.default.removeItem(atPath: cacheDir)
    prefs.removePersistentDomain(forName: appIdentifier)
    return true
}
