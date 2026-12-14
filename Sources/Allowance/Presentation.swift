/* DESIGN ------------------------------------------------------------------
 * This file decides in one place what the user sees: whether the item shows the
 * services, the rings or nothing, which readings are current and the words for
 * each case. I chose that a single instant decides visibility, percentages and
 * the next wake-up, so a reset or a change in freshness can't fall between the
 * image and the timer that updates it.
 * ------------------------------------------------------------------------- */

import Foundation

// The texts come from `Localizations/<lang>.lproj`, picked by macOS from the language of the Mac, and where a
// translation is missing English stays.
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

// Claude and ChatGPT both say how long until a reset, not at what time it happens, and Allowance does the same
func resetPhrase(until date: Date, from start: Date = Date(), locale: Locale = uiLocale) -> String {
    String(format: L("resets in %@"), duration(date.timeIntervalSince(start), locale: locale))
}

// What the rings say when no service has numbers to show
enum Neutral { case checking, offline, noData }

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
func readings(_ usage: [Service: Usage], at now: Date = Date(), current: (Service) -> Bool) -> [Reading] {
    Service.allCases.compactMap { s in usage[s].flatMap { $0.visible(at: now) ? Reading(service: s, usage: $0, current: current(s)) : nil } }
}

// The rings while the first checks run and for the neutral minute after them, nothing once it's over
func itemState(_ readings: [Reading], offline: Bool, checking: Bool, neutralShown: Bool) -> ItemState {
    if !readings.isEmpty { return .services(readings) }
    guard checking || neutralShown else { return .hidden }
    return .neutral(offline ? .offline : checking ? .checking : .noData)
}

// The bar is redrawn only when what you see changes, including a bar going from empty to a sliver
func barSignature(_ state: ItemState, at now: Date = Date()) -> String {
    switch state {
    case .hidden: return ""
    case .neutral: return "neutral"
    case let .services(readings):
        return readings.map { r in
            r.service.rawValue + (r.current ? [r.usage.session, r.usage.weekly].map { pct($0, at: now) + (($0?.used(at: now) ?? 0) > 0 ? "+" : "") }.joined() : "-")
        }.joined()
    }
}

// An open menu can't be rebuilt, so when its shape changes, the new one waits for the next opening
func menuShape(_ state: ItemState, offline: Bool) -> String {
    switch state {
    case .hidden: return ""
    case let .neutral(kind): return "\(kind)"
    case let .services(readings):
        return readings.map { $0.service.rawValue + ($0.current ? "" : "-") }.joined(separator: ",") + (offline ? " offline" : "")
    }
}

func staleness(_ usage: Usage, now: Date = Date()) -> String {
    String(format: L("Not updated for %@"), duration(now.timeIntervalSince(usage.updated(at: now) ?? now)))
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
            r.current ? "\(r.service.name): \(L("5-hour limit")) \(pct(r.usage.session, at: now)), \(L("Weekly")) \(pct(r.usage.weekly, at: now))"
                      : "\(r.service.name): \(L("Not available")), \(staleness(r.usage, now: now))"
        }.joined(separator: ". ")
    }
}

/*
 * The only wake-up the item needs: a reset, the end of the launch or of the
 * neutral minute, a watched reading (of a service no check can confirm at that
 * moment) that stops being current, or the next minute in the age of a reading
 * shown as dashes, so what VoiceOver reads keeps pace with the menu.
 */
func nextRender(after now: Date, usage: [Service: Usage], neutralUntil: Date, checkingUntil: Date?,
                watched: [Service], dashed: [Service] = []) -> Date? {
    var next = usage.values.flatMap(\.limits).compactMap(\.resets).filter { $0 > now }
    if neutralUntil > now { next.append(neutralUntil) }
    if let checkingUntil, checkingUntil > now { next.append(checkingUntil) }
    // At exactly 3 minutes the reading is still current, so the wake-up falls just past that boundary
    for s in watched {
        if let stale = usage[s]?.updated(at: now)?.addingTimeInterval(staleAfter), stale >= now { next.append(stale.addingTimeInterval(1)) }
    }
    for s in dashed {
        guard let updated = usage[s]?.updated(at: now) else { continue }
        let minutes = max(0, (now.timeIntervalSince(updated) / 60).rounded(.down))
        next.append(updated.addingTimeInterval((minutes + 1) * 60))
    }
    return next.min()
}
