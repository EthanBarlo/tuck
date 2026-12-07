import AppKit
import Observation
import OSLog
import SwiftUI
import UniformTypeIdentifiers

private let log = Logger(subsystem: "io.github.ethanbarlo.tuck", category: "arrange")

/// The Arrange window's state. The user rearranges a draft; nothing in the menu bar changes until
/// they press Apply. All of this runs only while the window is open.
@MainActor @Observable
final class LayoutModel {
    static let stripHeight: CGFloat = 28
    static let spacing: CGFloat = 2
    static let padding: CGFloat = 6

    /// What the menu bar holds now, left to right within each section.
    private(set) var actual: [Section: [String]] = [:]
    /// What the user wants, left to right within each section.
    private(set) var draft: [Section: [String]] = [:]
    private(set) var images: [String: NSImage] = [:]
    private(set) var trusted = AXIsProcessTrusted()
    private(set) var canCaptureIcons = IconCapture.allowed
    private(set) var busy = false
    private(set) var message: String?
    private(set) var menuBarIsDark = true
    var hoverSection: Section?

    @ObservationIgnored private var byID: [String: MenuBarItem] = [:]
    /// Item id → the autosave name its position is saved under (needs Screen Recording).
    @ObservationIgnored private var autosaveNames: [String: String] = [:]
    @ObservationIgnored private var dragging: String?
    @ObservationIgnored private unowned let controller: StatusBarController
    @ObservationIgnored private var iconCache: [String: NSImage] = [:]

    init(controller: StatusBarController) {
        self.controller = controller
    }

    /// Order inside Never isn't kept: most of those items are off-screen, so it rarely matters.
    var hasChanges: Bool { !Self.matches(draft, actual) }

    private static func matches(_ a: [Section: [String]], _ b: [Section: [String]]) -> Bool {
        a[.always] ?? [] == b[.always] ?? [] && a[.hidden] ?? [] == b[.hidden] ?? []
            && Set(a[.never] ?? []) == Set(b[.never] ?? [])
    }

    func ids(in section: Section) -> [String] { draft[section] ?? [] }
    func item(_ id: String) -> MenuBarItem? { byID[id] }

    func checkTrust() {
        trusted = AXIsProcessTrusted()
        canCaptureIcons = IconCapture.allowed
    }

    func requestTrust() {
        PermissionGuide.shared.show(.accessibility) { [controller] _ in
            // Granted or not, bring the Arrange window back in front of whatever macOS
            // activated when System Settings closed. Becoming key re-checks and refreshes.
            controller.openArrangeWindow()
        }
    }

    func requestScreenRecording() {
        PermissionGuide.shared.show(.screenRecording) { [controller] outcome in
            // Screen Recording only takes effect after Tuck relaunches.
            if outcome.granted || outcome.dropped {
                relaunchIntoArrange()
            } else {
                controller.openArrangeWindow()
            }
        }
    }

    func appIcon(for item: MenuBarItem) -> NSImage {
        let key = item.bundleID ?? String(item.pid)
        if let cached = iconCache[key] { return cached }
        let icon = NSRunningApplication(processIdentifier: item.pid)?.icon
            ?? NSImage(systemSymbolName: "app", accessibilityDescription: nil) ?? NSImage()
        iconCache[key] = icon
        return icon
    }

    func displayWidth(_ id: String) -> CGFloat {
        guard let image = images[id], image.size.height > 0 else { return 30 }
        return (image.size.width * Self.stripHeight / image.size.height).rounded()
    }

    // MARK: Reading

    /// Reads where every item is, with every section showing so all items have real positions.
    /// - Parameter keeping: a draft to keep showing (during and after an Apply).
    func refresh(keeping pending: [Section: [String]]? = nil) async {
        checkTrust()
        guard trusted else { return }
        controller.show(.showingAll)
        menuBarIsDark = controller.menuBarIsDark
        try? await Task.sleep(for: .milliseconds(250))

        let found = assignIDs(await Self.readItems())
        guard let anchors = controller.anchors() else {
            message = "Couldn't find Tuck's own menu bar items."
            return
        }
        byID = Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var sections: [Section: [String]] = [.always: [], .hidden: [], .never: []]
        for item in found.sorted(by: { $0.frame.midX < $1.frame.midX }) {
            sections[Self.section(atX: item.frame.midX, anchors), default: []].append(item.id)
        }
        actual = sections
        draft = Self.reconcile(pending ?? sections, with: sections)
        log.notice("refresh: \(found.count) items, always \(sections[.always]!.count), hidden \(sections[.hidden]!.count), never \(sections[.never]!.count)")

        if canCaptureIcons {
            let captured = await IconCapture.capture(found)
            images = images.filter { byID[$0.key] != nil }.merging(captured) { _, new in new }
            if let light = IconCapture.iconsAreLight(Array(captured.values)) { menuBarIsDark = light }
            log.notice("captured \(captured.count) of \(found.count) icons")
        }
    }

    /// Gives each item an id that survives reordering and its app reopening: its app plus the
    /// autosave name its position is saved under. That name comes from the item's window title,
    /// which needs Screen Recording; without it, items keep their previous id by AX element.
    private func assignIDs(_ found: [MenuBarItem]) -> [MenuBarItem] {
        let windows = MenuBarItems.statusWindows()
        let previous = Array(byID.values)
        var result = found
        var used = Set<String>()
        var unnamed: [Int] = []
        autosaveNames = [:]
        for i in result.indices {
            if let bundle = result[i].bundleID,
               let title = MenuBarItems.window(for: result[i], in: windows)?.title, !title.isEmpty,
               used.insert("\(bundle)|\(title)").inserted {
                result[i].id = "\(bundle)|\(title)"
                autosaveNames[result[i].id] = title
            } else {
                unnamed.append(i)
            }
        }
        for i in unnamed {
            if let old = previous.first(where: { CFEqual($0.ref.element, result[i].ref.element) }),
               used.insert(old.id).inserted {
                result[i].id = old.id
                continue
            }
            var id = result[i].id, n = 1
            while used.contains(id) { n += 1; id = "\(result[i].id)~\(n)" }
            result[i].id = id
            used.insert(id)
        }
        return result
    }

    /// Keeps the pending order, drops items that went away, and adds new items where they are now.
    private static func reconcile(_ pending: [Section: [String]], with actual: [Section: [String]]) -> [Section: [String]] {
        let present = Set(actual.values.flatMap { $0 })
        var result = pending.mapValues { $0.filter(present.contains) }
        let placed = Set(result.values.flatMap { $0 })
        for (section, ids) in actual {
            result[section, default: []].append(contentsOf: ids.filter { !placed.contains($0) })
        }
        return result
    }

    private static func section(atX x: CGFloat, _ anchors: StatusBarController.Anchors) -> Section {
        if x > anchors.divider.midX { return .always }
        if x > anchors.alwaysHidden.midX { return .hidden }
        return .never
    }

    private static func readItems() async -> [MenuBarItem] {
        let apps = MenuBarItems.runningApps()
        return await Task.detached { MenuBarItems.read(apps: apps) }.value
    }

    // MARK: Editing the draft

    func beginDrag(_ id: String) {
        dragging = id
    }

    /// Moves the dragged item to wherever the pointer is in a row, so the draft rearranges live.
    func dragOver(_ section: Section, x: CGFloat) {
        guard let id = dragging, !busy else { return }
        let row = draft[section] ?? []
        var left = Self.padding
        var index = 0
        for other in row {
            let width = displayWidth(other)
            if other != id && left + width / 2 < x { index += 1 }
            left += width + Self.spacing
        }
        var next = draft
        for key in Section.allCases { next[key]?.removeAll { $0 == id } }
        next[section, default: []].insert(id, at: min(index, next[section]?.count ?? 0))
        if next != draft {
            withAnimation(.snappy(duration: 0.18)) { draft = next }
        }
    }

    func endDrag() {
        dragging = nil
        hoverSection = nil
    }

    func revert() {
        withAnimation(.snappy(duration: 0.2)) { draft = actual }
        message = nil
    }

    // MARK: Applying

    /// Rearranges the real menu bar to match the draft. Off-screen items that need a new section
    /// are placed by saving their position and reopening their app; everything else is ⌘-dragged.
    /// - Parameter confirm: ask before reopening apps.
    func apply(confirm: Bool = true) async {
        guard !busy, hasChanges else { return }
        busy = true
        defer { busy = false }
        let target = draft

        await refresh(keeping: target)
        var notes: [String] = []
        let placement = await placeUnreachable(target, confirm: confirm)
        notes += placement.notes
        if placement.reopened { await refresh(keeping: target) }
        await dragReachable(draft)

        try? await Task.sleep(for: .milliseconds(300))
        await refresh(keeping: draft)
        if Self.matches(draft, actual) {
            draft = actual
            message = "Done."
            log.notice("apply succeeded")
        } else {
            let wrong = Section.allCases.flatMap { s in (draft[s] ?? []).filter { !(actual[s] ?? []).contains($0) } }
            let names = wrong.compactMap { byID[$0]?.name }.prefix(3).joined(separator: ", ")
            notes.insert(names.isEmpty
                ? "The order didn't come out quite right. Press Apply to try again."
                : "Couldn't move \(names). Press Apply to try again.", at: 0)
            message = notes.joined(separator: " ")
            log.notice("apply incomplete: \(wrong.count) items in the wrong section")
        }
    }

    /// Places items that need a new section but are off-screen, by saving a position just inside
    /// that section and reopening their app (once per app). Their exact order is then fixed by
    /// dragging, since they'll be on-screen if their new section is.
    private func placeUnreachable(_ target: [Section: [String]], confirm: Bool) async -> (reopened: Bool, notes: [String]) {
        guard let anchors = controller.anchors(),
              let toggle = SavedPositions.own("Tuck.Toggle"),
              let alwaysHidden = SavedPositions.own("Tuck.AlwaysHiddenDivider")
        else { return (false, []) }
        let visibleMinX = MenuBarItems.visibleMinX()

        struct Plan { let bundleID: String; let appName: String; var positions: [String: Double] }
        var plans: [pid_t: Plan] = [:]
        var stuck: [String] = []
        for section in Section.allCases {
            let ids = target[section] ?? []
            for (index, id) in ids.enumerated() {
                guard let item = byID[id], item.frame.minX < visibleMinX,
                      Self.section(atX: item.frame.midX, anchors) != section else { continue }
                guard let name = autosaveNames[id], let bundle = item.bundleID,
                      !MenuBarItems.systemBundles.contains(bundle) else {
                    log.notice("can't move off-screen item \(item.name, privacy: .public)")
                    stuck.append(item.name)
                    continue
                }
                // Positions count from the right edge, so bigger is further left. Spacing them by
                // 0.01 keeps them in draft order without passing any other item.
                let step = 0.01
                let value = switch section {
                case .always: toggle - step * Double(index + 1)       // just right of the arrow
                case .hidden: alwaysHidden - step * Double(index + 1) // just right of ┊
                case .never: alwaysHidden + step * Double(ids.count - index) // just left of ┊
                }
                let appName = NSRunningApplication(processIdentifier: item.pid)?.localizedName ?? bundle
                plans[item.pid, default: Plan(bundleID: bundle, appName: appName, positions: [:])].positions[name] = value
            }
        }

        var notes: [String] = []
        if !stuck.isEmpty {
            notes.append(canCaptureIcons
                ? "\(stuck.prefix(3).joined(separator: ", ")) can only be moved while on-screen."
                : "Allow Screen Recording so Tuck can move off-screen icons.")
        }
        guard !plans.isEmpty else { return (false, notes) }

        if confirm {
            let names = plans.values.map(\.appName).sorted().joined(separator: ", ")
            let alert = NSAlert()
            alert.messageText = plans.count == 1 ? "Reopen \(names)?" : "Reopen \(plans.count) apps?"
            alert.informativeText = """
                Some icons are off-screen, so Tuck can't drag them. To move them, Tuck saves their \
                new position, then quickly quits and reopens: \(names).
                """
            alert.addButton(withTitle: "Reopen")
            alert.addButton(withTitle: "Skip These Icons")
            guard alert.runModal() == .alertFirstButtonReturn else { return (false, notes) }
        }

        for (pid, plan) in plans {
            message = "Reopening \(plan.appName)…"
            log.notice("reopen \(plan.bundleID, privacy: .public) with \(plan.positions.description, privacy: .public)")
            if !(await SavedPositions.reopen(pid: pid, bundleID: plan.bundleID, positions: plan.positions)) {
                notes.append("\(plan.appName) wouldn't quit.")
            }
        }
        return (true, notes)
    }

    private enum Slot: Hashable { case item(String), alwaysHidden, divider, toggle }

    /// ⌘-drags on-screen items into place, using as few drags as it can: items already in the
    /// right place and order stay put.
    private func dragReachable(_ target: [Section: [String]]) async {
        var desired: [Slot] = (target[.never] ?? []).map { Slot.item($0) }
        desired.append(.alwaysHidden)
        desired += (target[.hidden] ?? []).map { Slot.item($0) }
        desired += [.divider, .toggle]
        desired += (target[.always] ?? []).map { Slot.item($0) }

        guard var frames = currentFrames(for: desired), let anchors = controller.anchors() else { return }
        let visibleMinX = MenuBarItems.visibleMinX()

        // Items already in Never stay (their order isn't kept). In the other sections, the longest
        // run already in the wanted order stays.
        var fixed = Set<String>()
        for section in Section.allCases {
            let inPlace = (target[section] ?? []).filter { id in
                guard let f = frames[.item(id)] else { return false }
                return Self.strictSection(atX: f.midX, anchors) == section
            }
            if section == .never {
                fixed.formUnion(inPlace)
            } else {
                fixed.formUnion(Self.longestIncreasingRun(inPlace) { frames[.item($0)]!.midX })
            }
        }
        let never = Set(target[.never] ?? [])

        let toMove = desired.filter { if case .item(let id) = $0 { !fixed.contains(id) } else { false } }
        log.notice("drag: \(toMove.count) moves")
        var done = 0
        for (position, slot) in desired.enumerated() {
            guard case .item(let id) = slot, !fixed.contains(id) else { continue }
            done += 1
            message = "Moving \(done) of \(toMove.count)…"
            guard let src = frames[slot], src.minX >= visibleMinX else { continue }
            let order = frames.sorted { $0.value.midX < $1.value.midX }.map(\.key)
            let index = order.firstIndex(of: slot)

            let dropX: CGFloat
            if never.contains(id) {
                // Just left of ┊; the item is to its right.
                guard let a = frames[.alwaysHidden] else { continue }
                dropX = a.minX + 3
            } else {
                // Just right of the slot before it, which is already in place.
                let before = desired[position - 1]
                guard let b = frames[before] else { continue }
                if let index, index > 0, order[index - 1] == before { continue }
                // Moving right: drop on the right edge of `before`. Moving left: drop just past it.
                dropX = src.midX < b.midX ? b.maxX - 3 : b.maxX + 3
            }
            guard dropX >= visibleMinX else { continue }

            await MenuBarItems.commandDrag(from: CGPoint(x: src.midX, y: src.midY), to: CGPoint(x: dropX, y: src.midY))
            try? await Task.sleep(for: .milliseconds(150))
            frames = currentFrames(for: desired) ?? frames
        }
    }

    /// Current frames of the given slots: Tuck's own items from their windows, others through AX.
    private func currentFrames(for slots: [Slot]) -> [Slot: CGRect]? {
        guard let anchors = controller.anchors() else { return nil }
        var frames: [Slot: CGRect] = [.toggle: anchors.toggle, .divider: anchors.divider,
                                      .alwaysHidden: anchors.alwaysHidden]
        for slot in slots {
            if case .item(let id) = slot, let frame = byID[id]?.currentFrame() { frames[slot] = frame }
        }
        return frames
    }

    /// Like `section(atX:)`, but items between │ and the arrow don't count as placed: the draft
    /// puts every Always item right of the arrow.
    private static func strictSection(atX x: CGFloat, _ anchors: StatusBarController.Anchors) -> Section? {
        if x > anchors.toggle.midX { return .always }
        if x > anchors.divider.midX { return nil }
        if x > anchors.alwaysHidden.midX { return .hidden }
        return .never
    }

    /// The longest subsequence of `ids` (kept in order) whose positions increase.
    private static func longestIncreasingRun(_ ids: [String], position: (String) -> CGFloat) -> [String] {
        guard !ids.isEmpty else { return [] }
        let xs = ids.map(position)
        var length = Array(repeating: 1, count: ids.count)
        var previous = Array(repeating: -1, count: ids.count)
        for i in ids.indices {
            for j in 0..<i where xs[j] < xs[i] && length[j] + 1 > length[i] {
                length[i] = length[j] + 1
                previous[i] = j
            }
        }
        var i = length.indices.max { length[$0] < length[$1] }!
        var run: [String] = []
        while i >= 0 {
            run.append(ids[i])
            i = previous[i]
        }
        return run.reversed()
    }
}

// MARK: - Window

@MainActor
final class ArrangeWindowController: NSObject, NSWindowDelegate {
    private unowned let controller: StatusBarController
    private let model: LayoutModel
    private var window: NSWindow?

    init(controller: StatusBarController) {
        self.controller = controller
        self.model = LayoutModel(controller: controller)
    }

    func show() {
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1040, height: 420),
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered, defer: false)
            window.title = "Arrange Menu Bar"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ArrangeView(model: model))
            window.delegate = self
            window.center()
            self.window = window
        }
        controller.beginArranging()
        window?.makeKeyAndOrderFront(nil)
        bringTuckToFront()
        Task { await model.refresh() }
    }


    /// Closing with unapplied changes applies them first, so nothing is lost.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if model.busy { return false }
        guard model.hasChanges else { return true }
        Task {
            await model.apply()
            sender.close()
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        PermissionGuide.resumeArrangingAfterRelaunch(false)
        controller.endArranging()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // Coming back from System Settings after granting permission.
        let wasTrusted = model.trusted
        model.checkTrust()
        if model.trusted && !wasTrusted { Task { await model.refresh() } }
    }
}

// MARK: - Views

private struct ArrangeView: View {
    let model: LayoutModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !model.trusted {
                Banner(
                    symbol: "lock.shield", tint: .orange,
                    title: "Tuck needs Accessibility permission to arrange icons",
                    detail: "It's used only while this window is open, to read where icons are and move them.",
                    buttons: [("Open Settings", { model.requestTrust() })])
            } else if !model.canCaptureIcons {
                Banner(
                    symbol: "eye", tint: .blue,
                    title: "See the real icons",
                    detail: "Allow Screen Recording so Tuck can show each icon as it looks in the menu bar. It's used only while this window is open. Tuck relaunches itself once it's allowed.",
                    buttons: [("Allow…", { model.requestScreenRecording() }), ("Relaunch", relaunchIntoArrange)])
            }

            ForEach(Section.allCases) { section in
                SectionRow(section: section, model: model)
            }

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                Text(model.message ?? "Drag icons to arrange them, then press Apply. Hover over an icon to see its name.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Button("Refresh") { Task { await model.refresh() } }
                    .disabled(model.busy || !model.trusted)
                Button("Revert") { model.revert() }
                    .disabled(model.busy || !model.hasChanges)
                Button("Apply") { Task { await model.apply() } }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy || !model.hasChanges)
            }
        }
        .padding(16)
        .frame(minWidth: 720, minHeight: 360)
    }

}

/// Makes Tuck the active app, even when another app is in front.
///
/// Since macOS 14, `NSApp.activate()` is only a request, and macOS turns it down unless the app in
/// front hands over. When System Settings quits, macOS gives focus to the previous app, so the
/// request fails and the Arrange window stays behind it. Asking Launch Services to open Tuck
/// works like clicking it in the Dock, which macOS allows (tested on macOS 26).
@MainActor
func bringTuckToFront() {
    NSApp.activate()
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config, completionHandler: nil)
}

/// Starts a fresh Tuck with the Arrange window open, then quits this one.
@MainActor
func relaunchIntoArrange() {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    process.arguments = ["-n", Bundle.main.bundlePath, "--args", "--arrange"]
    try? process.run()
    NSApp.terminate(nil)
}

private struct Banner: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    let buttons: [(String, () -> Void)]

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            ForEach(buttons.indices, id: \.self) { i in
                Button(buttons[i].0, action: buttons[i].1)
            }
        }
        .padding(12)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct SectionRow: View {
    let section: Section
    let model: LayoutModel

    var body: some View {
        let ids = model.ids(in: section)
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(section.title).font(.headline)
                Text(section.caption).font(.caption).foregroundStyle(.secondary)
            }
            GeometryReader { geometry in
                ScrollView(.horizontal) {
                    HStack(spacing: LayoutModel.spacing) {
                        ForEach(ids, id: \.self) { id in
                            if let item = model.item(id) {
                                ItemTile(item: item, model: model)
                            }
                        }
                    }
                    .padding(.horizontal, LayoutModel.padding)
                    .frame(minWidth: geometry.size.width, minHeight: geometry.size.height, alignment: .leading)
                    .contentShape(Rectangle())
                    .onDrop(of: [.text], delegate: RowDropDelegate(section: section, model: model))
                }
                .scrollIndicators(.never)
            }
            .frame(height: LayoutModel.stripHeight + 10)
            .background(model.menuBarIsDark ? Color(white: 0.17) : Color(white: 0.9),
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(model.hoverSection == section ? Color.accentColor : .clear, lineWidth: 2)
            }
            .overlay {
                if ids.isEmpty && model.trusted {
                    Text("Drop icons here")
                        .font(.callout)
                        .foregroundStyle(model.menuBarIsDark ? Color.white.opacity(0.4) : Color.black.opacity(0.35))
                        .allowsHitTesting(false)
                }
            }
        }
    }
}

private struct ItemTile: View {
    let item: MenuBarItem
    let model: LayoutModel

    var body: some View {
        Group {
            if let image = model.images[item.id] {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
            } else if let symbol = item.symbol {
                Image(systemName: symbol)
                    .foregroundStyle(model.menuBarIsDark ? .white : .black)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Image(nsImage: model.appIcon(for: item))
                    .resizable()
                    .frame(width: 18, height: 18)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: model.displayWidth(item.id), height: LayoutModel.stripHeight)
        .contentShape(Rectangle())
        .help(item.name)
        .onDrag {
            model.beginDrag(item.id)
            return NSItemProvider(object: item.id as NSString)
        }
    }
}

private struct RowDropDelegate: DropDelegate {
    let section: Section
    let model: LayoutModel

    func dropEntered(info: DropInfo) {
        model.hoverSection = section
        model.dragOver(section, x: info.location.x)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        model.dragOver(section, x: info.location.x)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if model.hoverSection == section { model.hoverSection = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        model.endDrag()
        return true
    }
}
