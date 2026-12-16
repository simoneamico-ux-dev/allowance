/* DESIGN ------------------------------------------------------------------
 * This file decides whether the numbers of a service can be shown and when to
 * ask for them again, and keeps it all in one small value per service. I chose
 * to pass the time as a parameter, so a whole sequence of checks, failures and
 * network changes can be replayed in a test, second by second.
 * ------------------------------------------------------------------------- */

import Foundation

// While the Mac is in use, the numbers of each service are asked for again when they turn this old
let checkEvery: TimeInterval = 60
// Past this age, 1 minute after the check that should have confirmed them, the numbers give way to dashes as soon as
// something says they may be wrong.
let staleAfter: TimeInterval = checkEvery + 60

struct Checks {
    // A clock correction voids both the start time and the time of the answer
    var started: Date?
    var answered: Date?
    // The checks in a row that left the numbers unconfirmed
    var failures = 0
    // The dashes stay until an observation newer than this arrives
    var doubted: Date?
    // The old time may still be within the 5 minutes of clock drift Allowance accepts for data on disk
    var beforeCorrection: Date?

    /*
     * When numbers arrive fresh from the files, the service can wait up to 10
     * minutes between one account check and the next. After a failure the next
     * try waits from the answer like any other check, so a lasting outage never
     * adds requests. The answer may take 30 seconds to arrive.
     */
    func due(age: TimeInterval, at now: Date) -> Bool {
        let sinceStart = now.timeIntervalSince(started ?? .distantPast)
        let sinceAnswer = now.timeIntervalSince(answered ?? .distantPast)
        if sinceStart < 0 || sinceAnswer < 0 || sinceStart >= 600 { return true }
        return age >= checkEvery && sinceAnswer >= checkEvery
    }

    // When the menu opens, numbers older than 15 seconds are asked for, at most once every 15 seconds
    func dueOnOpen(age: TimeInterval, at now: Date) -> Bool {
        age > 15 && !(0..<15).contains(now.timeIntervalSince(started ?? .distantPast))
    }

    mutating func start(at now: Date) { started = now }

    /*
     * Only numbers still fresh when the first check fails get a second try
     * before the dashes. A reading older than the start of the check wasn't
     * renewed by it, so an answer that brought only the other numbers counts
     * as a failure for that reading. Without a start, lost to a clock change
     * during the request, nothing shows what the answer renewed, so it counts
     * as a failure, which the next check clears.
     */
    mutating func finish(settled: Bool, reading: Date?, age: TimeInterval, at now: Date) {
        let renewed = started.map { (reading ?? .distantPast) >= $0 } ?? false
        if started == nil { started = now }
        answered = now
        if settled && renewed { failures = 0; return }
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

    // Age alone says nothing about a Mac left idle, while a lost connection or several failures in a row do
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
