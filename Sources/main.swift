import Cocoa

// The first argument names the operation, and each takes exactly its own arguments
let arguments = Array(CommandLine.arguments.dropFirst())

switch arguments.first {
// `Allowance --uninstall` runs the same uninstall as the menu item, for uninstall.sh
case "--uninstall":
    guard arguments.count == 1 else { exit(2) }
    exit(uninstallEverything() ? 0 : 1)

// `Allowance --finish-update <pid>`: the last step of an update, once the app with that pid has quit. Published copies only
case "--finish-update":
    guard Release.built, arguments.count == 2, let pid = pid_t(arguments[1]), pid > 0 else { exit(2) }
    // The handoff is read once and forgotten, so a later call finds nothing to do
    let handoff = Handoff(record: prefs.dictionary(forKey: "handoff"))
    prefs.removeObject(forKey: "handoff")
    prefs.synchronize()
    guard let handoff else {
        // Nothing handed over: the app that started me is only opened again once it has quit
        if waitForExit(pid, within: 120) { _ = openApp(Bundle.main.bundleURL) }
        exit(1)
    }
    exit(finishUpdate(handoff, installed: Bundle.main.bundleURL, pid: pid) ? 0 : 1)

// `Allowance --check-release <image> <build>`: release.sh has the finished image checked by the code that updates
case "--check-release":
    guard arguments.count == 3, let build = buildNumber(arguments[2]) else { exit(2) }
    let image = URL(fileURLWithPath: arguments[1])
    // Checked as a download is: a copy in a staging folder of its own
    guard let folder = stagingFolder(for: image),
          (try? FileManager.default.copyItem(at: image, to: folder.appendingPathComponent("Allowance.dmg"))) != nil else { exit(2) }
    let result = prepare(image: folder.appendingPathComponent("Allowance.dmg"), build: build, in: folder)
    clearStaging(folder)
    guard case .ready = result else { exit(1) }
    exit(0)

default:
    break
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
