import AppKit
import Darwin
import Foundation

/// Prevents duplicate `TrellisHUD.app` instances (for example, when launched by LaunchAgent at login
/// and later opened manually via Finder/Spotlight, or during concurrent startup races) from clobbering
/// the shared Unix domain socket or rendering overlapping HUD windows.
@MainActor
public enum SingleInstanceGuard {
    public static let reopenNotificationName = Notification.Name("com.superjinge.trellis-hud.reopen-existing-instance")

    /// Kept open for the lifetime of the primary process so the kernel holds the advisory lock
    /// and releases it automatically on normal exit or crash.
    private static var lockFileDescriptor: Int32 = -1

    /// Returns `true` if this process is the primary instance and may proceed with startup.
    /// Returns `false` if another instance already holds the instance lock or has the same
    /// bundle identifier (after signaling it to expand its workbench).
    public static func acquirePrimaryOrNotifyExisting(bundle: Bundle = .main) -> Bool {
        if ProcessInfo.processInfo.environment["TRELLIS_HUD_ALLOW_MULTIPLE"] == "1" {
            return true
        }
        guard let bundleId = bundle.bundleIdentifier, !bundleId.isEmpty else {
            return true
        }

        if lockFileDescriptor >= 0 {
            return true
        }

        let lockResult = acquireAdvisoryLock()
        if case .heldByAnotherProcess = lockResult {
            notifyExistingInstance(bundleId: bundleId)
            return false
        }

        let currentPID = ProcessInfo.processInfo.processIdentifier
        let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
            .first { $0.processIdentifier != currentPID && !$0.isTerminated }

        if let existing {
            releaseAdvisoryLock()
            notifyExistingInstance(bundleId: bundleId, existingApp: existing)
            return false
        }

        return true
    }

    private enum LockAcquisition {
        case acquired
        case heldByAnotherProcess
        case unavailable
    }

    private static func acquireAdvisoryLock() -> LockAcquisition {
        let supportDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/trellis-card", isDirectory: true)
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        let lockPath = supportDir.appendingPathComponent("hud.lock").path

        let fd = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            return .unavailable
        }

        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            let pidString = "\(ProcessInfo.processInfo.processIdentifier)\n"
            ftruncate(fd, 0)
            lseek(fd, 0, SEEK_SET)
            _ = pidString.withCString { ptr in
                write(fd, ptr, strlen(ptr))
            }
            lockFileDescriptor = fd
            return .acquired
        }

        let err = errno
        close(fd)
        if err == EWOULDBLOCK || err == EAGAIN {
            return .heldByAnotherProcess
        }
        return .unavailable
    }

    private static func releaseAdvisoryLock() {
        guard lockFileDescriptor >= 0 else { return }
        flock(lockFileDescriptor, LOCK_UN)
        close(lockFileDescriptor)
        lockFileDescriptor = -1
    }

    private static func notifyExistingInstance(
        bundleId: String,
        existingApp: NSRunningApplication? = nil
    ) {
        DistributedNotificationCenter.default().postNotificationName(
            reopenNotificationName,
            object: bundleId,
            userInfo: nil,
            deliverImmediately: true
        )
        let target = existingApp ?? NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
            .first { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated }
        target?.activate()
    }
}
