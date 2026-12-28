import Foundation

// Watches a single small JSON state file for changes and updates
// CompanionState accordingly. Event-driven via kqueue (DispatchSource), not
// polling, so idle CPU cost is effectively zero between writes.
final class StateFileWatcher {
    private let path: String
    private let state: CompanionState
    private let onQuit: () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var lastEvent: String?

    init(path: String, state: CompanionState, onQuit: @escaping () -> Void) {
        self.path = path
        self.state = state
        self.onQuit = onQuit

        // Deliberately does not create the file if it's missing: the hook owns
        // session files (existence == session lifetime). Recreating one here
        // after SessionEnd removed it would resurrect a pid-less phantom that
        // SessionRegistry keeps alive for its whole grace period.
        startWatching()
        readCurrentState(isInitialRead: true)
    }

    /// How recent the file must be for the read made at spawn to count as a
    /// live event. The hook writes the state *then* launches the app, so the
    /// event that caused a launch is only a second or two old; anything older
    /// is a replay of a past event (an app relaunch, or a companion
    /// respawning for a session that's been running a while).
    private static let freshInitialReadWindow: TimeInterval = 10

    /// Tears down the kqueue source and its file descriptor. Needed now
    /// that watchers come and go with sessions rather than living for the
    /// whole process -- an uncancelled source leaks its fd.
    func stop() {
        source?.cancel()
        source = nil
    }

    deinit {
        stop()
    }

    private func startWatching() {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return }

        let newSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .extend],
            queue: DispatchQueue.main
        )
        newSource.setEventHandler { [weak self, weak newSource] in
            // Atomic writes (write-to-temp + rename) replace the inode we're
            // watching, so only reopen when the file was actually
            // renamed/deleted out from under us -- not on every plain write.
            // Exactly one read per event either way: rewatch() does its own
            // read after reopening, and every read counts as a distinct mood
            // event (alerts, peeks, attention walks), so reading here too
            // would fire all of those twice per hook write.
            if let flags = newSource?.data, flags.contains(.delete) || flags.contains(.rename) {
                self?.rewatch()
            } else {
                self?.readCurrentState()
            }
        }
        // Capture this source's own fd by value so a stale reference from a
        // later rewatch() can never close the wrong descriptor.
        newSource.setCancelHandler {
            close(fd)
        }
        newSource.resume()
        source = newSource
    }

    private func rewatch() {
        source?.cancel()
        startWatching()
        // Read only after reopening: a write landing between a read and the
        // reopen would otherwise be missed, since the new watch only sees
        // changes from the moment it was opened.
        readCurrentState()
    }

    private func readCurrentState(isInitialRead: Bool = false) {
        guard let data = FileManager.default.contents(atPath: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = obj["state"] as? String,
              var mood = CompanionMood(rawValue: raw)
        else { return }

        // A stale state replayed at spawn must not count as a new event:
        // every moodEventID bump fires the completion/attention alerts, the
        // fullscreen peek and the walk home, so relaunching the app re-alerted
        // for every session's last finished turn. Celebrating/waving only
        // revert to idle on a recorded event, so a stale one starts as idle
        // instead of being stuck mid-animation forever.
        var isReplay = false
        if isInitialRead {
            let mtime = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
            let age = mtime.map { Date().timeIntervalSince($0) } ?? 0
            if age > Self.freshInitialReadWindow {
                isReplay = true
                if mood == .celebrating || mood == .waving { mood = .idle }
            }
        }

        let rawTarget = obj["target"] as? String
        let target = rawTarget.flatMap { TargetApp(rawValue: $0) }
        let planning = obj["planning"] as? Bool ?? false
        let agents = obj["agents"] as? Int ?? 0
        let host = obj["host"] as? String
        let pid = pid_t(exactly: obj["pid"] as? Int ?? 0) ?? 0
        // The hook repeats the last event's id when only the overlays changed
        // (an agent started or finished): show that, but don't sound the same
        // alert or start the same walk again. No id counts as a new event.
        let event = obj["event"] as? String
        let isNewEvent = event == nil || event != lastEvent
        lastEvent = event

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if mood == .quit {
                self.onQuit()
            } else {
                // targetApp and isPlanning first: @Published notifies
                // subscribers synchronously, so anything reacting to mood
                // (e.g. DockWalker deciding whether a walk is appropriate)
                // would otherwise see this write's *old* targetApp for the
                // rest of this block -- they're all part of the same state
                // update and should already agree by the time mood fires.
                self.state.hostBundleID = host
                self.state.sessionPID = pid
                if isNewEvent { self.state.targetApp = target }
                self.state.isPlanning = planning
                self.state.agentCount = agents
                self.state.mood = mood
                // Recorded last -- mood/targetApp/isPlanning are now
                // consistent, so anything waiting on a distinct occurrence
                // (see CompanionState.moodEventID) can safely read them the
                // moment this fires. Skipped for a replayed or repeated event.
                if !isReplay, isNewEvent {
                    self.state.recordMoodEvent()
                }
            }
        }
    }
}
