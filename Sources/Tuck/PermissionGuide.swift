import AppKit
import OSLog
import SwiftUI

private let log = Logger(subsystem: "io.github.ethanbarlo.tuck", category: "permissions")

/// The two permissions the Arrange window needs.
enum Permission {
    case accessibility, screenRecording

    var name: String {
        switch self {
        case .accessibility: "Accessibility"
        case .screenRecording: "Screen Recording"
        }
    }

    var isGranted: Bool {
        switch self {
        case .accessibility: AXIsProcessTrusted()
        case .screenRecording: CGPreflightScreenCaptureAccess()
        }
    }

    fileprivate var settingsURL: URL {
        let anchor = switch self {
        case .accessibility: "Privacy_Accessibility"
        case .screenRecording: "Privacy_ScreenCapture"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
    }
}

/// Opens the right page of System Settings and floats a small panel under its window with a Tuck
/// tile you can drag straight into the list. That saves scrolling for Tuck, or adding it with +
/// when it isn't listed yet.
///
/// The panel follows the System Settings window and goes away once the permission is granted or
/// System Settings closes. It only runs while it's on screen.
@MainActor
final class PermissionGuide {
    static let shared = PermissionGuide()

    /// What happened, passed to `show`'s completion.
    struct Outcome {
        var granted: Bool
        /// Tuck was dropped into the list, so it was probably turned on even if macOS won't say
        /// so until Tuck relaunches (Screen Recording works that way).
        var dropped: Bool
    }

    private let state = GuideState()
    private var panel: NSPanel?
    private var timer: Timer?
    private var started = Date()
    private var sawSettingsWindow = false
    private var onDone: ((Outcome) -> Void)?

    func show(_ permission: Permission, onDone: @escaping (Outcome) -> Void) {
        state.permission = permission
        state.dropped = false
        self.onDone = onDone
        log.info("guide: opening \(permission.name, privacy: .public)")
        started = Date()
        sawSettingsWindow = false
        Self.resumeArrangingAfterRelaunch(true)

        if permission == .accessibility && !permission.isGranted {
            removeStaleRow(permission)
        }

        // Deliberately no system prompt (AXIsProcessTrustedWithOptions or
        // CGRequestScreenCaptureAccess): its alert would cover the list you need to drag into.
        NSWorkspace.shared.open(permission.settingsURL)

        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.alphaValue = 0
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated { PermissionGuide.shared.tick() }
        }
    }

    func close() {
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
    }

    private func finish(granted: Bool) {
        close()
        let onDone = self.onDone
        self.onDone = nil
        let outcome = Outcome(granted: granted, dropped: state.dropped)

        // Once it's granted, System Settings has done its job, so close it. Left open, it would
        // sit behind the Arrange window, and closing it later hands focus to another app. It has
        // only one window, so Tuck can't open a separate one just for this, and leaving the
        // user's window on the privacy page would be worse than closing it.
        guard granted, let settings = Self.settingsApp else {
            onDone?(outcome)
            return
        }
        // Come forward first, then quit System Settings in the background. The other way round,
        // macOS hands focus to the next app in the ⌘Tab order when Settings quits, and Tuck, a
        // menu bar app, isn't in it, so another app flashes up before Tuck takes focus back.
        bringTuckToFront()
        Task { @MainActor in
            for _ in 0..<15 where !NSApp.isActive {
                try? await Task.sleep(for: .milliseconds(100))
            }
            settings.terminate()
            log.info("guide: closing System Settings (Tuck active: \(NSApp.isActive))")
            onDone?(outcome)
        }
    }

    /// A Tuck row that's switched on but doesn't count: left by a copy of Tuck signed
    /// differently (a development build, or an older install). macOS matches rows by signature,
    /// and dropping Tuck in again doesn't replace the row, so remove it first. Accessibility
    /// grants apply right away, so "not granted" here really means the row is off or stale.
    private func removeStaleRow(_ permission: Permission) {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", "Accessibility", bundleID]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            log.info("guide: cleared old Accessibility row (tccutil exit \(process.terminationStatus))")
        } catch {
            log.error("guide: couldn't run tccutil: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Resuming after a relaunch

    private static let resumeKey = "ResumeArrangingUntil"

    /// macOS offers to "Quit & Reopen" Tuck after a Screen Recording change, and the reopened
    /// Tuck would otherwise come back without the Arrange window. Remember for a few minutes
    /// that the user was setting up permissions.
    static func resumeArrangingAfterRelaunch(_ resume: Bool) {
        if resume {
            UserDefaults.standard.set(Date().addingTimeInterval(300), forKey: resumeKey)
        } else {
            UserDefaults.standard.removeObject(forKey: resumeKey)
        }
    }

    /// Whether this launch should reopen the Arrange window. Only answers yes once.
    static func shouldResumeArranging() -> Bool {
        guard let until = UserDefaults.standard.object(forKey: resumeKey) as? Date else { return false }
        resumeArrangingAfterRelaunch(false)
        return until > Date()
    }

    private func tick() {
        if state.permission.isGranted {
            log.info("guide: \(self.state.permission.name, privacy: .public) granted")
            finish(granted: true)
            return
        }
        guard let frame = settingsWindowFrame() else {
            // Give System Settings a few seconds to open. Once it has, its window closing means
            // the user is done with it.
            if sawSettingsWindow || Date().timeIntervalSince(started) > 10 {
                log.info("guide: System Settings closed or never appeared (saw it: \(self.sawSettingsWindow), dropped: \(self.state.dropped))")
                finish(granted: false)
            }
            return
        }
        sawSettingsWindow = true
        guard let panel else { return }

        // Only float over System Settings, not over whatever the user switches to.
        let settingsInFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.settingsBundleID
        if !settingsInFront && !state.dragging {
            if panel.isVisible { panel.orderOut(nil) }
            return
        }

        panel.setFrameOrigin(origin(for: panel.frame.size, below: frame))
        if !panel.isVisible {
            log.info("guide: showing panel at \(panel.frame.debugDescription, privacy: .public) for window \(frame.debugDescription, privacy: .public)")
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.2; panel.animator().alphaValue = 1 }
        }
    }

    // MARK: Finding System Settings

    private static let settingsBundleID = "com.apple.systempreferences"

    private static var settingsApp: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: settingsBundleID).first
    }

    /// The System Settings window in AppKit screen coordinates (origin bottom left). Window bounds
    /// don't need Screen Recording; only window titles do.
    private func settingsWindowFrame() -> CGRect? {
        guard let pid = Self.settingsApp?.processIdentifier else { return nil }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let frames = list.compactMap { info -> CGRect? in
            guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                  info[kCGWindowLayer as String] as? Int == 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  rect.width > 300, rect.height > 200 else { return nil }
            return rect
        }
        guard let rect = frames.max(by: { $0.width * $0.height < $1.width * $1.height }) else { return nil }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Just below the System Settings window, or inside its bottom edge when there's no room below.
    private func origin(for size: CGSize, below window: CGRect) -> CGPoint {
        let x = window.midX - size.width / 2
        var y = window.minY - size.height - 10
        let screen = NSScreen.screens.first { $0.frame.intersects(window) } ?? NSScreen.main
        if let visible = screen?.visibleFrame, y < visible.minY + 4 {
            y = window.minY + 16
        }
        return CGPoint(x: x.rounded(), y: y.rounded())
    }

    // MARK: Panel

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: GuideView.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: GuideView(state: state, close: { [weak self] in self?.close() }))
        return panel
    }
}

@MainActor @Observable
private final class GuideState {
    var permission: Permission = .accessibility
    /// The tile was dropped somewhere that accepted it, presumably the list.
    var dropped = false
    var dragging = false
}

private struct GuideView: View {
    let state: GuideState
    let close: () -> Void

    static let size = CGSize(width: 480, height: 116)
    private let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)

    var body: some View {
        HStack(spacing: 4) {
            if state.dropped {
                // Step 2: a copy of Tuck's row in the list, with the switch flicking on.
                SwitchHint()
                DottedArrow(kind: .left)
                    .frame(width: 44, height: 20)
            } else {
                // Step 1: drag the app up into the list.
                DropZone(state: state)
                DottedArrow(kind: .up)
                    .frame(width: 50, height: 88)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(state.dropped ? "Turn on Tuck's switch" : "Drag Tuck into the list above")
                    .font(.headline)
                Text(state.dropped
                     ? "It's in the list now. macOS may ask for your password."
                     : "This allows \(state.permission.name). If Tuck is already listed, just turn on its switch.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, 8)
            .padding(.trailing, 24)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(.regularMaterial, in: shape)
        .overlay(shape.strokeBorder(.quaternary))
        .overlay(alignment: .topTrailing) {
            Button(action: close) {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("Close")
            .padding(10)
        }
        .animation(.snappy, value: state.dropped)
    }
}

/// Tuck's icon and name inside a dashed outline, like the app in an installer disk image.
private struct DropZone: View {
    let state: GuideState
    private let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)

    var body: some View {
        ZStack {
            shape.fill(.primary.opacity(0.04))
            shape.strokeBorder(.secondary.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            VStack(spacing: 2) {
                Image(nsImage: NSApp.applicationIconImage ?? NSImage())
                    .resizable()
                    .frame(width: AppTileView.iconSize, height: AppTileView.iconSize)
                Text("Tuck")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            // Transparent, on top: starts the drag from anywhere in the outline.
            AppTile(state: state)
        }
        .frame(width: 88, height: 88)
        .transition(.opacity.combined(with: .scale(scale: 0.9)))
    }
}

/// Looks like Tuck's row in the System Settings list. The switch turns on and off on a loop to
/// show what to click.
private struct SwitchHint: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.1)) { context in
            let tick = Int(context.date.timeIntervalSinceReferenceDate / 1.1)
            let isOn = reduceMotion || tick % 2 == 0
            HStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage ?? NSImage())
                    .resizable()
                    .frame(width: 26, height: 26)
                Text("Tuck")
                    .font(.body)
                Spacer(minLength: 12)
                FakeSwitch(isOn: isOn)
            }
            .padding(.horizontal, 12)
            .frame(width: 168, height: 48)
            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .transition(.opacity.combined(with: .scale(scale: 0.9)))
    }
}

/// Drawn rather than a real Toggle, so it can't be clicked and animates the same everywhere.
private struct FakeSwitch: View {
    let isOn: Bool

    var body: some View {
        Capsule()
            .fill(isOn ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary.opacity(0.18)))
            .frame(width: 40, height: 22)
            .overlay(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(.white)
                    .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
                    .frame(width: 26, height: 18)
                    .padding(2)
            }
            .animation(.snappy(duration: 0.25), value: isOn)
    }
}

/// A dotted arrow with dots marching along it: curving up from the icon toward the list, or
/// pointing left at the switch.
private struct DottedArrow: View {
    enum Kind { case up, left }
    let kind: Kind
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let phase = reduceMotion ? 0 : -CGFloat((t * 2.5).truncatingRemainder(dividingBy: 1)) * 8
            Canvas { ctx, size in
                let (start, control, end) = points(in: size)
                var curve = Path()
                curve.move(to: start)
                curve.addQuadCurve(to: end, control: control)
                ctx.stroke(curve, with: .color(.accentColor),
                           style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [0, 8], dashPhase: phase))

                // Arrowhead along the curve's direction at its end.
                let angle = atan2(end.y - control.y, end.x - control.x)
                var head = Path()
                for side in [-1.0, 1.0] {
                    let a = angle + .pi - side * .pi / 5
                    head.move(to: end)
                    head.addLine(to: CGPoint(x: end.x + 10 * cos(a), y: end.y + 10 * sin(a)))
                }
                ctx.stroke(head, with: .color(.accentColor),
                           style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
            }
        }
        .transition(.opacity)
    }

    private func points(in size: CGSize) -> (CGPoint, CGPoint, CGPoint) {
        switch kind {
        case .up:
            (CGPoint(x: 4, y: size.height * 0.62),
             CGPoint(x: size.width * 0.68, y: size.height * 0.64),
             CGPoint(x: size.width * 0.68, y: 8))
        case .left:
            (CGPoint(x: size.width - 4, y: size.height / 2),
             CGPoint(x: size.width / 2, y: size.height / 2),
             CGPoint(x: 8, y: size.height / 2))
        }
    }
}

/// Tuck's icon as a drag source. System Settings' privacy lists accept an app's file URL.
private struct AppTile: NSViewRepresentable {
    let state: GuideState
    func makeNSView(context: Context) -> AppTileView { AppTileView(state: state) }
    func updateNSView(_ view: AppTileView, context: Context) {}
}

private final class AppTileView: NSView, NSDraggingSource {
    private let state: GuideState
    static let iconSize: CGFloat = 52
    private let icon = NSApp.applicationIconImage ?? NSImage()

    init(state: GuideState) {
        self.state = state
        super.init(frame: .zero)
        toolTip = "Drag into the list in System Settings"
    }

    required init?(coder: NSCoder) { fatalError() }

    // The panel never becomes key, so the first click has to start the drag.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    override func mouseDown(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
        // Where DropZone draws the icon: centred, nudged up to leave room for the name.
        let side = Self.iconSize
        let frame = NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2 + 8, width: side, height: side)
        item.setDraggingFrame(frame, contents: icon)
        state.dragging = true
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .generic, .link] : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        state.dragging = false
        log.info("guide: drag ended with operation \(operation.rawValue)")
        if !operation.isEmpty { state.dropped = true }
    }
}

