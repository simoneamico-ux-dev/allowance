import Cocoa

let arguments = CommandLine.arguments

// `Allowance --uninstall` runs the same uninstall as the menu item, for uninstall.sh
if arguments.contains("--uninstall") {
    exit(uninstallEverything() ? 0 : 1)
}

// `Allowance --finish-update <app> <pid> <build>`: the last step of an update, once the old app has quit. Published copies only
if let i = arguments.firstIndex(of: "--finish-update") {
    guard Release.built, arguments.count == i + 4, let pid = pid_t(arguments[i + 2]), pid > 0, let build = buildNumber(arguments[i + 3]) else { exit(2) }
    exit(finishUpdate(staged: URL(fileURLWithPath: arguments[i + 1]), installed: Bundle.main.bundleURL, pid: pid, build: build) ? 0 : 1)
}

// `Allowance --check-release <image> <build>`: release.sh has the finished image checked by the code that updates.
// Any mistake in the request ends here with an error, never in the app starting
if let i = arguments.firstIndex(of: "--check-release") {
    guard arguments.count == i + 3, let build = buildNumber(arguments[i + 2]) else { exit(2) }
    let image = URL(fileURLWithPath: arguments[i + 1])
    // Checked as a download is: a copy in a staging folder of its own
    guard let folder = stagingFolder(for: image),
          (try? FileManager.default.copyItem(at: image, to: folder.appendingPathComponent("Allowance.dmg"))) != nil else { exit(2) }
    let result = prepare(image: folder.appendingPathComponent("Allowance.dmg"), build: build, in: folder)
    clearStaging(folder)
    guard case .ready = result else { exit(1) }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
