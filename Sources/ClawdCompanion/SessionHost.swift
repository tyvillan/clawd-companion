import AppKit

/// The app a Claude Code session is running inside (VS Code, Terminal, iTerm,
/// ...): where "home" is, and whose focus means the user is looking at it.
struct SessionHost: Equatable {
    let pid: pid_t
    let bundleID: String?
    let isVSCode: Bool
    /// Names its Dock icon may go by.
    let dockTitles: [String]

    /// Walks up from the session's own process to the first regular app (one
    /// with a Dock icon). iTerm and tmux run shells under a server that isn't
    /// the terminal's child, so failing that it goes by the bundle id macOS
    /// hands down to everything an app starts, as recorded by the hook. nil if
    /// neither leads to a running app.
    static func find(sessionPID: pid_t, bundleID: String?) -> SessionHost? {
        var pid = sessionPID
        for _ in 0..<32 where pid > 1 {
            if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular {
                return SessionHost(app)
            }
            pid = parent(of: pid)
        }
        guard let bundleID, !bundleID.isEmpty else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first { $0.activationPolicy == .regular }
            .map(SessionHost.init)
    }

    private init(_ app: NSRunningApplication) {
        pid = app.processIdentifier
        bundleID = app.bundleIdentifier
        isVSCode = FocusWatcher.isVSCode(app)
        dockTitles = [app.bundleURL?.deletingPathExtension().lastPathComponent, app.localizedName].compactMap { $0 }
    }

    /// By bundle id too: a terminal can be quit and reopened under a tmux
    /// session that lives on.
    func isFrontmost(_ front: FocusWatcher.Front) -> Bool {
        front.pid == pid || (bundleID != nil && front.bundleID == bundleID) || (isVSCode && front.isVSCode)
    }

    private static func parent(of pid: pid_t) -> pid_t {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return 0 }
        return info.kp_eproc.e_ppid
    }
}
