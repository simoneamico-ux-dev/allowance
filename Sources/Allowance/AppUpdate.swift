/* DESIGN ------------------------------------------------------------------
 * This is where the updates of the copies published on GitHub live, and I chose
 * to build them with Apple's own frameworks only, with no dependencies. Once a
 * day, counting from the last check, Allowance reads the number of the latest
 * build and the oldest macOS it opens on from a fixed address. If the build is
 * higher and opens on this Mac, Allowance downloads the disk image and checks
 * its Developer ID signature (the certificate Apple uses to know who
 * distributes apps outside the App Store) before opening it, then copies the
 * app out and checks that too: my team, my identifier, the notarization
 * (Apple's automatic check that lets macOS open the app without warnings) and
 * exactly the announced build.
 *
 * A build for a newer macOS is treated as installed until the Mac has that
 * macOS, so it installs by itself once macOS is updated. The copied app has
 * the last word, so if it asks for a newer macOS than was announced, the build
 * waits in the same way.
 *
 * With the menu closed and the Mac idle for 5 minutes, Allowance writes the
 * handoff (the folder, the builds and the identity on disk of the folder and of
 * the two apps), starts a copy of itself, the helper, in a session of its own,
 * and quits. The helper finds everything again by identity, never through a
 * path it's given. Once Allowance has quit, the helper swaps the two apps in a
 * single step and opens the new one, which confirms by writing its own build
 * into the folder as soon as it has created its menu bar item, still hidden.
 * Without that confirmation the old app comes back, but only if the two apps
 * are still the ones that were swapped; anything that no longer matches stays
 * where it is.
 *
 * What can't happen on its own becomes a menu row that leads to the releases
 * page, whose address is written here. This happens in these cases:
 * - a copy the user can't replace
 * - a build that failed the checks or is too large
 * - 3 failed attempts on the same build
 * ------------------------------------------------------------------------- */

import Cocoa

// The app's permanent identity: install.sh and release.sh write the same identifier, which Tools/identifier.sh reads from this line
let appIdentifier = "com.simoneamico.allowance"

enum Release {
    static let team = "HXH9SL24H2"
    static let page = URL(string: "https://github.com/simoneamico-ux-dev/allowance/releases")!
    static let build = URL(string: "https://github.com/simoneamico-ux-dev/allowance/releases/latest/download/build.txt")!
    static let image = URL(string: "https://github.com/simoneamico-ux-dev/allowance/releases/latest/download/Allowance.dmg")!
    // Days on which the app checked and couldn't confirm it's up to date, after which the menu offers to update it by hand
    static let behindLimit = 14
    static let maxImage = 20_000_000
    // Room for the fields a later version may add to the announcement
    static let maxAnnouncement = 1024
    #if PUBLIC_RELEASE
    static let built = true
    #else
    static let built = false
    #endif
}

// MARK: Checks that need no network

// A signature requirement, the rule macOS uses to check who signed: my team's Developer ID and my identifier, and for
// what gets installed also the notarization.
func requirement(_ identifier: String, notarized: Bool = true) -> String {
    "anchor apple generic and identifier \"\(identifier)\""
        + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        + " and certificate leaf[subject.OU] = \"\(Release.team)\"" + (notarized ? " and notarized" : "")
}

// The rules for what gets installed: the app, and the image it arrives in
let appRequirement = requirement(appIdentifier), imageRequirement = requirement(appIdentifier + ".dmg")

func secRequirement(_ text: String) -> SecRequirement? {
    var requirement: SecRequirement?
    return SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess ? requirement : nil
}

// A signature found wrong is a verdict, while a file that couldn't be read or an error from the Security framework isn't
enum Verdict { case valid, invalid, unknown }

let definitiveFailures: Set<OSStatus> = [
    errSecCSUnsigned, errSecCSSignatureFailed, errSecCSSignatureInvalid, errSecCSSignatureUntrusted, errSecCSSignatureNotVerifiable,
    errSecCSSignatureUnsupported, errSecCSReqFailed, errSecCSReqInvalid, errSecCSInvalidTeamIdentifier, errSecCSRevokedNotarization,
    errSecCSBadResource, errSecCSResourcesInvalid, errSecCSResourcesNotSealed, errSecCSResourcesNotFound, errSecCSResourceDirectoryFailed,
    errSecCSWeakResourceRules, errSecCSWeakResourceEnvelope, errSecCSBadMainExecutable, errSecCSNoMainExecutable, errSecCSBadObjectFormat,
    errSecCSBadNestedCode, errSecCSBadBundleFormat, errSecCSInfoPlistFailed, errSecCSUnsealedAppRoot, errSecCSBadDiskImageFormat,
    errSecCSInvalidSymlink,
]

// An app or a disk image as it is on disk, checked for every architecture and in every nested part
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

// Only a copy signed by my team asks for updates, never one built from source, and the check doesn't use the network
func publishedCopy() -> Bool {
    var me: SecCode?
    guard Release.built, SecCodeCopySelf([], &me) == errSecSuccess, let me,
          let requirement = secRequirement(requirement(appIdentifier, notarized: false)) else { return false }
    return SecCodeCheckValidity(me, .noNetworkAccess, requirement) == errSecSuccess
}

// A build number is a positive integer, and anything else is treated as no answer
func buildNumber(_ text: String?) -> Int? {
    guard let text, let n = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), n > 0 else { return nil }
    return n
}

// A version of macOS as an app's Info.plist and the announcement write it, that is 1 to 3 whole numbers joined by dots
func systemVersion(_ text: String?) -> OperatingSystemVersion? {
    guard let parts = text?.split(separator: ".", omittingEmptySubsequences: false), (1...3).contains(parts.count) else { return nil }
    let numbers = parts.compactMap { part in part.allSatisfy { ("0"..."9").contains($0) } ? Int(part) : nil }
    guard numbers.count == parts.count else { return nil }
    return OperatingSystemVersion(majorVersion: numbers[0], minorVersion: numbers.count > 1 ? numbers[1] : 0,
                                  patchVersion: numbers.count > 2 ? numbers[2] : 0)
}

// Compared number by number, so 14.10 comes after 14.9
func atLeast(_ running: OperatingSystemVersion, _ needed: OperatingSystemVersion) -> Bool {
    (running.majorVersion, running.minorVersion, running.patchVersion) >= (needed.majorVersion, needed.minorVersion, needed.patchVersion)
}

// The announcement release.sh writes in build.txt, that is the build, a space and the oldest macOS it opens on, as
// in "42 14.0". What follows on that line, and every line after it, is left to later versions, so it can grow.
func announcement(_ text: String?) -> (build: Int, macOS: OperatingSystemVersion)? {
    // `isNewline` also ends a line at "\r\n", which Swift reads as a single character
    guard let line = text?.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline).first else { return nil }
    let fields = line.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ", omittingEmptySubsequences: false)
    guard fields.count >= 2, let build = buildNumber(String(fields[0])), String(build) == fields[0],
          let macOS = systemVersion(String(fields[1])) else { return nil }
    return (build, macOS)
}

// The check release.sh asks of a release: the announcement asks for exactly the macOS its app asks for
func announcesMinimum(of app: URL, _ macOS: OperatingSystemVersion) -> Bool {
    guard let needed = systemVersion(bundleInfo(app)["LSMinimumSystemVersion"] as? String) else { return false }
    return atLeast(needed, macOS) && atLeast(macOS, needed)
}

func bundleInfo(_ app: URL) -> [String: Any] {
    NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
}

let currentBuild = buildNumber(Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? 0

// My identifier and exactly the announced build
func bundleMatches(_ app: URL, build: Int) -> Bool {
    let info = bundleInfo(app)
    return info["CFBundleIdentifier"] as? String == appIdentifier && buildNumber(info["CFBundleVersion"] as? String) == build
}

// ...plus my signature, notarized
func appMatches(_ app: URL, build: Int) -> Bool { bundleMatches(app, build: build) && verified(app, satisfying: appRequirement) }

// Once a day from the last check; a clock moved back by more than 5 minutes is no reason to wait, and after an error the wait is an hour
func updateDue(now: Date, last: Date?, retry: Date?) -> Bool {
    if let retry, now < retry { return false }
    guard let last else { return true }
    return now.timeIntervalSince(last) >= 86_400 || last.timeIntervalSince(now) > 300
}

// GitHub answers through hosts of its own, github.com and those under githubusercontent.com, so a redirect elsewhere ends the check
func trustedHop(_ url: URL?, hops: Int) -> Bool {
    guard hops <= 5, let url, url.scheme == "https", let host = url.host?.lowercased() else { return false }
    return host == "github.com" || host.hasSuffix(".githubusercontent.com")
}

/*
 * Replaced automatically only when it's the user's own copy, reached without
 * symbolic links, in a folder the user can write to. On a disk that ignores
 * ownership, as most external disks do by default, every file looks like the
 * user's own, so ownership proves nothing there, and mounting the image of a
 * new version there would make macOS ask for an administrator's password.
 */
func replaceable(_ app: URL) -> Bool {
    var info = stat(), volume = statfs()
    return physical(app.path) == app.path && lstat(app.path, &info) == 0 && info.st_uid == getuid()
        && access(app.path, W_OK) == 0 && access(app.deletingLastPathComponent().path, W_OK) == 0
        && statfs(app.path, &volume) == 0 && volume.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) == 0
}

/*
 * The app on a verified image, taken by name: a real folder and not a symbolic
 * link. The root of an image mounted in the staging folder (where the update is
 * prepared) can't be listed, and the image's signature already covers
 * everything it holds.
 */
func imageApp(in root: URL) -> URL? {
    let app = root.appendingPathComponent("Allowance.app")
    var info = stat()
    guard lstat(app.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
    return app
}

// The new app takes the old one's place in a single step: `renamex_np` with `RENAME_SWAP` swaps the two paths in one
// file system operation, so the path is never empty, not even if the Mac shuts down halfway.
func swapApps(_ a: URL, _ b: URL) -> Bool { renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 }

// A system tool with fixed arguments and a time limit, called off the main thread
@discardableResult
func runSystemTool(_ path: String, _ arguments: [String], deadline: TimeInterval = 120) -> Bool {
    systemTool(path, arguments, deadline: deadline, keep: false) != nil
}

// Its output goes to a file of its own, so a long answer can't block it the way a full pipe would; nil when it fails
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
        // A tool that ignores the request to quit is stopped by force: 5 seconds later it gets `SIGKILL`, which can't be ignored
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

/*
 * The identity of a folder on disk: the same device and the same inode (the
 * number the file system knows an item by, which stays the same if you rename
 * it or move it within the volume), whatever path leads to it now, and never a
 * symbolic link.
 */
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

// MARK: Staging folder

// macOS creates it on the app's volume, so the two apps swap without leaving that volume
func stagingFolder(for app: URL) -> URL? {
    try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
}

// A real staging folder holds only what Allowance put there: the image, the folder it's mounted in, the app and the new app's confirmation
func isStaging(_ folder: URL) -> Bool {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return false }
    return Set(names).isSubset(of: ["Allowance.dmg", "image", "Allowance.app", "launched"])
}

// Emptied one piece at a time, removing each item only if it's of a kind Allowance put there, and never going inside a mounted image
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

// Where `hdiutil` is, which a test changes to stand for a macOS that no longer has it
var hdiutilPath = "/usr/bin/hdiutil"

// The devices `hdiutil` (the macOS tool for disk images) still lists for an image, found by the image's path; nil when
// it can't answer. Listing isn't deprecated on macOS 27; `diskutil image info` would attach the image to read it.
func attachedDevices(of image: URL) -> [String]? {
    guard let data = systemToolOutput(hdiutilPath, ["info", "-plist"]),
          let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else { return nil }
    let target = physical(image.path) ?? image.path
    let images = info["images"] as? [[String: Any]] ?? []
    return images.filter { ($0["image-path"] as? String).map { physical($0) ?? $0 } == target }.compactMap { attached in
        // The whole disk, whose name is the shortest of its entries
        (attached["system-entities"] as? [[String: Any]])?.compactMap { $0["dev-entry"] as? String }.min { $0.count < $1.count }
    }
}

/*
 * Detached by device, so an image mounted without a volume goes too; true
 * when `hdiutil` no longer lists it. Should `hdiutil` stop answering, as it
 * would on a macOS without it, the volume at `mount` is ejected instead,
 * which takes the whole image with it, and true means it's no longer there.
 */
@discardableResult
func detachAll(_ image: URL, mount: URL? = nil) -> Bool {
    for force in [false, true] {
        let eject = ["eject"] + (force ? ["force"] : [])
        if let devices = attachedDevices(of: image) {
            if devices.isEmpty { return true }
            for device in devices { runSystemTool("/usr/sbin/diskutil", eject + [device]) }
        } else if let mount, isMountPoint(mount) {
            // `diskutil` finds a volume only by the path it's mounted at, links resolved: the staging folder's /var is /private/var
            runSystemTool("/usr/sbin/diskutil", eject + [canonical(mount.path)])
        }
    }
    if let devices = attachedDevices(of: image) { return devices.isEmpty }
    return mount.map { !isMountPoint($0) } ?? false
}

// A signature or an image that isn't mine, or one too large, is rejected for good, while anything else may go better in an hour
enum Preparation: Equatable { case ready(URL), rejected, failed }

// `diskutil` is what macOS 27 names in place of `hdiutil attach`, which it calls deprecated; its `image` verb came with macOS 13
func mountImage(_ image: URL, at mount: URL) -> Bool {
    runSystemTool("/usr/sbin/diskutil", ["image", "attach", "--readOnly", "--mountOptions", "nobrowse",
                                         "--mountPoint", mount.path, image.path])
}

// The image mounted read-only and hidden in a folder of Allowance's, and detached whatever happens
func attached(_ image: URL, at mount: URL, going: () -> Bool = { true }, _ body: (URL) -> Preparation) -> Preparation {
    let mounted = mountImage(image, at: mount)
    let result = mounted && isMountPoint(mount) && going() ? body(mount) : .failed
    // A device left mounted would stay until the next restart, so the attempt is treated as failed, unless it was rejected anyway
    return detachAll(image, mount: mount) || result == .rejected ? result : .failed
}

// `going` turns false when updates are turned off
func prepare(image: URL, build: Int, in folder: URL, going: () -> Bool = { true }) -> Preparation {
    let mount = folder.appendingPathComponent("image"), copy = folder.appendingPathComponent("Allowance.app")
    switch verdict(image, satisfying: imageRequirement) {
    case .invalid: return .rejected
    case .unknown: return .failed
    case .valid: break
    }
    guard going(), (try? FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)) != nil else { return .failed }
    return attached(image, at: mount, going: going) { root in
        guard let app = imageApp(in: root) else { return .failed }
        guard bundleInfo(app)["CFBundleIdentifier"] as? String == appIdentifier else { return .rejected }
        switch verdict(app, satisfying: appRequirement) {
        case .invalid: return .rejected
        case .unknown: return .failed
        case .valid: break
        }
        // A different build means the release changed after Allowance read its number
        guard bundleMatches(app, build: build), going(), runSystemTool("/usr/bin/ditto", [app.path, copy.path]), going(),
              appMatches(copy, build: build) else { return .failed }
        return .ready(copy)
    }
}

// MARK: The last step

// What the helper needs, written by the app just before starting it and found again by identity
struct Handoff: Equatable {
    let folder: URL, build: Int, oldBuild: Int
    let folderID: FileID, oldID: FileID, newID: FileID

    init?(folder: URL, build: Int, installed: URL, oldBuild: Int) {
        guard let folderID = FileID(folder), let oldID = FileID(installed), let newID = FileID(folder.appendingPathComponent("Allowance.app")),
              oldID != newID, FileID(installed.deletingLastPathComponent()) != folderID else { return nil }
        self.init(folder: folder, build: build, oldBuild: oldBuild, folderID: folderID, oldID: oldID, newID: newID)
    }

    init(folder: URL, build: Int, oldBuild: Int, folderID: FileID, oldID: FileID, newID: FileID) {
        // The folder by its path alone, so the same folder compares equal however its address was built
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
 * The last step is run by the old app after it has quit, started again as
 * `Allowance --finish-update`. The installed app must still be the very one
 * that started it, and the folder the one it prepared, with the same copy
 * inside. After the swap the new app must confirm, and if it doesn't, the two
 * swap back only when both are still where the swap left them. A build that
 * doesn't install isn't tried again on its own, and the menu leads to the
 * releases page.
 */
func finishUpdate(_ handoff: Handoff, installed: URL, pid: pid_t, wait: TimeInterval = 120,
                  check: (URL, Int) -> Bool = appMatches, open: (URL) -> Bool = openApp,
                  launch: (URL, URL, Int) -> Launch = launchUpdated, reveal: (URL) -> Void = revealInFinder) -> Bool {
    let folder = handoff.folder, staged = folder.appendingPathComponent("Allowance.app")
    let ours = { FileID(folder) == handoff.folderID && FileID(staged) == handoff.newID && isStaging(folder) }
    // The app didn't quit: it keeps working and shows the update as left to the user
    guard waitForExit(pid, within: wait) else {
        if ours() { clearStaging(folder) }
        return leftToUser(handoff.build)
    }
    guard FileID(installed) == handoff.oldID, check(installed, handoff.oldBuild) else {
        if ours() { clearStaging(folder) }
        // Something else is in its place now, and it's opened only if it's a signed Allowance, checked against its own build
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
        // Now the old app waits where the new one was, and it's removed only if it's still that app
        if FileID(staged) == handoff.oldID { clearStaging(folder) }
        return true
    case .inconclusive:
        // The new app is still starting, so the helper neither swaps back nor removes anything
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

// When the two can't swap back, the previous version leaves the temporary folder for a place next to the installed one
// (`Allowance (previous).app`) and is shown in the Finder.
func keepPrevious(_ staged: URL, id: FileID, beside installed: URL, reveal: (URL) -> Void) {
    guard FileID(staged) == id else { return }
    let kept = installed.deletingLastPathComponent().appendingPathComponent("Allowance (previous).app")
    reveal((try? FileManager.default.moveItem(at: staged, to: kept)) != nil ? kept : staged)
}

func revealInFinder(_ item: URL) { runSystemTool("/usr/bin/open", ["-R", item.path], deadline: 30) }

func openApp(_ app: URL) -> Bool { runSystemTool("/usr/bin/open", ["-g", app.path], deadline: 60) }

enum Launch { case confirmed, failed, inconclusive }

// The new app is told where to confirm, which it does at the end of `showSaved`
func launchUpdated(_ app: URL, confirmingIn folder: URL, build: Int) -> Launch {
    guard runSystemTool("/usr/bin/open", ["-g", app.path, "--args", "--updated", folder.path], deadline: 60) else { return .failed }
    return awaitLaunch(confirmation: folder.appendingPathComponent("launched"), build: build,
                       executable: app.appendingPathComponent("Contents/MacOS/Allowance").path)
}

// Failed when the app never starts, or starts and ends without confirming; uncertain when it's still running at the
// deadline without having confirmed.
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

// Opened by the last step of an update, the app confirms in the folder the helper is watching
func confirmUpdate(arguments: [String], build: Int) {
    guard let i = arguments.firstIndex(of: "--updated"), i + 1 < arguments.count else { return }
    let folder = URL(fileURLWithPath: arguments[i + 1])
    guard isStaging(folder) else { return }
    try? Data("\(build)".utf8).write(to: folder.appendingPathComponent("launched"))
}

// The processes running this executable, except this very process
func runningCopies(of executable: String) -> [pid_t] {
    let target = physical(executable) ?? executable
    var pids = [pid_t](repeating: 0, count: 8192), path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let count = Int(proc_listallpids(&pids, Int32(MemoryLayout<pid_t>.size * pids.count)))
    return pids.prefix(max(count, 0)).filter { pid in
        pid > 0 && pid != getpid() && proc_pidpath(pid, &path, UInt32(path.count)) > 0 && String(cString: path) == target
    }
}

// The helper runs in a Unix session of its own (`POSIX_SPAWN_SETSID`) and with none of the app's open files, so nothing
// that closes the app closes the helper too.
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

enum Download: Equatable { case saved(URL), failed, oversized }

// A download through GitHub's own hosts only, with no cookies, cache or stored credentials, and with a size limit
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
        // The download stops as soon as it's known to be too large, because it says so or because it has already written that much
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

// The update generation, a counter also read by the queue that prepares an image: turning updates off moves it forward,
// so work already started knows it has to stop.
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
    // The failed attempts on a build: the third leaves it to the user until the next day
    var attempts: (build: Int, count: Int)?
    // The folder of an image being prepared, to detach if the app quits in the meantime
    var preparing: URL?
    // Set by the uninstall, so from then on nothing starts again before the app quits
    var ended = false
    let run = UpdateRun()
}

extension AppDelegate {
    // The switch is read first, so with updates off the app doesn't even examine its own signature
    var updatesOn: Bool { !prefs.bool(forKey: "automaticUpdatesOff") && isPublished }

    // A newer build the user has to install by hand
    var manualUpdate: Bool {
        updatesOn && (prefs.integer(forKey: "manualBuild") > installedBuild || behindDays >= Release.behindLimit)
    }

    // The clock timer, the Mac waking up and the network coming back all arrive here
    func updateTick(at now: Date = Date()) {
        guard updatesOn, !update.ended else { return }
        let last = (prefs.object(forKey: "lastUpdateCheck") as? Double).map { Date(timeIntervalSince1970: $0) }
        let due = updateDue(now: now, last: last, retry: update.retry)
        if let staged = update.staged {
            // A candidate (the version already prepared and waiting to install) a day old may have been overtaken, so
            // it gives way to a new check.
            guard due else {
                if readyToInstall { install(staged) }
                return
            }
            dropStaged()
        }
        guard networkUp == true, due else { return }
        // A check or a preparation that never ends would hold back every check after it, so its day counts as one behind
        guard update.cancel == nil else { return noteBehind(at: now) }
        let run = update.run.current, file = FileManager.default.temporaryDirectory.appendingPathComponent("allowance-build-\(UUID().uuidString)")
        update.cancel = download(Release.build, file, Release.maxAnnouncement) { result in
            guard case let .saved(saved) = result else {
                return DispatchQueue.main.async { MainActor.assumeIsolated { self.announced(nil, run: run) } }
            }
            let release = announcement(try? String(contentsOf: saved, encoding: .utf8))
            try? FileManager.default.removeItem(at: file)
            DispatchQueue.main.async { MainActor.assumeIsolated { self.announced(release, run: run) } }
        }
    }

    // Nobody has used the Mac for 5 minutes, and no menu, alert or check of Allowance is halfway through anything
    var readyToInstall: Bool {
        !menuOpen && NSApp?.modalWindow == nil && fetching.isEmpty && !resolving && idleSeconds() >= 300
    }

    func announced(_ release: (build: Int, macOS: OperatingSystemVersion)?, run: Int) {
        guard run == update.run.current else { return }
        update.cancel = nil
        guard let release else {
            noteBehind()
            return retryLater()
        }
        update.retry = nil
        let app = installedApp, build = release.build
        // The macOS the app of this build asked for, when it asked for more than its announcement
        let asked = announcement(prefs.string(forKey: "unsupportedRelease")).flatMap { $0.build == build ? $0.macOS : nil }
        guard build > installedBuild, atLeast(macOS, asked ?? release.macOS) else {
            clearBehind()
            return checkedUpdates(manual: nil)
        }
        noteBehind()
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
            // A minimum missing from the app is no limit, as for macOS itself
            if let needed = bundleInfo(app)["LSMinimumSystemVersion"] as? String, let version = systemVersion(needed),
               !atLeast(macOS, version) {
                clearStaging(folder)
                prefs.set("\(build) \(needed)", forKey: "unsupportedRelease")
                return checkedUpdates(manual: nil)
            }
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

    /*
     * The days on which the app couldn't confirm it's up to date, by a check
     * that failed or a newer version not installed yet, whatever the reason.
     * Each day counts once and only when the app checks, which it never does
     * with the Mac off or offline, and with the Mac asleep only in the
     * brief wakes macOS makes in the background. It isn't tied to someone
     * being at the Mac: one that stays awake checks at about the same hour
     * every day, and should that hour fall with the display asleep, no day
     * would ever count. The count belongs to the build installed, so a new
     * version starts from zero.
     */
    var behindDays: Int { prefs.integer(forKey: "behindBuild") == installedBuild ? prefs.integer(forKey: "behindDays") : 0 }

    func noteBehind(at now: Date = Date()) {
        if prefs.integer(forKey: "behindBuild") != installedBuild { clearBehind() }
        let day = Calendar.current.startOfDay(for: now).timeIntervalSince1970
        guard prefs.object(forKey: "behindDay") as? Double != day else { return }
        prefs.set(installedBuild, forKey: "behindBuild")
        prefs.set(day, forKey: "behindDay")
        prefs.set(behindDays + 1, forKey: "behindDays")
        // The item may have to appear for the row, even with nothing else to show
        render()
    }

    func clearBehind() { for key in ["behindDays", "behindDay", "behindBuild"] { prefs.removeObject(forKey: key) } }

    func checkedUpdates(manual build: Int?) {
        prefs.set(Date().timeIntervalSince1970, forKey: "lastUpdateCheck")
        if let build { prefs.set(build, forKey: "manualBuild") } else { prefs.removeObject(forKey: "manualBuild") }
        render()
    }

    func dropStaged() {
        if let staged = update.staged { clearStaging(staged.app.deletingLastPathComponent()) }
        update.staged = nil
    }

    // While it runs, the app can't replace itself, so a copy of it finishes the job after it has quit
    func install(_ staged: (app: URL, build: Int)) {
        update.staged = nil
        let folder = staged.app.deletingLastPathComponent()
        // The app checks this now, while it can still keep working: its signed copy, the very one it runs from, and the copy it prepared
        guard let handoff = Handoff(folder: folder, build: staged.build, installed: installedApp, oldBuild: installedBuild),
              handoff.oldID == launchID, isStaging(folder) else { return clearStaging(folder) }
        // A copy that fails its own check can't update itself, so the download page offers the new version instead
        guard verifyApp(installedApp, installedBuild) else {
            clearStaging(folder)
            return checkedUpdates(manual: staged.build)
        }
        prefs.set(handoff.record, forKey: "handoff")
        prefs.synchronize()
        guard spawnHelper(installedApp.appendingPathComponent("Contents/MacOS/Allowance").path, ["--finish-update", String(getpid())]) else {
            prefs.removeObject(forKey: "handoff")
            clearStaging(folder)
            return checkedUpdates(manual: staged.build)
        }
        quit()
    }

    // Nothing of an update outlives the app: an image being prepared is detached and a candidate never installed is removed
    func applicationWillTerminate(_ note: Notification) {
        if let folder = update.preparing {
            // The image is mounted only once its folder exists, so a quit during the download asks nothing of the disk tools
            if FileManager.default.fileExists(atPath: folder.appendingPathComponent("image").path) {
                let detach = detachImage, image = folder.appendingPathComponent("Allowance.dmg"), done = DispatchSemaphore(value: 0)
                let mount = folder.appendingPathComponent("image")
                DispatchQueue.global(qos: .userInitiated).async {
                    _ = detach(image, mount)
                    done.signal()
                }
                // A log out waits for every app to quit, so a stuck disk tool can hold it up for 5 seconds at most
                _ = done.wait(timeout: .now() + 5)
            }
            clearStaging(folder)
        }
        guard update.staged != nil else { return }
        dropStaged()
        // So the next launch checks again
        prefs.removeObject(forKey: "lastUpdateCheck")
    }

    @objc func toggleAutomaticUpdates() {
        let off = !prefs.bool(forKey: "automaticUpdatesOff")
        prefs.set(off, forKey: "automaticUpdatesOff")
        if off {
            stopUpdates()
        } else {
            clearBehind()
            updateTick()
        }
        render()
    }

    // With updates off, Allowance goes back to how it was before they existed, with nothing running, nothing waiting and no row in the menu
    func stopUpdates() {
        update.run.next()
        update.cancel?()
        update.cancel = nil
        update.retry = nil
        update.attempts = nil
        dropStaged()
    }

    // A row the user has clicked goes away until the days behind add up again, so a network that never reaches GitHub isn't nagged
    @objc func openReleases() {
        clearBehind()
        openPage(Release.page)
        render()
    }
}
