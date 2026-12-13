/* DESIGN ------------------------------------------------------------------
 * Updates for the copies published on GitHub, built from Apple's own pieces with
 * no dependency. Once a day, counted from the last check, I read the number of
 * the latest build from a fixed address. If it is higher I download the disk
 * image, verify its Developer ID signature before opening it, copy the app out
 * and verify that too: our team, our identifier, notarized, the very build
 * announced. With the menu closed and the Mac idle for five minutes I hand over
 * to a copy of myself, in a session of its own, that waits for me to quit,
 * checks that the installed app is still mine, older and the user's to replace,
 * swaps the two apps in a single step and opens the new one. If the new one does
 * not stay running, the old one goes back.
 *
 * What cannot happen on its own becomes one menu row to the release page, whose
 * address is written here: a copy that is not the user's to replace, a build
 * that failed its checks, three attempts at a build that came to nothing. While
 * the row waits the item stays in the bar, even with nothing else to show. A
 * network error only waits an hour. Copies built from source never ask
 * anything, and with the switch off nothing is asked at all.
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

// Only a copy signed by our team asks for updates: one built from source never does. Checked without the network
func publishedCopy() -> Bool {
    var me: SecCode?
    guard Release.built, SecCodeCopySelf([], &me) == errSecSuccess, let me,
          let requirement = secRequirement(requirement(appIdentifier, notarized: false)) else { return false }
    return SecCodeCheckValidity(me, .noNetworkAccess, requirement) == errSecSuccess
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

// The app on a verified image, taken by its name: a real folder, not a link. The root of an image attached in
// the staging folder cannot be listed, and the image's signature already covers everything on it
func imageApp(in root: URL) -> URL? {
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
        // A tool that ignores the request to stop is ended for good
        process.terminate()
        if done.wait(timeout: .now() + 5) != .success {
            kill(process.processIdentifier, SIGKILL)
            _ = done.wait(timeout: .now() + 5)
        }
        return false
    }
    return process.terminationStatus == 0
}

// MARK: Staging

// Made by macOS on the volume of the app, so the two apps swap on one volume
func stagingFolder(for app: URL) -> URL? {
    try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
}

// A folder of mine holds only what I put there: the image, the folder it is attached at, the app
func isStaging(_ folder: URL) -> Bool {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return false }
    return Set(names).isSubset(of: ["Allowance.dmg", "image", "Allowance.app"])
}

// Removed piece by piece, never through an attached image; a folder holding anything else stays as it is
func clearStaging(_ folder: URL) {
    guard isStaging(folder) else { return }
    try? FileManager.default.removeItem(at: folder.appendingPathComponent("Allowance.dmg"))
    try? FileManager.default.removeItem(at: folder.appendingPathComponent("Allowance.app"))
    rmdir(folder.appendingPathComponent("image").path)
    rmdir(folder.path)
}

func isMountPoint(_ folder: URL) -> Bool {
    var inner = stat(), outer = stat()
    return stat(folder.path, &inner) == 0 && stat(folder.deletingLastPathComponent().path, &outer) == 0 && inner.st_dev != outer.st_dev
}

// A signature or an image that is not ours is rejected for good; anything else may go better in an hour
enum Preparation: Equatable { case ready(URL), rejected, failed }

// The image attached read only and hidden at a folder of mine, and detached on every path, even after an attach that ran out of time
func attached(_ image: URL, at mount: URL, _ body: (URL) -> Preparation) -> Preparation {
    let mounted = runSystemTool("/usr/bin/hdiutil", ["attach", image.path, "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, "-quiet"])
    let result = mounted && isMountPoint(mount) ? body(mount) : .failed
    for force in [false, true] where isMountPoint(mount) {
        runSystemTool("/usr/bin/hdiutil", ["detach", mount.path, "-quiet"] + (force ? ["-force"] : []))
    }
    // A volume left attached would stay hidden until the next restart: the attempt counts as failed
    return isMountPoint(mount) && result != .rejected ? .failed : result
}

// Verified before it is opened, the app on it verified, copied out and verified again. `going` turns false when updates are switched off
func prepare(image: URL, build: Int, in folder: URL, going: () -> Bool = { true }) -> Preparation {
    let mount = folder.appendingPathComponent("image"), copy = folder.appendingPathComponent("Allowance.app")
    guard verified(image, satisfying: requirement(appIdentifier + ".dmg")) else { return .rejected }
    guard going(), (try? FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)) != nil else { return .failed }
    return attached(image, at: mount) { root in
        guard let app = imageApp(in: root), bundleInfo(app)["CFBundleIdentifier"] as? String == appIdentifier,
              verified(app, satisfying: requirement(appIdentifier)) else { return .rejected }
        // Another build means the release changed after its number was read
        guard bundleMatches(app, build: build), going(), runSystemTool("/usr/bin/ditto", [app.path, copy.path]),
              appMatches(copy, build: build) else { return .failed }
        return .ready(copy)
    }
}

// MARK: The last step

/*
 * The last step runs from the old app once it has quit, as `Allowance
 * --finish-update`. While it waited the user may have installed another copy:
 * only my own app, older than the new one and still the user's to replace, is
 * swapped. The new app must still be running a few seconds after it opens;
 * otherwise the old one goes back. A build that does not install is not tried
 * again on its own, and the menu leads to the release page.
 */
func finishUpdate(staged: URL, installed: URL, pid: pid_t, build: Int, wait: TimeInterval = 30,
                  check: (URL, Int) -> Bool = appMatches, open: (URL) -> Bool = openApp) -> Bool {
    let folder = staged.deletingLastPathComponent()
    guard staged.lastPathComponent == "Allowance.app", folder.path != installed.deletingLastPathComponent().path, isStaging(folder) else { return false }
    let started = Date()
    while kill(pid, 0) == 0 {
        // The old app did not quit: it goes on as it is, and the update is left to the user
        guard Date().timeIntervalSince(started) < wait else {
            clearStaging(folder)
            return leftToUser(build)
        }
        usleep(100_000)
    }
    let info = bundleInfo(installed)
    guard info["CFBundleIdentifier"] as? String == appIdentifier else {
        clearStaging(folder)
        return false
    }
    guard (buildNumber(info["CFBundleVersion"] as? String) ?? 0) < build else {
        clearStaging(folder)
        _ = open(installed)
        return false
    }
    guard replaceable(installed), check(staged, build), swapApps(staged, installed) else {
        clearStaging(folder)
        leftToUser(build)
        _ = open(installed)
        return false
    }
    if open(installed) {
        clearStaging(folder)
        return true
    }
    leftToUser(build)
    // If even the swap back fails, nothing is deleted: the old app opens from where it waits
    guard swapApps(staged, installed) else {
        _ = open(staged)
        return false
    }
    clearStaging(folder)
    _ = open(installed)
    return false
}

@discardableResult
func leftToUser(_ build: Int) -> Bool {
    prefs.set(build, forKey: "failedBuild")
    prefs.set(build, forKey: "manualBuild")
    prefs.synchronize()
    return false
}

// Opened, and still running a few seconds later: a crash at launch, or another copy already running, would have ended it
func openApp(_ app: URL) -> Bool {
    guard runSystemTool("/usr/bin/open", ["-g", app.path], deadline: 60) else { return false }
    let executable = app.appendingPathComponent("Contents/MacOS/Allowance").path, started = Date()
    var seen: Date?
    while Date().timeIntervalSince(started) < 30 {
        if runningCopies(of: executable).isEmpty {
            if seen != nil { return false }
        } else if let seen, Date().timeIntervalSince(seen) >= 3 {
            return true
        } else if seen == nil {
            seen = Date()
        }
        usleep(200_000)
    }
    return false
}

// The processes running this executable, other than me
func runningCopies(of executable: String) -> [pid_t] {
    let target = physical(executable) ?? executable
    var pids = [pid_t](repeating: 0, count: 8192), path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let count = Int(proc_listallpids(&pids, Int32(MemoryLayout<pid_t>.size * pids.count)))
    return pids.prefix(max(count, 0)).filter { pid in
        pid > 0 && pid != getpid() && proc_pidpath(pid, &path, UInt32(path.count)) > 0 && String(cString: path) == target
    }
}

// The helper runs in a session of its own with none of my files open, so nothing that ends me ends it
func spawnDetached(_ path: String, _ arguments: [String]) -> Bool {
    var attributes: posix_spawnattr_t?, actions: posix_spawn_file_actions_t?
    posix_spawnattr_init(&attributes)
    posix_spawn_file_actions_init(&actions)
    defer {
        posix_spawnattr_destroy(&attributes)
        posix_spawn_file_actions_destroy(&actions)
    }
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
    for fd: Int32 in 0...2 { posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0) }
    let argv = ([path] + arguments).map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    var pid = pid_t()
    return posix_spawn(&pid, path, &actions, &attributes, argv, environ) == 0
}

// MARK: Network

// One download through GitHub's own hosts, with no cookies, cache or stored credentials, and a size limit
final class UpdateTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL, limit: Int, done: (URL?) -> Void
    private var hops = 0, saved: URL?
    private var session: URLSession?

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 300
        configuration.httpAdditionalHeaders = ["User-Agent": "Allowance"]
        return configuration
    }

    init(_ url: URL, to destination: URL, limit: Int, configuration: URLSessionConfiguration = UpdateTransfer.configuration(),
         done: @escaping (URL?) -> Void) {
        self.destination = destination
        self.limit = limit
        self.done = done
        super.init()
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
        // Stopped as soon as the size is known to be too large, announced or written
        if totalBytesWritten > limit || totalBytesExpectedToWrite > limit { downloadTask.cancel() }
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

// The generation of updates, also read on the queue that prepares an image: switching off moves it on
final class UpdateRun: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var current: Int { lock.withLock { value } }
    func next() { lock.withLock { value += 1 } }
}

struct UpdateState {
    var cancel: (() -> Void)?
    var retry: Date?
    var staged: (app: URL, build: Int)?
    // Attempts at one build that came to nothing: the third leaves it to the user until the next day
    var attempts: (build: Int, count: Int)?
    let run = UpdateRun()
}

extension AppDelegate {
    // The switch is read first: with updates off not even my own signature is examined
    var updatesOn: Bool { !prefs.bool(forKey: "automaticUpdatesOff") && isPublished }

    // A newer build the user has to install: the row at the top of the menu
    var manualUpdate: Bool { updatesOn && prefs.integer(forKey: "manualBuild") > installedBuild }

    // The half minute tick, a wake and a network that comes back all land here
    func updateTick(at now: Date = Date()) {
        guard updatesOn else { return }
        let last = (prefs.object(forKey: "lastUpdateCheck") as? Double).map { Date(timeIntervalSince1970: $0) }
        let due = updateDue(now: now, last: last, retry: update.retry)
        if let staged = update.staged {
            // A candidate a day old may have been superseded: it makes way for a new check
            guard due else {
                if readyToInstall { install(staged) }
                return
            }
            dropStaged()
        }
        guard networkUp == true, update.cancel == nil, due else { return }
        let run = update.run.current, file = FileManager.default.temporaryDirectory.appendingPathComponent("allowance-build-\(UUID().uuidString)")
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
        guard run == update.run.current else { return }
        update.cancel = nil
        guard let build else { return retryLater() }
        update.retry = nil
        let app = installedApp
        guard build > installedBuild else { return checkedUpdates(manual: nil) }
        guard build != prefs.integer(forKey: "failedBuild"), replaceable(app), let folder = stagingFolder(for: app)
        else { return checkedUpdates(manual: build) }
        let image = folder.appendingPathComponent("Allowance.dmg"), generation = update.run
        update.cancel = download(Release.image, image, Release.maxImage) { saved in
            DispatchQueue.global(qos: .utility).async {
                let going = { generation.current == run }
                let result = saved.map { going() ? prepare(image: $0, build: build, in: folder, going: going) : .failed } ?? .failed
                DispatchQueue.main.async { MainActor.assumeIsolated { self.prepared(result, build: build, folder: folder, run: run) } }
            }
        }
    }

    func prepared(_ result: Preparation, build: Int, folder: URL, run: Int) {
        guard run == update.run.current else { return clearStaging(folder) }
        update.cancel = nil
        switch result {
        case let .ready(app):
            update.staged = (app, build)
            update.attempts = nil
            checkedUpdates(manual: nil)
            updateTick()
        case .rejected:
            clearStaging(folder)
            prefs.set(build, forKey: "failedBuild")
            checkedUpdates(manual: build)
        case .failed:
            clearStaging(folder)
            let count = (update.attempts?.build == build ? update.attempts?.count ?? 0 : 0) + 1
            update.attempts = count < 3 ? (build, count) : nil
            if count < 3 { retryLater() } else { checkedUpdates(manual: build) }
        }
    }

    func retryLater() { update.retry = Date().addingTimeInterval(3600) }

    // The day's check is done; a build left to the user becomes the menu row, and keeps the item in the bar
    func checkedUpdates(manual build: Int?) {
        prefs.set(Date().timeIntervalSince1970, forKey: "lastUpdateCheck")
        if let build { prefs.set(build, forKey: "manualBuild") } else { prefs.removeObject(forKey: "manualBuild") }
        render()
    }

    func dropStaged() {
        if let staged = update.staged { clearStaging(staged.app.deletingLastPathComponent()) }
        update.staged = nil
    }

    // I cannot replace the app I am running from while I run: a copy of myself finishes once I have quit
    func install(_ staged: (app: URL, build: Int)) {
        update.staged = nil
        let folder = staged.app.deletingLastPathComponent()
        // The copy may be gone, or the user may have installed another build meanwhile: then nothing happens today
        guard FileManager.default.fileExists(atPath: staged.app.path),
              buildNumber(bundleInfo(installedApp)["CFBundleVersion"] as? String) == installedBuild else { return clearStaging(folder) }
        guard spawnHelper(installedApp.appendingPathComponent("Contents/MacOS/Allowance").path,
                          ["--finish-update", staged.app.path, String(getpid()), String(staged.build)]) else {
            clearStaging(folder)
            return checkedUpdates(manual: staged.build)
        }
        quit()
    }

    // A candidate that was never installed is not left behind, and the next launch checks again
    func applicationWillTerminate(_ note: Notification) {
        guard update.staged != nil else { return }
        dropStaged()
        prefs.removeObject(forKey: "lastUpdateCheck")
    }

    @objc func toggleAutomaticUpdates() {
        let off = !prefs.bool(forKey: "automaticUpdatesOff")
        prefs.set(off, forKey: "automaticUpdatesOff")
        if off { stopUpdates() } else { updateTick() }
        render()
    }

    // Switched off, Allowance is as it was before updates: nothing in flight, nothing waiting, no row
    func stopUpdates() {
        update.run.next()
        update.cancel?()
        update.cancel = nil
        update.retry = nil
        update.attempts = nil
        dropStaged()
    }

    @objc func openReleases() { NSWorkspace.shared.open(Release.page) }
}
