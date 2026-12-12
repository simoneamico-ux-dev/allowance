/* DESIGN ------------------------------------------------------------------
 * What the user sees, decided in one place: whether the item shows the services,
 * the rings or nothing, which readings are current, and the words for each case.
 * The bar, the menu and VoiceOver all read the same state, so they can never
 * disagree. Nothing here touches AppKit or the clock: the time is a parameter,
 * which keeps every decision testable.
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
 * when it is over three minutes old and either two checks in a row have failed or
 * none can run for lack of network, so a single hiccup never flips it. The last
 * values and their age stay in the menu.
 */
let staleAfter: TimeInterval = 180
func isCurrent(age: TimeInterval, offline: Bool, failures: Int) -> Bool { age <= staleAfter || !(offline || failures >= 2) }

// What the rings say when no service has numbers to show
enum Neutral { case checking, offline, noData }

// What the item knows about one service
struct Reading {
    let service: Service, usage: Usage
    var current = true
}

enum ItemState {
    case hidden
    case neutral(Neutral)
    case services([Reading])
}

// The services with numbers to show, in the order of the bar
func readings(_ usage: [Service: Usage], current: (Service) -> Bool) -> [Reading] {
    Service.allCases.compactMap { s in usage[s].flatMap { $0.visible ? Reading(service: s, usage: $0, current: current(s)) : nil } }
}

// Rings while the first checks run and for the neutral minute after, nothing once that is over
func itemState(_ readings: [Reading], offline: Bool, checking: Bool, neutralShown: Bool) -> ItemState {
    if !readings.isEmpty { return .services(readings) }
    guard checking || neutralShown else { return .hidden }
    return .neutral(offline ? .offline : checking ? .checking : .noData)
}

// The bar is redrawn only when what you see changes, a bar going from empty to a hair included
func barSignature(_ state: ItemState) -> String {
    switch state {
    case .hidden: return ""
    case .neutral: return "neutral"
    case let .services(readings):
        return readings.map { r in
            r.service.rawValue + (r.current ? [r.usage.session, r.usage.weekly].map { pct($0) + (($0?.used ?? 0) > 0 ? "+" : "") }.joined() : "-")
        }.joined()
    }
}

// An open menu cannot be rebuilt: when its shape changes, the new one waits for the next opening
func menuShape(_ state: ItemState, offline: Bool) -> String {
    switch state {
    case .hidden: return ""
    case let .neutral(kind): return "\(kind)"
    case let .services(readings):
        return readings.map { $0.service.rawValue + ($0.current ? "" : "-") }.joined(separator: ",") + (offline ? " offline" : "")
    }
}

func staleness(_ usage: Usage, now: Date = Date()) -> String {
    String(format: L("Not updated for %@"), duration(now.timeIntervalSince(usage.updated ?? now)))
}

func spoken(_ kind: Neutral) -> String {
    switch kind {
    case .checking: return L("Checking usage limits…")
    case .offline: return L("No Internet connection")
    case .noData: return L("No usage data")
    }
}

// What VoiceOver reads for the item
func spoken(_ state: ItemState, now: Date = Date()) -> String {
    switch state {
    case .hidden: return ""
    case let .neutral(kind): return spoken(kind)
    case let .services(readings):
        return readings.map { r in
            r.current ? "\(r.service.name): \(L("5-hour limit")) \(pct(r.usage.session)), \(L("Weekly")) \(pct(r.usage.weekly))"
                      : "\(r.service.name): \(L("Not available")), \(staleness(r.usage, now: now))"
        }.joined(separator: ". ")
    }
}

// The one wake-up the item needs: a reset, the end of the start or of the neutral minute, or a watched reading turning stale
func nextRender(after now: Date, usage: [Service: Usage], neutralUntil: Date, checkingUntil: Date?, watched: [Service]) -> Date? {
    var next = usage.values.flatMap(\.limits).compactMap(\.resets).filter { $0 > now }
    if neutralUntil > now { next.append(neutralUntil) }
    if let checkingUntil, checkingUntil > now { next.append(checkingUntil) }
    for s in watched { if let stale = usage[s]?.updated?.addingTimeInterval(staleAfter), stale > now { next.append(stale) } }
    return next.min()
}
