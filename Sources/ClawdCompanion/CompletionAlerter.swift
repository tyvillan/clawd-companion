import AppKit
import UserNotifications

/// Plays the optional audible/banner alerts when Claude finishes a
/// response. Both are off by default; notification authorization is
/// requested when the user opts in rather than at launch, so an accessory
/// app never prompts unprompted.
final class CompletionAlerter: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    private let settings: Settings

    /// The system's real authorization state: true = authorized, false =
    /// denied, nil = not yet determined. Read from the system rather than
    /// remembered locally -- a local flag starts nil on every launch, so a
    /// previously-denied user would be re-asked forever and a previously
    /// authorized one would look undetermined.
    @Published private(set) var notificationsAuthorized: Bool?

    init(settings: Settings) {
        self.settings = settings
        super.init()

        // Must be assigned before anything is posted. Without a delegate,
        // macOS decides on its own not to present a notification from an app
        // that is currently running -- it is still *delivered*, so the API
        // reports success and it silently piles up in Notification Centre
        // with no banner ever shown. That was the whole bug.
        UNUserNotificationCenter.current().delegate = self

        refreshAuthorization()
        // Coming back from System Settings with our window still open.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.refreshAuthorization() }
        // A setting that persisted from a previous launch has to re-register
        // here; previously authorization was only ever requested at the
        // moment the toggle flipped, so restarting the app with it already on
        // meant the app never registered at all.
        if settings.notificationsEnabled {
            requestNotificationAuthorizationIfNeeded()
        }
    }

    /// Tells macOS to actually show the banner even though this app is
    /// running. Sound is deliberately excluded: the sound toggle is separate,
    /// and letting the notification carry its own would make banners audible
    /// regardless of that setting.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list])
    }

    /// When a banner was last clicked. macOS may report that as the app being
    /// opened again, which mustn't bring up Settings.
    private(set) var lastBannerClick: Date = .distantPast

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        lastBannerClick = Date()
        completionHandler()
    }

    /// Claude finished responding.
    func fireCompletion() {
        fire(body: "Finished responding.")
    }

    /// Claude is blocked on the user -- a permission prompt, or idle waiting
    /// on input. A separate entry point (rather than a parameter on the mood
    /// sink that calls this) so each call site names what actually happened,
    /// not just which UI text results.
    func fireNeedsAttention() {
        fire(body: "There's a prompt that needs your attention.")
    }

    private func fire(body: String) {
        if settings.soundEnabled {
            NSSound(named: settings.soundName)?.play()
        }
        if settings.notificationsEnabled {
            postBanner(body: body)
        }
    }

    /// Plays a one-off preview of the given sound, for the Settings
    /// window's preview button -- deliberately ignores soundEnabled so the
    /// user can audition a sound before switching alerts on.
    static func preview(sound name: String) {
        NSSound(named: name)?.play()
    }

    /// Called at launch when notifications are already on, and whenever the
    /// toggle is switched on. Safe to call repeatedly -- the system only
    /// shows its prompt once, and every call refreshes the cached state.
    func requestNotificationAuthorizationIfNeeded() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            DispatchQueue.main.async { self?.notificationsAuthorized = granted }
        }
    }

    func refreshAuthorization() {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let value: Bool?
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral: value = true
            case .denied: value = false
            default: value = nil
            }
            DispatchQueue.main.async { self?.notificationsAuthorized = value }
        }
    }

    private func postBanner(body: String) {
        // Posted whatever notificationsAuthorized says: macOS drops it if
        // they're denied, while our copy of that answer can be out of date
        // and kept banners off until a relaunch after they were allowed.
        let content = UNMutableNotificationContent()
        content.title = "Claude Code"
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
