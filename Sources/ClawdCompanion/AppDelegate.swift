import AppKit
import Combine
import SwiftUI

/// Owns everything machine-wide -- the menu bar item, settings, focus and
/// fullscreen watching -- and one SessionCompanion per live Claude Code
/// session. Anything session-scoped (mood, movement, the panel itself)
/// belongs to the companion, not here.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var registry: SessionRegistry!
    private var focusWatcher: FocusWatcher!
    private var fullScreenWatcher: FullScreenWatcher!
    private var statusItemController: StatusItemController!
    private var alerter: CompletionAlerter!

    private let settings = Settings.shared
    private var cancellables = Set<AnyCancellable>()

    /// Live companions keyed by session id, plus the slots they occupy.
    private var companions: [String: SessionCompanion] = [:]
    /// True once at least one session has existed, so an empty sessions
    /// directory at launch (the hook may not have written yet) doesn't read
    /// as "every session ended" and quit immediately.
    private var hasSeenASession = false
    private var settleWork: DispatchWorkItem?
    private let launchedAt = Date()

    private static let sessionsDirectory =
        ("~/.claude/creature/sessions" as NSString).expandingTildeInPath

    func applicationDidFinishLaunching(_ notification: Notification) {
        // .accessory keeps him out of the Dock and the app switcher; the
        // status bar item below is the app's only chrome.
        NSApp.setActivationPolicy(.accessory)

        alerter = CompletionAlerter(settings: settings)
        statusItemController = StatusItemController(settings: settings, alerter: alerter)
        statusItemController.install()
        statusItemController.attachContextMenu { [weak self] in
            self?.companions.values.filter { $0.panel.alphaValue > 0 }.map(\.bodyFrame) ?? []
        }

        statusItemController.onSettingsClosed = { [weak self] in self?.quitIfNothingLeft() }

        focusWatcher = FocusWatcher { [weak self] front in
            self?.companions.values.forEach { $0.frontmostAppChanged(front) }
        }
        fullScreenWatcher = FullScreenWatcher { [weak self] isFullScreen in
            guard let self else { return }
            self.companions.values.forEach {
                $0.state.isAnyAppFullScreen = isFullScreen
                $0.setFullScreenHidden(isFullScreen)
            }
        }

        settings.$scaleMultiplier
            .removeDuplicates()
            .dropFirst() // the launch value is already applied per companion
            .sink { [weak self] scale in
                self?.companions.values.forEach { $0.applyScale(scale) }
            }
            .store(in: &cancellables)

        registry = SessionRegistry(directory: Self.sessionsDirectory)
        registry.onChange = { [weak self] added, removed in
            self?.applySessionChanges(added: added, removed: removed)
        }
        registry.start()

        if CommandLine.arguments.contains("--settings") {
            statusItemController.presentSettings()
        } else {
            // The hook writes a session file *before* launching the app, so a
            // live session is visible within the first rescan. If none shows
            // up shortly after launch, nothing will ever trigger the
            // "last session ended" quit (hasSeenASession stays false), so
            // exit rather than linger as an invisible process. Opened by hand
            // (the README's first step), that looked like a broken app and
            // never got as far as asking for Accessibility: show Settings.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, !self.hasSeenASession, self.companions.isEmpty else { return }
                if CommandLine.arguments.contains("--from-hook") {
                    NSApp.terminate(nil)
                } else {
                    self.statusItemController.presentSettings()
                    DockWalker.requestAccessibilityIfNeeded()
                }
            }
        }
    }

    /// Opening the app again while it runs only sends this: the second launch
    /// never happens, so its `--settings` argument is lost. Ignored just after
    /// launch, when two hooks firing at once may both try to start him.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard Date().timeIntervalSince(launchedAt) > 5 else { return false }
        // The click on a banner may be reported just before or after this.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, Date().timeIntervalSince(self.alerter.lastBannerClick) > 2 else { return }
            self.statusItemController.presentSettings()
        }
        return false
    }

    private func applySessionChanges(added: [String], removed: [String]) {
        for id in removed {
            companions.removeValue(forKey: id)?.close()
        }
        for id in added where companions[id] == nil {
            hasSeenASession = true
            spawnCompanion(for: id)
        }
        if !removed.isEmpty { settleAfterRemoval() }
    }

    /// `/clear` and `/resume` end one session and start another a moment
    /// later. Closing the gap at once recolored every other companion, and
    /// quitting at once left the new session with no app: the hook still saw
    /// the old process exiting, so it didn't launch another. Waiting lets the
    /// replacement take over the free slot; if none came, close the gap (so
    /// its color isn't stranded unused) or quit.
    private static let replacementGracePeriod: TimeInterval = 3

    private func settleAfterRemoval() {
        settleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.repackSlots()
            self?.quitIfNothingLeft()
        }
        settleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.replacementGracePeriod, execute: work)
    }

    private func spawnCompanion(for sessionID: String) {
        let companion = SessionCompanion(
            sessionID: sessionID,
            slotIndex: nextFreeSlot(),
            statePath: SessionRegistry.statePath(directory: Self.sessionsDirectory, sessionID: sessionID),
            settings: settings,
            alerter: alerter
        )
        // Seed the machine-wide state the watchers already know about --
        // a companion spawning mid-session would otherwise start out
        // assuming focused and not-fullscreen until the next change.
        companion.frontmostAppChanged(focusWatcher.front)
        companion.state.isAnyAppFullScreen = fullScreenWatcher.isFullScreen
        companion.setFullScreenHidden(fullScreenWatcher.isFullScreen)
        companion.onQuitRequested = { [weak self] in
            self?.handleQuitRequest(from: sessionID)
        }
        companions[sessionID] = companion
    }

    private func nextFreeSlot() -> Int {
        let taken = Set(companions.values.map(\.slotIndex))
        var slot = 0
        while taken.contains(slot) { slot += 1 }
        return slot
    }

    /// Assigns slots 0..n-1, keeping the companions' current order, so the
    /// set of colors on screen is always a prefix of the palette. Ordering by
    /// session id instead meant a new session whose random id happened to
    /// sort first took over orange and recolored everyone already there.
    private func repackSlots() {
        let ordered = companions.values.sorted { $0.slotIndex < $1.slotIndex }
        for (index, companion) in ordered.enumerated() {
            companion.reassign(slotIndex: index)
        }
    }

    /// A session's state file asked the app to quit outright (the legacy
    /// `"quit"` mood). Treat it as that one session ending; the app only
    /// exits once nothing is left.
    private func handleQuitRequest(from sessionID: String) {
        companions.removeValue(forKey: sessionID)?.close()
        settleAfterRemoval()
    }

    /// Exits once the last companion is gone, but not while Settings is open:
    /// the window used to vanish mid-edit when a session ended. Closing it
    /// calls this again.
    private func quitIfNothingLeft() {
        guard companions.isEmpty, !statusItemController.isSettingsOpen else { return }
        NSApp.terminate(nil)
    }
}
