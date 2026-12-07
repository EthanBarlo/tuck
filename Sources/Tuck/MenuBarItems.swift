import AppKit
import ApplicationServices

enum Section: String, CaseIterable, Identifiable, Sendable {
    case always, hidden, never

    var id: String { rawValue }

    var title: String {
        switch self {
        case .always: "Always"
        case .hidden: "Hidden"
        case .never: "Never"
        }
    }

    var caption: String {
        switch self {
        case .always: "Always in the menu bar"
        case .hidden: "Shown when you click ‹"
        case .never: "Shown only when you ⌥-click ‹"
        }
    }
}

/// Wraps an AXUIElement so it can come back from the background read. AX elements are safe to
/// use from any thread.
final class AXRef: @unchecked Sendable {
    let element: AXUIElement
    init(_ element: AXUIElement) { self.element = element }
}

/// Another app's menu bar item, read through Accessibility.
struct MenuBarItem: Identifiable, Sendable, Hashable {
    var id: String
    let name: String
    let bundleID: String?
    let pid: pid_t
    /// Global screen coordinates, origin at the top left.
    let frame: CGRect
    /// SF Symbol for system items, which would otherwise all get Control Center's app icon.
    let symbol: String?
    let ref: AXRef

    static func == (a: MenuBarItem, b: MenuBarItem) -> Bool { a.id == b.id && a.frame == b.frame }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// Current frame, read straight from the item (one quick AX call).
    func currentFrame() -> CGRect? { MenuBarItems.frame(of: ref.element) }
}

struct RunningAppInfo: Sendable {
    let pid: pid_t
    let bundleID: String?
    let name: String
}

enum MenuBarItems {
    /// System items macOS won't let anyone move.
    private static let unmovable: Set<String> = [
        "com.apple.menuextra.clock", "com.apple.menuextra.controlcenter",
    ]
    static let systemBundles: Set<String> = ["com.apple.controlcenter", "com.apple.systemuiserver"]

    static func runningApps() -> [RunningAppInfo] {
        let own = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications
            .filter { $0.processIdentifier != own }  // AX calls into ourselves would deadlock
            .map { RunningAppInfo(pid: $0.processIdentifier, bundleID: $0.bundleIdentifier, name: $0.localizedName ?? "App") }
    }

    /// Reads every app's menu bar items. Blocking (one AX round trip per app), so call it off the
    /// main thread. Only runs when the Arrange window asks for it.
    static func read(apps: [RunningAppInfo]) -> [MenuBarItem] {
        var result: [MenuBarItem] = []
        for app in apps {
            let element = AXUIElementCreateApplication(app.pid)
            AXUIElementSetMessagingTimeout(element, 0.25)  // don't stall on a hung app
            guard let bar: AXUIElement = attribute(element, "AXExtrasMenuBar"),
                  let children: [AXUIElement] = attribute(bar, kAXChildrenAttribute)
            else { continue }

            struct Raw { let element: AXUIElement; let frame: CGRect; let identifier: String?; let label: String? }
            let raws: [Raw] = children.compactMap { child in
                guard let frame = frame(of: child), frame.width > 0, frame.height > 0 else { return nil }
                let identifier: String? = attribute(child, "AXIdentifier")
                if let identifier, unmovable.contains(identifier) { return nil }
                let description: String? = attribute(child, kAXDescriptionAttribute)
                let title: String? = attribute(child, kAXTitleAttribute)
                let label = [description, title].compactMap { $0 }.first { !$0.isEmpty }
                return Raw(element: child, frame: frame, identifier: identifier, label: label)
            }

            let isSystem = app.bundleID.map(systemBundles.contains) ?? false
            for (index, raw) in raws.enumerated() {
                let name: String
                if isSystem {
                    name = raw.label ?? raw.identifier.map(readableName) ?? "System item"
                } else if raws.count == 1 {
                    name = app.name
                } else if let label = raw.label, label != app.name {
                    name = "\(app.name): \(label)"
                } else {
                    name = "\(app.name) \(index + 1)"
                }
                // Labels can hold live values (iStat's "CPU 59%"), so they can't be part of the id.
                let key = raw.identifier ?? "#\(index)"
                result.append(MenuBarItem(
                    id: "\(app.bundleID ?? String(app.pid))|\(key)",
                    name: name, bundleID: app.bundleID, pid: app.pid, frame: raw.frame,
                    symbol: isSystem ? symbol(for: raw.identifier ?? raw.label ?? "") : nil,
                    ref: AXRef(raw.element)))
            }
        }
        return result
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value as? T
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        var position = CGPoint.zero, size = CGSize.zero
        guard let p: AXValue = attribute(element, kAXPositionAttribute),
              let s: AXValue = attribute(element, kAXSizeAttribute),
              AXValueGetValue(p, .cgPoint, &position), AXValueGetValue(s, .cgSize, &size)
        else { return nil }
        return CGRect(origin: position, size: size)
    }

    private static func readableName(_ identifier: String) -> String {
        let last = identifier.split(separator: ".").last.map(String.init) ?? identifier
        return last.prefix(1).uppercased() + last.dropFirst()
    }

    private static func symbol(for key: String) -> String {
        let k = key.lowercased()
        let table: [(String, String)] = [
            ("wifi", "wifi"), ("wi-fi", "wifi"), ("battery", "battery.75percent"),
            ("bluetooth", "dot.radiowaves.left.and.right"), ("sound", "speaker.wave.2.fill"),
            ("volume", "speaker.wave.2.fill"), ("focus", "moon.fill"), ("display", "sun.max.fill"),
            ("nowplaying", "play.fill"), ("now playing", "play.fill"), ("airdrop", "dot.radiowaves.up.forward"),
            ("keyboard", "keyboard"), ("textinput", "keyboard"), ("timemachine", "clock.arrow.circlepath"),
            ("user", "person.crop.circle"), ("siri", "mic.fill"), ("spotlight", "magnifyingglass"),
            ("screenmirroring", "rectangle.on.rectangle"), ("vpn", "lock.shield"),
            ("accessibility", "accessibility"), ("weather", "cloud.sun.fill"),
        ]
        return table.first { k.contains($0.0) }?.1 ?? "switch.2"
    }

    // MARK: - Moving

    /// A menu bar item's window, from the window list.
    struct StatusWindow {
        let frame: CGRect
        /// The item's autosave name, the key its position is saved under. Only readable with
        /// Screen Recording permission.
        let title: String?
        let onScreen: Bool
    }

    static func statusWindows() -> [StatusWindow] {
        let level = Int(CGWindowLevelForKey(.statusWindow))
        let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == level,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), frame.height < 60
            else { return nil }
            return StatusWindow(frame: frame, title: info[kCGWindowName as String] as? String,
                                onScreen: info[kCGWindowIsOnscreen as String] as? Bool ?? false)
        }
    }

    /// The window that holds an item. An item's Accessibility frame is inset within its window.
    static func window(for item: MenuBarItem, in windows: [StatusWindow]) -> StatusWindow? {
        let center = CGPoint(x: item.frame.midX, y: item.frame.midY)
        return windows.filter { $0.frame.contains(center) }.min { $0.frame.width < $1.frame.width }
    }

    /// Left edge of the part of the menu bar where items can be seen (and so dragged): the
    /// leftmost item window macOS is actually showing. Items further left (behind the notch, or
    /// pushed out on a crowded bar) are off-screen.
    static func visibleMinX() -> CGFloat {
        statusWindows().filter { $0.onScreen && $0.frame.minY < 5 }.map(\.frame.minX).min() ?? 0
    }

    /// ⌘-drags from one point to another by posting mouse events, exactly as a person would,
    /// then puts the pointer back. Needs Accessibility, and both points must be visible.
    @MainActor
    static func commandDrag(from start: CGPoint, to end: CGPoint) async {
        let restore = CGEvent(source: nil)?.location
        let source = CGEventSource(stateID: .hidSystemState)
        func post(_ type: CGEventType, _ point: CGPoint) {
            guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                      mouseCursorPosition: point, mouseButton: .left) else { return }
            event.flags = .maskCommand
            event.post(tap: .cghidEventTap)
        }
        post(.leftMouseDown, start)
        try? await Task.sleep(for: .milliseconds(60))
        let steps = 8
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            post(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
            try? await Task.sleep(for: .milliseconds(8))
        }
        try? await Task.sleep(for: .milliseconds(60))
        post(.leftMouseUp, end)
        if let restore { CGWarpMouseCursorPosition(restore) }
    }
}
