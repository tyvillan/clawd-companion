import Combine
import Foundation

enum CompanionMood: String, Codable {
    case idle, thinking, typing, inspecting, working, celebrating, waving, needsAttention, delegating, creating, quit
}

/// Which dock app the current Claude Code activity relates to, driving
/// where DockWalker should walk Clawd to (independent of mood/animation).
enum TargetApp: String, Codable {
    case finder, terminal, browser
}

final class CompanionState: ObservableObject {
    @Published var mood: CompanionMood = .idle {
        didSet {
            guard mood != oldValue else { return }
            if mood == .idle {
                idleSince = Date()
            } else {
                idleSince = nil
                isDrowsy = false
                // Fresh real activity is a new reason to nag if focus gets
                // lost again -- re-arm the jump-for-attention nag rather
                // than leaving it permanently suppressed after the first
                // time it's acknowledged.
                hasAcknowledgedAttention = false
            }
        }
    }
    /// Bumped by StateFileWatcher on every hook-driven state read, even one
    /// that reports the same mood string as before -- e.g. a permission
    /// prompt followed shortly by an idle-waiting-on-you notification both
    /// write "needsAttention". Subscribers that only compare mood *values*
    /// (Combine's removeDuplicates, SwiftUI's onChange) silently collapse
    /// that second real occurrence into a no-op, which is what dropped the
    /// sound/banner/walk-home and cut the flash's redisplay short. Anything
    /// that needs to react to each distinct occurrence, not just each
    /// distinct value, should key off this instead of mood directly.
    @Published private(set) var moodEventID: Int = 0
    func recordMoodEvent() {
        moodEventID += 1
    }
    /// True while Claude Code's permission mode is "plan" -- driven by the
    /// hook reading the common `permission_mode` field on every event, not
    /// tied to any specific tool, since plan mode spans many tool calls
    /// between EnterPlanMode and ExitPlanMode. Purely a visual overlay (see
    /// CompanionView's blueprint prop) layered on top of whatever
    /// mood/displayState is already happening, not a mood of its own.
    @Published var isPlanning: Bool = false
    /// Subagents currently running for this session, as counted by the hook.
    /// Like isPlanning, a visual overlay (orbiting mini Clawds) on top of
    /// whatever mood is animating, not a mood of its own.
    @Published var agentCount: Int = 0
    /// Process id of the session itself, from its state file; 0 if the file
    /// has none (an older hook), nil until it has been read.
    @Published var sessionPID: pid_t?
    /// Bundle id of the app the session was started from, if the hook knew it.
    /// Set before sessionPID, whose subscriber uses it.
    var hostBundleID: String?
    /// The app this session runs in. nil if there isn't one to be found.
    var host: SessionHost?
    /// Whether the app this session runs in is frontmost.
    @Published var isHostFocused: Bool = true {
        didSet {
            guard isHostFocused != oldValue else { return }
            if isHostFocused {
                // Regaining focus acknowledges whatever jump-for-attention
                // nag was playing -- don't jump again on the next unfocus
                // unless new activity (above) gives a fresh reason to.
                hasAcknowledgedAttention = true
            }
        }
    }
    /// True once a jump-for-attention has been "seen" (focus regained at
    /// least once since it started) and not yet re-armed by new activity.
    /// While true, losing focus again falls through to ordinary idle
    /// wander/sleep instead of re-jumping -- see displayState.
    @Published private(set) var hasAcknowledgedAttention: Bool = false
    @Published var targetApp: TargetApp?
    /// True only while DockWalker is actively mid-stride toward a named
    /// target (not idle wander) -- CompanionView uses this to pick up the
    /// pace regardless of which mood is currently animating in place.
    @Published var isTargetWalking: Bool = false
    /// True only while DockWalker is walking home to the VS Code icon after
    /// a refocus -- distinct from isTargetWalking since it isn't tied to
    /// TargetApp/tool activity at all.
    @Published var isHeadingHome: Bool = false
    /// True only while DockWalker is mid-stride on an idle wander (not a
    /// named target or home walk). isDrowsy is purely time-based and can
    /// flip true mid-stride -- this keeps displayState reporting .walking
    /// until he actually arrives, so he doesn't start playing the sleep
    /// animation while still sliding across the Dock.
    @Published var isWandering: Bool = false
    /// Flipped by DockWalker on every movement tick while walking, purely to
    /// drive the walk-cycle foot animation in CompanionView.
    @Published var footToggle: Bool = false
    /// True once idle has run long enough to nap instead of wander.
    @Published private(set) var isDrowsy: Bool = false
    /// Set by AppDelegate's mouse-position poll (see HoverWatcher) -- SwiftUI's
    /// own .onHover relies on a tracking area that only activates while our
    /// app is the active/frontmost app, which an LSUIElement accessory app
    /// never is, so it silently never fires here.
    @Published var isHovering: Bool = false
    /// True whenever any app (other than us) is in real macOS fullscreen --
    /// see FullScreenWatcher. AppDelegate uses this to hide the whole window.
    @Published var isAnyAppFullScreen: Bool = false

    private static let drowsyThreshold: TimeInterval = 45
    private var idleSince: Date? = Date()
    private var drowsyTimer: Timer?

    init() {
        let timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.evaluateDrowsy()
        }
        RunLoop.main.add(timer, forMode: .common)
        drowsyTimer = timer
    }

    deinit {
        // The run loop retains a scheduled timer, so without this it keeps
        // firing (as a no-op) after its session's companion is gone.
        drowsyTimer?.invalidate()
    }

    private func evaluateDrowsy() {
        guard mood == .idle, let since = idleSince else { return }
        isDrowsy = Date().timeIntervalSince(since) > Self.drowsyThreshold
    }

    /// Called once DockWalker's home-walk (triggered by a VS Code refocus)
    /// arrives. Backdates idleSince rather than setting isDrowsy directly, so
    /// the ordinary timer-driven evaluation keeps agreeing with it on every
    /// subsequent tick instead of the two fighting each other.
    func markHomeArrival() {
        idleSince = Date().addingTimeInterval(-Self.drowsyThreshold - 1)
        evaluateDrowsy()
    }

    /// What should actually be displayed/animated right now. Walking only
    /// happens when nothing else is going on; if the session's app is unfocused and
    /// that hasn't been acknowledged yet, jump for attention instead. Long
    /// uninterrupted idling naps in place rather than wandering. Any real
    /// activity (non-idle mood) always wins, regardless of focus -- the
    /// jump nag is specifically about idle neglect, not about interrupting
    /// active work. Once a jump has been acknowledged (focus regained),
    /// losing focus again just resumes ordinary idle wander/sleep rather
    /// than nagging on every single tab-away.
    var displayState: DisplayState {
        guard mood == .idle else { return .active(mood) }
        if !isHostFocused && !hasAcknowledgedAttention { return .jumping }
        // Any of the three ways he can be mid-transit (idle wander, walking
        // home after a refocus, walking to a named target) has to keep
        // reporting .walking regardless of isDrowsy -- otherwise the sleep
        // animation (closed eyes, floating Z's, breathing bob) can start
        // while he's still visibly sliding across the Dock toward wherever
        // he was headed.
        if isWandering || isHeadingHome || isTargetWalking { return .walking }
        return isDrowsy ? .sleeping : .walking
    }

    enum DisplayState: Equatable {
        case walking
        case jumping
        case sleeping
        case active(CompanionMood)
    }
}
