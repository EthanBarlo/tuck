import AppKit
import ServiceManagement

/// Hides menu bar items using three status items we own. Reading right to left:
///
///   [Always] ‹toggle›  │divider  [Hidden]  ┊alwaysHiddenDivider  [Never]
///
/// To collapse a section, its divider's length is set very large, which pushes every item to the
/// left of it off-screen. So collapsing `divider` hides Hidden and Never; collapsing
/// `alwaysHiddenDivider` hides only Never. Items are moved between sections by ⌘-dragging,
/// either by hand or from the Arrange window (see `LayoutModel`).
@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    enum State { case collapsed, expanded, showingAll }

    /// Frames of our three items, in global screen coordinates with the origin at the top left
    /// (the same space as Accessibility positions and CGEvent locations).
    struct Anchors {
        let toggle: CGRect
        let divider: CGRect
        let alwaysHidden: CGRect
    }

    private static let offscreenLength: CGFloat = 10_000
    private static let dividerLength: CGFloat = 12
    private static let autoCollapseKey = "autoCollapseDelay"
    private static let autoCollapseChoices: [(String, TimeInterval)] = [
        ("Never", 0), ("5 seconds", 5), ("10 seconds", 10), ("15 seconds", 15),
        ("30 seconds", 30), ("1 minute", 60),
    ]

    private let toggle: NSStatusItem
    private let divider: NSStatusItem
    private let alwaysHiddenDivider: NSStatusItem
    private let menu = NSMenu()
    private(set) var state: State = .showingAll
    private var autoCollapseTimer: Timer?
    private lazy var arrangeWindow = ArrangeWindowController(controller: self)

    /// True while the Arrange window is open: auto-collapse is paused.
    private(set) var isArranging = false

    private var autoCollapseDelay: TimeInterval {
        get { UserDefaults.standard.object(forKey: Self.autoCollapseKey) as? Double ?? 15 }
        set { UserDefaults.standard.set(newValue, forKey: Self.autoCollapseKey) }
    }

    override init() {
        // macOS adds new status items at the far left of the menu bar items. On a crowded bar
        // that's behind the notch, where they can't be seen. So on first launch we seed each
        // item's saved position (points from the right edge) so all three sit next to Control
        // Center, in the order toggle → divider → alwaysHiddenDivider (right to left). After that,
        // macOS saves wherever the items get dragged under the same keys.
        let names = ["Tuck.Toggle", "Tuck.Divider", "Tuck.AlwaysHiddenDivider"]
        for (index, name) in names.enumerated() {
            let key = "NSStatusItem Preferred Position \(name)"
            if UserDefaults.standard.object(forKey: key) == nil {
                UserDefaults.standard.set(Double(index), forKey: key)
            }
        }

        // The autosaveName is set before the item gets a width, so it appears at the saved
        // position right away instead of jumping there.
        func makeItem(_ name: String) -> NSStatusItem {
            let item = NSStatusBar.system.statusItem(withLength: 0)
            item.autosaveName = name
            return item
        }
        toggle = makeItem(names[0])
        divider = makeItem(names[1])
        alwaysHiddenDivider = makeItem(names[2])
        toggle.length = NSStatusItem.variableLength
        super.init()

        for item in [toggle, divider, alwaysHiddenDivider] {
            item.button?.target = self
            item.button?.action = #selector(itemClicked(_:))
            item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        divider.button?.setAccessibilityLabel("Tuck divider: items to the left are hidden when collapsed")
        alwaysHiddenDivider.button?.setAccessibilityLabel("Tuck divider: items to the left are never shown")

        menu.delegate = self
        apply(.showingAll)
        // Give the menu bar a moment to lay out so the order check can read real positions.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !self.isArranging else { return }
            self.transition(to: .collapsed)
        }
    }

    // MARK: - Arranging

    func openArrangeWindow() {
        arrangeWindow.show()
    }

    func beginArranging() {
        isArranging = true
        apply(.showingAll)
    }

    func endArranging() {
        isArranging = false
        transition(to: .collapsed)
    }

    /// Switches state without the order check. Used while moving items, when the check's alert
    /// would get in the way.
    func show(_ newState: State) {
        apply(newState)
    }

    /// Whether menu bar icons are currently drawn light-on-dark, so captured icons can be shown
    /// on a matching background.
    var menuBarIsDark: Bool {
        let appearance = toggle.button?.effectiveAppearance ?? NSApp.effectiveAppearance
        return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    func anchors() -> Anchors? {
        guard let t = frame(of: toggle), let d = frame(of: divider), let a = frame(of: alwaysHiddenDivider)
        else { return nil }
        return Anchors(toggle: t, divider: d, alwaysHidden: a)
    }

    private func frame(of item: NSStatusItem) -> CGRect? {
        guard let window = item.button?.window else { return nil }
        let f = window.frame
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
    }

    // MARK: - Clicks

    @objc private func itemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let flags = event?.modifierFlags ?? []
        if event?.type == .rightMouseUp || flags.contains(.control) {
            showMenu(from: sender)
        } else if flags.contains(.option) {
            transition(to: state == .showingAll ? .collapsed : .showingAll)
        } else {
            transition(to: state == .collapsed ? .expanded : .collapsed)
        }
    }

    private func showMenu(from button: NSStatusBarButton) {
        let item = [toggle, divider, alwaysHiddenDivider].first { $0.button === button } ?? toggle
        item.menu = menu
        button.performClick(nil)
    }

    // MARK: - State

    private func transition(to newState: State) {
        if newState != .showingAll, let problem = orderProblem() {
            apply(.showingAll)
            explainOrder(problem)
            return
        }
        apply(newState)
    }

    private func apply(_ newState: State) {
        state = newState
        switch newState {
        case .collapsed:
            setCollapsed(alwaysHiddenDivider, true, dashed: true)
            setCollapsed(divider, true, dashed: false)
        case .expanded:
            setCollapsed(alwaysHiddenDivider, true, dashed: true)
            setCollapsed(divider, false, dashed: false)
        case .showingAll:
            setCollapsed(alwaysHiddenDivider, false, dashed: true)
            setCollapsed(divider, false, dashed: false)
        }

        let symbol = newState == .collapsed ? "chevron.left" : "chevron.right"
        let label = newState == .collapsed ? "Show hidden menu bar items" : "Hide menu bar items"
        toggle.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        toggle.button?.setAccessibilityLabel(label)

        if newState == .collapsed || isArranging {
            autoCollapseTimer?.invalidate()
            autoCollapseTimer = nil
        } else {
            scheduleAutoCollapse(after: autoCollapseDelay)
        }
    }

    private func setCollapsed(_ item: NSStatusItem, _ collapsed: Bool, dashed: Bool) {
        item.length = collapsed ? Self.offscreenLength : Self.dividerLength
        item.button?.image = collapsed ? nil : Self.lineImage(dashed: dashed)
    }

    /// Checks that the dividers sit to the left of the toggle. If they didn't, collapsing would push
    /// the toggle off-screen and leave the user with no way to bring their items back.
    private func orderProblem() -> String? {
        func minX(_ item: NSStatusItem) -> CGFloat? {
            guard item.length != Self.offscreenLength else { return nil }
            return item.button?.window?.frame.minX
        }
        let t = minX(toggle), d = minX(divider), a = minX(alwaysHiddenDivider)
        if let t, let d, d > t {
            return "The solid divider (│) needs to be to the left of the arrow."
        }
        if let d, let a, a > d {
            return "The dotted divider (┊) needs to be to the left of the solid divider (│)."
        }
        if let t, let a, a > t {
            return "The dotted divider (┊) needs to be to the left of the arrow."
        }
        return nil
    }

    // MARK: - Auto-collapse

    private func scheduleAutoCollapse(after delay: TimeInterval) {
        autoCollapseTimer?.invalidate()
        autoCollapseTimer = nil
        guard delay > 0 else { return }
        autoCollapseTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.autoCollapseFired() }
        }
    }

    private func autoCollapseFired() {
        guard state != .collapsed, !isArranging else { return }
        if userIsInMenuBar() {
            scheduleAutoCollapse(after: 3) // check again shortly; don't yank items mid-use
        } else {
            transition(to: .collapsed)
        }
    }

    /// Runs once when the timer fires, never in a loop: is the pointer in the menu bar, or is a
    /// menu open (for example, one belonging to an item the user just revealed)?
    private func userIsInMenuBar() -> Bool {
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
            let barHeight = max(screen.frame.maxY - screen.visibleFrame.maxY, NSStatusBar.system.thickness)
            if mouse.y >= screen.frame.maxY - barHeight { return true }
        }
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return windows.contains { ($0[kCGWindowLayer as String] as? Int) == menuLevel }
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let arrange = NSMenuItem(title: "Arrange Icons…", action: #selector(menuArrange), keyEquivalent: ",")
        arrange.target = self
        menu.addItem(arrange)

        let showAll = NSMenuItem(
            title: state == .showingAll ? "Hide Items" : "Show All Items (⌥-click)",
            action: #selector(menuToggleShowAll), keyEquivalent: "")
        showAll.target = self
        menu.addItem(showAll)
        menu.addItem(.separator())

        let autoItem = NSMenuItem(title: "Auto-Hide After", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (title, seconds) in Self.autoCollapseChoices {
            let choice = NSMenuItem(title: title, action: #selector(menuSetAutoCollapse(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = seconds
            choice.state = seconds == autoCollapseDelay ? .on : .off
            sub.addItem(choice)
        }
        autoItem.submenu = sub
        menu.addItem(autoItem)

        let login = NSMenuItem(title: "Launch at Login", action: #selector(menuToggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Tuck", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    func menuDidClose(_ menu: NSMenu) {
        // Detach so the next left-click goes to itemClicked instead of reopening the menu.
        for item in [toggle, divider, alwaysHiddenDivider] { item.menu = nil }
    }

    @objc private func menuArrange() {
        openArrangeWindow()
    }

    @objc private func menuToggleShowAll() {
        transition(to: state == .showingAll ? .collapsed : .showingAll)
    }

    @objc private func menuSetAutoCollapse(_ sender: NSMenuItem) {
        autoCollapseDelay = sender.representedObject as? Double ?? 0
        if state != .collapsed && !isArranging { scheduleAutoCollapse(after: autoCollapseDelay) }
    }

    @objc private func menuToggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            alert("Couldn't change Launch at Login", error.localizedDescription)
        }
    }

    private func explainOrder(_ problem: String) {
        alert("Tuck's dividers are out of order", problem + """


            Everything is shown for now. Hold ⌘ and drag the dividers so that, from right to left, \
            the order is: arrow ‹, solid divider │, dotted divider ┊.
            """)
    }

    private func alert(_ title: String, _ message: String) {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    // MARK: - Drawing

    private static func lineImage(dashed: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 4, height: 16), flipped: false) { rect in
            let path = NSBezierPath()
            path.move(to: NSPoint(x: rect.midX, y: rect.minY + 1))
            path.line(to: NSPoint(x: rect.midX, y: rect.maxY - 1))
            path.lineWidth = 1.5
            if dashed { path.setLineDash([2, 2], count: 2, phase: 0) }
            NSColor.black.setStroke()
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }
}
