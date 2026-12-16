import Foundation
import os

/// Shared resolver for locating the `trellis` CLI executable across macOS `.app` minimal `PATH`,
/// Homebrew, user bins, and nvm-managed Node installations, with TTL-cached version probing.
public enum TrellisCLIResolver: Sendable {
    public static let versionCacheTTL: TimeInterval = 60.0
    private static let negativeCacheTTL: TimeInterval = 15.0

    private struct VersionCacheState: Sendable {
        var resolved: Bool = false
        var version: String?
        var fetchedAt: Date = .distantPast
    }

    private static let versionCacheLock = OSAllocatedUnfairLock<VersionCacheState>(
        initialState: VersionCacheState()
    )

    /// Sorts nvm Node version directory names (e.g. `v25.2.1`, `v22.0.0`, `v9.11.2`)
    /// by numeric SemVer descending so `v25.2.1` always beats `v9.11.2`.
    public static func sortNodeVersionNamesDescending(_ names: [String]) -> [String] {
        names
            .filter { !$0.hasPrefix(".") }
            .sorted { lhs, rhs in
                let lv = parseNodeVersionTuple(lhs)
                let rv = parseNodeVersionTuple(rhs)
                switch (lv, rv) {
                case let (l?, r?):
                    if l != r { return l > r }
                    return lhs > rhs
                case (.some, nil):
                    return true
                case (nil, .some):
                    return false
                case (nil, nil):
                    return lhs.localizedStandardCompare(rhs) == .orderedDescending
                }
            }
    }

    /// Resolves the `trellis` executable path across `PATH`, standard macOS tool paths,
    /// and nvm Node installations (ordered by numeric SemVer descending).
    public static func resolveExecutable(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String? {
        let fm = FileManager.default
        var candidateDirs: [String] = []
        var seenDirs = Set<String>()

        func appendDir(_ dir: String) {
            let trimmed = dir.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seenDirs.insert(trimmed).inserted else { return }
            candidateDirs.append(trimmed)
        }

        for dir in (environment["PATH"] ?? "").split(separator: ":") {
            appendDir(String(dir))
        }
        appendDir("/opt/homebrew/bin")
        appendDir("/usr/local/bin")
        appendDir((homeDirectoryPath as NSString).appendingPathComponent(".local/bin"))
        appendDir((homeDirectoryPath as NSString).appendingPathComponent(".npm-global/bin"))

        for dir in candidateDirs {
            let candidate = (dir as NSString).appendingPathComponent("trellis")
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }

        let nvmNodeDir = (homeDirectoryPath as NSString).appendingPathComponent(".nvm/versions/node")
        if let versions = try? fm.contentsOfDirectory(atPath: nvmNodeDir) {
            for version in sortNodeVersionNamesDescending(versions) {
                let candidate = (((nvmNodeDir as NSString)
                    .appendingPathComponent(version) as NSString)
                    .appendingPathComponent("bin/trellis"))
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    /// Resolves the installed global `trellis` CLI version cleanly by running `trellis --version` in `/tmp`
    /// so outdated project banners never pollute the output. Results are cached for `versionCacheTTL` seconds
    /// unless `forceRefresh` is true.
    public static func resolveInstalledVersion(forceRefresh: Bool = false) -> String? {
        let now = Date()
        if !forceRefresh {
            let cached: (hit: Bool, version: String?) = versionCacheLock.withLock { state in
                guard state.resolved else { return (false, nil) }
                let ttl = state.version == nil ? negativeCacheTTL : versionCacheTTL
                if now.timeIntervalSince(state.fetchedAt) < ttl {
                    return (true, state.version)
                }
                return (false, nil)
            }
            if cached.hit {
                return cached.version
            }
        }

        let version = probeInstalledVersion()
        let fetchedAt = Date()
        versionCacheLock.withLock { state in
            state.resolved = true
            state.version = version
            state.fetchedAt = fetchedAt
        }
        return version
    }

    /// Invalidates the cached CLI version so the next lookup re-probes `trellis --version`.
    public static func invalidateVersionCache() {
        versionCacheLock.withLock { state in
            state = VersionCacheState()
        }
    }

    private static func probeInstalledVersion() -> String? {
        guard let trellis = resolveExecutable() else { return nil }
        let binDir = URL(fileURLWithPath: trellis).deletingLastPathComponent().path
        var env = TaskActionRunner.augmentedEnvironment(prependingDir: binDir)
        env["NO_COLOR"] = "1"
        let result = SubprocessRunner.run(
            executable: trellis,
            arguments: ["--version"],
            currentDirectory: "/tmp",
            environment: env,
            timeoutSeconds: 4.0
        )
        guard result.succeeded else { return nil }
        let cleaned = TaskActionRunner.stripANSI(result.stdout)
        return TrellisVersionComparator.extractVersion(from: cleaned)
    }

    private static func parseNodeVersionTuple(_ raw: String) -> (Int, Int, Int)? {
        let stripped = raw.hasPrefix("v") || raw.hasPrefix("V") ? String(raw.dropFirst()) : raw
        let coreOnly = stripped
            .split(whereSeparator: { $0 == "-" || $0 == "+" })
            .first
            .map(String.init) ?? stripped
        let parts = coreOnly.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        var nums: [Int] = []
        nums.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty,
                  part.allSatisfy(\.isASCII),
                  part.allSatisfy(\.isNumber),
                  let n = Int(part) else {
                return nil
            }
            nums.append(n)
        }
        let major = nums[0]
        let minor = nums.count >= 2 ? nums[1] : 0
        let patch = nums.count >= 3 ? nums[2] : 0
        return (major, minor, patch)
    }
}
