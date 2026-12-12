import Cocoa

// `Allowance --uninstall` runs the same uninstall as the menu item, for uninstall.sh
if CommandLine.arguments.contains("--uninstall") {
    exit(uninstallEverything() ? 0 : 1)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
