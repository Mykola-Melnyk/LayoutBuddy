import Cocoa
import Sparkle

/// Self-updates through Sparkle: checks the appcast (see `SUFeedURL` in
/// Info.plist) once a day, offers the new version and installs it. Updates are
/// signed with the EdDSA key whose public half is `SUPublicEDKey`; anything
/// else is refused. App-only: the Swift package used for tests leaves it out.
final class UpdateController: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {

    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
    private var defaultsObservation: NSKeyValueObservation?

    func start() {
        // Menu: "Check for Updates…", renamed while an update waits.
        MenuBarController.updateHooks = .init(checkForUpdates: { [weak self] in self?.checkForUpdates() })
        controller.startUpdater()

        // Settings' checkbox writes Sparkle's own defaults key; apply it now
        // rather than at the next launch.
        defaultsObservation = UserDefaults.standard.observe(\.SUEnableAutomaticChecks, options: [.new]) { [weak self] _, change in
            guard let self, let enabled = change.newValue,
                  self.controller.updater.automaticallyChecksForUpdates != enabled else { return }
            DispatchQueue.main.async { self.controller.updater.automaticallyChecksForUpdates = enabled }
        }
    }

    func checkForUpdates() {
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
    }

    /// `defaults write mmelnyk.LayoutBuddy UpdateFeedURLOverride <url>` points
    /// the updater at another appcast — a local one, to try an update
    /// without publishing it.
    func feedURLString(for updater: SPUUpdater) -> String? {
        UserDefaults.standard.string(forKey: "UpdateFeedURLOverride")
    }

    // MARK: - Background app etiquette

    // LayoutBuddy lives in the menu bar and the user is usually typing in
    // another app: a scheduled check must not steal focus mid-word. Sparkle
    // shows the update without activating us, and the menu says it's waiting.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        true
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        MenuBarController.updateHooks?.pendingVersion = update.displayVersionString
        MenuBarController.updateHooks?.changed?()
    }

    func standardUserDriverWillFinishUpdateSession() {
        MenuBarController.updateHooks?.pendingVersion = nil
        MenuBarController.updateHooks?.changed?()
    }
}

private extension UserDefaults {
    /// Sparkle's own key for "check for updates automatically".
    @objc dynamic var SUEnableAutomaticChecks: Bool {
        object(forKey: "SUEnableAutomaticChecks") as? Bool ?? true
    }
}
