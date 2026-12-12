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
 * readings the most recently observed one wins. When the account changes I set
 * a cutoff, so readings from sessions started before it are ignored. I follow
 * the configuration a new terminal would use, a folder moved with
 * CLAUDE_CONFIG_DIR or CODEX_HOME included, and never mix in another one.
 *
 * Anything unexpected is a temporary failure, never a change: an error or an
 * unknown format keeps the numbers I already have, and once they are over five
 * minutes old the bar shows a dash in their place while the menu says why and
 * how old they are, so an old number never passes for a current one. A service
 * disappears only when its account is gone, when the provider explicitly
 * reports no limits twice in a row, or when all its windows have expired.
 *
 * The cost follows a single rule: I listen where I can (FSEvents, no work while
 * idle), I ask only where I must (every 2 minutes while the screen is on and the
 * Mac is in use, plus when the menu opens) and I redraw only when what you see
 * changes. Every tool runs with a hard deadline, off the main thread.
 *
 * The app looks after itself: it registers as a login item on first launch and
 * links the Claude Code status line only if none is set, editing nothing it
 * does not own and respecting later choices made by the user.
 * ------------------------------------------------------------------------- */

import Cocoa
import Network
import ServiceManagement

let reopenNotification = Notification.Name("local.allowance.reopen")

final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = Store()
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let work = DispatchQueue(label: "local.allowance.work", qos: .utility)
    var tools: Tools?
    var resolving = false
    var nextResolve = Date.distantFuture
    var icons: [String: NSImage] = [:]
    var stream: FSEventStreamRef?
    var following: Homes?
    // Bumped when the followed folders change: a reading begun before is dropped on arrival
    var generation = 0
    var resetTimer: Timer?
    var lastDrawn = ""
    var fetching: Set<String> = []
    var lastAutoRefresh = Date.distantPast
    var lastLive: [String: Date] = [:]
    var screensAsleep = false
    var neutralUntil = Date.distantPast
    var hiding = false
    let network = NWPathMonitor()
    var offline = false
    // Services whose last live check brought no numbers: once their reading is old, it turns to dashes
    var failed: Set<String> = []
    // Every start shows the rings while the first answers arrive, for 30 seconds at most
    var checking: Set<String> = ["claude", "codex"]
    let checkingUntil = Date().addingTimeInterval(30)
    var menuOpen = false
    var menuTimer: Timer?
    var menuComposition = ""
    var rows: [String: (session: NSTextField, weekly: NSTextField)] = [:]
    var notes: [String: NSTextField] = [:]
    // Measured inside the menu on macOS 27: where the text of "Quit Allowance" starts
    let rowInset: CGFloat = 14

    func applicationDidFinishLaunching(_ note: Notification) {
        // Started at login and then double clicked: the running copy shows itself and this one leaves
        if NSRunningApplication.runningApplications(withBundleIdentifier: "local.allowance").contains(where: { $0 != .current }) {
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
        for s in sources {
            if let url = Bundle.main.url(forResource: s.key, withExtension: "png"), let img = NSImage(contentsOf: url) {
                icons[s.key] = trimmed(img)
            }
        }
        item.autosaveName = "allowance"
        item.button?.imagePosition = .imageOnly
        item.button?.setAccessibilityLabel("Allowance")
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        item.isVisible = false

        store.load()
        if let saved = savedHomes() {
            follow(saved)
            linkBundledStatusLine()
        }
        render()
        resolve { self.refreshAll() }
        network.pathUpdateHandler = { path in
            let up = path.status == .satisfied
            DispatchQueue.main.async { MainActor.assumeIsolated { self.networkChanged(up) } }
        }
        network.start(queue: work)

        let live = Timer(timeInterval: 120, target: self, selector: #selector(liveTick), userInfo: nil, repeats: true)
        live.tolerance = 20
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
        // The agent of earlier builds goes only once the new login item is in place
        if prefs.bool(forKey: "loginItemRegistered"),
           NSDictionary(contentsOfFile: legacyLaunchAgent)?["Label"] as? String == "local.allowance" {
            try? FileManager.default.removeItem(atPath: legacyLaunchAgent)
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

    @objc func render() {
        if !checking.isEmpty && Date() >= checkingUntil {
            checking.removeAll()
            if store.visibleServices().isEmpty { neutralUntil = Date().addingTimeInterval(60) }
        }
        let shown = sources.compactMap { s in
            store.usage[s.key].flatMap {
                $0.visible ? Shown(icon: icons[s.key], symbol: s.symbol, usage: $0, current: current(s.key), color: s.color) : nil
            }
        }
        let neutral = shown.isEmpty && (isChecking || neutralUntil > Date())
        // The status line rewrites its files often: I redraw only when what you see changes
        // A bar going from empty to a hair changes the picture even when the digits still read 0%
        let signature = neutral ? "neutral" : shown.map { s in
            s.symbol + (s.current ? [s.usage.session, s.usage.weekly].map { pct($0) + (($0?.used ?? 0) > 0 ? "+" : "") }.joined() : "-")
        }.joined()
        if signature != lastDrawn {
            lastDrawn = signature
            if neutral { show(ringsImage()) } else if shown.isEmpty { hide() } else { show(barImage(shown)) }
        }
        item.button?.setAccessibilityValue(neutral ? spoken(neutralKind) : shown.map(spoken).joined(separator: ". "))
        // A single wake-up: the next reset, the end of the start or of the neutral item, or a reading turning stale
        resetTimer?.invalidate()
        resetTimer = nil
        var next = store.usage.values.flatMap(\.limits).compactMap(\.resets).filter { $0 > Date() }
        if neutralUntil > Date() { next.append(neutralUntil) }
        if isChecking { next.append(checkingUntil) }
        for key in sources.map(\.key) where offline || failed.contains(key) {
            if let stale = store.usage[key]?.updated?.addingTimeInterval(300), stale > Date() { next.append(stale) }
        }
        if let soonest = next.min() {
            let t = Timer(fireAt: soonest.addingTimeInterval(1), interval: 0, target: self,
                          selector: #selector(render), userInfo: nil, repeats: false)
            t.tolerance = 30
            RunLoop.main.add(t, forMode: .common)
            resetTimer = t
        }
        updateOpenMenu()
    }

    // A dissolve, the transition Apple keeps even with Reduce Motion: the item fades in, fades out and changes picture softly
    func show(_ image: NSImage) {
        guard let button = item.button else { return }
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
        guard item.isVisible, !hiding, let button = item.button else { return }
        hiding = true
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; button.animator().alphaValue = 0 }) {
            MainActor.assumeIsolated {
                guard self.hiding else { return }
                self.hiding = false
                self.item.isVisible = false
                button.alphaValue = 1
            }
        }
    }

    func spoken(_ neutral: Neutral) -> String {
        switch neutral {
        case .checking: return L("Checking usage limits…")
        case .offline: return L("No Internet connection")
        case .noData: return L("No usage data")
        }
    }

    func spoken(_ s: Shown) -> String {
        guard let source = sources.first(where: { $0.symbol == s.symbol }) else { return "" }
        guard s.current else { return "\(source.name): \(L("Not available")), \(staleness(source.key))" }
        return "\(source.name): \(L("5-hour limit")) \(pct(s.usage.session)), \(L("Weekly")) \(pct(s.usage.weekly))"
    }
}

// Shared by the menu and by `Allowance --uninstall`; false when the status line could not be removed, so the app stays
func uninstallEverything() -> Bool {
    guard unlinkEverywhere() else { return false }
    try? SMAppService.mainApp.unregister()
    if NSDictionary(contentsOfFile: legacyLaunchAgent)?["Label"] as? String == "local.allowance" {
        try? FileManager.default.removeItem(atPath: legacyLaunchAgent)
    }
    try? FileManager.default.removeItem(atPath: cacheDir)
    prefs.removePersistentDomain(forName: "local.allowance")
    return true
}
