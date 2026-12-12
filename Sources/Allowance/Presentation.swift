/* DESIGN ------------------------------------------------------------------
 * The words and rules behind what the user sees: the language of the Mac,
 * durations, and when a reading may still be shown as current.
 * ------------------------------------------------------------------------- */

import Foundation

// Terms come from Localizations/<lang>.lproj, matched by macOS to the Mac's language; English is the fallback
func L(_ key: String) -> String { Bundle.main.localizedString(forKey: key, value: key, table: nil) }
let uiLocale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")

func duration(_ seconds: TimeInterval, locale: Locale = uiLocale) -> String {
    var cal = Calendar(identifier: .gregorian)
    cal.locale = locale
    let f = DateComponentsFormatter()
    f.calendar = cal
    f.unitsStyle = .abbreviated
    f.allowedUnits = [.day, .hour, .minute]
    f.maximumUnitCount = 2
    return f.string(from: max(60, seconds)) ?? ""
}

// Claude and ChatGPT both say how long until a reset, not at what time: I do the same
func resetPhrase(until date: Date, from start: Date = Date(), locale: Locale = uiLocale) -> String {
    String(format: L("resets in %@"), duration(date.timeIntervalSince(start), locale: locale))
}

/*
 * A percentage in the menu bar must be one the user can trust. A reading stays
 * while it is fresh, or while nothing says it went stale: it turns to dashes only
 * when it is over five minutes old and a check has failed or could not run for
 * lack of network, so a hiccup never flips it. The last values and their age stay
 * in the menu.
 */
func isCurrent(age: TimeInterval, offline: Bool, failed: Bool) -> Bool { age <= 300 || !(offline || failed) }

// What the rings say when no service has numbers to show
enum Neutral { case checking, offline, noData }
