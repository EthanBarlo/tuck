import AppKit
import OSLog

private let log = Logger(subsystem: "io.github.ethanbarlo.tuck", category: "positions")

/// macOS saves each menu bar item's position in its app's settings, under
/// "NSStatusItem Preferred Position <autosave name>": a distance from the right edge of the screen.
/// Items are laid out in order of these values, and an app reads them when it creates its items.
/// So an item that can't be dragged (because it's off-screen) can still be moved: save a new value
/// and reopen the app.
enum SavedPositions {
    static func key(_ autosaveName: String) -> String {
        "NSStatusItem Preferred Position \(autosaveName)"
    }

    /// Tuck's own items' saved positions.
    static func own(_ autosaveName: String) -> Double? {
        UserDefaults.standard.object(forKey: key(autosaveName)) as? Double
    }

    /// Where an app keeps its settings: its sandbox container if it has one.
    static func domain(for bundleID: String) -> String {
        let container = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/\(bundleID)/Data/Library/Preferences/\(bundleID).plist")
        return FileManager.default.fileExists(atPath: container.path) ? container.path : bundleID
    }

    static func write(_ value: Double, for autosaveName: String, in domain: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        process.arguments = ["write", domain, key(autosaveName), "-float", String(value)]
        try? process.run()
        process.waitUntilExit()
    }

    /// Quits an app, saves new positions for its items, and opens it again. Returns false if the
    /// app wouldn't quit (Tuck never force-quits).
    @MainActor
    static func reopen(pid: pid_t, bundleID: String, positions: [String: Double]) async -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid), let url = app.bundleURL else { return false }
        let domain = domain(for: bundleID)
        func save() {
            for (name, value) in positions { write(value, for: name, in: domain) }
        }

        // Saved before quitting too, in case something relaunches the app the moment it quits.
        save()
        app.terminate()
        for _ in 0..<50 where !app.isTerminated {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard app.isTerminated else {
            log.notice("\(bundleID, privacy: .public) didn't quit")
            return false
        }
        save()
        try? await Task.sleep(for: .milliseconds(300))

        if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.addsToRecentItems = false
            NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
        }

        // Wait for its items to come back.
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(150))
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
               itemCount(pid: running.processIdentifier) >= positions.count {
                try? await Task.sleep(for: .milliseconds(300))  // let the menu bar settle
                log.notice("reopened \(bundleID, privacy: .public)")
                return true
            }
        }
        log.notice("\(bundleID, privacy: .public) reopened, but its items didn't come back in time")
        return true
    }

    private static func itemCount(pid: pid_t) -> Int {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.25)
        var bar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXExtrasMenuBar" as CFString, &bar) == .success,
              let bar, CFGetTypeID(bar) == AXUIElementGetTypeID() else { return 0 }
        var children: CFTypeRef?
        AXUIElementCopyAttributeValue(bar as! AXUIElement, kAXChildrenAttribute as CFString, &children)
        return (children as? [AXUIElement])?.count ?? 0
    }
}
