/* DESIGN ------------------------------------------------------------------
 * Updates for the copies published on GitHub, built from Apple's own pieces with
 * no dependency. Once a day, counted from the last check, I read the number of
 * the latest build from a fixed address. If it is higher I download the disk
 * image, verify its Developer ID signature before opening it, copy the app out
 * and verify that too: our team, our identifier, notarized, the very build
 * announced.
 *
 * With the menu closed and the Mac idle for five minutes I write down the
 * handoff (the folder, the builds, and the identity on disk of the folder and of
 * both apps), start a copy of myself in a session of its own and quit. The
 * helper finds everything again by identity, never by a path it is given. Once
 * I have quit it swaps the two apps in a single step and opens the new one,
 * which confirms by writing its build into the folder once it is in the menu
 * bar. Without that confirmation the old app goes back, but only if both apps
 * are still the ones swapped; anything that no longer matches is left in place.
 *
 * What cannot happen on its own becomes one menu row to the release page, whose
 * address is written here: a copy that is not the user's to replace, a build
 * that failed its checks or is too large, three attempts at a build that came
 * to nothing. While the row waits the item stays in the bar, even with nothing
 * else to show. A network error only waits an hour. Copies built from source
 * never ask anything, and with the switch off nothing is asked at all.
 * ------------------------------------------------------------------------- */

import Cocoa

// The permanent identity of the app: install.sh and release.sh write the same identifier
let appIdentifier = "com.simoneamico.allowance"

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

// A signature found wrong is a verdict; a file that could not be read, or Security failing, is not
enum Verdict { case valid, invalid, unknown }

let definitiveFailures: Set<OSStatus> = [
    errSecCSUnsigned, errSecCSSignatureFailed, errSecCSSignatureInvalid, errSecCSSignatureUntrusted, errSecCSSignatureNotVerifiable,
    errSecCSSignatureUnsupported, errSecCSReqFailed, errSecCSReqInvalid, errSecCSInvalidTeamIdentifier, errSecCSRevokedNotarization,
    errSecCSBadResource, errSecCSResourcesInvalid, errSecCSResourcesNotSealed, errSecCSResourcesNotFound, errSecCSResourceDirectoryFailed,
    errSecCSWeakResourceRules, errSecCSWeakResourceEnvelope, errSecCSBadMainExecutable, errSecCSNoMainExecutable, errSecCSBadObjectFormat,
    errSecCSBadNestedCode, errSecCSBadBundleFormat, errSecCSInfoPlistFailed, errSecCSUnsealedAppRoot, errSecCSBadDiskImageFormat,
    errSecCSInvalidSymlink,
]

// An app or a disk image on disk, every architecture and every nested piece
func verdict(_ url: URL, satisfying text: String) -> Verdict {
    var code: SecStaticCode?
    guard let requirement = secRequirement(text) else { return .invalid }
    let created = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
    guard created == errSecSuccess, let code else { return definitiveFailures.contains(created) ? .invalid : .unknown }
    let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
    let status = SecStaticCodeCheckValidityWithErrors(code, flags, requirement, nil)
    return status == errSecSuccess ? .valid : definitiveFailures.contains(status) ? .invalid : .unknown
}

func verified(_ url: URL, satisfying text: String) -> Bool { verdict(url, satisfying: text) == .valid }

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

// A system tool with fixed arguments and a deadline, called away from the main thread
@discardableResult
func runSystemTool(_ path: String, _ arguments: [String], deadline: TimeInterval = 120) -> Bool {
    systemTool(path, arguments, deadline: deadline, keep: false) != nil
}

// Its output goes to a file of its own, so a long answer cannot block it; nil when it fails
func systemToolOutput(_ path: String, _ arguments: [String], deadline: TimeInterval = 60) -> Data? {
    systemTool(path, arguments, deadline: deadline, keep: true)
}

private func systemTool(_ path: String, _ arguments: [String], deadline: TimeInterval, keep: Bool) -> Data? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("allowance-tool-\(UUID().uuidString)")
    var handle: FileHandle?
    if keep {
        guard FileManager.default.createFile(atPath: file.path, contents: nil), let opened = try? FileHandle(forWritingTo: file) else { return nil }
        handle = opened
        process.standardOutput = opened
    } else {
        process.standardOutput = FileHandle.nullDevice
    }
    defer {
        try? handle?.close()
        if keep { try? FileManager.default.removeItem(at: file) }
    }
    let done = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in done.signal() }
    guard (try? process.run()) != nil else { return nil }
    guard done.wait(timeout: .now() + deadline) == .success else {
        // A tool that ignores the request to stop is ended for good
        process.terminate()
        if done.wait(timeout: .now() + 5) != .success {
            kill(process.processIdentifier, SIGKILL)
            _ = done.wait(timeout: .now() + 5)
        }
        return nil
    }
    guard process.terminationStatus == 0 else { return nil }
    return keep ? (try? Data(contentsOf: file)) ?? Data() : Data()
}

// The identity of a folder on disk: the same device and inode, whichever path leads to it now. Never a link
struct FileID: Equatable {
    let device: Int64, inode: Int64

    init(device: Int64, inode: Int64) {
        self.device = device
        self.inode = inode
    }

    init?(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        self.init(device: Int64(info.st_dev), inode: Int64(bitPattern: info.st_ino))
    }
}

// MARK: Staging

// Made by macOS on the volume of the app, so the two apps swap on one volume
func stagingFolder(for app: URL) -> URL? {
    try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
}

// A folder of mine holds only what I put there: the image, the folder it is attached at, the app, the new app's confirmation
func isStaging(_ folder: URL) -> Bool {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return false }
    return Set(names).isSubset(of: ["Allowance.dmg", "image", "Allowance.app", "launched"])
}

// Removed piece by piece, each only if it is the kind of thing I put there; never through an attached image
func clearStaging(_ folder: URL) {
    guard isStaging(folder) else { return }
    for (name, kind) in [("Allowance.dmg", S_IFREG), ("launched", S_IFREG), ("Allowance.app", S_IFDIR)] {
        let item = folder.appendingPathComponent(name)
        var info = stat()
        if lstat(item.path, &info) == 0, info.st_mode & S_IFMT == kind { try? FileManager.default.removeItem(at: item) }
    }
    rmdir(folder.appendingPathComponent("image").path)
    rmdir(folder.path)
}

func isMountPoint(_ folder: URL) -> Bool {
    var inner = stat(), outer = stat()
    return stat(folder.path, &inner) == 0 && stat(folder.deletingLastPathComponent().path, &outer) == 0 && inner.st_dev != outer.st_dev
}

// The devices hdiutil still lists for an image, found by the image's path; nil when hdiutil cannot say
func attachedDevices(of image: URL) -> [String]? {
    guard let data = systemToolOutput("/usr/bin/hdiutil", ["info", "-plist"]),
          let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else { return nil }
    let target = physical(image.path) ?? image.path
    let images = info["images"] as? [[String: Any]] ?? []
    return images.filter { ($0["image-path"] as? String).map { physical($0) ?? $0 } == target }.compactMap { attached in
        // The whole disk, whose name is the shortest of its entries
        (attached["system-entities"] as? [[String: Any]])?.compactMap { $0["dev-entry"] as? String }.min { $0.count < $1.count }
    }
}

// Detached by device, so an image attached without a volume goes too; true once hdiutil no longer lists it
@discardableResult
func detachAll(_ image: URL) -> Bool {
    for force in [false, true] {
        guard let devices = attachedDevices(of: image) else { continue }
        if devices.isEmpty { return true }
        for device in devices { runSystemTool("/usr/bin/hdiutil", ["detach", device, "-quiet"] + (force ? ["-force"] : [])) }
    }
    return attachedDevices(of: image)?.isEmpty == true
}

// A signature or an image that is not ours, or too large, is rejected for good; anything else may go better in an hour
enum Preparation: Equatable { case ready(URL), rejected, failed }

// The image attached read only and hidden at a folder of mine, and detached on every path
func attached(_ image: URL, at mount: URL, going: () -> Bool = { true }, _ body: (URL) -> Preparation) -> Preparation {
    let mounted = runSystemTool("/usr/bin/hdiutil", ["attach", image.path, "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, "-quiet"])
    let result = mounted && isMountPoint(mount) && going() ? body(mount) : .failed
    // A device left attached would stay until the next restart: the attempt counts as failed, unless it was rejected anyway
    return detachAll(image) || result == .rejected ? result : .failed
}

// Verified before it is opened, the app on it verified, copied out and verified again. `going` turns false when updates are switched off
func prepare(image: URL, build: Int, in folder: URL, going: () -> Bool = { true }) -> Preparation {
    let mount = folder.appendingPathComponent("image"), copy = folder.appendingPathComponent("Allowance.app")
    switch verdict(image, satisfying: requirement(appIdentifier + ".dmg")) {
    case .invalid: return .rejected
    case .unknown: return .failed
    case .valid: break
    }
    guard going(), (try? FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)) != nil else { return .failed }
    return attached(image, at: mount, going: going) { root in
        guard let app = imageApp(in: root) else { return .failed }
        guard bundleInfo(app)["CFBundleIdentifier"] as? String == appIdentifier else { return .rejected }
        switch verdict(app, satisfying: requirement(appIdentifier)) {
        case .invalid: return .rejected
        case .unknown: return .failed
        case .valid: break
        }
        // Another build means the release changed after its number was read
        guard bundleMatches(app, build: build), going(), runSystemTool("/usr/bin/ditto", [app.path, copy.path]), going(),
              appMatches(copy, build: build) else { return .failed }
        return .ready(copy)
    }
}

// MARK: The last step

// What the helper needs, written down by the app just before it starts it, and found again by identity
struct Handoff: Equatable {
    let folder: URL, build: Int, oldBuild: Int
    let folderID: FileID, oldID: FileID, newID: FileID

    init?(folder: URL, build: Int, installed: URL, oldBuild: Int) {
        guard let folderID = FileID(folder), let oldID = FileID(installed), let newID = FileID(folder.appendingPathComponent("Allowance.app")),
              oldID != newID, FileID(installed.deletingLastPathComponent()) != folderID else { return nil }
        self.init(folder: folder, build: build, oldBuild: oldBuild, folderID: folderID, oldID: oldID, newID: newID)
    }

    init(folder: URL, build: Int, oldBuild: Int, folderID: FileID, oldID: FileID, newID: FileID) {
        // The folder by its path alone, so the same folder compares equal however its address was made
        self.folder = URL(fileURLWithPath: folder.path, isDirectory: true)
        (self.build, self.oldBuild, self.folderID, self.oldID, self.newID) = (build, oldBuild, folderID, oldID, newID)
    }

    var record: [String: Any] {
        ["folder": folder.path, "build": build, "oldBuild": oldBuild, "ids": [folderID, oldID, newID].flatMap { [$0.device, $0.inode] }]
    }

    init?(record: [String: Any]?) {
        guard let record, let path = record["folder"] as? String, let build = record["build"] as? Int, let oldBuild = record["oldBuild"] as? Int,
              let ids = record["ids"] as? [Int64], ids.count == 6 else { return nil }
        self.init(folder: URL(fileURLWithPath: path), build: build, oldBuild: oldBuild, folderID: FileID(device: ids[0], inode: ids[1]),
                  oldID: FileID(device: ids[2], inode: ids[3]), newID: FileID(device: ids[4], inode: ids[5]))
    }
}

func waitForExit(_ pid: pid_t, within wait: TimeInterval) -> Bool {
    let started = ContinuousClock.now
    while kill(pid, 0) == 0 {
        guard (ContinuousClock.now - started) / .seconds(1) < wait else { return false }
        usleep(100_000)
    }
    return true
}

/*
 * The last step runs from the old app once it has quit, as `Allowance
 * --finish-update`. The installed app must still be the very one that started
 * it, the folder the one it prepared, holding the same copy. After the swap the
 * new app has to confirm; if it does not, the two go back only when both are
 * still where the swap left them. A build that does not install is not tried
 * again on its own, and the menu leads to the release page.
 */
func finishUpdate(_ handoff: Handoff, installed: URL, pid: pid_t, wait: TimeInterval = 120,
                  check: (URL, Int) -> Bool = appMatches, open: (URL) -> Bool = openApp,
                  launch: (URL, URL, Int) -> Launch = launchUpdated, reveal: (URL) -> Void = revealInFinder) -> Bool {
    let folder = handoff.folder, staged = folder.appendingPathComponent("Allowance.app")
    let ours = { FileID(folder) == handoff.folderID && FileID(staged) == handoff.newID && isStaging(folder) }
    // The app did not quit: it carries on, and shows the update as left to the user
    guard waitForExit(pid, within: wait) else {
        if ours() { clearStaging(folder) }
        return leftToUser(handoff.build)
    }
    guard FileID(installed) == handoff.oldID, check(installed, handoff.oldBuild) else {
        if ours() { clearStaging(folder) }
        // Something else is there now: it is opened only if it is a signed Allowance of its own
        let info = bundleInfo(installed)
        if info["CFBundleIdentifier"] as? String == appIdentifier, let build = buildNumber(info["CFBundleVersion"] as? String),
           check(installed, build) { _ = open(installed) }
        return false
    }
    guard ours(), replaceable(installed), check(staged, handoff.build), swapApps(staged, installed) else {
        if ours() { clearStaging(folder) }
        leftToUser(handoff.build)
        _ = open(installed)
        return false
    }
    switch launch(installed, folder, handoff.build) {
    case .confirmed:
        // The old app now waits where the new one was, and goes only if it is still that app
        if FileID(staged) == handoff.oldID { clearStaging(folder) }
        return true
    case .inconclusive:
        // The new app is still starting: nothing is swapped back or removed
        return false
    case .failed:
        leftToUser(handoff.build)
        guard FileID(installed) == handoff.newID, FileID(staged) == handoff.oldID, swapApps(staged, installed) else {
            keepPrevious(staged, id: handoff.oldID, beside: installed, reveal: reveal)
            return false
        }
        clearStaging(folder)
        _ = open(installed)
        return false
    }
}

@discardableResult
func leftToUser(_ build: Int) -> Bool {
    prefs.set(build, forKey: "failedBuild")
    prefs.set(build, forKey: "manualBuild")
    prefs.synchronize()
    return false
}

// When the two cannot go back, the previous app leaves temporary storage for a place beside the installed one, shown in Finder
func keepPrevious(_ staged: URL, id: FileID, beside installed: URL, reveal: (URL) -> Void) {
    guard FileID(staged) == id else { return }
    let kept = installed.deletingLastPathComponent().appendingPathComponent("Allowance (previous).app")
    reveal((try? FileManager.default.moveItem(at: staged, to: kept)) != nil ? kept : staged)
}

func revealInFinder(_ item: URL) { runSystemTool("/usr/bin/open", ["-R", item.path], deadline: 30) }

func openApp(_ app: URL) -> Bool { runSystemTool("/usr/bin/open", ["-g", app.path], deadline: 60) }

enum Launch { case confirmed, failed, inconclusive }

// The new app is told where to confirm, and confirms once it is in the menu bar
func launchUpdated(_ app: URL, confirmingIn folder: URL, build: Int) -> Launch {
    guard runSystemTool("/usr/bin/open", ["-g", app.path, "--args", "--updated", folder.path], deadline: 60) else { return .failed }
    return awaitLaunch(confirmation: folder.appendingPathComponent("launched"), build: build,
                       executable: app.appendingPathComponent("Contents/MacOS/Allowance").path)
}

// Failed when the app never runs, or runs and ends without confirming; inconclusive when it still runs unconfirmed at the deadline
func awaitLaunch(confirmation: URL, build: Int, executable: String, grace: TimeInterval = 20, deadline: TimeInterval = 120) -> Launch {
    let started = ContinuousClock.now
    var seen = false, misses = 0
    let confirmed = { buildNumber(try? String(contentsOf: confirmation, encoding: .utf8)) == build }
    while !confirmed() {
        let running = !runningCopies(of: executable).isEmpty, elapsed = (ContinuousClock.now - started) / .seconds(1)
        if running {
            seen = true
            misses = 0
        } else {
            misses += 1
            if (seen && misses >= 2) || (!seen && elapsed >= grace) { return confirmed() ? .confirmed : .failed }
        }
        if elapsed >= deadline { return running ? .inconclusive : .failed }
        usleep(250_000)
    }
    return .confirmed
}

// Opened by the last step of an update: I confirm in the folder it watches
func confirmUpdate(arguments: [String], build: Int) {
    guard let i = arguments.firstIndex(of: "--updated"), i + 1 < arguments.count else { return }
    let folder = URL(fileURLWithPath: arguments[i + 1])
    guard isStaging(folder) else { return }
    try? Data("\(build)".utf8).write(to: folder.appendingPathComponent("launched"))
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
// What a download comes to: a file, nothing, or something larger than allowed
enum Download: Equatable { case saved(URL), failed, oversized }

final class UpdateTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL, limit: Int, done: (Download) -> Void
    private var hops = 0, saved: URL?, tooLarge = false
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
         done: @escaping (Download) -> Void) {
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
        guard totalBytesWritten > limit || totalBytesExpectedToWrite > limit else { return }
        tooLarge = true
        downloadTask.cancel()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let size = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? Int) ?? nil
        guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200, let size else { return }
        guard size <= limit else {
            tooLarge = true
            return
        }
        guard (try? FileManager.default.moveItem(at: location, to: destination)) != nil else { return }
        saved = destination
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        if error == nil, let saved { done(.saved(saved)) } else { done(tooLarge ? .oversized : .failed) }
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
    // The folder of an image being prepared, detached if I quit meanwhile
    var preparing: URL?
    // Set by uninstall: nothing starts again before the app quits
    var ended = false
    let run = UpdateRun()
}

extension AppDelegate {
    // The switch is read first: with updates off not even my own signature is examined
    var updatesOn: Bool { !prefs.bool(forKey: "automaticUpdatesOff") && isPublished }

    // A newer build the user has to install: the row at the top of the menu
    var manualUpdate: Bool { updatesOn && prefs.integer(forKey: "manualBuild") > installedBuild }

    // The half minute tick, a wake and a network that comes back all land here
    func updateTick(at now: Date = Date()) {
        guard updatesOn, !update.ended else { return }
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
        update.cancel = download(Release.build, file, 64) { result in
            guard case let .saved(saved) = result else {
                return DispatchQueue.main.async { MainActor.assumeIsolated { self.announced(nil, run: run) } }
            }
            let build = buildNumber(try? String(contentsOf: saved, encoding: .utf8))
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
        update.preparing = folder
        update.cancel = download(Release.image, image, Release.maxImage) { result in
            DispatchQueue.global(qos: .utility).async {
                let going = { generation.current == run }
                let outcome: Preparation = switch result {
                case let .saved(saved): going() ? prepare(image: saved, build: build, in: folder, going: going) : .failed
                // Larger than any release of mine: downloading it again would end the same way
                case .oversized: .rejected
                case .failed: .failed
                }
                DispatchQueue.main.async { MainActor.assumeIsolated { self.prepared(outcome, build: build, folder: folder, run: run) } }
            }
        }
    }

    func prepared(_ result: Preparation, build: Int, folder: URL, run: Int) {
        if update.preparing == folder { update.preparing = nil }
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
        // Checked now, while I can still carry on: my own signed copy, the very one I run from, and the copy I prepared
        guard let handoff = Handoff(folder: folder, build: staged.build, installed: installedApp, oldBuild: installedBuild),
              handoff.oldID == launchID, isStaging(folder), verifyApp(installedApp, installedBuild) else { return clearStaging(folder) }
        prefs.set(handoff.record, forKey: "handoff")
        prefs.synchronize()
        guard spawnHelper(installedApp.appendingPathComponent("Contents/MacOS/Allowance").path, ["--finish-update", String(getpid())]) else {
            prefs.removeObject(forKey: "handoff")
            clearStaging(folder)
            return checkedUpdates(manual: staged.build)
        }
        quit()
    }

    // Nothing of an update outlives me: an image being prepared is detached, a candidate never installed is removed
    func applicationWillTerminate(_ note: Notification) {
        if let folder = update.preparing {
            detachAll(folder.appendingPathComponent("Allowance.dmg"))
            clearStaging(folder)
        }
        guard update.staged != nil else { return }
        dropStaged()
        // The next launch checks again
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
