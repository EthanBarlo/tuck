import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: StatusBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        migrateSettings()
        controller = StatusBarController()
        // Also reopen it when macOS restarted Tuck after a permission change.
        let resume = PermissionGuide.shouldResumeArranging()
        if CommandLine.arguments.contains("--arrange") || resume {
            controller?.openArrangeWindow()
        }
    }

    /// Early builds used the bundle ID `local.tuck.menubar`. Copy their settings once, including
    /// where Tuck's own items sit in the menu bar, so switching IDs doesn't reshuffle the user's
    /// sections.
    private func migrateSettings() {
        let defaults = UserDefaults.standard
        let doneKey = "MigratedFromLocalID"
        guard !defaults.bool(forKey: doneKey) else { return }
        defaults.set(true, forKey: doneKey)
        guard let old = defaults.persistentDomain(forName: "local.tuck.menubar") else { return }
        for (key, value) in old where defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
