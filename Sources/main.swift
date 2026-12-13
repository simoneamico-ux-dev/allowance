import Cocoa

// `Allowance --uninstall` runs the same uninstall as the menu item, for uninstall.sh
if CommandLine.arguments.contains("--uninstall") {
    exit(uninstallEverything() ? 0 : 1)
}

// `Allowance --finish-update <app> <pid> <build>`: the last step of an update, once the old app has quit
if let i = CommandLine.arguments.firstIndex(of: "--finish-update"), CommandLine.arguments.count == i + 4,
   let pid = pid_t(CommandLine.arguments[i + 2]), pid > 0, let build = Int(CommandLine.arguments[i + 3]) {
    // Its own session, so nothing that ends the old app ends this step too
    setsid()
    exit(finishUpdate(staged: URL(fileURLWithPath: CommandLine.arguments[i + 1]), installed: Bundle.main.bundleURL, pid: pid, build: build) ? 0 : 1)
}

// `Allowance --check-release <image> <build>`: release.sh has the finished image checked by the code that updates
if let i = CommandLine.arguments.firstIndex(of: "--check-release"), CommandLine.arguments.count == i + 3,
   let build = Int(CommandLine.arguments[i + 2]),
   let folder = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                             appropriateFor: URL(fileURLWithPath: CommandLine.arguments[i + 1]), create: true) {
    let ready = prepare(image: URL(fileURLWithPath: CommandLine.arguments[i + 1]), build: build, in: folder) != nil
    try? FileManager.default.removeItem(at: folder)
    exit(ready ? 0 : 1)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
