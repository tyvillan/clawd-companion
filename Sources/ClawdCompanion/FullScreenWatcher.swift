import AppKit
import ApplicationServices

// Polls the frontmost application's focused/main window for the AXFullScreen
// attribute. NSWorkspace notifications only cover switching *between* apps,
// not toggling fullscreen on the app that's already frontmost (e.g. clicking
// the green button on the current window), so a FocusWatcher-style
// notification approach can't catch every case -- a lightweight poll (same
// pattern as HoverWatcher) is the reliable fallback. Requires Accessibility;
// silently reports false (never hides Clawd) if it isn't granted.
final class FullScreenWatcher {
    /// Fullscreen is machine-wide, not per-session, so this broadcasts to
    /// every live companion rather than owning one state.
    private let onChange: (Bool) -> Void
    private var timer: Timer?

    private(set) var isFullScreen = false

    init(onChange: @escaping (Bool) -> Void) {
        self.onChange = onChange
        evaluate()
        let t = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.evaluate()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func evaluate() {
        guard let value = frontmostAppIsFullScreen(), value != isFullScreen else { return }
        isFullScreen = value
        onChange(value)
    }

    /// The app the last definite answer was about.
    private var lastAnsweredPID: pid_t?

    /// nil when the app was too busy to answer and it's the same one as last
    /// time: a loading full-screen app used to read as "not fullscreen", which
    /// popped Clawd up on top of it for a moment.
    private func frontmostAppIsFullScreen() -> Bool? {
        guard AXIsProcessTrusted(),
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else { return false }

        // This runs on the main thread once a second; the default AX timeout
        // is several seconds, so a hung frontmost app would freeze every
        // companion's animation. Fail fast instead.
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.25)
        // Either window counts: a dialog or panel opened over a full-screen
        // window takes focus, but isn't full screen itself.
        for attribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var windowRef: CFTypeRef?
            var result = AXUIElementCopyAttributeValue(axApp, attribute as CFString, &windowRef)
            if result == .success, let windowRef, CFGetTypeID(windowRef) == AXUIElementGetTypeID() {
                // swiftlint:disable:next force_cast
                let window = windowRef as! AXUIElement
                AXUIElementSetMessagingTimeout(window, 0.25)
                var fullScreenRef: CFTypeRef?
                result = AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &fullScreenRef)
                if result == .success, fullScreenRef as? Bool == true {
                    lastAnsweredPID = app.processIdentifier
                    return true
                }
            }
            // Timed out. Don't ask again this round; it would only stall us longer.
            if result == .cannotComplete { return app.processIdentifier == lastAnsweredPID ? nil : false }
        }
        lastAnsweredPID = app.processIdentifier
        return false
    }
}
