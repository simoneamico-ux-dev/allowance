/* DESIGN ------------------------------------------------------------------
 * Updates for the copies published on GitHub, built from Apple's own pieces with
 * no dependency. Once a day, counted from the last check, I read the number of
 * the latest build from a fixed address. If it is higher I download the disk
 * image, verify its Developer ID signature before opening it, copy the app out
 * and verify that too: our team, our identifier, notarized, the very build
 * announced. With the menu closed and the Mac idle for five minutes I hand over
 * to a copy of myself that waits for me to quit, swaps the two apps in a single
 * step and opens the new one; if macOS refuses it, the old one goes back.
 *
 * What cannot happen on its own becomes one menu row to the release page, whose
 * address is written here: a copy that is not the user's to replace, a build
 * that failed its checks. A network error only waits an hour. Copies built from
 * source never ask anything, and with the switch off nothing is asked at all.
 * ------------------------------------------------------------------------- */

import Cocoa

// The permanent identity of the app: install.sh and release.sh write the same identifier
let appIdentifier = "local.allowance"

enum Release {
    static let team = "TEAMID"
    static let page = URL(string: "https://github.com/simoneamico-ux-dev/allowance/releases")!
    static let build = URL(string: "https://github.com/simoneamico-ux-dev/allowance/releases/latest/download/build.txt")!
    static let image = URL(string: "https://github.com/simoneamico-ux-dev/allowance/releases/latest/download/Allowance.dmg")!
    // GitHub answers through hosts of its own: a redirect anywhere else ends the check
    static let hosts: Set<String> = ["github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com"]
    static let maxImage = 20_000_000
    #if PUBLIC_RELEASE
    static let built = true
    #else
    static let built = false
    #endif
}

// MARK: Checks that need no network

// Developer ID of our team and our identifier; what I install must be notarized too
func requirement(_ identifier: String, notarized: Bool = true) -> String {
    "anchor apple generic and identifier \"\(identifier)\""
        + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        + " and certificate leaf[subject.OU] = \"\(Release.team)\"" + (notarized ? " and notarized" : "")
}

func secRequirement(_ text: String) -> SecRequirement? {
    var requirement: SecRequirement?
    return SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess ? requirement : nil
}

// An app or a disk image on disk, every architecture and every nested piece
func verified(_ url: URL, satisfying text: String) -> Bool {
    var code: SecStaticCode?
    guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
          let requirement = secRequirement(text) else { return false }
    let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
    return SecStaticCodeCheckValidityWithErrors(code, flags, requirement, nil) == errSecSuccess
}

// Only a copy signed by our team asks for updates: one built from source never does
func publishedCopy() -> Bool {
    var me: SecCode?
    guard Release.built, SecCodeCopySelf([], &me) == errSecSuccess, let me,
          let requirement = secRequirement(requirement(appIdentifier, notarized: false)) else { return false }
    return SecCodeCheckValidity(me, [], requirement) == errSecSuccess
}

// A build number is a positive integer; anything else counts as no answer
func buildNumber(_ text: String?) -> Int? {
    guard let text, let n = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), n > 0 else { return nil }
    return n
}

func bundleInfo(_ app: URL) -> [String: Any] {
    NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
}

let currentBuild = buildNumber(Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? 0

// Our identifier and exactly the build announced
func bundleMatches(_ app: URL, build: Int) -> Bool {
    let info = bundleInfo(app)
    return info["CFBundleIdentifier"] as? String == appIdentifier && buildNumber(info["CFBundleVersion"] as? String) == build
}

// ...and our signature, notarized
func appMatches(_ app: URL, build: Int) -> Bool { bundleMatches(app, build: build) && verified(app, satisfying: requirement(appIdentifier)) }

// Once a day from the last check; a clock moved back is no reason to wait, an error waits an hour
func updateDue(now: Date, last: Date?, retry: Date?) -> Bool {
    if let retry, now < retry { return false }
    guard let last else { return true }
    return now.timeIntervalSince(last) >= 86_400 || last.timeIntervalSince(now) > 300
}

func trustedHop(_ url: URL?, hops: Int) -> Bool {
    guard hops <= 5, let url, url.scheme == "https", let host = url.host else { return false }
    return Release.hosts.contains(host)
}

// Replaced on its own only when it is the user's own copy, reached without links, in a folder the user can write
func replaceable(_ app: URL) -> Bool {
    var info = stat()
    return physical(app.path) == app.path && lstat(app.path, &info) == 0 && info.st_uid == getuid()
        && access(app.path, W_OK) == 0 && access(app.deletingLastPathComponent().path, W_OK) == 0
}

// The app on a verified image: a folder named Allowance.app, beside at most the usual link to /Applications
func imageApp(in root: URL) -> URL? {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return nil }
    for name in names where name != "Allowance.app" && !name.hasPrefix(".") {
        let link = try? FileManager.default.destinationOfSymbolicLink(atPath: root.appendingPathComponent(name).path)
        guard name == "Applications", link == "/Applications" else { return nil }
    }
    let app = root.appendingPathComponent("Allowance.app")
    var info = stat()
    guard lstat(app.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
    return app
}

// The new app takes the place of the old one in one step: the path is never empty, even if the Mac goes off
func swapApps(_ a: URL, _ b: URL) -> Bool { renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 }

// A system tool with fixed arguments and a deadline, called from a background queue
@discardableResult
func runSystemTool(_ path: String, _ arguments: [String], deadline: TimeInterval = 120) -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    let done = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in done.signal() }
    guard (try? process.run()) != nil else { return false }
    guard done.wait(timeout: .now() + deadline) == .success else {
        process.terminate()
        _ = done.wait(timeout: .now() + 5)
        return false
    }
    return process.terminationStatus == 0
}

// Verified before it is opened, read only and hidden while I copy the app out, the copy verified again
func prepare(image: URL, build: Int, in folder: URL) -> URL? {
    let mount = folder.appendingPathComponent("image"), copy = folder.appendingPathComponent("Allowance.app")
    guard verified(image, satisfying: requirement(appIdentifier + ".dmg")), (try? FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)) != nil,
          runSystemTool("/usr/bin/hdiutil", ["attach", image.path, "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, "-quiet"])
    else { return nil }
    defer { runSystemTool("/usr/bin/hdiutil", ["detach", mount.path, "-force", "-quiet"]) }
    guard let app = imageApp(in: mount), appMatches(app, build: build), runSystemTool("/usr/bin/ditto", [app.path, copy.path]) else { return nil }
    return appMatches(copy, build: build) ? copy : nil
}

/*
 * The last step runs from the old app once it has quit, as `Allowance
 * --finish-update`: it checks the new copy once more, swaps the two and opens the
 * new one. If macOS refuses to open it, the swap is undone, the old app opens
 * again and that build is not tried again on its own.
 */
func finishUpdate(staged: URL, installed: URL, pid: pid_t, build: Int, wait: TimeInterval = 30,
                  check: (URL, Int) -> Bool = appMatches, open: (URL) -> Bool = openApp) -> Bool {
    let started = Date()
    while kill(pid, 0) == 0 {
        guard Date().timeIntervalSince(started) < wait else { return false }
        usleep(100_000)
    }
    let folder = staged.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: folder) }
    guard bundleInfo(installed)["CFBundleIdentifier"] as? String == appIdentifier, check(staged, build), swapApps(staged, installed) else {
        _ = open(installed)
        return false
    }
    if open(installed) { return true }
    _ = swapApps(staged, installed)
    prefs.set(build, forKey: "failedBuild")
    prefs.synchronize()
    _ = open(installed)
    return false
}

func openApp(_ app: URL) -> Bool { runSystemTool("/usr/bin/open", ["-g", app.path], deadline: 60) }

// MARK: Network

// One download through GitHub's own hosts, with no cookies, cache or stored credentials, and a size limit
final class UpdateTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL, limit: Int, done: (URL?) -> Void
    private var hops = 0, saved: URL?
    private var session: URLSession?

    init(_ url: URL, to destination: URL, limit: Int, done: @escaping (URL?) -> Void) {
        self.destination = destination
        self.limit = limit
        self.done = done
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 300
        configuration.httpAdditionalHeaders = ["User-Agent": "Allowance"]
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session
        session.downloadTask(with: url).resume()
    }

    func cancel() { session?.invalidateAndCancel() }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        hops += 1
        completionHandler(trustedHop(request.url, hops: hops) ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > limit { downloadTask.cancel() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let size = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? Int) ?? nil
        guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200, let size, size <= limit,
              (try? FileManager.default.moveItem(at: location, to: destination)) != nil else { return }
        saved = destination
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        done(error == nil ? saved : nil)
    }
}

// MARK: Schedule

struct UpdateState {
    var cancel: (() -> Void)?
    var retry: Date?
    var staged: (app: URL, build: Int)?
    var manual = false
    // Bumped when updates are switched off: an answer that arrives later is dropped
    var run = 0
}

extension AppDelegate {
    var updatesOn: Bool { isPublished && !prefs.bool(forKey: "automaticUpdatesOff") }

    // The half minute tick, a wake and a network that comes back all land here
    func updateTick(at now: Date = Date()) {
        guard updatesOn else { return }
        if let staged = update.staged {
            if readyToInstall { install(staged) }
            return
        }
        let last = prefs.object(forKey: "lastUpdateCheck") as? Double
        guard networkUp == true, update.cancel == nil,
              updateDue(now: now, last: last.map { Date(timeIntervalSince1970: $0) }, retry: update.retry) else { return }
        let run = update.run, file = FileManager.default.temporaryDirectory.appendingPathComponent("allowance-build-\(UUID().uuidString)")
        update.cancel = download(Release.build, file, 64) { saved in
            let build = buildNumber(saved.flatMap { try? String(contentsOf: $0, encoding: .utf8) })
            try? FileManager.default.removeItem(at: file)
            DispatchQueue.main.async { MainActor.assumeIsolated { self.announced(build, run: run) } }
        }
    }

    // Nobody is using the Mac, and no menu, alert or check of mine is in the middle of something
    var readyToInstall: Bool {
        !menuOpen && NSApp?.modalWindow == nil && fetching.isEmpty && !resolving && idleSeconds() >= 300
    }

    func announced(_ build: Int?, run: Int) {
        guard run == update.run else { return }
        update.cancel = nil
        guard let build else {
            update.retry = Date().addingTimeInterval(3600)
            return
        }
        update.retry = nil
        let app = installedApp
        guard build > installedBuild else { return checkedUpdates(manual: false) }
        guard build != prefs.integer(forKey: "failedBuild"), replaceable(app),
              let folder = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        else { return checkedUpdates(manual: true) }
        let image = folder.appendingPathComponent("Allowance.dmg")
        update.cancel = download(Release.image, image, Release.maxImage) { saved in
            DispatchQueue.global(qos: .utility).async {
                let ready = saved.flatMap { prepare(image: $0, build: build, in: folder) }
                DispatchQueue.main.async { MainActor.assumeIsolated { self.prepared(ready, downloaded: saved != nil, build: build, folder: folder, run: run) } }
            }
        }
    }

    func prepared(_ app: URL?, downloaded: Bool, build: Int, folder: URL, run: Int) {
        guard run == update.run else {
            try? FileManager.default.removeItem(at: folder)
            return
        }
        update.cancel = nil
        if let app {
            update.staged = (app, build)
            checkedUpdates(manual: false)
            updateTick()
            return
        }
        try? FileManager.default.removeItem(at: folder)
        // A download cut short is tried again in an hour; a build that fails its checks is left to the user
        guard downloaded else {
            update.retry = Date().addingTimeInterval(3600)
            return
        }
        prefs.set(build, forKey: "failedBuild")
        checkedUpdates(manual: true)
    }

    func checkedUpdates(manual: Bool) {
        prefs.set(Date().timeIntervalSince1970, forKey: "lastUpdateCheck")
        update.manual = manual
        prefs.set(manual, forKey: "manualUpdate")
    }

    // I cannot replace the app I am running from while I run: a copy of myself finishes once I have quit
    func install(_ staged: (app: URL, build: Int)) {
        guard let executable = Bundle.main.executableURL else { return }
        let helper = Process()
        helper.executableURL = executable
        helper.arguments = ["--finish-update", staged.app.path, String(getpid()), String(staged.build)]
        update.staged = nil
        guard (try? helper.run()) != nil else {
            try? FileManager.default.removeItem(at: staged.app.deletingLastPathComponent())
            return checkedUpdates(manual: true)
        }
        NSApp.terminate(nil)
    }

    @objc func toggleAutomaticUpdates() {
        let off = !prefs.bool(forKey: "automaticUpdatesOff")
        prefs.set(off, forKey: "automaticUpdatesOff")
        if off { stopUpdates() } else { updateTick() }
    }

    // Switched off, Allowance is as it was before updates: nothing in flight, nothing waiting, no row
    func stopUpdates() {
        update.run += 1
        update.cancel?()
        update.cancel = nil
        update.retry = nil
        if let staged = update.staged { try? FileManager.default.removeItem(at: staged.app.deletingLastPathComponent()) }
        update.staged = nil
        update.manual = false
        prefs.set(false, forKey: "manualUpdate")
    }

    @objc func openReleases() { NSWorkspace.shared.open(Release.page) }
}
