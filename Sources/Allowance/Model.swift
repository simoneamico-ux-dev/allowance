/* DESIGN ------------------------------------------------------------------
 * This file holds the data Allowance works with, namely a usage window, the two
 * windows of a service, what a live check can answer, and the two services with
 * the colors of their rings in the app icon. I chose that a value that can't be
 * trusted never reaches the screen, so out-of-range percentages are treated as
 * missing, while for a reset more than 400 days away only the date is dropped
 * and the window is kept. A plan without the 5-hour window keeps a null in its
 * place, which only the live check writes, because the snapshots and the logs
 * can lack a window on any plan.
 * ------------------------------------------------------------------------- */

import Cocoa

// The two services in the order of the bar; the raw value (`rawValue`) names their files in the cache
enum Service: String, CaseIterable {
    case claude, codex

    var name: String { self == .claude ? "Claude" : "Codex" }
    // The rings of the app icon (Tools/appicon.swift)
    var color: NSColor {
        self == .claude ? NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1) : NSColor(srgbRed: 0.33, green: 0.38, blue: 1.0, alpha: 1)
    }
}

// A JSON true or false also becomes an NSNumber, but it's never a number to show
func number(_ any: Any?) -> NSNumber? {
    guard let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
    return n
}

struct Limit {
    var percent: Double
    let resets: Date?
    var observed: Date?
    var length: TimeInterval?
    // A window resets within its own length of when it was observed, so one with no known reset ends there at the latest
    var end: Date? { resets ?? observed.flatMap { seen in length.map { seen.addingTimeInterval($0) } } }
    func expired(at now: Date) -> Bool { end.map { $0 <= now } ?? false }
    func used(at now: Date) -> Double { expired(at: now) ? 0 : percent }

    // A damaged file must never reach `Int()`, which crashes the app with an infinite or too large value, so
    // out-of-range values are treated as missing.
    init?(_ any: Any?, window name: String? = nil, observed: Date? = nil) {
        guard let d = any as? [String: Any], let p = number(d["used_percentage"])?.doubleValue,
              p.isFinite, p >= 0, p <= 1000 else { return nil }
        percent = p
        if let r = (d["resets_at"] as? NSNumber)?.doubleValue, r.isFinite, abs(r - Date().timeIntervalSince1970) < 400 * 86400 {
            resets = Date(timeIntervalSince1970: r)
        } else {
            resets = nil
        }
        self.observed = observed
        length = name.flatMap { windowMinutes[$0] }.map { $0 * 60 }
    }
}

struct Usage {
    let session: Limit?, weekly: Limit?
    // The plan has no 5-hour window, as the live check said with a null in its place, so the week is all there is to show
    let noSession: Bool
    private let timestamp: Date?

    init(_ json: [String: Any]) {
        let seen = number(json["updated"]).map { Date(timeIntervalSince1970: $0.doubleValue) }
        // A window kept from an earlier reading brings its own date (see `Store.storeCodex`)
        func dated(_ key: String) -> Limit? {
            let own = number((json[key] as? [String: Any])?["observed"]).map { Date(timeIntervalSince1970: $0.doubleValue) }
            return Limit(json[key], window: key, observed: own ?? seen)
        }
        session = dated("session")
        weekly = dated("weekly")
        noSession = json["session"] is NSNull
        timestamp = seen
    }

    init(session: Limit?, weekly: Limit?, noSession: Bool = false) {
        self.session = noSession ? nil : session
        self.weekly = weekly
        self.noSession = noSession
        timestamp = nil
    }

    // The windows of the plan in the order of the bar, each with its numbers or nil when they're missing
    var windows: [Limit?] { noSession ? [weekly] : [session, weekly] }

    // Windows can come from different readings, each with its own date, and one that has reset needs no observing.
    // A record with no window still running, such as one that hides the service, keeps the date of its reading.
    func updated(at now: Date) -> Date? {
        limits.filter { !$0.expired(at: now) }.compactMap(\.observed).min() ?? timestamp
    }

    var limits: [Limit] { [session, weekly].compactMap { $0 } }
    func visible(at now: Date) -> Bool { limits.contains { !$0.expired(at: now) } }
}

// The account is an identifier and never a token, and it only serves to tell whether it changed
enum Live {
    case limits([String: Any], account: String?)
    case noLimits(account: String?)
    // An account without numbers, as when the live check of Claude is off, which is still enough to notice an account switch or a sign-out
    case accountOnly(String)
    case failed
}

func readJSON(_ path: String) -> [String: Any]? {
    guard let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber,
          size.intValue <= maxFileSize, let data = FileManager.default.contents(atPath: path) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

func parseDate(_ s: String?) -> Date? {
    guard let s else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: s)
}

/*
 * Only the two windows the providers document, 300 and 10,080 minutes. A server
 * may round them, so a gap of 5% either way is still accepted (15 and 504
 * minutes), while another group of limits, a daily one for example, is ignored
 * rather than given a wrong name.
 */
let windowMinutes: [String: Double] = ["session": 300, "weekly": 10080]
func window(_ minutes: Double) -> String? {
    windowMinutes.first { abs(minutes - $0.value) <= $0.value / 20 }?.key
}

func creationDate(_ path: String) -> Double {
    (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.creationDateKey]))?.creationDate?.timeIntervalSince1970 ?? 0
}

func now() -> Double { Date().timeIntervalSince1970 }
