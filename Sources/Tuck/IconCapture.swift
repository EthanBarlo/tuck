import AppKit
import OSLog
@preconcurrency import ScreenCaptureKit

private let log = Logger(subsystem: "io.github.ethanbarlo.tuck", category: "capture")

/// Takes a picture of each menu bar item so the Arrange window can show what it really looks like.
/// Needs Screen Recording permission, and runs only when the Arrange window refreshes.
enum IconCapture {
    static var allowed: Bool { CGPreflightScreenCaptureAccess() }

    static func requestAccess() {
        // Adds Tuck to the Screen Recording list. macOS applies the grant after Tuck relaunches.
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Whether captured icons are drawn light (for a dark menu bar), judged by the average
    /// brightness of their visible pixels. More reliable than asking for the menu bar's appearance.
    static func iconsAreLight(_ images: [NSImage]) -> Bool? {
        var total: CGFloat = 0, count: CGFloat = 0
        for image in images.prefix(12) {
            guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
            let rep = NSBitmapImageRep(cgImage: cg)
            for y in stride(from: 0, to: rep.pixelsHigh, by: 3) {
                for x in stride(from: 0, to: rep.pixelsWide, by: 3) {
                    guard let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.5,
                          let rgb = c.usingColorSpace(.deviceRGB) else { continue }
                    total += (rgb.redComponent + rgb.greenComponent + rgb.blueComponent) / 3
                    count += 1
                }
            }
        }
        return count > 0 ? total / count > 0.5 : nil
    }

    /// Returns an image for each item whose menu bar window could be found, keyed by item id.
    @MainActor
    static func capture(_ items: [MenuBarItem]) async -> [String: NSImage] {
        guard allowed, !items.isEmpty else { return [:] }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            log.notice("couldn't list windows: \(error.localizedDescription, privacy: .public)")
            return [:]
        }
        // Menu bar item windows sit at the status window level along the top of a screen.
        let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
        let candidates = content.windows.filter { $0.windowLayer == statusLevel && $0.frame.height < 60 }
        let scale = NSScreen.main?.backingScaleFactor ?? 2

        var images: [String: NSImage] = [:]
        var missing = 0, failed = 0
        for item in items {
            // An item's Accessibility frame is inset within its window, so match by containment.
            let center = CGPoint(x: item.frame.midX, y: item.frame.midY)
            guard let window = candidates.filter({ $0.frame.contains(center) })
                .min(by: { $0.frame.width < $1.frame.width })
            else { missing += 1; continue }

            let config = SCStreamConfiguration()
            config.width = Int(window.frame.width * scale)
            config.height = Int(window.frame.height * scale)
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            let filter = SCContentFilter(desktopIndependentWindow: window)
            guard let cgImage = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            else { failed += 1; continue }
            images[item.id] = NSImage(cgImage: cgImage, size: window.frame.size)
        }
        if missing + failed > 0 {
            log.notice("capture: \(missing) items had no matching window, \(failed) captures failed")
        }
        return images
    }
}
