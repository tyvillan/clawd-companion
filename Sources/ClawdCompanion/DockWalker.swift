import AppKit
import ApplicationServices
import Combine

// Figures out where the Dock is and where its icons are, and drives the
// companion window walking between them. Degrades gracefully through three
// tiers rather than hard-failing: precise per-icon stops (needs
// Accessibility permission) -> evenly-spaced stops along the Dock's measured
// width (no extra permission) -> a fixed band near the screen bottom if the
// Dock's own geometry can't be read at all.
//
// Two independent things can make it move: idle wandering (random stop,
// only while displayState == .walking) and activity-driven targeting (a
// specific named icon, whenever CompanionState.targetApp names one and it's
// currently in the Dock) -- the latter pre-empts and suppresses the former.
final class DockWalker {
    private let state: CompanionState
    private let settings: Settings
    var onPositionChange: ((CGPoint) -> Void)?
    var onFootToggle: (() -> Void)?
    /// Called after the Dock itself changed and geometry was re-read.
    var onResettle: (() -> Void)?
    /// Whether standing at this icon keeps the companion fully on screen --
    /// only the owner knows its slot offset. Used to pick wander stops.
    var fitsOnScreen: ((CGFloat) -> Bool)?

    private(set) var position: CGPoint = .zero
    /// Average measured Dock icon size (points), used by the app to size
    /// itself relative to the real Dock instead of a hardcoded constant.
    private(set) var measuredTileSize: CGFloat = 64

    private var stops: [CGFloat] = []
    private var iconsByTitle: [String: IconGeometry] = [:]
    private var topY: CGFloat = 0
    /// The icon he last arrived at, to stay with it when the Dock shifts.
    private var standingOn: String?
    private var timer: Timer?
    private var heightTimer: Timer?
    /// A height that differs from topY, and which read it came from. Taken
    /// only once a separate read agrees: the Dock slides in and out (unlock,
    /// auto-hide), and a read mid-slide left him parked inside it.
    private var unconfirmedTopY: (y: CGFloat, read: Date)?
    private var cancellables = Set<AnyCancellable>()

    /// The three kinds of walk share one timer, so starting a walk silently
    /// kills whichever one was in flight. Each kind owns an in-flight flag on
    /// CompanionState; tracking which kind is running lets animate() clear
    /// the interrupted walk's flag instead of leaving it stuck true (a stuck
    /// isHeadingHome blocked idle wander and sleep indefinitely).
    private enum WalkKind { case wander, target, home }
    private var inFlight: WalkKind?

    /// True once Accessibility has produced real per-icon geometry. A later
    /// transient AX read failure keeps that geometry instead of downgrading
    /// to the estimated Tier 2 stops (which would also empty iconsByTitle and
    /// make every named target unresolvable for that moment).
    private var hasPreciseGeometry = false
    private var gainedPreciseGeometry = false
    private var lastRefresh: Date = .distantPast
    /// Dock contents change while sessions run (apps open and quit, which
    /// shifts every icon after them), so geometry is re-read before walks,
    /// but no more often than this.
    private static let refreshInterval: TimeInterval = 1.0

    /// Nudges the window's bottom edge down into the Dock icon's own top
    /// padding -- the AX-reported icon frame extends above where the icon
    /// glyph visually starts, which otherwise reads as a floating gap.
    /// Calibrated visually against the real Dock, not derived from math.
    private static let verticalSeatOffset: CGFloat = 6

    init(state: CompanionState, settings: Settings = .shared) {
        self.state = state
        self.settings = settings
        state.$targetApp
            .removeDuplicates()
            // Deferred on purpose: @Published notifies *before* storing the
            // new value, so clearing targetApp from inside this sink (icon
            // not in the Dock, or already standing at it) was immediately
            // overwritten by the assignment still in progress. The target
            // then stayed set forever, blocking wander and both walks home.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] target in
                self?.handleTargetChange(target)
            }
            .store(in: &cancellables)

        // Posted for display changes and when the Dock itself is resized.
        // Geometry is otherwise only re-read before a walk, so a standing or
        // sleeping Clawd was left floating at the old Dock height, or off
        // screen entirely. The delay lets the Dock finish moving first.
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .debounce(for: .seconds(0.7), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.resettle() }
            .store(in: &cancellables)

        state.$isHostFocused
            .removeDuplicates()
            .dropFirst() // ignore the initial seed value at launch
            .sink { [weak self] focused in
                if focused { self?.handleRefocus() }
            }
            .store(in: &cancellables)

        // Keyed on moodEventID (see CompanionState) rather than mood's own
        // value -- two needsAttention notifications in a row (a permission
        // prompt, then an idle nudge) are two separate reasons to walk home,
        // not one; removeDuplicates on mood collapsed the second into a
        // no-op.
        state.$moodEventID
            .dropFirst()
            .sink { [weak self] _ in
                guard let self, self.state.mood == .needsAttention else { return }
                self.handleNeedsAttention()
            }
            .store(in: &cancellables)
    }

    /// Once per launch: every session has a walker, and each used to bring the
    /// system's dialog up again.
    private static var hasRequestedAccessibility = false

    static func requestAccessibilityIfNeeded() {
        guard !hasRequestedAccessibility else { return }
        hasRequestedAccessibility = true
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// Reads the Dock's real geometry (icon positions, measured tile size)
    /// without starting the wander timer -- call before sizing the window,
    /// since the companion's own size is derived from `measuredTileSize`.
    func primeGeometry() {
        refreshStops()
    }

    func start() {
        refreshStops()
        position = CGPoint(x: stops.first ?? 200, y: topY)
        standingOn = iconTitle(at: position.x)
        onPositionChange?(position)
        scheduleNextMove()

        // Nothing announces the Dock finishing a slide, and a standing or
        // sleeping Clawd re-reads nothing by himself, so check now and then.
        let check = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.correctPosition()
        }
        RunLoop.main.add(check, forMode: .common)
        heightTimer = check
    }

    private func correctPosition() {
        guard inFlight == nil else { return }
        refreshStopsIfStale()
        if gainedPreciseGeometry {
            // Accessibility was just granted: his size came from an estimate.
            gainedPreciseGeometry = false
            onResettle?()
        }
        moveToRestingPlace()
    }

    /// An app opening or quitting slides every icon along, which left a
    /// resting Clawd standing between two of them. Also covers the Dock
    /// moving to another display.
    private func moveToRestingPlace() {
        guard let left = stops.min(), let right = stops.max() else { return }
        let x = standingOn.flatMap { iconsByTitle[$0]?.centerX } ?? min(max(position.x, left), right)
        guard abs(position.x - x) > 0.5 || abs(position.y - topY) > 0.5 else { return }
        position = CGPoint(x: x, y: topY)
        onPositionChange?(position)
    }

    private func iconTitle(at x: CGFloat) -> String? {
        iconsByTitle.first { abs($0.value.centerX - x) < 1 }?.key
    }

    /// Halts all movement permanently -- called when a session ends and its
    /// companion is despawned. Without this the walk timer keeps firing
    /// against a closed panel for the rest of the app's life, since Timer
    /// holds its target until invalidated.
    func stop() {
        timer?.invalidate()
        timer = nil
        heightTimer?.invalidate()
        heightTimer = nil
        cancellables.removeAll()
        onPositionChange = nil
        onFootToggle = nil
        onResettle = nil
        fitsOnScreen = nil
    }

    private func refreshStopsIfStale() {
        guard Date().timeIntervalSince(lastRefresh) >= Self.refreshInterval else { return }
        refreshStops()
    }

    /// Puts a stationary Clawd back on the Dock after it moved. A walk in
    /// progress picks the new height up by itself on its next tick.
    private func resettle() {
        // One fresh read, shared: every companion gets this same notification.
        if let shared = Self.sharedIcons, Date().timeIntervalSince(shared.read) > 0.2 { Self.sharedIcons = nil }
        refreshStops(dockHasSettled: true)
        onResettle?()
        guard inFlight == nil else { return }
        moveToRestingPlace()
    }

    private func refreshStops(dockHasSettled: Bool = false) {
        lastRefresh = Date()
        // Tier 1: precise, from the Dock's own icon geometry via Accessibility.
        // Note this deliberately does NOT use CGWindowListCopyWindowInfo's
        // bounds for the Dock -- on this OS that API reports the Dock's
        // window as covering the *entire screen* (a compositor/Stage
        // Manager artifact), not the visible icon bar, so it's useless for
        // positioning and would put the sprite at the top of the screen.
        // AX has been observed occasionally reporting an icon rect well past
        // the screen's own bounds -- a transient/stale read (seen right after
        // a relaunch, presumably before the Dock's AX tree is fully settled)
        // rather than a real Dock state. Trusting it put the companion's
        // whole window below the visible screen, clipped to a sliver of feet
        // at the very bottom edge. A candidate topY outside the screen is
        // exactly that case, so that height is never used.
        if AXIsProcessTrusted(), let icons = Self.dockIconGeometry(), !icons.isEmpty {
            // AXPositionAttribute is in Quartz's global display space, whose
            // origin is always the *primary* display's top-left -- not
            // whichever screen currently has keyboard focus (NSScreen.main).
            // Using the wrong height here silently mis-places the window
            // whenever focus is on a secondary display.
            let primaryHeight = NSScreen.screens.first?.frame.height ?? 900
            if let screen = Self.sideDockScreen(icons, primaryHeight: primaryHeight) {
                // Nothing to stand on along a Dock at the side of the screen
                // (he hung in the air beside its top icon), so he lives along
                // the bottom edge instead.
                topY = screen.minY
                unconfirmedTopY = nil
                stops = Array(stride(from: screen.minX + 80, through: screen.maxX - 80, by: 80))
                iconsByTitle = [:]
                measuredTileSize = icons.map(\.size).reduce(0, +) / CGFloat(icons.count)
                if !hasPreciseGeometry { gainedPreciseGeometry = true }
                hasPreciseGeometry = true
                return
            }
            let quartzTop = icons.map(\.quartzY).min() ?? 0
            let candidateTopY = primaryHeight - quartzTop - Self.verticalSeatOffset
            let dockX = icons[icons.count / 2].centerX
            if Self.isOnScreen(CGPoint(x: dockX, y: candidateTopY), screens: NSScreen.screens.map(\.frame)) {
                let read = Self.sharedIcons?.read ?? Date()
                if dockHasSettled || !hasPreciseGeometry || abs(candidateTopY - topY) <= 0.5 {
                    topY = candidateTopY
                    unconfirmedTopY = nil
                } else if let pending = unconfirmedTopY, abs(pending.y - candidateTopY) <= 0.5 {
                    if pending.read != read {
                        topY = candidateTopY
                        unconfirmedTopY = nil
                    }
                } else {
                    unconfirmedTopY = (candidateTopY, read)
                }
            } else if Self.dockAutoHides() {
                // Tucked away until the mouse comes by: stand on the screen's
                // own edge rather than float where the Dock would be.
                topY = NSScreen.screens.first?.frame.minY ?? 0
                unconfirmedTopY = nil
            } else if !hasPreciseGeometry {
                // The Dock is hidden just past the screen edge (auto-hide, or
                // the screen is locked). Only the height is unusable: icon
                // positions and names are still right, and dropping them left
                // a companion that spawned then unable to find VS Code.
                topY = Self.estimatedTopY(tileSize: Self.dockTileSize() ?? 64)
            }
            stops = icons.map(\.centerX)
            measuredTileSize = icons.map(\.size).reduce(0, +) / CGFloat(icons.count)
            iconsByTitle = [:]
            for icon in icons where icon.title != nil {
                iconsByTitle[icon.title!] = icon
            }
            if !hasPreciseGeometry { gainedPreciseGeometry = true }
            hasPreciseGeometry = true
            return
        }

        // A one-off AX hiccup after a good read: keep the last real geometry.
        if hasPreciseGeometry { return }

        // Tier 2: no Accessibility -- estimate from the Dock's own size
        // preference rather than the unreliable window bounds.
        let screen = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let tileSize = Self.dockTileSize() ?? 64
        measuredTileSize = tileSize
        iconsByTitle = [:]
        topY = screen.minY + Self.estimatedTopY(tileSize: tileSize)
        let span = min(screen.width * 0.6, 900)
        stops = Array(stride(from: screen.midX - span / 2, to: screen.midX + span / 2, by: tileSize))
        if stops.isEmpty {
            // Tier 3: even preferences unavailable -- fixed band near the bottom.
            topY = screen.minY + 70
            stops = Array(stride(from: screen.minX + 40, to: screen.maxX - 40, by: 80))
        }
    }

    /// The display with a Dock on its left or right side; nil for one along the
    /// bottom. Icons in a column share an x and spread over y.
    private static func sideDockScreen(_ icons: [IconGeometry], primaryHeight: CGFloat) -> CGRect? {
        let xs = icons.map(\.centerX), ys = icons.map(\.quartzY)
        guard let left = xs.min(), let right = xs.max(), let top = ys.min(), let bottom = ys.max(),
              bottom - top > right - left
        else { return nil }
        let middle = CGPoint(x: (left + right) / 2, y: primaryHeight - (top + bottom) / 2)
        let screens = NSScreen.screens.map(\.frame)
        return screens.first { $0.contains(middle) } ?? screens.first
    }

    /// Any display counts, not just the primary: a Dock on a display that sits
    /// lower or higher than it was taken for a bad read, so its height was
    /// never used.
    private static func isOnScreen(_ point: CGPoint, screens: [CGRect]) -> Bool {
        screens.contains {
            $0.minX <= point.x && point.x <= $0.maxX && $0.minY <= point.y && point.y <= $0.maxY
        }
    }

    /// Roughly where the Dock's icons top out, from its size preference.
    private static func estimatedTopY(tileSize: CGFloat) -> CGFloat {
        tileSize * 1.15 - verticalSeatOffset
    }

    private func scheduleNextMove() {
        timer?.invalidate()
        let pause = Double.random(in: 4...8)
        timer = Timer.scheduledTimer(withTimeInterval: pause, repeats: false) { [weak self] _ in
            self?.attemptMove()
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    private func attemptMove() {
        // A named target or a homeward walk always takes priority; idle
        // wandering only runs once nothing in particular is going on.
        guard settings.idleWanderEnabled,
              state.targetApp == nil, !state.isHeadingHome,
              state.displayState == .walking
        else {
            scheduleNextMove()
            return
        }
        refreshStopsIfStale()
        let reachable = stops.filter { fitsOnScreen?($0) ?? true }
        guard let target = (reachable.isEmpty ? stops : reachable).randomElement() else {
            scheduleNextMove()
            return
        }
        animate(
            to: target,
            kind: .wander,
            isStillValid: { [weak state] in state?.displayState == .walking },
            onFinish: { _ in }
        )
    }

    /// Called whenever CompanionState.targetApp changes (not on every mood
    /// update -- Combine's removeDuplicates means repeated same-target tool
    /// calls, e.g. several Reads in a row, don't re-trigger a walk).
    private func handleTargetChange(_ target: TargetApp?) {
        // Delivery is deferred, so a newer change may already have landed;
        // that one gets its own call.
        guard state.targetApp == target else { return }
        // Re-read first: the target app may have opened (or icons shifted)
        // since this companion spawned.
        if target != nil { refreshStopsIfStale() }
        // Walk-to-target turned off behaves exactly like an unresolvable
        // target: clear it so it can't block idle wander, and let the mood
        // animation play wherever he already is.
        guard settings.walkToTargetEnabled, let target, let stopX = resolveStop(for: target) else {
            // Also covers an unresolvable target (e.g. Terminal isn't
            // currently open) -- same staleness problem as below applies:
            // leaving it set would block idle wander indefinitely on an
            // icon that was never actually reachable.
            state.isTargetWalking = false
            state.targetApp = nil
            return
        }
        animate(
            to: stopX,
            kind: .target,
            isStillValid: { [weak state] in state?.targetApp == target },
            onFinish: { [weak state] _ in
                // A newer target is already set and about to get its own
                // walk; clearing it here would drop that walk.
                guard state?.targetApp == target else { return }
                // Release the target once arrived -- otherwise targetApp
                // stays set indefinitely (nothing else clears it between
                // tool calls of the same kind, and removeDuplicates means a
                // later identical write is a no-op), permanently blocking
                // attemptMove()'s `targetApp == nil` guard and leaving him
                // stuck at the last target icon instead of resuming idle
                // wander -- and eventually sleep -- once things go quiet.
                state?.targetApp = nil
            }
        )
    }

    /// Called on every VS Code focus *transition into* focused (not on every
    /// focus update -- dropFirst+removeDuplicates upstream). Walking home
    /// only makes sense if nothing activity-driven is already in charge of
    /// where Clawd's headed.
    private func handleRefocus() {
        // Walking home is only the *movement* half of a refocus -- the idle
        // clock still needs backdating either way, or turning this off would
        // silently also disable "comes back already sleepy."
        guard settings.walkHomeEnabled else {
            state.markHomeArrival()
            return
        }
        guard state.targetApp == nil else { return }
        refreshStopsIfStale()
        guard let homeX = resolveHome() else { return }
        animate(
            to: homeX,
            kind: .home,
            isStillValid: { [weak state] in state?.isHostFocused == true },
            // Only a completed walk counts: leaving VS Code again partway
            // used to mark him home and put him to sleep mid-Dock.
            onFinish: { [weak state] arrived in if arrived { state?.markHomeArrival() } }
        )
    }

    /// Called whenever mood becomes .needsAttention (a permission prompt, or
    /// Claude idle waiting on input) -- walks home regardless of focus,
    /// unlike handleRefocus, since the whole point is to fetch you back when
    /// you're *not* looking at VS Code. Deliberately doesn't call
    /// markHomeArrival on arrival: that backdates the idle clock to make him
    /// look drowsy, which reads as "you were away a while" -- the wrong
    /// message for "come look at this now."
    ///
    /// Doesn't guard on `!state.isHeadingHome` (unlike its own isStillValid
    /// below) -- animate() unconditionally replaces the shared `timer`, so
    /// calling it again is exactly what recovers a walk whose own timer got
    /// silently reassigned out from under it by a second call landing mid-
    /// flight (the same hazard handleRefocus already runs with). Refusing to
    /// re-trigger here would instead leave isHeadingHome stuck true forever
    /// whenever that happens, permanently blocking every future attention
    /// walk -- worse than the rare double-animate it would have prevented.
    private func handleNeedsAttention() {
        guard settings.walkHomeEnabled, state.targetApp == nil else { return }
        refreshStopsIfStale()
        guard let homeX = resolveHome() else { return }
        animate(
            to: homeX,
            kind: .home,
            isStillValid: { [weak state] in state?.isHeadingHome == true },
            onFinish: { _ in }
        )
    }

    private func resolveStop(for target: TargetApp) -> CGFloat? {
        switch target {
        case .finder:
            return iconsByTitle["Finder"]?.centerX
        case .terminal:
            return iconsByTitle["Terminal"]?.centerX ?? resolveHostTerminal()
        case .browser:
            let runningBrowserNames = Set(
                NSWorkspace.shared.runningApplications.compactMap(\.localizedName)
            )
            let preferred = ["Google Chrome", "Safari"].first { runningBrowserNames.contains($0) } ?? "Google Chrome"
            return iconsByTitle[preferred]?.centerX
                ?? iconsByTitle["Google Chrome"]?.centerX
                ?? iconsByTitle["Safari"]?.centerX
        }
    }

    /// Someone working in iTerm, Ghostty and so on rarely has Terminal open.
    private func resolveHostTerminal() -> CGFloat? {
        guard let host = state.host, !host.isVSCode else { return nil }
        return resolveHome()
    }

    private static let vsCodeTitles = ["Visual Studio Code", "Code", "Visual Studio Code - Insiders", "VSCodium"]

    private func resolveHome() -> CGFloat? {
        let host = state.host
        let titles = (host?.dockTitles ?? []) + (host?.isVSCode ?? (state.sessionPID == 0) ? Self.vsCodeTitles : [])
        for title in titles {
            if let icon = iconsByTitle[title] { return icon.centerX }
        }
        return nil
    }

    /// Animates the window toward targetX. `isStillValid` is checked every
    /// tick (and once up front for the zero-distance case) so each caller
    /// can define its own abort condition -- idle wander aborts if walking
    /// stops being appropriate at all; an activity/home walk only aborts if
    /// its own reason for existing (a target, or focus) goes away, since
    /// those are meant to play out alongside whatever mood animation is
    /// active. `onFinish` runs once, whether the walk completes or aborts,
    /// for the caller to clear its own in-flight flag.
    ///
    /// `kind`'s in-flight flag is set here and cleared on completion, abort,
    /// or when a newer walk interrupts this one. An interrupted walk's
    /// `onFinish` does *not* run -- e.g. a target walk replaced by another
    /// target walk must not clear the new targetApp.
    private func setInFlightFlag(_ kind: WalkKind, _ value: Bool) {
        switch kind {
        case .wander: state.isWandering = value
        case .target: state.isTargetWalking = value
        case .home: state.isHeadingHome = value
        }
    }

    private func animate(
        to targetX: CGFloat,
        kind: WalkKind,
        isStillValid: @escaping () -> Bool,
        onFinish: @escaping (_ arrived: Bool) -> Void
    ) {
        if let interrupted = inFlight {
            setInFlightFlag(interrupted, false)
        }
        inFlight = kind
        setInFlightFlag(kind, true)
        standingOn = nil

        let finish = { [weak self] (arrived: Bool) in
            guard let self else { return }
            if self.inFlight == kind {
                self.inFlight = nil
                self.setInFlightFlag(kind, false)
                if arrived { self.standingOn = self.iconTitle(at: self.position.x) }
            }
            onFinish(arrived)
            self.scheduleNextMove()
        }

        let startX = position.x
        let distance = targetX - startX
        guard abs(distance) > 1 else {
            finish(true)
            return
        }
        // Clamped at both ends regardless of the configured speed, so a very
        // short hop still reads as a walk and a cross-Dock trek doesn't
        // crawl.
        let duration = min(2.5, max(0.35, abs(distance) / max(1, settings.walkSpeed)))
        let startTime = Date()
        // Position updates at 30Hz, but legs flipping that fast are just a
        // flicker -- step at a readable pace, brisker when he has somewhere
        // to be.
        let strideInterval = kind == .wander ? 0.18 : 0.12
        var strides = 0
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] tick in
            guard let self else { tick.invalidate(); return }
            guard isStillValid() else {
                tick.invalidate()
                finish(false)
                return
            }
            let elapsed = Date().timeIntervalSince(startTime)
            let t = min(1.0, elapsed / duration)
            let eased = t * (2 - t)
            self.position = CGPoint(x: startX + distance * eased, y: self.topY)
            self.onPositionChange?(self.position)
            if Int(elapsed / strideInterval) >= strides {
                strides += 1
                self.onFootToggle?()
            }
            if t >= 1.0 {
                tick.invalidate()
                finish(true)
            }
        }
    }

    // MARK: - Dock introspection

    private struct IconGeometry {
        let centerX: CGFloat
        /// Top edge in Quartz (top-left-origin, Y-down) coordinates -- the
        /// same space AXPositionAttribute reports in.
        let quartzY: CGFloat
        /// Roughly-square tile size (points), averaged from width/height.
        let size: CGFloat
        /// The icon's AXTitle (app display name), used to match a specific
        /// app for activity-driven targeting. Some Dock items (spacers,
        /// the Trash) may not expose one.
        let title: String?
    }

    /// Reading the Dock costs three round trips per icon on the main thread
    /// (~7ms warm, tens of ms on a cold read), and it's the same Dock for every companion, so concurrent
    /// sessions share one read instead of each doing their own.
    private static var sharedIcons: (read: Date, icons: [IconGeometry])?

    private static func dockIconGeometry() -> [IconGeometry]? {
        if let shared = sharedIcons, Date().timeIntervalSince(shared.read) < refreshInterval {
            return shared.icons
        }
        guard let icons = readDockIcons() else { return nil }
        sharedIcons = (Date(), icons)
        return icons
    }

    private static func readDockIcons() -> [IconGeometry]? {
        guard let dockApp = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.dock" })
        else { return nil }

        let axApp = AXUIElementCreateApplication(dockApp.processIdentifier)
        var listRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXChildrenAttribute as CFString, &listRef) == .success,
              let topChildren = listRef as? [AXUIElement],
              let iconList = topChildren.first
        else { return nil }

        var iconsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(iconList, kAXChildrenAttribute as CFString, &iconsRef) == .success,
              let icons = iconsRef as? [AXUIElement]
        else { return nil }

        var geometry: [IconGeometry] = []
        for icon in icons {
            var posRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(icon, kAXPositionAttribute as CFString, &posRef) == .success,
                  AXUIElementCopyAttributeValue(icon, kAXSizeAttribute as CFString, &sizeRef) == .success,
                  let posValue = posRef, let sizeValue = sizeRef,
                  CFGetTypeID(posValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID()
            else { continue }

            var point = CGPoint.zero
            var size = CGSize.zero
            // swiftlint:disable:next force_cast
            AXValueGetValue(posValue as! AXValue, .cgPoint, &point)
            // swiftlint:disable:next force_cast
            AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)

            var titleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(icon, kAXTitleAttribute as CFString, &titleRef)
            let title = titleRef as? String

            geometry.append(IconGeometry(
                centerX: point.x + size.width / 2,
                quartzY: point.y,
                size: (size.width + size.height) / 2,
                title: title
            ))
        }
        return geometry
    }

    /// Read in-process: this runs every few seconds while Accessibility isn't
    /// granted, and used to start a `defaults` process each time and wait for it.
    private static func dockTileSize() -> CGFloat? {
        dockPreference("tilesize").map { CGFloat($0.doubleValue) }
    }

    private static func dockAutoHides() -> Bool {
        dockPreference("autohide")?.boolValue ?? false
    }

    private static func dockPreference(_ key: String) -> NSNumber? {
        let dock = "com.apple.dock" as CFString
        CFPreferencesAppSynchronize(dock)
        return CFPreferencesCopyAppValue(key as CFString, dock) as? NSNumber
    }
}
