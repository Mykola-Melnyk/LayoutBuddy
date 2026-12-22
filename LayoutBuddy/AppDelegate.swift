import Cocoa

final class AppDelegate: NSObject, NSApplicationDelegate {

    let preferences = LayoutPreferences()
    private var coordinator: AppCoordinator?
    private let updates = UpdateController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Before the menu is built: it adds "Check for Updates…" then.
        updates.start()
        let coordinator = AppCoordinator(preferences: preferences)
        self.coordinator = coordinator
        coordinator.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator?.stop()
    }
}

