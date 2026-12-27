import Foundation
import os

/// Resolved Trellis project identity distinguishing the code checkout (`codeRoot`)
/// from the canonical `.trellis/tasks` home (`trellisRoot`).
public struct ResolvedTrellisProject: Sendable, Equatable, Hashable {
    public var codeRoot: String
    public var trellisRoot: String
    public var isLinkedWorktree: Bool

    public init(codeRoot: String, trellisRoot: String, isLinkedWorktree: Bool) {
        self.codeRoot = codeRoot
        self.trellisRoot = trellisRoot
        self.isLinkedWorktree = isLinkedWorktree
    }
}

/// Resolves linked git worktrees and symlinked `.trellis` checkouts back to their
/// canonical main repository root, and enumerates worktree families for session matching.
public enum WorktreeResolver: Sendable {
    private struct CachedFamily: Sendable {
        let roots: [String]
        let cachedAt: Date
    }

    private static let familyCacheTTL: TimeInterval = 10.0
    private static let familyCache = OSAllocatedUnfairLock(initialState: [String: CachedFamily]())

    /// Pure-filesystem resolution of the main worktree root for a linked git worktree.
    /// Returns `nil` for normal repositories (`.git` directory), non-git directories,
    /// submodules, or when the resolved root equals the current checkout.
    public static func resolveMainWorktreeRoot(for path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let expanded = ConfigStore.expandHome(trimmed)
        let normalizedStart = ConfigStore.normalizePath(expanded)
        let fm = FileManager.default

        var isDir: ObjCBool = false
        var cur: String
        if fm.fileExists(atPath: normalizedStart, isDirectory: &isDir), !isDir.boolValue {
            cur = URL(fileURLWithPath: normalizedStart).deletingLastPathComponent().path
        } else {
            cur = normalizedStart
        }

        while true {
            let gitEntry = (cur as NSString).appendingPathComponent(".git")
            var gitIsDir: ObjCBool = false
            if fm.fileExists(atPath: gitEntry, isDirectory: &gitIsDir) {
                if gitIsDir.boolValue {
                    // Normal repository root (.git directory), not a linked worktree.
                    return nil
                }

                guard let content = try? String(contentsOfFile: gitEntry, encoding: .utf8),
                      let rawGitDir = parseGitDirPointer(from: content),
                      let gitDirPath = ConfigStore.resolvePath(rawGitDir, relativeTo: cur)
                else {
                    return nil
                }

                guard let mainRoot = resolveCommonMainRoot(fromGitDir: gitDirPath, fileManager: fm) else {
                    return nil
                }

                let normalizedCur = ConfigStore.normalizePath(cur)
                return mainRoot == normalizedCur ? nil : mainRoot
            }

            if cur == "/" { break }
            let parent = URL(fileURLWithPath: cur).deletingLastPathComponent().path
            if parent == cur { break }
            cur = parent
        }

        return nil
    }

    /// Pure-filesystem resolution of a Trellis project root from any path inside a main repo,
    /// linked worktree (with or without local `.trellis`), or symlinked `.trellis` checkout.
    public static func resolveTrellisProject(for path: String) -> ResolvedTrellisProject? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let expanded = ConfigStore.expandHome(trimmed)
        let normalizedStart = ConfigStore.normalizePath(expanded)
        let fm = FileManager.default

        var isDir: ObjCBool = false
        var cur: String
        if fm.fileExists(atPath: normalizedStart, isDirectory: &isDir), !isDir.boolValue {
            cur = URL(fileURLWithPath: normalizedStart).deletingLastPathComponent().path
        } else {
            cur = normalizedStart
        }

        while true {
            let normalizedCur = ConfigStore.normalizePath(cur)

            if hasTrellisTasksDir(at: normalizedCur, fileManager: fm) {
                if let mainRoot = resolveMainWorktreeRoot(for: normalizedCur),
                   mainRoot != normalizedCur,
                   hasTrellisTasksDir(at: mainRoot, fileManager: fm) {
                    return ResolvedTrellisProject(
                        codeRoot: normalizedCur,
                        trellisRoot: mainRoot,
                        isLinkedWorktree: true
                    )
                }

                if let symlinkMainRoot = resolveSymlinkedTrellisMainRoot(at: normalizedCur, fileManager: fm),
                   symlinkMainRoot != normalizedCur,
                   hasTrellisTasksDir(at: symlinkMainRoot, fileManager: fm) {
                    return ResolvedTrellisProject(
                        codeRoot: normalizedCur,
                        trellisRoot: symlinkMainRoot,
                        isLinkedWorktree: true
                    )
                }

                return ResolvedTrellisProject(
                    codeRoot: normalizedCur,
                    trellisRoot: normalizedCur,
                    isLinkedWorktree: false
                )
            }

            let gitEntry = (normalizedCur as NSString).appendingPathComponent(".git")
            var gitIsDir: ObjCBool = false
            if fm.fileExists(atPath: gitEntry, isDirectory: &gitIsDir), !gitIsDir.boolValue {
                if let mainRoot = resolveMainWorktreeRoot(for: normalizedCur),
                   mainRoot != normalizedCur,
                   hasTrellisTasksDir(at: mainRoot, fileManager: fm) {
                    return ResolvedTrellisProject(
                        codeRoot: normalizedCur,
                        trellisRoot: mainRoot,
                        isLinkedWorktree: true
                    )
                }
            }

            if cur == "/" { break }
            let parent = URL(fileURLWithPath: cur).deletingLastPathComponent().path
            if parent == cur { break }
            cur = parent
        }

        return nil
    }

    /// Returns all normalized worktree roots belonging to the same git repository family as `path`,
    /// placing `mainRoot` first and caching results per base root for 10 seconds.
    public static func worktreeFamily(for path: String, timeoutSeconds: Double = 1.5) -> [String] {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let normalizedPath = ConfigStore.normalizePath(trimmed)
        let resolved = resolveTrellisProject(for: normalizedPath)
        let mainRoot = resolved?.trellisRoot
            ?? resolveMainWorktreeRoot(for: normalizedPath)
            ?? normalizedPath
        let checkoutRoot = resolved?.codeRoot ?? normalizedPath

        let now = Date()
        if let cached = familyCache.withLock({ cache -> [String]? in
            guard let entry = cache[mainRoot],
                  now.timeIntervalSince(entry.cachedAt) < familyCacheTTL else {
                return nil
            }
            return entry.roots
        }) {
            if checkoutRoot != mainRoot && !isNormalizedPath(checkoutRoot, inNormalizedFamily: cached) {
                let augmented = cached + [checkoutRoot]
                familyCache.withLock { cache in
                    cache[mainRoot] = CachedFamily(roots: augmented, cachedAt: now)
                }
                return augmented
            }
            return cached
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: mainRoot, isDirectory: &isDir), isDir.boolValue {
            let result = SubprocessRunner.run(
                executable: "/usr/bin/git",
                arguments: ["-c", "core.quotepath=false", "worktree", "list", "--porcelain"],
                currentDirectory: mainRoot,
                timeoutSeconds: timeoutSeconds
            )
            if result.succeeded {
                let parsed = parseWorktreePorcelain(result.stdout)
                var seen = Set<String>()
                var ordered: [String] = []
                if seen.insert(mainRoot).inserted {
                    ordered.append(mainRoot)
                }
                for wt in parsed where seen.insert(wt).inserted {
                    ordered.append(wt)
                }
                if checkoutRoot != mainRoot && !isNormalizedPath(checkoutRoot, inNormalizedFamily: ordered) {
                    ordered.append(checkoutRoot)
                }
                let finalOrdered = ordered
                familyCache.withLock { cache in
                    cache[mainRoot] = CachedFamily(roots: finalOrdered, cachedAt: Date())
                }
                return finalOrdered
            }
        }

        if checkoutRoot != mainRoot {
            return [mainRoot, checkoutRoot]
        }

        let fallback = [mainRoot]
        familyCache.withLock { cache in
            cache[mainRoot] = CachedFamily(roots: fallback, cachedAt: Date())
        }
        return fallback
    }

    /// Returns `true` when `candidate` equals or lies inside any root in `familyRoots`.
    public static func isPath(_ candidate: String, inFamily familyRoots: [String]) -> Bool {
        let trimmedCandidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCandidate.isEmpty, !familyRoots.isEmpty else { return false }

        let normCandidate = ConfigStore.normalizePath(trimmedCandidate)
        for rawRoot in familyRoots {
            let trimmedRoot = rawRoot.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedRoot.isEmpty else { continue }
            if trimmedRoot.hasPrefix("/"),
               trimmedRoot == "/" || !trimmedRoot.hasSuffix("/"),
               matchesNormalizedRoot(normCandidate, normRoot: trimmedRoot) {
                return true
            }
            let normRoot = ConfigStore.normalizePath(trimmedRoot)
            if matchesNormalizedRoot(normCandidate, normRoot: normRoot) {
                return true
            }
        }
        return false
    }

    /// Fast-path matcher when `normalizedRoots` are already canonicalized via `ConfigStore.normalizePath`.
    internal static func isPath(_ candidate: String, inNormalizedFamily normalizedRoots: [String]) -> Bool {
        let trimmedCandidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCandidate.isEmpty, !normalizedRoots.isEmpty else { return false }
        let normCandidate = ConfigStore.normalizePath(trimmedCandidate)
        return isNormalizedPath(normCandidate, inNormalizedFamily: normalizedRoots)
    }

    private static func isNormalizedPath(_ normCandidate: String, inNormalizedFamily normalizedRoots: [String]) -> Bool {
        for normRoot in normalizedRoots {
            if matchesNormalizedRoot(normCandidate, normRoot: normRoot) {
                return true
            }
        }
        return false
    }

    private static func matchesNormalizedRoot(_ normCandidate: String, normRoot: String) -> Bool {
        if normCandidate == normRoot {
            return true
        }
        if normRoot == "/" {
            return normCandidate.hasPrefix("/")
        }
        return normCandidate.hasPrefix(normRoot + "/")
    }

    /// Clears the cached worktree family entries.
    public static func clearCache() {
        familyCache.withLock { $0.removeAll() }
    }

    // MARK: - Private Helpers

    private static func parseGitDirPointer(from content: String) -> String? {
        for rawLine in content.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.lowercased().hasPrefix("gitdir:") {
                let value = String(trimmed.dropFirst("gitdir:".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    private static func resolveCommonMainRoot(fromGitDir gitDirPath: String, fileManager fm: FileManager) -> String? {
        let commonDirFile = (gitDirPath as NSString).appendingPathComponent("commondir")
        var commonIsDir: ObjCBool = false

        if fm.fileExists(atPath: commonDirFile, isDirectory: &commonIsDir), !commonIsDir.boolValue {
            guard let rawCommon = try? String(contentsOfFile: commonDirFile, encoding: .utf8) else {
                return nil
            }
            let trimmedCommon = rawCommon
                .components(separatedBy: .newlines)
                .first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmedCommon.isEmpty,
                  let resolvedCommon = ConfigStore.resolvePath(trimmedCommon, relativeTo: gitDirPath)
            else {
                return nil
            }
            let commonURL = URL(fileURLWithPath: resolvedCommon)
            if commonURL.lastPathComponent == ".git" {
                return ConfigStore.normalizePath(commonURL.deletingLastPathComponent().path)
            }
            return ConfigStore.normalizePath(resolvedCommon)
        }

        let gitDirURL = URL(fileURLWithPath: gitDirPath)
        let worktreeName = gitDirURL.lastPathComponent
        let worktreesURL = gitDirURL.deletingLastPathComponent()
        let dotGitURL = worktreesURL.deletingLastPathComponent()
        guard !worktreeName.isEmpty,
              worktreeName != ".",
              worktreeName != "..",
              worktreesURL.lastPathComponent == "worktrees",
              dotGitURL.lastPathComponent == ".git"
        else {
            return nil
        }
        return ConfigStore.normalizePath(dotGitURL.deletingLastPathComponent().path)
    }

    private static func hasTrellisTasksDir(at projectDir: String, fileManager fm: FileManager) -> Bool {
        let tasksDir = (projectDir as NSString).appendingPathComponent(".trellis/tasks")
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: tasksDir, isDirectory: &isDir) && isDir.boolValue
    }

    private static func resolveSymlinkedTrellisMainRoot(at projectDir: String, fileManager fm: FileManager) -> String? {
        let trellisPath = (projectDir as NSString).appendingPathComponent(".trellis")
        guard (try? fm.destinationOfSymbolicLink(atPath: trellisPath)) != nil else {
            return nil
        }
        let resolvedTrellis = ConfigStore.normalizePath(trellisPath)
        let resolvedURL = URL(fileURLWithPath: resolvedTrellis)
        guard resolvedURL.lastPathComponent == ".trellis" else {
            return nil
        }
        let parentRoot = ConfigStore.normalizePath(resolvedURL.deletingLastPathComponent().path)
        return parentRoot == projectDir ? nil : parentRoot
    }

    private static func parseWorktreePorcelain(_ output: String) -> [String] {
        var roots: [String] = []
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if line.hasPrefix("worktree ") {
                let rawPath = String(line.dropFirst("worktree ".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawPath.isEmpty {
                    roots.append(ConfigStore.normalizePath(rawPath))
                }
            }
        }
        return roots
    }
}
