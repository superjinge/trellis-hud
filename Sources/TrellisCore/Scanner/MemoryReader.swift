import Foundation
import os

/// Reads `.trellis/workspace/<developer>/journal-*.md` files and queries cross-platform
/// local AI session memory (`trellis mem` CLI + cached direct local readers for Antigravity, Claude, Codex, Pi).
public enum MemoryReader: Sendable {
    private static let maxEnumeratedFilesPerPlatform = 2000
    private static let maxHeaderCacheEntries = 500
    private static let maxTranscriptPreviewBytes = 2 * 1024 * 1024

    private struct CachedSessionHeader: Sendable {
        let mtime: Date
        let fileSize: UInt64
        let item: MemorySessionItem?
    }

    private struct AntigravityParsedHeader: Sendable {
        let id: String
        let title: String?
        let explicitCwd: String?
        let inferredCwd: String?
        let createdAt: Date
        let updatedAt: Date
        let filePath: String
        let excerpts: [MemoryExcerpt]
        let hasUserInput: Bool
    }

    private struct CachedAntigravityHeader: Sendable {
        let mtime: Date
        let fileSize: UInt64
        let header: AntigravityParsedHeader
    }

    private static let headerCache = OSAllocatedUnfairLock(initialState: [String: CachedSessionHeader]())
    private static let antigravityHeaderCache = OSAllocatedUnfairLock(initialState: [String: CachedAntigravityHeader]())

    public static func clearCache() {
        headerCache.withLock { $0.removeAll() }
        antigravityHeaderCache.withLock { $0.removeAll() }
        AntigravitySummaryStore.clearCache()
    }

    // MARK: - Workspace Journals

    /// Scans `<projectPath>/.trellis/workspace/<developer>/journal-*.md` into `[WorkspaceJournal]`.
    public static func scanJournals(projectPath: String) -> [WorkspaceJournal] {
        let normalizedProject = ConfigStore.normalizePath(projectPath)
        let workspaceDir = (normalizedProject as NSString).appendingPathComponent(".trellis/workspace")
        let fm = FileManager.default

        guard let developers = try? fm.contentsOfDirectory(atPath: workspaceDir) else {
            return []
        }

        var journals: [WorkspaceJournal] = []
        for dev in developers where !dev.hasPrefix(".") {
            let devDir = (workspaceDir as NSString).appendingPathComponent(dev)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: devDir, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            guard let files = try? fm.contentsOfDirectory(atPath: devDir) else { continue }
            for file in files where file.hasPrefix("journal-") && file.hasSuffix(".md") {
                let fullPath = (devDir as NSString).appendingPathComponent(file)
                guard let content = try? String(contentsOfFile: fullPath, encoding: .utf8) else {
                    continue
                }
                let indexNum = parseJournalNumber(file)
                let lines = content.components(separatedBy: .newlines)
                let mtime = ((try? fm.attributesOfItem(atPath: fullPath)[.modificationDate]) as? Date) ?? .distantPast
                let (latestHeading, preview) = extractLatestJournalSection(lines: lines)

                journals.append(
                    WorkspaceJournal(
                        developer: dev,
                        fileName: file,
                        filePath: fullPath,
                        indexNumber: indexNum,
                        lineCount: lines.count,
                        mtime: mtime,
                        latestHeading: latestHeading,
                        preview: preview,
                        content: content
                    )
                )
            }
        }

        return journals.sorted { lhs, rhs in
            if lhs.mtime != rhs.mtime { return lhs.mtime > rhs.mtime }
            if lhs.indexNumber != rhs.indexNumber { return lhs.indexNumber > rhs.indexNumber }
            return lhs.developer < rhs.developer
        }
    }

    // MARK: - Cross-Platform Session Memory

    /// Scans recent local AI session files across Antigravity, Claude Code, Codex, and Pi.
    /// Uses prefetched `contentModificationDateKey` attributes and a bounded `(path, mtime, fileSize)` header cache.
    public static func scanLocalSessions(
        projectPath: String? = nil,
        limit: Int = 40,
        homeDirectory: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [MemorySessionItem] {
        let home = homeDirectory ?? NSHomeDirectory()
        let family: [String]
        let lexicalProject: String?
        if let projectPath, !projectPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let expanded = expandHome(projectPath.trimmingCharacters(in: .whitespacesAndNewlines), home: home)
            var lex = URL(fileURLWithPath: expanded).standardizedFileURL.path
            if lex.count > 1 && lex.hasSuffix("/") { lex.removeLast() }
            lexicalProject = lex
            let normalizedTarget = ConfigStore.normalizePath(expanded)
            family = WorktreeResolver.worktreeFamily(for: normalizedTarget)
        } else {
            lexicalProject = nil
            family = []
        }

        var items: [MemorySessionItem] = []
        items.append(contentsOf: scanAntigravitySessions(home: home, family: family, limit: limit, environment: environment))
        items.append(contentsOf: scanClaudeSessions(home: home, family: family, limit: limit))
        items.append(contentsOf: scanCodexSessions(home: home, family: family, limit: limit))
        items.append(contentsOf: scanPiSessions(home: home, family: family, lexicalProject: lexicalProject, limit: limit, environment: environment))

        let sorted = items.sorted { lhs, rhs in
            let lDate = lhs.updatedAt ?? lhs.createdAt ?? .distantPast
            let rDate = rhs.updatedAt ?? rhs.createdAt ?? .distantPast
            return lDate > rDate
        }
        return limit > 0 ? Array(sorted.prefix(limit)) : sorted
    }

    /// Searches memory sessions using multi-token case-insensitive AND matching.
    /// Optionally prefers `trellis mem search --json` when available on PATH, falling back to direct local scanning.
    public static func searchMemory(
        query: String,
        projectPath: String? = nil,
        limit: Int = 30,
        homeDirectory: String? = nil,
        preferCLI: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [MemorySessionItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if preferCLI, let cli = queryTrellisMemCLI(query: nil, projectPath: projectPath, limit: limit) {
                return cli
            }
            return scanLocalSessions(projectPath: projectPath, limit: limit, homeDirectory: homeDirectory, environment: environment)
        }

        if preferCLI, let cli = queryTrellisMemCLI(query: trimmed, projectPath: projectPath, limit: limit) {
            return cli
        }

        let tokens = trimmed
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return [] }

        let candidates = scanLocalSessions(
            projectPath: projectPath,
            limit: max(limit * 4, 120),
            homeDirectory: homeDirectory,
            environment: environment
        )

        var matches: [MemorySessionItem] = []
        for var session in candidates {
            let corpus = buildSearchCorpus(for: session)
            let lowered = corpus.lowercased()
            guard tokens.allSatisfy({ lowered.contains($0) }) else { continue }

            var hitCount = 0
            for token in tokens {
                hitCount += countOccurrences(of: token, in: lowered)
            }
            let excerpts = extractMatchingSnippets(from: corpus, tokens: tokens, maxSnippets: 3)
            session.matchCount = max(hitCount, excerpts.count)
            session.score = Double(hitCount) + (session.title?.lowercased().contains(tokens[0]) == true ? 5.0 : 0.0)
            if !excerpts.isEmpty {
                session.excerpts = excerpts
            }
            matches.append(session)
        }

        let sorted = matches.sorted { lhs, rhs in
            let ls = lhs.score ?? 0
            let rs = rhs.score ?? 0
            if ls != rs { return ls > rs }
            return (lhs.updatedAt ?? .distantPast) > (rhs.updatedAt ?? .distantPast)
        }
        return limit > 0 ? Array(sorted.prefix(limit)) : sorted
    }

    /// Optional CLI bridge to `trellis mem list --json` / `trellis mem search <query> --json`.
    /// Uses deadlock-free `SubprocessRunner` and probes Homebrew, `~/.local`, `~/.npm-global`, `~/.nvm`, and `PATH`.
    public static func queryTrellisMemCLI(
        query: String? = nil,
        projectPath: String? = nil,
        limit: Int = 30,
        timeoutSeconds: Double = 3.0
    ) -> [MemorySessionItem]? {
        guard let trellisBin = TrellisCLIResolver.resolveExecutable() else { return nil }
        let binDir = URL(fileURLWithPath: trellisBin).deletingLastPathComponent().path

        var args = ["mem"]
        if let q = query?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
            args.append(contentsOf: ["search", q])
        } else {
            args.append("list")
        }
        if let projectPath, !projectPath.isEmpty {
            args.append(contentsOf: ["--cwd", projectPath])
        } else {
            args.append("--global")
        }
        args.append(contentsOf: ["--limit", String(limit), "--json"])

        let result = SubprocessRunner.run(
            executable: trellisBin,
            arguments: args,
            environment: TaskActionRunner.augmentedEnvironment(prependingDir: binDir),
            timeoutSeconds: timeoutSeconds
        )
        guard result.succeeded,
              let data = result.stdout.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data)
        else { return nil }

        return decodeTrellisMemJSON(parsed)
    }

    /// Loads structured conversation turns (`user` / `assistant`) directly from a local session file
    /// so the History preview pane can display real dialogue even when no search query is active.
    /// For large transcripts (> 2 MiB), reads the bounded tail and keeps the most recent `maxTurns` turns.
    public static func loadSessionExcerpts(
        for session: MemorySessionItem,
        maxTurns: Int = 60,
        maxCharsPerTurn: Int = 2000
    ) -> [MemoryExcerpt] {
        guard !session.filePath.isEmpty,
              let content = readTailText(path: session.filePath, maxBytes: maxTranscriptPreviewBytes),
              !content.isEmpty
        else {
            return session.excerpts
        }

        let turns: [MemoryExcerpt]
        switch session.platform {
        case .antigravity:
            turns = extractAntigravityDialogue(from: content, maxTurns: maxTurns, maxCharsPerTurn: maxCharsPerTurn)
        case .pi:
            turns = extractPiDialogue(from: content, maxTurns: maxTurns, maxCharsPerTurn: maxCharsPerTurn)
        case .claude:
            turns = extractClaudeDialogue(from: content, maxTurns: maxTurns, maxCharsPerTurn: maxCharsPerTurn)
        case .codex:
            turns = extractCodexDialogue(from: content, maxTurns: maxTurns, maxCharsPerTurn: maxCharsPerTurn)
        default:
            turns = []
        }

        return turns.isEmpty ? session.excerpts : turns
    }

    // MARK: - Header Cache

    internal static func expandHome(_ rawPath: String, home: String) -> String {
        if rawPath == "~" { return home }
        if rawPath.hasPrefix("~/") {
            return (home as NSString).appendingPathComponent(String(rawPath.dropFirst(2)))
        }
        return rawPath
    }

    private static func cachedHeader(path: String, mtime: Date, fileSize: UInt64) -> MemorySessionItem?? {
        headerCache.withLock { cache in
            guard let entry = cache[path], entry.mtime == mtime, entry.fileSize == fileSize else {
                return .none
            }
            return .some(entry.item)
        }
    }

    private static func storeHeader(path: String, mtime: Date, fileSize: UInt64, item: MemorySessionItem?) {
        headerCache.withLock { cache in
            if cache.count >= maxHeaderCacheEntries {
                cache.removeAll(keepingCapacity: true)
            }
            cache[path] = CachedSessionHeader(mtime: mtime, fileSize: fileSize, item: item)
        }
    }

    private static func cachedAntigravityHeader(path: String, mtime: Date, fileSize: UInt64) -> AntigravityParsedHeader? {
        antigravityHeaderCache.withLock { cache in
            guard let entry = cache[path], entry.mtime == mtime, entry.fileSize == fileSize else { return nil }
            return entry.header
        }
    }

    private static func storeAntigravityHeader(path: String, mtime: Date, fileSize: UInt64, header: AntigravityParsedHeader) {
        antigravityHeaderCache.withLock { cache in
            if cache.count >= maxHeaderCacheEntries {
                cache.removeAll(keepingCapacity: true)
            }
            cache[path] = CachedAntigravityHeader(mtime: mtime, fileSize: fileSize, header: header)
        }
    }

    // MARK: - Local Platform Adapters

    private static func scanAntigravitySessions(
        home: String,
        family: [String],
        limit: Int,
        environment: [String: String]
    ) -> [MemorySessionItem] {
        let fm = FileManager.default
        var roots: [String] = []
        if let envRoot = environment["ANTIGRAVITY_BRAIN_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envRoot.isEmpty {
            roots.append(expandHome(envRoot, home: home))
        }
        roots.append((home as NSString).appendingPathComponent(".gemini/antigravity/brain"))
        roots.append((home as NSString).appendingPathComponent(".gemini/antigravity-cli/brain"))
        roots.append((home as NSString).appendingPathComponent(".gemini/antigravity-ide/brain"))

        var candidates: [(id: String, path: String, mtime: Date, fileSize: UInt64, brainRoot: String)] = []
        var seenIds = Set<String>()

        for root in roots {
            let rootURL = URL(fileURLWithPath: root, isDirectory: true)
            guard let dirURLs = try? fm.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for convURL in dirURLs {
                if candidates.count >= maxEnumeratedFilesPerPlatform { break }
                let convId = convURL.lastPathComponent
                let transcriptURL = convURL
                    .appendingPathComponent(".system_generated/logs/transcript.jsonl", isDirectory: false)
                guard seenIds.insert(convId).inserted,
                      let values = try? transcriptURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
                      values.isRegularFile == true
                else { continue }
                let mtime = values.contentModificationDate ?? .distantPast
                let size = UInt64(max(0, values.fileSize ?? 0))
                candidates.append((convId, transcriptURL.path, mtime, size, root))
            }
        }

        candidates.sort { $0.mtime > $1.mtime }
        var items: [MemorySessionItem] = []
        var repoRootCache: [String: String?] = [:]
        var summaryCatalogs: [String: [String: AntigravitySummaryMeta]] = [:]
        var parsedBudget = 0
        let maxParsedBudget = max(limit * 4, 80)

        for cand in candidates {
            let catalog: [String: AntigravitySummaryMeta]
            if let loaded = summaryCatalogs[cand.brainRoot] {
                catalog = loaded
            } else {
                let loaded = AntigravitySummaryStore.loadCatalog(forBrainRoot: cand.brainRoot)
                summaryCatalogs[cand.brainRoot] = loaded
                catalog = loaded
            }

            let meta = catalog[cand.id]
            if meta?.isSubagent == true {
                continue
            }

            let dbMatchedCwd: String?
            if let dbWorkspaces = meta?.workspaces, !dbWorkspaces.isEmpty {
                if !family.isEmpty {
                    guard let matched = dbWorkspaces.first(where: { WorktreeResolver.isPath($0, inNormalizedFamily: family) }) else {
                        continue
                    }
                    dbMatchedCwd = matched
                } else {
                    dbMatchedCwd = dbWorkspaces.first
                }
            } else {
                dbMatchedCwd = nil
            }

            if parsedBudget >= maxParsedBudget { break }
            parsedBudget += 1

            let header: AntigravityParsedHeader
            if let hit = cachedAntigravityHeader(path: cand.path, mtime: cand.mtime, fileSize: cand.fileSize) {
                header = hit
            } else {
                guard let parsed = parseAntigravitySessionHeader(
                    id: cand.id,
                    path: cand.path,
                    mtime: cand.mtime,
                    repoRootCache: &repoRootCache
                ) else {
                    continue
                }
                header = parsed
                storeAntigravityHeader(path: cand.path, mtime: cand.mtime, fileSize: cand.fileSize, header: header)
            }

            guard header.hasUserInput else { continue }

            let resolvedCwd: String?
            if let dbMatchedCwd {
                resolvedCwd = dbMatchedCwd
            } else {
                let fallbackCwd = header.explicitCwd ?? header.inferredCwd
                if !family.isEmpty {
                    guard let cwd = fallbackCwd, WorktreeResolver.isPath(cwd, inNormalizedFamily: family) else {
                        continue
                    }
                    resolvedCwd = cwd
                } else {
                    resolvedCwd = fallbackCwd
                }
            }

            items.append(
                MemorySessionItem(
                    id: header.id,
                    platform: .antigravity,
                    title: header.title ?? meta?.title,
                    cwd: resolvedCwd,
                    createdAt: header.createdAt,
                    updatedAt: header.updatedAt,
                    filePath: header.filePath,
                    excerpts: header.excerpts
                )
            )
            if items.count >= limit { break }
        }

        return items
    }

    private static func scanClaudeSessions(
        home: String,
        family: [String],
        limit: Int
    ) -> [MemorySessionItem] {
        let fm = FileManager.default
        let projectsRoot = URL(fileURLWithPath: (home as NSString).appendingPathComponent(".claude/projects"), isDirectory: true)
        guard fm.fileExists(atPath: projectsRoot.path) else { return [] }

        let projectDirs: [(url: URL, memberCwd: String?)]
        if !family.isEmpty {
            var seenSanitized = Set<String>()
            var resolvedDirs: [(url: URL, memberCwd: String?)] = []
            for member in family {
                let sanitized = sanitizeClaudeCwd(member)
                guard seenSanitized.insert(sanitized).inserted else { continue }
                let direct = projectsRoot.appendingPathComponent(sanitized, isDirectory: true)
                if fm.fileExists(atPath: direct.path) {
                    resolvedDirs.append((direct, member))
                }
            }
            projectDirs = resolvedDirs
        } else {
            let dirs = (try? fm.contentsOfDirectory(
                at: projectsRoot,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            projectDirs = dirs.map { ($0, nil) }
        }

        var files: [(id: String, path: String, mtime: Date, fileSize: UInt64, memberCwd: String?)] = []
        for dir in projectDirs {
            if files.count >= maxEnumeratedFilesPerPlatform { break }
            guard let entries = try? fm.contentsOfDirectory(
                at: dir.url,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for fileURL in entries where fileURL.pathExtension == "jsonl" {
                if files.count >= maxEnumeratedFilesPerPlatform { break }
                let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey])
                guard values?.isRegularFile == true else { continue }
                let mtime = values?.contentModificationDate ?? .distantPast
                let size = UInt64(max(0, values?.fileSize ?? 0))
                files.append((fileURL.deletingPathExtension().lastPathComponent, fileURL.path, mtime, size, dir.memberCwd))
            }
        }

        files.sort { $0.mtime > $1.mtime }
        var items: [MemorySessionItem] = []

        for entry in files.prefix(max(limit * 2, 40)) {
            let item: MemorySessionItem
            if let cached = cachedHeader(path: entry.path, mtime: entry.mtime, fileSize: entry.fileSize) {
                guard let hit = cached else { continue }
                item = hit
            } else {
                guard let head = readPrefixText(path: entry.path, maxBytes: 32 * 1024) else { continue }
                var cwd: String?
                var createdAt: Date?
                var title: String?
                var excerpts: [MemoryExcerpt] = []

                for line in head.components(separatedBy: .newlines) where !line.isEmpty {
                    guard let data = line.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    else { continue }

                    if cwd == nil, let c = obj["cwd"] as? String, !c.isEmpty { cwd = c }
                    if createdAt == nil, let ts = obj["timestamp"] as? String {
                        createdAt = ISO8601FastParser.parse(ts)
                    }

                    if (obj["type"] as? String) == "user",
                       let msg = obj["message"] as? [String: Any]
                    {
                        let cleaned = extractTextContent(msg["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty {
                            if title == nil { title = firstLineSummary(cleaned) }
                            if excerpts.isEmpty {
                                excerpts.append(MemoryExcerpt(role: "user", snippet: String(cleaned.prefix(220))))
                            }
                        }
                    }
                    if cwd != nil && createdAt != nil && title != nil { break }
                }

                item = MemorySessionItem(
                    id: entry.id,
                    platform: .claude,
                    title: title,
                    cwd: cwd ?? entry.memberCwd,
                    createdAt: createdAt ?? entry.mtime,
                    updatedAt: entry.mtime,
                    filePath: entry.path,
                    excerpts: excerpts
                )
                storeHeader(path: entry.path, mtime: entry.mtime, fileSize: entry.fileSize, item: item)
            }

            if !family.isEmpty {
                if let cwd = item.cwd {
                    guard WorktreeResolver.isPath(cwd, inNormalizedFamily: family) else { continue }
                } else if entry.memberCwd == nil {
                    continue
                }
            }
            items.append(item)
            if items.count >= limit { break }
        }
        return items
    }

    private static func scanCodexSessions(
        home: String,
        family: [String],
        limit: Int
    ) -> [MemorySessionItem] {
        let fm = FileManager.default
        let sessionsRoot = URL(fileURLWithPath: (home as NSString).appendingPathComponent(".codex/sessions"), isDirectory: true)
        guard let enumerator = fm.enumerator(
            at: sessionsRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var files: [(path: String, mtime: Date, fileSize: UInt64)] = []
        for case let fileURL as URL in enumerator {
            guard fileURL.pathExtension == "jsonl", fileURL.lastPathComponent.hasPrefix("rollout-") else {
                continue
            }
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey])
            guard values?.isRegularFile == true else { continue }
            let size = UInt64(max(0, values?.fileSize ?? 0))
            files.append((fileURL.path, values?.contentModificationDate ?? .distantPast, size))
            if files.count >= maxEnumeratedFilesPerPlatform { break }
        }

        files.sort { $0.mtime > $1.mtime }
        var items: [MemorySessionItem] = []

        for entry in files.prefix(max(limit * 2, 40)) {
            let item: MemorySessionItem
            if let cached = cachedHeader(path: entry.path, mtime: entry.mtime, fileSize: entry.fileSize) {
                guard let hit = cached else { continue }
                item = hit
            } else {
                guard let head = readPrefixText(path: entry.path, maxBytes: 32 * 1024) else { continue }
                var sessionId = (entry.path as NSString).lastPathComponent
                var cwd: String?
                var createdAt: Date?
                var title: String?
                var excerpts: [MemoryExcerpt] = []

                for line in head.components(separatedBy: .newlines) where !line.isEmpty {
                    guard let data = line.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                    else { continue }

                    if createdAt == nil, let ts = obj["timestamp"] as? String {
                        createdAt = ISO8601FastParser.parse(ts)
                    }
                    if let payload = obj["payload"] as? [String: Any] {
                        if let id = payload["id"] as? String, !id.isEmpty { sessionId = id }
                        if cwd == nil, let c = payload["cwd"] as? String, !c.isEmpty { cwd = c }
                        if (payload["type"] as? String) == "message",
                           (payload["role"] as? String) == "user",
                           let parts = payload["content"] as? [[String: Any]]
                        {
                            let text = parts.compactMap { part -> String? in
                                guard (part["type"] as? String) == "input_text" else { return nil }
                                return part["text"] as? String
                            }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                            if !text.isEmpty {
                                if title == nil { title = firstLineSummary(text) }
                                if excerpts.isEmpty {
                                    excerpts.append(MemoryExcerpt(role: "user", snippet: String(text.prefix(200))))
                                }
                            }
                        }
                    }
                    if cwd != nil && title != nil { break }
                }

                item = MemorySessionItem(
                    id: sessionId,
                    platform: .codex,
                    title: title,
                    cwd: cwd,
                    createdAt: createdAt ?? entry.mtime,
                    updatedAt: entry.mtime,
                    filePath: entry.path,
                    excerpts: excerpts
                )
                storeHeader(path: entry.path, mtime: entry.mtime, fileSize: entry.fileSize, item: item)
            }

            if !family.isEmpty {
                guard let cwd = item.cwd, WorktreeResolver.isPath(cwd, inNormalizedFamily: family) else { continue }
            }

            items.append(item)
            if items.count >= limit { break }
        }
        return items
    }

    private static func piAgentDir(home: String, environment: [String: String]) -> String {
        if let env = environment["PI_CODING_AGENT_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !env.isEmpty {
            return expandHome(env, home: home)
        }
        return (home as NSString).appendingPathComponent(".pi/agent")
    }

    private static func readPiSettingsSessionDir(settingsPath: String, home: String) -> String? {
        guard let data = FileManager.default.contents(atPath: settingsPath),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = obj["sessionDir"] as? String
        else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = expandHome(trimmed, home: home)
        if expanded.hasPrefix("/") {
            return ConfigStore.normalizePath(expanded)
        }
        let baseDir = URL(fileURLWithPath: settingsPath).deletingLastPathComponent().path
        return ConfigStore.normalizePath(
            URL(fileURLWithPath: baseDir).appendingPathComponent(expanded).path
        )
    }

    private static func piEncodedProjectDirName(for cwd: String) -> String {
        var stripped = cwd
        if stripped.count > 1 && stripped.hasSuffix("/") {
            stripped.removeLast()
        }
        if stripped.hasPrefix("/") || stripped.hasPrefix("\\") {
            stripped.removeFirst()
        }
        let encoded = stripped
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        return "--\(encoded)--"
    }

    private static func piSessionRoots(
        home: String,
        family: [String],
        environment: [String: String]
    ) -> (defaultRoot: String, allRoots: [String]) {
        let agentDir = piAgentDir(home: home, environment: environment)
        let defaultRoot = ConfigStore.normalizePath((agentDir as NSString).appendingPathComponent("sessions"))
        var candidates: [String] = [defaultRoot]
        if let envSessions = environment["PI_CODING_AGENT_SESSION_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envSessions.isEmpty {
            candidates.append(ConfigStore.normalizePath(expandHome(envSessions, home: home)))
        }
        let globalSettings = (agentDir as NSString).appendingPathComponent("settings.json")
        if let customGlobal = readPiSettingsSessionDir(settingsPath: globalSettings, home: home) {
            candidates.append(customGlobal)
        }
        for member in family {
            let projSettings = (member as NSString).appendingPathComponent(".pi/settings.json")
            if let customProject = readPiSettingsSessionDir(settingsPath: projSettings, home: home) {
                candidates.append(customProject)
            }
        }
        var seen = Set<String>()
        var unique: [String] = []
        for root in candidates where seen.insert(root).inserted {
            unique.append(root)
        }
        return (defaultRoot, unique)
    }

    private static func scanPiSessions(
        home: String,
        family: [String],
        lexicalProject: String?,
        limit: Int,
        environment: [String: String]
    ) -> [MemorySessionItem] {
        let fm = FileManager.default
        let (defaultRoot, roots) = piSessionRoots(home: home, family: family, environment: environment)

        // When scanning globally (family.isEmpty), avoid truncating at 2000 files in arbitrary walk order before mtime sort.
        let maxFiles = family.isEmpty ? 20_000 : maxEnumeratedFilesPerPlatform
        var files: [(path: String, mtime: Date, fileSize: UInt64)] = []
        var seenPaths = Set<String>()

        func collectJsonl(under dirPath: String) {
            let dirURL = URL(fileURLWithPath: dirPath, isDirectory: true)
            guard let enumerator = fm.enumerator(
                at: dirURL,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            for case let fileURL as URL in enumerator where fileURL.pathExtension == "jsonl" {
                let normalized = ConfigStore.normalizePath(fileURL.path)
                guard seenPaths.insert(normalized).inserted else { continue }
                let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey])
                guard values?.isRegularFile == true else { continue }
                let size = UInt64(max(0, values?.fileSize ?? 0))
                files.append((fileURL.path, values?.contentModificationDate ?? .distantPast, size))
                if files.count >= maxFiles { return }
            }
        }

        // Check both lexical (non-dereferenced) projectPath and resolved family members for symlinked repo dirs.
        var lookupMembers: [String] = []
        var seenEncoded = Set<String>()
        for member in ([lexicalProject].compactMap { $0 }) + family {
            let encoded = piEncodedProjectDirName(for: member)
            if seenEncoded.insert(encoded).inserted {
                lookupMembers.append(encoded)
            }
        }

        for root in roots {
            if files.count >= maxFiles { break }
            if !family.isEmpty && root == defaultRoot {
                // Directly target --<encoded-cwd>-- subdirs so >60 unrelated sessions never hide this project.
                for encodedName in lookupMembers {
                    if files.count >= maxFiles { break }
                    let encodedDir = (defaultRoot as NSString).appendingPathComponent(encodedName)
                    collectJsonl(under: encodedDir)
                }
            } else {
                collectJsonl(under: root)
            }
        }

        files.sort { $0.mtime > $1.mtime }
        var items: [MemorySessionItem] = []

        for entry in files.prefix(max(limit * 3, 60)) {
            let item: MemorySessionItem
            if let cached = cachedHeader(path: entry.path, mtime: entry.mtime, fileSize: entry.fileSize) {
                guard let hit = cached else { continue }
                item = hit
            } else {
                guard let head = readPrefixText(path: entry.path, maxBytes: 128 * 1024) else { continue }
                let lines = head.components(separatedBy: .newlines).filter { !$0.isEmpty }
                guard let firstLine = lines.first,
                      let firstData = firstLine.data(using: .utf8),
                      let header = try? JSONSerialization.jsonObject(with: firstData) as? [String: Any],
                      (header["type"] as? String) == "session"
                else {
                    storeHeader(path: entry.path, mtime: entry.mtime, fileSize: entry.fileSize, item: nil)
                    continue
                }

                let id = (header["id"] as? String) ?? ((entry.path as NSString).lastPathComponent as NSString).deletingPathExtension
                let cwd = header["cwd"] as? String
                let createdAt = (header["timestamp"] as? String).flatMap(ISO8601FastParser.parse) ?? entry.mtime

                var explicitTitle: String?
                var fallbackTitle: String?
                var excerpts: [MemoryExcerpt] = []

                for line in lines.dropFirst() {
                    guard let data = line.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let entryType = obj["type"] as? String
                    else { continue }

                    if entryType == "session_info",
                       let name = obj["name"] as? String {
                        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            explicitTitle = trimmed
                        }
                    } else if entryType == "message",
                              let msg = obj["message"] as? [String: Any],
                              let role = msg["role"] as? String,
                              (role == "user" || role == "assistant") {
                        let text = extractTextContent(msg["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { continue }
                        if role == "user", fallbackTitle == nil {
                            fallbackTitle = firstLineSummary(text)
                        }
                        if excerpts.count < 2 {
                            excerpts.append(MemoryExcerpt(role: role, snippet: String(text.prefix(220))))
                        }
                    }
                }

                // Skip zero-dialogue empty Pi sessions even when explicitTitle is set (matches pi.ts).
                if excerpts.isEmpty {
                    storeHeader(path: entry.path, mtime: entry.mtime, fileSize: entry.fileSize, item: nil)
                    continue
                }

                item = MemorySessionItem(
                    id: id,
                    platform: .pi,
                    title: explicitTitle ?? fallbackTitle,
                    cwd: cwd,
                    createdAt: createdAt,
                    updatedAt: entry.mtime,
                    filePath: entry.path,
                    excerpts: excerpts
                )
                storeHeader(path: entry.path, mtime: entry.mtime, fileSize: entry.fileSize, item: item)
            }

            if !family.isEmpty {
                guard let cwd = item.cwd, WorktreeResolver.isPath(cwd, inNormalizedFamily: family) else { continue }
            }

            items.append(item)
            if items.count >= limit { break }
        }
        return items
    }

    // MARK: - Private Helpers

    private static func parseJournalNumber(_ fileName: String) -> Int {
        let stem = (fileName as NSString).deletingPathExtension
        if stem.hasPrefix("journal-"), let num = Int(stem.dropFirst("journal-".count)) {
            return num
        }
        return 1
    }

    private static func extractLatestJournalSection(lines: [String]) -> (String?, String) {
        var latestHeadingIndex: Int?
        var latestHeading: String?

        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("## ") {
                latestHeadingIndex = idx
                latestHeading = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            }
        }

        let start = latestHeadingIndex.map { $0 + 1 } ?? 0
        var previewLines: [String] = []
        for idx in start..<lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("<!--") || trimmed == "---" { continue }
            previewLines.append(trimmed)
            if previewLines.count >= 4 { break }
        }

        let preview = previewLines.joined(separator: " ")
        return (latestHeading, String(preview.prefix(240)))
    }

    private static func readPrefixText(path: String, maxBytes: Int) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: maxBytes)) ?? Data()
        var text = String(decoding: data, as: UTF8.self)
        // If we hit the byte cap, drop the potentially torn trailing line/UTF-8 sequence.
        if data.count >= maxBytes, let lastNewline = text.lastIndex(of: "\n") {
            text = String(text[..<lastNewline])
        }
        return text
    }

    private static func readTailText(path: String, maxBytes: Int) -> String? {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let fileSize = (attrs[.size] as? NSNumber)?.uint64Value
        else {
            return readPrefixText(path: path, maxBytes: maxBytes)
        }
        let limit = UInt64(maxBytes)
        if fileSize <= limit {
            return try? String(contentsOfFile: path, encoding: .utf8)
        }
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: fileSize - limit)
        } catch {
            return readPrefixText(path: path, maxBytes: maxBytes)
        }
        let data = (try? handle.read(upToCount: maxBytes)) ?? Data()
        var text = String(decoding: data, as: UTF8.self)
        // Drop the potentially torn leading partial line at the seek boundary.
        if let firstNewline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: firstNewline)...])
        }
        return text
    }

    private static func buildSearchCorpus(for session: MemorySessionItem) -> String {
        var parts: [String] = []
        if let title = session.title { parts.append(title) }
        if let cwd = session.cwd { parts.append(cwd) }
        for ex in session.excerpts { parts.append(ex.snippet) }
        if let body = readPrefixText(path: session.filePath, maxBytes: 128 * 1024) {
            parts.append(body)
        }
        return parts.joined(separator: "\n")
    }

    private static func countOccurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var range = haystack.startIndex..<haystack.endIndex
        while let found = haystack.range(of: needle, range: range) {
            count += 1
            range = found.upperBound..<haystack.endIndex
            if count >= 50 { break }
        }
        return count
    }

    private static func extractMatchingSnippets(
        from corpus: String,
        tokens: [String],
        maxSnippets: Int
    ) -> [MemoryExcerpt] {
        var excerpts: [MemoryExcerpt] = []
        for line in corpus.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 8 else { continue }
            let lower = trimmed.lowercased()
            if tokens.contains(where: { lower.contains($0) }) {
                let snippet = String(trimmed.prefix(220))
                excerpts.append(MemoryExcerpt(role: "match", snippet: snippet))
                if excerpts.count >= maxSnippets { break }
            }
        }
        return excerpts
    }

    private static func parseAntigravitySessionHeader(
        id: String,
        path: String,
        mtime: Date,
        repoRootCache: inout [String: String?]
    ) -> AntigravityParsedHeader? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }

        let maxTotalBytes = 1024 * 1024
        let chunkSizes = [256 * 1024, maxTotalBytes - 256 * 1024]

        var createdAt: Date?
        var explicitCwd: String?
        var cwdVotes: [String: Int] = [:]
        var totalVotes = 0
        var title: String?
        var excerpts: [MemoryExcerpt] = []
        var hasUserInput = false
        var remainder = Data()
        var reachedEOF = false

        func processLine(_ lineData: Data) -> Bool {
            guard !lineData.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any]
            else { return false }

            if createdAt == nil, let ts = obj["created_at"] as? String {
                createdAt = ISO8601FastParser.parse(ts)
            }
            if explicitCwd == nil {
                explicitCwd = nonEmptyTrimmed(obj["cwd"] as? String)
                    ?? nonEmptyTrimmed(obj["workspace_path"] as? String)
                    ?? nonEmptyTrimmed((obj["workspacePaths"] as? [String])?.first)
            }
            if explicitCwd == nil {
                totalVotes += recordAntigravityToolCwdVotes(
                    obj["tool_calls"],
                    votes: &cwdVotes,
                    repoRootCache: &repoRootCache
                )
            }
            if let type = obj["type"] as? String, let content = obj["content"] as? String {
                if type == "USER_INPUT" {
                    let cleaned = extractUserRequestText(content)
                    if !cleaned.isEmpty {
                        hasUserInput = true
                        if title == nil { title = firstLineSummary(cleaned) }
                        if excerpts.count < 2 {
                            excerpts.append(MemoryExcerpt(role: "user", snippet: String(cleaned.prefix(220))))
                        }
                    }
                } else if type == "PLANNER_RESPONSE", excerpts.count < 2 {
                    let cleaned = content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty {
                        excerpts.append(MemoryExcerpt(role: "assistant", snippet: String(cleaned.prefix(220))))
                    }
                }
            }

            let hasEnoughCwd = explicitCwd != nil || totalVotes >= 5
            return createdAt != nil && title != nil && excerpts.count >= 2 && hasEnoughCwd
        }

        for chunkSize in chunkSizes {
            guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else {
                reachedEOF = true
                break
            }
            if chunk.count < chunkSize {
                reachedEOF = true
            }
            var buffer = remainder
            buffer.append(chunk)
            remainder.removeAll(keepingCapacity: true)

            var lineStart = buffer.startIndex
            var doneEarly = false
            while let newlineIdx = buffer[lineStart...].firstIndex(of: 0x0A) {
                let lineSlice = buffer[lineStart..<newlineIdx]
                if processLine(Data(lineSlice)) {
                    doneEarly = true
                    break
                }
                lineStart = buffer.index(after: newlineIdx)
            }
            if doneEarly {
                break
            }
            if lineStart < buffer.endIndex {
                remainder = Data(buffer[lineStart...])
            }
            if reachedEOF {
                if !remainder.isEmpty {
                    _ = processLine(remainder)
                    remainder.removeAll()
                }
                break
            }
            // If we already found a cwd within the first 256 KB chunk, no need to read further to 1 MB.
            if explicitCwd != nil || !cwdVotes.isEmpty {
                break
            }
        }

        return AntigravityParsedHeader(
            id: id,
            title: title,
            explicitCwd: explicitCwd,
            inferredCwd: topVotedCwd(cwdVotes),
            createdAt: createdAt ?? mtime,
            updatedAt: mtime,
            filePath: path,
            excerpts: excerpts,
            hasUserInput: hasUserInput
        )
    }

    private static func extractAntigravityDialogue(
        from content: String,
        maxTurns: Int,
        maxCharsPerTurn: Int
    ) -> [MemoryExcerpt] {
        var turns: [MemoryExcerpt] = []
        for line in content.components(separatedBy: .newlines) where !line.isEmpty {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String,
                  let rawContent = obj["content"] as? String
            else { continue }

            if type == "USER_INPUT" {
                let cleaned = extractUserRequestText(rawContent)
                if !cleaned.isEmpty {
                    turns.append(MemoryExcerpt(role: "user", snippet: truncateTurn(cleaned, limit: maxCharsPerTurn)))
                }
            } else if type == "PLANNER_RESPONSE" {
                let cleaned = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    turns.append(MemoryExcerpt(role: "assistant", snippet: truncateTurn(cleaned, limit: maxCharsPerTurn)))
                }
            }
        }
        return (maxTurns > 0 && turns.count > maxTurns) ? Array(turns.suffix(maxTurns)) : turns
    }

    private static func extractPiDialogue(
        from content: String,
        maxTurns: Int,
        maxCharsPerTurn: Int
    ) -> [MemoryExcerpt] {
        var turns: [MemoryExcerpt] = []
        for line in content.components(separatedBy: .newlines) where !line.isEmpty {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["type"] as? String) == "message",
                  let msg = obj["message"] as? [String: Any],
                  let role = msg["role"] as? String,
                  (role == "user" || role == "assistant")
            else { continue }

            let text = extractTextContent(msg["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            turns.append(MemoryExcerpt(role: role, snippet: truncateTurn(text, limit: maxCharsPerTurn)))
        }
        return (maxTurns > 0 && turns.count > maxTurns) ? Array(turns.suffix(maxTurns)) : turns
    }

    private static func extractClaudeDialogue(
        from content: String,
        maxTurns: Int,
        maxCharsPerTurn: Int
    ) -> [MemoryExcerpt] {
        var turns: [MemoryExcerpt] = []
        for line in content.components(separatedBy: .newlines) where !line.isEmpty {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String,
                  (type == "user" || type == "assistant"),
                  let msg = obj["message"] as? [String: Any]
            else { continue }

            let text = extractTextContent(msg["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            turns.append(MemoryExcerpt(role: type, snippet: truncateTurn(text, limit: maxCharsPerTurn)))
        }
        return (maxTurns > 0 && turns.count > maxTurns) ? Array(turns.suffix(maxTurns)) : turns
    }

    private static func extractCodexDialogue(
        from content: String,
        maxTurns: Int,
        maxCharsPerTurn: Int
    ) -> [MemoryExcerpt] {
        var turns: [MemoryExcerpt] = []
        for line in content.components(separatedBy: .newlines) where !line.isEmpty {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let payload = obj["payload"] as? [String: Any],
                  (payload["type"] as? String) == "message",
                  let role = payload["role"] as? String,
                  (role == "user" || role == "assistant")
            else { continue }

            let text = extractTextContent(payload["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            turns.append(MemoryExcerpt(role: role, snippet: truncateTurn(text, limit: maxCharsPerTurn)))
        }
        return (maxTurns > 0 && turns.count > maxTurns) ? Array(turns.suffix(maxTurns)) : turns
    }

    private static func extractTextContent(_ raw: Any?) -> String {
        if let str = raw as? String {
            return str
        }
        guard let blocks = raw as? [[String: Any]] else { return "" }
        let parts: [String] = blocks.compactMap { block in
            let type = (block["type"] as? String) ?? ""
            if type == "text" || type == "input_text" || type == "output_text" || type.isEmpty {
                return block["text"] as? String
            }
            return nil
        }
        return parts.joined(separator: "\n")
    }

    private static func truncateTurn(_ text: String, limit: Int) -> String {
        guard limit > 0, text.count > limit else { return text }
        return String(text.prefix(limit)) + "\n…"
    }

    private static func nonEmptyTrimmed(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func unwrapArgString(_ raw: Any?) -> String? {
        guard let str = raw as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") {
            if let data = trimmed.data(using: .utf8),
               let decoded = try? JSONDecoder().decode(String.self, from: data) {
                let cleaned = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
                return cleaned.isEmpty ? nil : cleaned
            }
        }
        return trimmed
    }

    private static func stripXMLBlock(_ text: String, tag: String) -> String {
        let openTag = "<\(tag)>"
        let closeTag = "</\(tag)>"
        var result = text
        while let open = result.range(of: openTag),
              let close = result.range(of: closeTag, range: open.upperBound..<result.endIndex) {
            result.removeSubrange(open.lowerBound..<close.upperBound)
        }
        return result
    }

    private static func extractUserRequestText(_ raw: String) -> String {
        var cleaned = stripXMLBlock(raw, tag: "ADDITIONAL_METADATA")
        cleaned = stripXMLBlock(cleaned, tag: "USER_SETTINGS_CHANGE")
        if let open = cleaned.range(of: "<USER_REQUEST>"),
           let close = cleaned.range(of: "</USER_REQUEST>", range: open.upperBound..<cleaned.endIndex)
        {
            return String(cleaned[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    private static func recordAntigravityToolCwdVotes(
        _ raw: Any?,
        votes: inout [String: Int],
        repoRootCache: inout [String: String?]
    ) -> Int {
        guard let calls = raw as? [[String: Any]] else { return 0 }
        let fm = FileManager.default
        var addedVotes = 0
        for call in calls {
            guard let args = call["args"] as? [String: Any] else { continue }
            for key in ["Path", "path", "Cwd", "cwd", "DirectoryPath"] {
                guard let candidate = unwrapArgString(args[key]), candidate.hasPrefix("/") else { continue }
                let normalized = candidate.replacingOccurrences(of: "\\", with: "/")
                if normalized.contains("/.gemini/antigravity")
                    || normalized.contains("/.gemini/config/")
                    || normalized.contains("/.agents/skills/") {
                    continue
                }
                let root: String?
                if let cached = repoRootCache[normalized] {
                    root = cached
                } else {
                    var cur = URL(fileURLWithPath: candidate).standardizedFileURL
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: cur.path, isDirectory: &isDir), !isDir.boolValue {
                        cur = cur.deletingLastPathComponent()
                    }
                    let startDir = cur.path
                    if let cachedDir = repoRootCache[startDir] {
                        root = cachedDir
                        repoRootCache[normalized] = cachedDir
                    } else {
                        var visited: [String] = []
                        var found: String?
                        while cur.path != "/" {
                            if let cachedAncestor = repoRootCache[cur.path] {
                                found = cachedAncestor
                                break
                            }
                            visited.append(cur.path)
                            if fm.fileExists(atPath: cur.appendingPathComponent(".trellis").path)
                                || fm.fileExists(atPath: cur.appendingPathComponent(".git").path)
                            {
                                var resolvedRoot = cur
                                if resolvedRoot.lastPathComponent == ".trellis" {
                                    let parent = resolvedRoot.deletingLastPathComponent()
                                    if parent.path != resolvedRoot.path {
                                        resolvedRoot = parent
                                    }
                                }
                                found = resolvedRoot.path
                                break
                            }
                            cur = cur.deletingLastPathComponent()
                        }
                        for dir in visited {
                            repoRootCache[dir] = found
                        }
                        repoRootCache[normalized] = found
                        root = found
                    }
                }
                if let root {
                    votes[root, default: 0] += 1
                    addedVotes += 1
                }
            }
        }
        return addedVotes
    }

    private static func topVotedCwd(_ votes: [String: Int]) -> String? {
        votes.max { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            return lhs.key > rhs.key
        }?.key
    }

    private static func firstLineSummary(_ text: String) -> String? {
        guard let line = text.components(separatedBy: .newlines)
            .map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { !$0.isEmpty })
        else { return nil }
        return line.count > 80 ? String(line.prefix(77)) + "..." : line
    }

    private static func sanitizeClaudeCwd(_ cwd: String) -> String {
        var out = ""
        for ch in cwd {
            if ch == "/" || ch == "_" { out.append("-") } else { out.append(ch) }
        }
        return out
    }

    private static func decodeTrellisMemJSON(_ json: Any) -> [MemorySessionItem] {
        let rows: [[String: Any]]
        if let arr = json as? [[String: Any]] {
            rows = arr
        } else if let dict = json as? [String: Any], let arr = dict["matches"] as? [[String: Any]] {
            rows = arr
        } else if let dict = json as? [String: Any], let arr = dict["sessions"] as? [[String: Any]] {
            rows = arr
        } else {
            return []
        }

        return rows.compactMap { row -> MemorySessionItem? in
            let sessionObj = (row["session"] as? [String: Any]) ?? row
            guard let id = sessionObj["id"] as? String else { return nil }
            let platform = MemoryPlatform.from(raw: (sessionObj["platform"] as? String) ?? "unknown")
            let title = sessionObj["title"] as? String
            let cwd = sessionObj["cwd"] as? String
            let filePath = (sessionObj["filePath"] as? String) ?? ""
            let createdAt = (sessionObj["created"] as? String).flatMap(ISO8601FastParser.parse)
            let updatedAt = (sessionObj["updated"] as? String).flatMap(ISO8601FastParser.parse)
            let score = row["score"] as? Double
            let hitCount = (row["hitCount"] as? Int) ?? (row["matchCount"] as? Int) ?? 0
            let rawExcerpts = (row["excerpts"] as? [[String: Any]]) ?? []
            let excerpts = rawExcerpts.compactMap { ex -> MemoryExcerpt? in
                guard let snippet = (ex["snippet"] as? String) ?? (ex["text"] as? String) else { return nil }
                return MemoryExcerpt(role: (ex["role"] as? String) ?? "match", snippet: snippet)
            }
            return MemorySessionItem(
                id: id,
                platform: platform,
                title: title,
                cwd: cwd,
                createdAt: createdAt,
                updatedAt: updatedAt,
                filePath: filePath,
                score: score,
                matchCount: hitCount,
                excerpts: excerpts
            )
        }
    }
}
