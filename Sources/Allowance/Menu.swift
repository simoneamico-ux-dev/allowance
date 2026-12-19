/* DESIGN ------------------------------------------------------------------
 * The menu explains what the bar shows, that is the limits with their reset
 * times, or why there are none. On macOS 27 a menu rebuilt or resized while
 * it's open leaves its rows out of place, so I chose that the rows are decided
 * when it opens, each as wide as the longest text it may show, and that while
 * it stays open only their texts change. A service that appears in the
 * meantime, the first numbers included, joins at the next opening.
 * ------------------------------------------------------------------------- */

import Cocoa

// With digits of equal width, the widest countdowns and ages under 100 days, well past the longest window, which is a
// week, are hours and minutes, days and hours, and days and minutes, each with 2 digits.
func longestDurations(locale: Locale = uiLocale) -> [String] {
    [(0, 23, 59), (99, 23, 0), (99, 0, 59)].compactMap { durationFormatter(locale: locale).string(from: DateComponents(day: $0, hour: $1, minute: $2)) }
}

// The labels of a service in the open menu, and their texts
typealias ServiceLabels = (age: NSTextField, session: NSTextField, weekly: NSTextField)
typealias ServiceTexts = (age: String, session: String, weekly: String)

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

    // An item that had to hide while its menu was open hides now
    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
        menuTimer?.invalidate()
        menuTimer = nil
        render()
    }

    var rowFont: NSFont { .monospacedDigitSystemFont(ofSize: NSFont.menuFont(ofSize: 0).pointSize, weight: .regular) }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        rows = [:]
        neutralHeading = nil
        let now = Date()
        let heading = NSFont.systemFont(ofSize: 11, weight: .semibold)
        // An update that couldn't install itself leads to the releases page, at the top, where it's seen
        if manualUpdate {
            let row = NSMenuItem(title: String(format: L("Update %@ Manually…"), "Allowance"), action: #selector(openReleases), keyEquivalent: "")
            row.target = self
            menu.addItem(row)
            menu.addItem(.separator())
        }
        switch state(at: now, neutralShown: true) {
        case .hidden:
            break
        case let .neutral(kind):
            // The heading follows the state while the menu stays open, so it's as wide as the words of every state
            let words = sized(spoken(kind), heading, .secondaryLabelColor, fitting: [Neutral.checking, .offline, .noData].map { spoken($0) })
            neutralHeading = words
            menu.addItem(textRow(words, top: 5, bottom: 3))
            if kind == .noData {
                menu.addItem(textRow(sized(L("Open Claude Code or Codex with a plan to see the limits here."), rowFont)))
                // An update left to the user keeps the item in the bar, so here the menu doesn't announce that the item will hide
                if !manualUpdate { menu.addItem(textRow(sized(L("This item hides in a minute."), rowFont))) }
            }
        case let .services(readings):
            let spans = longestDurations(), ages = spans.map { String(format: L("Not updated for %@"), $0) } + [L("Not available")]
            for (i, r) in readings.enumerated() {
                if i > 0 { menu.addItem(.separator()) }
                let t = texts(r, at: now)
                let labels = (age: sized(t.age, .monospacedDigitSystemFont(ofSize: 11, weight: .regular), .secondaryLabelColor, fitting: ages),
                              session: sized(t.session, rowFont, fitting: spans.map { limitText("5-hour limit", "100%", resetPhrase($0)) }),
                              weekly: sized(t.weekly, rowFont, fitting: spans.map { limitText("Weekly", "100%", resetPhrase($0)) }))
                labels.age.alignment = .right
                menu.addItem(textRow(sized(r.service.name, heading, .secondaryLabelColor), trailing: labels.age, top: 5, bottom: 3))
                // A plan without the 5-hour window has only the week, and a change of plan shows at the next opening
                if !r.usage.noSession { menu.addItem(textRow(labels.session)) }
                menu.addItem(textRow(labels.weekly))
                show(t, in: labels)
                rows[r.service] = labels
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
        // An action of its own, because macOS 26 adds an image to the standard one and the text would no longer line up with the rows
        let quitItem = NSMenuItem(title: String(format: L("Quit %@"), "Allowance"), action: #selector(quitFromMenu), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        // An alternate item that takes the place of "Quit" while Option is held
        let remove = NSMenuItem(title: String(format: L("Uninstall %@…"), "Allowance"), action: #selector(uninstall), keyEquivalent: "q")
        remove.keyEquivalentModifierMask = [.command, .option]
        remove.isAlternate = true
        remove.target = self
        menu.addItem(remove)
    }

    // The rows chosen at opening, refreshed at every redraw and every minute, so the open menu says what the bar says
    func updateOpenMenu(at now: Date = Date()) {
        guard menuOpen else { return }
        var shown: [Service: Reading] = [:]
        switch state(at: now, neutralShown: true) {
        case .hidden: break
        case let .neutral(kind): neutralHeading?.stringValue = spoken(kind)
        case let .services(readings): for r in readings { shown[r.service] = r }
        }
        for (service, labels) in rows { show(texts(shown[service], at: now), in: labels) }
    }

    // A service that leaves the bar while the menu stays open (signed out, with no plan, or with all its windows reset)
    // keeps its rows, without its old numbers.
    func texts(_ r: Reading?, at now: Date) -> ServiceTexts {
        guard let r else { return (L("Not available"), info("5-hour limit", nil, at: now), info("Weekly", nil, at: now)) }
        return (r.current ? "" : staleness(r.usage, now: now), info("5-hour limit", r.usage.session, at: now), info("Weekly", r.usage.weekly, at: now))
    }

    // An empty age is hidden, so VoiceOver doesn't stop on it
    func show(_ t: ServiceTexts, in labels: ServiceLabels) {
        labels.age.stringValue = t.age
        labels.age.isHidden = t.age.isEmpty
        labels.session.stringValue = t.session
        labels.weekly.stringValue = t.weekly
    }

    func info(_ label: String, _ l: Limit?, at now: Date) -> String {
        limitText(label, pct(l, at: now), l?.resets.flatMap { $0 > now ? resetPhrase(until: $0, from: now) : nil })
    }

    func limitText(_ label: String, _ percent: String, _ reset: String?) -> String { "\(L(label)): \(percent)" + (reset.map { " (\($0))" } ?? "") }

    // A label as large as the longest of the texts it may show while the menu stays open
    func sized(_ text: String, _ font: NSFont, _ color: NSColor = .labelColor, fitting longest: [String] = []) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = font
        label.textColor = color
        var size = NSSize.zero
        for t in longest + [text] {
            label.stringValue = t
            label.sizeToFit()
            size = NSSize(width: max(size.width, label.frame.width), height: max(size.height, label.frame.height))
        }
        label.setFrameSize(size)
        return label
    }

    /*
     * On macOS 27 disabled items are dimmed even with an explicit color, while
     * a view isn't highlighted and stays readable. A trailing label takes the
     * space after the first one, so its text, aligned to the right, ends where
     * the menu puts the shortcuts, even when the menu is wider than the row.
     */
    func textRow(_ label: NSTextField, trailing: NSTextField? = nil, top: CGFloat = 4, bottom: CGFloat = 4) -> NSMenuItem {
        let gap: CGFloat = 20
        let width = rowInset * 2 + label.frame.width + (trailing.map { gap + $0.frame.width } ?? 0)
        let view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: max(label.frame.height, trailing?.frame.height ?? 0) + top + bottom))
        view.autoresizingMask = [.width]
        label.frame.origin = NSPoint(x: rowInset, y: bottom)
        view.addSubview(label)
        if let trailing {
            trailing.frame.origin = NSPoint(x: label.frame.maxX + gap, y: bottom)
            trailing.autoresizingMask = [.width]
            view.addSubview(trailing)
        } else {
            label.autoresizingMask = [.width]
        }
        let item = NSMenuItem()
        item.view = view
        return item
    }
}
