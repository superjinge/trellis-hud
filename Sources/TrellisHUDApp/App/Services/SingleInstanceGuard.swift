import AppKit
import Foundation

/// Prevents duplicate `TrellisHUD.app` instances (for example, when launched by LaunchAgent at login
/// and later opened manually via Finder/Spotlight) from clobbering the shared Unix domain socket or
/// rendering overlapping HUD windows.
@MainActor
public enum SingleInstanceGuard {
    public static let reopenNotificationName = Notification.Name("com.superjinge.trellis-hud.reopen-existing-instance")

    /// Returns `true` if this process is the primary instance and may proceed with startup.
    /// Returns `false` if another instance with the same bundle identifier is already running
    /// (after signaling it to expand its workbench).
    public static func acquirePrimaryOrNotifyExisting(bundle: Bundle = .main) -> Bool {
        if ProcessInfo.processInfo.environment["TRELLIS_HUD_ALLOW_MULTIPLE"] == "1" {
            return true
        }
        guard let bundleId = bundle.bundleIdentifier, !bundleId.isEmpty else {
            return true
        }

        let currentPID = ProcessInfo.processInfo.processIdentifier
        let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
            .first { $0.processIdentifier != currentPID && !$0.isTerminated }

        guard let existing else {
            return true
        }

        DistributedNotificationCenter.default().postNotificationName(
            reopenNotificationName,
            object: bundleId,
            userInfo: nil,
            deliverImmediately: true
        )
        existing.activate()
        return false
    }
}
