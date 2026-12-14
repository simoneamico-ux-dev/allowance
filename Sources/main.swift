import Cocoa

// The first argument picks the operation, and each one accepts exactly its own arguments
let arguments = Array(CommandLine.arguments.dropFirst())

switch arguments.first {
// `Allowance --uninstall` runs the same uninstall as the menu item, for uninstall.sh
case "--uninstall":
    guard arguments.count == 1 else { exit(2) }
    exit(uninstallEverything() ? 0 : 1)

// `Allowance --finish-update <pid>`: the last step of an update, after the app with that pid (the number of its
// process) has quit, and only in the published copies.
case "--finish-update":
    guard Release.built, arguments.count == 2, let pid = pid_t(arguments[1]), pid > 0 else { exit(2) }
    // The handoff is read once and then forgotten, so a later call finds nothing to do
    let handoff = Handoff(record: prefs.dictionary(forKey: "handoff"))
    prefs.removeObject(forKey: "handoff")
    prefs.synchronize()
    guard let handoff else {
        // Nothing was handed off, so the helper reopens the app that started it only after that app has quit
        if waitForExit(pid, within: 120) { _ = openApp(Bundle.main.bundleURL) }
        exit(1)
    }
    exit(finishUpdate(handoff, installed: Bundle.main.bundleURL, pid: pid) ? 0 : 1)

// `Allowance --check-release <image> <build.txt>`: release.sh has the finished image and its announcement checked by the
// same code that updates.
case "--check-release":
    guard arguments.count == 3, let release = announcement(try? String(contentsOfFile: arguments[2], encoding: .utf8)) else { exit(2) }
    let image = URL(fileURLWithPath: arguments[1])
    // The image is checked like a download, that is copied into a staging folder of its own
    guard let folder = stagingFolder(for: image),
          (try? FileManager.default.copyItem(at: image, to: folder.appendingPathComponent("Allowance.dmg"))) != nil else { exit(2) }
    let result = prepare(image: folder.appendingPathComponent("Allowance.dmg"), build: release.build, in: folder)
    // The announcement asks for exactly the macOS the app asks for
    var needed: OperatingSystemVersion?
    if case let .ready(copy) = result { needed = systemVersion(bundleInfo(copy)["LSMinimumSystemVersion"] as? String) }
    clearStaging(folder)
    guard let needed, atLeast(needed, release.macOS), atLeast(release.macOS, needed) else { exit(1) }
    exit(0)

default:
    break
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
