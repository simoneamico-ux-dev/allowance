/* DESIGN ------------------------------------------------------------------
 * The menu explains what the bar shows, that is the limits with their reset
 * times, or why there are none. An open menu can't be rebuilt, so I chose that
 * while it stays open only its texts change, ages and countdowns included.
 * ------------------------------------------------------------------------- */

import Cocoa

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        let now = Date()
        refresh { (checks[$0] ?? Checks()).dueOnOpen(age: store.age($0, at: now), at: now) }
        // While the menu stays open, the ages and reset times follow the clock, updated every minute
        let t = Timer(timeInterval: 60, repeats: true) { _ in MainActor.assumeIsolated { self.updateOpenMenu() } }
        RunLoop.main.add(t, forMode: .common)
        menuTimer = t
    }

    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
        menuTimer?.invalidate()
        menuTimer = nil
    }

    var rowFont: NSFont { .monospacedDigitSystemFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .regular) }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        rows = [:]
        notes = [:]
        let now = Date(), state = state(at: now, neutralShown: true)
        menuComposition = menuShape(state, offline: offline)
        // An update that couldn't install itself leads to the releases page, at the top, where it's seen
        if manualUpdate {
            let row = NSMenuItem(title: String(format: L("Update %@ Manually…"), "Allowance"), action: #selector(openReleases), keyEquivalent: "")
            row.target = self
            menu.addItem(row)
            menu.addItem(.separator())
        }
        func header(_ text: String) {
            menu.addItem(textRow(str(text, .systemFont(ofSize: 11, weight: .semibold), .secondaryLabelColor), top: 5, bottom: 3).item)
        }
        func note(_ text: String) -> NSTextField {
            let row = textRow(str(text, .systemFont(ofSize: 11), .secondaryLabelColor), top: 1, bottom: 3)
            menu.addItem(row.item)
            return row.label
        }
        switch state {
        case .hidden:
            break
        case let .neutral(kind):
            header(spoken(kind))
            switch kind {
            case .checking: break
            case .offline: menu.addItem(textRow(str(L("Limits will appear when the connection is back."), rowFont)).item)
            case .noData:
                menu.addItem(textRow(str(L("Open Claude Code or Codex with a plan to see the limits here."), rowFont)).item)
                // An update left to the user keeps the item in the bar, so here the menu doesn't announce that the item will hide
                if !manualUpdate { menu.addItem(textRow(str(L("This item hides in a minute."), rowFont)).item) }
            }
        case let .services(readings):
            // Without a connection the menu puts the cause first and a reminder last, because other devices may have
            // used the same limits in the meantime.
            let offlineNote = offline && readings.contains { !$0.current }
            if offlineNote {
                header(L("No Internet connection"))
                menu.addItem(.separator())
            }
            for (i, r) in readings.enumerated() {
                if i > 0 { menu.addItem(.separator()) }
                header(r.service.name)
                if !r.current { notes[r.service] = note(staleness(r.usage, now: now)) }
                let session = textRow(info("5-hour limit", r.usage.session, at: now)), weekly = textRow(info("Weekly", r.usage.weekly, at: now))
                menu.addItem(session.item)
                menu.addItem(weekly.item)
                rows[r.service] = (session.label, weekly.label)
            }
            if offlineNote {
                menu.addItem(.separator())
                _ = note(L("Usage on other devices may be higher."))
            }
        }
        menu.addItem(.separator())
        // Shown only when the menu opens with Option held, next to Uninstall, and only in the copies that update themselves
        if isPublished && optionHeld() {
            let automatic = NSMenuItem(title: L("Automatic Updates"), action: #selector(toggleAutomaticUpdates), keyEquivalent: "")
            automatic.target = self
            automatic.state = prefs.bool(forKey: "automaticUpdatesOff") ? .off : .on
            menu.addItem(automatic)
        }
        menu.addItem(NSMenuItem(title: String(format: L("Quit %@"), "Allowance"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        // An alternate item that takes the place of "Quit" while Option is held
        let remove = NSMenuItem(title: String(format: L("Uninstall %@…"), "Allowance"), action: #selector(uninstall), keyEquivalent: "q")
        remove.keyEquivalentModifierMask = [.command, .option]
        remove.isAlternate = true
        remove.target = self
        menu.addItem(remove)
    }

    // Rebuilding the open menu left an empty space under "Quit", so only the texts change, and only while the shape stays the same
    func updateOpenMenu(at now: Date = Date()) {
        guard menuOpen, menuShape(state(at: now, neutralShown: true), offline: offline) == menuComposition else { return }
        for (service, r) in rows {
            guard let u = store.usage[service] else { continue }
            r.session.attributedStringValue = info("5-hour limit", u.session, at: now)
            r.weekly.attributedStringValue = info("Weekly", u.weekly, at: now)
        }
        for (service, label) in notes {
            guard let u = store.usage[service] else { continue }
            label.attributedStringValue = str(staleness(u, now: now), .systemFont(ofSize: 11), .secondaryLabelColor)
        }
    }

    func info(_ label: String, _ l: Limit?, at now: Date) -> NSAttributedString {
        var text = "\(L(label)): \(pct(l, at: now))"
        if let r = l?.resets, r > now { text += " (\(resetPhrase(until: r, from: now)))" }
        return str(text, rowFont)
    }

    // On macOS 27 disabled items are dimmed even with an explicit color, while a view isn't highlighted and stays readable
    func textRow(_ text: NSAttributedString, top: CGFloat = 4, bottom: CGFloat = 4) -> (item: NSMenuItem, label: NSTextField) {
        let label = NSTextField(labelWithAttributedString: text)
        label.sizeToFit()
        let view = NSView(frame: NSRect(x: 0, y: 0, width: label.frame.width + rowInset * 2, height: label.frame.height + top + bottom))
        label.frame.origin = NSPoint(x: rowInset, y: bottom)
        label.autoresizingMask = [.width]
        view.autoresizingMask = [.width]
        view.addSubview(label)
        let item = NSMenuItem()
        item.view = view
        return (item, label)
    }
}
