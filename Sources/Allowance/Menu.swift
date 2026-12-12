/* DESIGN ------------------------------------------------------------------
 * The menu explains what the bar shows: the limits with their reset times, or why
 * there are none. An open menu cannot be rebuilt, so while it stays open only its
 * texts change, ages and countdowns included.
 * ------------------------------------------------------------------------- */

import Cocoa

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        if store.age("codex") > 15 { refresh("codex") }
        if store.age("claude") > 15 { refresh("claude") }
        // While the menu stays open, ages and reset times move with the clock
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

    // The shape of the menu: an open menu cannot be rebuilt, so when this changes the rows wait for the next opening
    func composition() -> String {
        let keys = store.visibleServices()
        guard !keys.isEmpty else { return "\(neutralKind)" }
        return keys.map { $0 + (current($0) ? "" : "-") }.joined(separator: ",") + (offline ? " offline" : "")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        rows = [:]
        notes = [:]
        menuComposition = composition()
        func header(_ text: String) {
            menu.addItem(textRow(str(text, .systemFont(ofSize: 11, weight: .semibold), .secondaryLabelColor), top: 5, bottom: 3).item)
        }
        func note(_ text: String) -> NSTextField {
            let row = textRow(str(text, .systemFont(ofSize: 11), .secondaryLabelColor), top: 1, bottom: 3)
            menu.addItem(row.item)
            return row.label
        }
        let keys = store.visibleServices()
        if keys.isEmpty {
            header(spoken(neutralKind))
            switch neutralKind {
            case .checking: break
            case .offline: menu.addItem(textRow(str(L("Limits will appear when the connection is back."), rowFont)).item)
            case .noData:
                menu.addItem(textRow(str(L("Open Claude Code or Codex with a plan to see the limits here."), rowFont)).item)
                menu.addItem(textRow(str(L("This item hides in a minute."), rowFont)).item)
            }
        }
        // Offline, the cause comes first and a reminder last: other devices may have used the same quota meanwhile
        let offlineNote = offline && keys.contains { !current($0) }
        if offlineNote {
            header(L("No Internet connection"))
            menu.addItem(.separator())
        }
        for (i, key) in keys.enumerated() {
            guard let s = sources.first(where: { $0.key == key }), let u = store.usage[key] else { continue }
            if i > 0 { menu.addItem(.separator()) }
            header(s.name)
            if !current(key) { notes[key] = note(staleness(key)) }
            let session = textRow(info("5-hour limit", u.session)), weekly = textRow(info("Weekly", u.weekly))
            menu.addItem(session.item)
            menu.addItem(weekly.item)
            rows[key] = (session.label, weekly.label)
        }
        if offlineNote {
            menu.addItem(.separator())
            _ = note(L("Usage on other devices may be higher."))
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: String(format: L("Quit %@"), "Allowance"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        // Alternate item: it replaces "Quit" while Option is held
        let remove = NSMenuItem(title: String(format: L("Uninstall %@…"), "Allowance"), action: #selector(uninstall), keyEquivalent: "q")
        remove.keyEquivalentModifierMask = [.command, .option]
        remove.isAlternate = true
        remove.target = self
        menu.addItem(remove)
    }

    // Rebuilding the open menu left a blank gap under "Quit": I only change the text of the rows
    func updateOpenMenu() {
        guard menuOpen, composition() == menuComposition else { return }
        for (key, r) in rows {
            guard let u = store.usage[key] else { continue }
            r.session.attributedStringValue = info("5-hour limit", u.session)
            r.weekly.attributedStringValue = info("Weekly", u.weekly)
        }
        for (key, label) in notes { label.attributedStringValue = str(staleness(key), .systemFont(ofSize: 11), .secondaryLabelColor) }
    }

    func info(_ label: String, _ l: Limit?) -> NSAttributedString {
        var text = "\(L(label)): \(pct(l))"
        if let r = l?.resets, r > Date() { text += " (\(resetPhrase(until: r)))" }
        return str(text, rowFont)
    }

    // On macOS 27 disabled items are dimmed even with an explicit color: a view does not highlight and stays readable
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
