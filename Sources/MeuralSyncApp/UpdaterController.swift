import AppKit
import Foundation
import Observation
import Sparkle

/// Wraps Sparkle 2 (`SPUStandardUpdaterController`) for in-app auto-updates.
/// Gracefully disables itself in local dev builds that do not bundle a `SUPublicEDKey`.
@MainActor
@Observable
final class UpdaterController {
    let isConfigured: Bool
    private(set) var canCheckForUpdates = false
    /// Non-nil when Sparkle has detected a newer version in the background (e.g. `"1.0.28"`).
    private(set) var availableUpdateVersion: String?
    var automaticallyChecksForUpdates = false {
        didSet {
            controller?.updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        }
    }

    private let controller: SPUStandardUpdaterController?
    private let delegateBridge: SparkleDelegateBridge?
    private var canCheckObservation: NSKeyValueObservation?

    var appVersionString: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        if let build, !build.isEmpty, build != short {
            return "\(short) (\(build))"
        }
        return short
    }

    init() {
        let publicKey = (Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let feedURL = (Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isBundledApp = Bundle.main.bundleURL.pathExtension == "app"

        guard isBundledApp, !publicKey.isEmpty, !feedURL.isEmpty else {
            self.isConfigured = false
            self.controller = nil
            self.delegateBridge = nil
            return
        }

        let bridge = SparkleDelegateBridge()
        let updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: bridge,
            userDriverDelegate: bridge
        )
        self.isConfigured = true
        self.controller = updaterController
        self.delegateBridge = bridge
        self.automaticallyChecksForUpdates = updaterController.updater.automaticallyChecksForUpdates
        self.canCheckForUpdates = updaterController.updater.canCheckForUpdates

        bridge.setCallbacks(
            onUpdateAvailable: { [weak self] version in
                Task { @MainActor [weak self] in
                    self?.availableUpdateVersion = version
                }
            },
            onUpdateCleared: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.availableUpdateVersion = nil
                }
            }
        )

        self.canCheckObservation = updaterController.updater.observe(
            \.canCheckForUpdates,
            options: [.new]
        ) { [weak self] _, change in
            guard let canCheck = change.newValue else { return }
            Task { @MainActor [weak self] in
                self?.canCheckForUpdates = canCheck
            }
        }

        // Silent startup probe so an available update badge reappears after relaunch.
        if updaterController.updater.automaticallyChecksForUpdates {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 3 * 1_000_000_000)
                guard let self, let updater = self.controller?.updater, updater.canCheckForUpdates else { return }
                updater.checkForUpdateInformation()
            }
        }
    }

    func checkForUpdates() {
        guard let controller else { return }
        NSApp.activate()
        controller.checkForUpdates(nil)
    }
}

/// Bridges Sparkle's Objective-C delegates into `UpdaterController` using gentle scheduled update reminders
/// so background update checks light up the menu bar update pill without stealing focus.
private final class SparkleDelegateBridge: NSObject, @unchecked Sendable, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    private let lock = NSLock()
    private nonisolated(unsafe) var _onUpdateAvailable: (@Sendable (String) -> Void)?
    private nonisolated(unsafe) var _onUpdateCleared: (@Sendable () -> Void)?

    nonisolated func setCallbacks(
        onUpdateAvailable: @escaping @Sendable (String) -> Void,
        onUpdateCleared: @escaping @Sendable () -> Void
    ) {
        lock.withLock {
            _onUpdateAvailable = onUpdateAvailable
            _onUpdateCleared = onUpdateCleared
        }
    }

    private nonisolated func notifyAvailable(_ version: String) {
        let cb = lock.withLock { _onUpdateAvailable }
        cb?(version)
    }

    private nonisolated func notifyCleared() {
        let cb = lock.withLock { _onUpdateCleared }
        cb?()
    }

    nonisolated var supportsGentleScheduledUpdateReminders: Bool {
        true
    }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        // Defer scheduled UI until the user clicks the menu bar Update pill.
        false
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        if !state.userInitiated {
            notifyAvailable(update.displayVersionString)
        }
    }

    nonisolated func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        notifyCleared()
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        notifyCleared()
    }

    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        notifyAvailable(item.displayVersionString)
    }

    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        notifyCleared()
    }
}
