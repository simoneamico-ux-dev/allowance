/* DESIGN ------------------------------------------------------------------
 * Whether the numbers of a service can be shown and when to ask for them again,
 * kept in one small value per service. The time is a parameter, so a whole
 * sequence of checks, failures and network changes can be played in a test,
 * second by second.
 * ------------------------------------------------------------------------- */

import Foundation

// Numbers older than this give way to dashes once something says they may be wrong
let staleAfter: TimeInterval = 180

struct Checks {
    // A clock correction invalidates both the start and the answer time
    var started: Date?
    var answered: Date?
    // Checks in a row that left the numbers unconfirmed
    var failures = 0
    // Dashes stay until an observation newer than this one arrives
    var doubted: Date?
    // The old timestamp may still be within the five minutes of skew allowed on disk
    var beforeCorrection: Date?

    /*
     * Fresh files let the service wait up to ten minutes between account checks.
     * Only the first failure shortens the wait, so a lasting outage never doubles
     * the requests. The wait starts with the answer, which can take 30 seconds.
     */
    func due(age: TimeInterval, at now: Date) -> Bool {
        let sinceStart = now.timeIntervalSince(started ?? .distantPast)
        let sinceAnswer = now.timeIntervalSince(answered ?? .distantPast)
        if sinceStart < 0 || sinceAnswer < 0 || sinceStart >= 600 { return true }
        return age >= 120 && sinceAnswer >= (failures == 1 ? 60 : 120)
    }

    // Opening the menu asks for numbers over 15 seconds old, at most once every 15 seconds
    func dueOnOpen(age: TimeInterval, at now: Date) -> Bool {
        age > 15 && !(0..<15).contains(now.timeIntervalSince(started ?? .distantPast))
    }

    mutating func start(at now: Date) { started = now }

    // Only numbers still fresh when the first check fails get a second try before the dashes
    mutating func finish(settled: Bool, reading: Date?, age: TimeInterval, at now: Date) {
        // The clock may have changed while the request was in flight
        if started == nil { started = now }
        answered = now
        if settled { failures = 0; return }
        failures += 1
        if age > staleAfter { doubt(reading, at: now) }
    }

    mutating func doubt(_ reading: Date?, at now: Date = Date()) {
        guard (reading?.timeIntervalSince(now) ?? 0) <= 300, !doubts(reading) else { return }
        doubted = reading ?? .distantPast
        beforeCorrection = nil
    }

    private func doubts(_ reading: Date?) -> Bool {
        guard let doubted else { return false }
        return (reading ?? .distantPast) <= doubted || reading == beforeCorrection
    }

    // Age alone says nothing about a Mac left idle. A lost connection or repeated failures do
    func current(reading: Date?, age: TimeInterval, offline: Bool) -> Bool {
        !doubts(reading) && (age <= staleAfter || !(offline || failures >= 2))
    }

    mutating func clockChanged(at now: Date = Date()) {
        started = nil
        answered = nil
        if let doubted, doubted > now {
            beforeCorrection = beforeCorrection ?? doubted
            self.doubted = now
        }
    }
}
