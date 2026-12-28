import AppKit

/// The app a Claude Code session is running inside (VS Code, Terminal, iTerm,
/// ...): where "home" is, and whose focus means the user is looking at it.
struct SessionHost: Equatable {
    let pid: pid_t
    let isVSCode: Bool
    /// Names its Dock icon may go by.
    let dockTitles: [String]

    /// Walks up from the session's own process to the first regular app (one
    /// with a Dock icon). nil when there is none, e.g. under tmux, whose server
    /// isn't a child of the terminal showing it.
    static func find(sessionPID: pid_t) -> SessionHost? {
        var pid = sessionPID
        for _ in 0..<32 where pid > 1 {
            if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular {
                let fileName = app.bundleURL?.deletingPathExtension().lastPathComponent
                return SessionHost(
                    pid: pid,
                    isVSCode: FocusWatcher.isVSCode(app),
                    dockTitles: [fileName, app.localizedName].compactMap { $0 }
                )
            }
            pid = parent(of: pid)
        }
        return nil
    }

    private static func parent(of pid: pid_t) -> pid_t {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return 0 }
        return info.kp_eproc.e_ppid
    }
}
