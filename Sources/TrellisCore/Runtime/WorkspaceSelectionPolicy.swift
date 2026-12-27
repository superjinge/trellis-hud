import Foundation

/// Pure reducers for which project/task the HUD should keep selected.
/// Kept in TrellisCore so refresh, hook auto-follow, and path matching can be tested without AppKit.
public enum WorkspaceSelectionPolicy {
    /// After a project scan finishes, pick the project that should remain selected.
    ///
    /// `scanPreferred` is the selection captured when the scan started.
    /// `livePreferred` is the selection at apply time (the user may have changed it mid-scan).
    public static func resolvedProjectPath(
        scanPreferred: String?,
        livePreferred: String?,
        discoveredPaths: [String]
    ) -> String? {
        let normalizedDiscovered = discoveredPaths.map { ConfigStore.normalizePath($0) }

        func match(_ path: String?) -> String? {
            guard let path, !path.isEmpty else { return nil }
            let norm = ConfigStore.normalizePath(path)
            guard let idx = normalizedDiscovered.firstIndex(of: norm) else { return nil }
            return discoveredPaths[idx]
        }

        if let live = match(livePreferred) {
            return live
        }
        if let scan = match(scanPreferred) {
            return scan
        }
        return discoveredPaths.first
    }

    /// After scanning a project's active tasks, pick the task that should remain selected.
    public static func resolvedTaskId(
        preferred: String?,
        currentTaskId: String? = nil,
        availableIds: [String]
    ) -> String? {
        if let preferred, availableIds.contains(preferred) {
            return preferred
        }
        if let currentTaskId, availableIds.contains(currentTaskId) {
            return currentTaskId
        }
        return availableIds.first
    }

    /// Whether an inbound hook event should steal the selected project.
    public static func shouldFollowHookFocus(
        autoFollowFocus: Bool,
        isInspecting: Bool,
        currentProjectPath: String?,
        hookProjectPath: String,
        knownProjectPaths: [String]
    ) -> Bool {
        guard autoFollowFocus, !isInspecting else { return false }
        guard !hookProjectPath.isEmpty else { return false }
        let hook = ConfigStore.normalizePath(hookProjectPath)
        if let current = currentProjectPath, ConfigStore.normalizePath(current) == hook {
            return false
        }
        return knownProjectPaths.contains { ConfigStore.normalizePath($0) == hook }
    }
}
