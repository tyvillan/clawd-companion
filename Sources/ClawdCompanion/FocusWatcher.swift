import AppKit

// Tracks which application is frontmost, purely via public
// NSWorkspace notifications -- no special permission needed.
final class FocusWatcher {
    struct Front {
        let pid: pid_t?
        let bundleID: String?
        let isVSCode: Bool
    }

    private static let vsCodeBundleIDs: Set<String> = [
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.vscodium",
    ]

    /// Broadcast to every live companion; each compares it with the app its
    /// own session runs in.
    private let onChange: (Front) -> Void
    private var observer: NSObjectProtocol?

    private(set) var front: Front

    init(onChange: @escaping (Front) -> Void) {
        self.onChange = onChange
        front = Self.front(NSWorkspace.shared.frontmostApplication)
        onChange(front)

        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            // Opening his own Settings isn't leaving the editor: it used to set
            // every idle companion hopping for attention.
            if app?.processIdentifier == ProcessInfo.processInfo.processIdentifier { return }
            self.front = Self.front(app)
            self.onChange(self.front)
        }
    }

    deinit {
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    private static func front(_ app: NSRunningApplication?) -> Front {
        Front(pid: app?.processIdentifier, bundleID: app?.bundleIdentifier, isVSCode: isVSCode(app))
    }

    static func isVSCode(_ app: NSRunningApplication?) -> Bool {
        guard let bundleID = app?.bundleIdentifier else { return false }
        return vsCodeBundleIDs.contains(bundleID)
    }
}
