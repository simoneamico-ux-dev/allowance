/* DESIGN ------------------------------------------------------------------
 * The data Allowance works with: one usage window, the two windows of a service,
 * what a live check can answer, and the two services with the colors of their
 * rings in the app icon. A value I cannot trust never reaches the screen:
 * percentages out of range and resets years away count as missing.
 * ------------------------------------------------------------------------- */

import Cocoa

// The two services in the order of the bar; the raw value names their files in the cache
enum Service: String, CaseIterable {
    case claude, codex

    var name: String { self == .claude ? "Claude" : "Codex" }
    // Drawn only when the logo of the installed app is missing
    var symbol: String { self == .claude ? "✳︎" : "◎" }
    // The rings of the app icon (Tools/appicon.swift): Claude outside in terracotta, Codex inside in blue
    var color: NSColor {
        self == .claude ? NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1) : NSColor(srgbRed: 0.33, green: 0.38, blue: 1.0, alpha: 1)
    }
}

// A JSON true or false bridges to NSNumber too: it is never a number I can show
func number(_ any: Any?) -> NSNumber? {
    guard let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
    return n
}

struct Limit {
    var percent: Double
    let resets: Date?
    var observed: Date?
    func expired(at now: Date) -> Bool { resets.map { $0 <= now } ?? false }
    func used(at now: Date) -> Double { expired(at: now) ? 0 : percent }

    // A damaged file must never reach Int(): out of range values count as missing
    init?(_ any: Any?) {
        guard let d = any as? [String: Any], let p = number(d["used_percentage"])?.doubleValue,
              p.isFinite, p >= 0, p <= 1000 else { return nil }
        percent = p
        if let r = (d["resets_at"] as? NSNumber)?.doubleValue, r.isFinite, abs(r - Date().timeIntervalSince1970) < 400 * 86400 {
            resets = Date(timeIntervalSince1970: r)
        } else {
            resets = nil
        }
    }
}

struct Usage {
    let session: Limit?, weekly: Limit?
    private let timestamp: Date?

    init(_ json: [String: Any]) {
        session = Limit(json["session"])
        weekly = Limit(json["weekly"])
        timestamp = number(json["updated"]).map { Date(timeIntervalSince1970: $0.doubleValue) }
    }

    init(session: Limit?, weekly: Limit?) {
        self.session = session
        self.weekly = weekly
        timestamp = nil
    }

    // Merged windows have individual dates. Once one resets, its zero needs no observation
    func updated(at now: Date) -> Date? {
        timestamp ?? limits.filter { !$0.expired(at: now) }.compactMap(\.observed).min()
    }

    var limits: [Limit] { [session, weekly].compactMap { $0 } }
    func visible(at now: Date) -> Bool { limits.contains { !$0.expired(at: now) } }
}

// The account is an opaque identifier, never a token: it only tells me whether it changed
enum Live {
    case limits([String: Any], account: String?)
    case noLimits(account: String?)
    // An account with no numbers, as when the Claude live check is off: a switch or a sign out still counts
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
 * Only the two windows the providers document, 300 and 10 080 minutes. A server
 * may round them, so 5% either way still counts; another bucket, a daily one say,
 * is ignored rather than mislabeled.
 */
func window(_ minutes: Double) -> String? {
    if abs(minutes - 300) <= 15 { return "session" }
    if abs(minutes - 10080) <= 504 { return "weekly" }
    return nil
}

func creationDate(_ path: String) -> Double {
    (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.creationDateKey]))?.creationDate?.timeIntervalSince1970 ?? 0
}

func now() -> Double { Date().timeIntervalSince1970 }
