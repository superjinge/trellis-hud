import Foundation

/// Combined git + spec governance report for a Trellis project.
public struct SpecGovernanceReport: Sendable, Codable, Equatable {
    public var specs: [SpecDocument]
    public var gitStatus: GitStatusSnapshot
    public var uncoveredModifiedFiles: [String]

    public init(
        specs: [SpecDocument] = [],
        gitStatus: GitStatusSnapshot,
        uncoveredModifiedFiles: [String] = []
    ) {
        self.specs = specs
        self.gitStatus = gitStatus
        self.uncoveredModifiedFiles = uncoveredModifiedFiles
    }
}

/// Recursively scans `.trellis/spec/**/*.md` at any depth (supporting 2-level and 3-level monorepos),
/// captures lightweight git status/worktree state, and matches actual git-modified files against spec `paths:` globs.
public enum SpecAndGitAnalyzer: Sendable {
    // MARK: - Glob Matching (`*`, `**`, `?`, `{a,b}`)

    /// Matches a POSIX-normalized relative path against a glob pattern supporting `*`, `**`, `?`, and `{a,b}` braces.
    public static func matchesGlob(pattern: String, path: String) -> Bool {
        let normPattern = normalizeRelPath(pattern)
        let normPath = normalizeRelPath(path)
        guard !normPattern.isEmpty, !normPath.isEmpty else { return false }
        if normPattern == normPath { return true }

        let regexPattern = globToRegex(normPattern)
        guard let regex = try? NSRegularExpression(pattern: regexPattern, options: []) else {
            return false
        }
        let range = NSRange(normPath.startIndex..<normPath.endIndex, in: normPath)
        return regex.firstMatch(in: normPath, options: [], range: range) != nil
    }

    // MARK: - Project Config Spec Budget Limits

    /// Reads `context_injection.max_file_bytes` and `spec_injection.max_spec_chars` directly from
    /// `<projectPath>/.trellis/config.yaml` (single source of truth; no duplicate HUD settings).
    public static func readSpecBudgetLimits(projectPath: String) -> SpecBudgetLimits {
        let normalized = ConfigStore.normalizePath(projectPath)
        let configPath = (normalized as NSString).appendingPathComponent(".trellis/config.yaml")
        guard let content = try? String(contentsOfFile: configPath, encoding: .utf8) else {
            return SpecBudgetLimits()
        }

        var hardMaxBytes = SpecBudgetLimits.defaultHardMaxBytes
        var softMaxChars = SpecBudgetLimits.defaultSoftMaxChars
        var currentSection: String?

        for rawLine in content.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }
            let isIndented = rawLine.hasPrefix(" ") || rawLine.hasPrefix("\t")
            if !isIndented {
                if let colonIdx = trimmed.firstIndex(of: ":") {
                    let key = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespaces)
                    let rest = stripInlineYAMLComment(String(trimmed[trimmed.index(after: colonIdx)...]))
                    currentSection = rest.isEmpty ? key : nil
                } else {
                    currentSection = nil
                }
                continue
            }

            guard let section = currentSection,
                  let colonIdx = trimmed.firstIndex(of: ":") else {
                continue
            }
            let key = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            let rawVal = stripInlineYAMLComment(String(trimmed[trimmed.index(after: colonIdx)...]))
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))
            guard let parsed = Int(rawVal), parsed >= 0 else { continue }

            if section == "context_injection" && key == "max_file_bytes" {
                hardMaxBytes = parsed
            } else if section == "spec_injection" && key == "max_spec_chars" {
                softMaxChars = parsed
            }
        }

        return SpecBudgetLimits(hardMaxBytes: hardMaxBytes, softMaxChars: softMaxChars)
    }

    /// Evaluates whether a spec exceeds hard byte or soft char budgets.
    public static func evaluateBudgetStatus(
        byteSize: Int,
        charCount: Int,
        limits: SpecBudgetLimits
    ) -> SpecBudgetStatus {
        if limits.hardMaxBytes > 0 && byteSize > limits.hardMaxBytes {
            return .oversized
        }
        if limits.softMaxChars > 0 && charCount > limits.softMaxChars {
            return .softOversized
        }
        return .ok
    }

    /// Builds a structured, ready-to-paste prompt asking an AI agent to clean up oversized or unhealthy specs.
    public static func buildSpecCleanupPrompt(
        specs: [SpecDocument],
        projectName: String,
        limits: SpecBudgetLimits = SpecBudgetLimits()
    ) -> String {
        let oversized = specs.filter { $0.budgetStatus == .oversized }.sorted { $0.byteSize > $1.byteSize }
        let softOversized = specs.filter { $0.budgetStatus == .softOversized }.sorted { $0.charCount > $1.charCount }
        var lines: [String] = [
            "请帮我清理项目 \(projectName) 的 `.trellis/spec/` 规范文档：",
            "1. 先运行 `python3 ./.trellis/scripts/task.py spec-check --drift`（若旧版脚本暂不支持 `--drift`，则回退运行 `spec-check`；若仍不支持，则直接扫描 `.trellis/spec/` 的体积、孤儿文件、断链和 `paths:` 串台）。",
            "2. 按 P0（超硬上限/断链/串台）与 P1（超软上限/去重瘦身）给出精简拆分方案，保留全部核心契约与避坑规则，去掉一次性任务流水账。",
            "3. 建议单篇控制在 ≤ \(limits.softMaxChars > 0 ? limits.softMaxChars : SpecBudgetLimits.defaultSoftMaxChars) 字符，严格低于 \(limits.hardMaxBytes > 0 ? limits.hardMaxBytes : SpecBudgetLimits.defaultHardMaxBytes) 字节。",
        ]
        if !oversized.isEmpty {
            lines.append("")
            lines.append("当前已超硬上限（会触发 subagent 截断）：")
            for spec in oversized.prefix(10) {
                lines.append("- \(spec.relativePath) (\(spec.formattedSize) / \(spec.charCount) chars / \(spec.lineCount)L)")
            }
        }
        if !softOversized.isEmpty {
            lines.append("")
            lines.append("当前已超软上限（建议拆分或压缩）：")
            for spec in softOversized.prefix(12) {
                lines.append("- \(spec.relativePath) (\(spec.charCount) chars / \(spec.formattedSize) / \(spec.lineCount)L)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func stripInlineYAMLComment(_ raw: String) -> String {
        var inSingle = false
        var inDouble = false
        for idx in raw.indices {
            let ch = raw[idx]
            if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if ch == "#" && !inSingle && !inDouble {
                return String(raw[..<idx]).trimmingCharacters(in: .whitespaces)
            }
        }
        return raw.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Recursive Spec Scanning (2-level & 3-level Monorepo)

    /// Recursively scans `<projectPath>/.trellis/spec/**/*.md`, computes health/template status,
    /// extracts YAML frontmatter `paths:` globs, and matches them against `modifiedFiles`.
    public static func scanSpecs(
        projectPath: String,
        modifiedFiles: [String] = [],
        referencedSpecPaths: [String] = []
    ) -> [SpecDocument] {
        let normalizedProject = ConfigStore.normalizePath(projectPath)
        let specRoot = (normalizedProject as NSString).appendingPathComponent(".trellis/spec")
        let fm = FileManager.default

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: specRoot, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        let budgetLimits = readSpecBudgetLimits(projectPath: normalizedProject)

        var refCounts: [String: Int] = [:]
        for rawRef in referencedSpecPaths {
            let norm = normalizeRelPath(rawRef)
            refCounts[norm, default: 0] += 1
            if norm.hasPrefix(".trellis/spec/") {
                let stripped = String(norm.dropFirst(".trellis/spec/".count))
                refCounts[stripped, default: 0] += 1
            } else if norm.hasPrefix("spec/") {
                let stripped = String(norm.dropFirst("spec/".count))
                refCounts[stripped, default: 0] += 1
            }
        }

        let normalizedModified = modifiedFiles.map(normalizeRelPath)
        var documents: [SpecDocument] = []

        guard let enumerator = fm.enumerator(atPath: specRoot) else { return [] }
        for case let relInsideSpec as String in enumerator {
            let posixRel = relInsideSpec.replacingOccurrences(of: "\\", with: "/")
            let parts = posixRel.split(separator: "/").map(String.init)
            if parts.contains(where: { $0.hasPrefix(".") }) {
                continue
            }
            guard posixRel.hasSuffix(".md") else { continue }

            let absPath = (specRoot as NSString).appendingPathComponent(posixRel)
            var itemIsDir: ObjCBool = false
            guard fm.fileExists(atPath: absPath, isDirectory: &itemIsDir), !itemIsDir.boolValue else {
                continue
            }

            let content = (try? String(contentsOfFile: absPath, encoding: .utf8)) ?? ""
            let fileName = parts.last ?? posixRel
            let dirParts = Array(parts.dropLast())

            let packageName: String?
            let layer: String?
            let category: String
            switch dirParts.count {
            case 0:
                packageName = nil
                layer = nil
                category = "general"
            case 1:
                packageName = nil
                layer = dirParts[0]
                category = dirParts[0]
            default:
                packageName = dirParts[0]
                layer = dirParts[1]
                category = dirParts.joined(separator: "/")
            }

            let displayName: String
            if fileName == "index.md" {
                displayName = dirParts.last ?? "index"
            } else {
                displayName = String(fileName.dropLast(3))
            }

            let lineCount = countPhysicalLines(content)
            let isEmptyTemplate = isEmptySpecTemplate(content: content)
            let byteSize = content.utf8.count
            let charCount = content.count
            let budgetStatus = evaluateBudgetStatus(
                byteSize: byteSize,
                charCount: charCount,
                limits: budgetLimits
            )
            let pathGlobs = MarkdownChecklistParser.extractFrontmatterPaths(markdown: content)
            let matched = pathGlobs.isEmpty
                ? []
                : normalizedModified.filter { modFile in
                    pathGlobs.contains { glob in matchesGlob(pattern: glob, path: modFile) }
                }

            let fullRelPath = ".trellis/spec/\(posixRel)"
            let refCount = max(refCounts[fullRelPath] ?? 0, refCounts[posixRel] ?? 0)

            documents.append(
                SpecDocument(
                    relativePath: fullRelPath,
                    absolutePath: absPath,
                    name: displayName,
                    category: category,
                    packageName: packageName,
                    layer: layer,
                    lineCount: lineCount,
                    byteSize: byteSize,
                    charCount: charCount,
                    budgetStatus: budgetStatus,
                    hardMaxBytes: budgetLimits.hardMaxBytes,
                    softMaxChars: budgetLimits.softMaxChars,
                    isEmptyTemplate: isEmptyTemplate,
                    pathGlobs: pathGlobs,
                    matchedModifiedFiles: matched,
                    referencedByTaskCount: refCount,
                    content: content
                )
            )
        }

        return documents.sorted { lhs, rhs in
            if lhs.category != rhs.category { return lhs.category < rhs.category }
            return lhs.relativePath < rhs.relativePath
        }
    }

    // MARK: - Lightweight Git Status & Worktree Capture

    /// Captures branch, ahead/behind, worktree status, and dirty files for `projectPath`.
    /// Uses deadlock-free `SubprocessRunner` and `-c core.quotepath=false` so UTF-8/CJK paths stay unescaped.
    public static func captureGitStatus(
        projectPath: String,
        timeoutSeconds: Double = 3.0
    ) -> GitStatusSnapshot {
        let normalized = ConfigStore.normalizePath(projectPath)

        guard let porcelain = runGit(
            args: ["-c", "core.quotepath=false", "status", "--porcelain=v1", "--branch"],
            cwd: normalized,
            timeoutSeconds: timeoutSeconds
        ) else {
            return GitStatusSnapshot(projectPath: normalized, capturedAt: Date())
        }

        var branch: String?
        var upstream: String?
        var ahead = 0
        var behind = 0
        var isDetachedHead = false
        var changes: [GitFileChange] = []

        for line in porcelain.components(separatedBy: .newlines) where !line.isEmpty {
            if line.hasPrefix("## ") {
                let parsed = parsePorcelainBranchHeader(String(line.dropFirst(3)))
                branch = parsed.branch
                upstream = parsed.upstream
                ahead = parsed.ahead
                behind = parsed.behind
                isDetachedHead = parsed.isDetached
                continue
            }

            if let change = parsePorcelainChangeLine(line) {
                changes.append(change)
            }
        }

        if branch == nil {
            if let revBranch = runGit(
                args: ["rev-parse", "--abbrev-ref", "HEAD"],
                cwd: normalized,
                timeoutSeconds: timeoutSeconds
            )?.trimmingCharacters(in: .whitespacesAndNewlines), !revBranch.isEmpty {
                if revBranch == "HEAD" {
                    isDetachedHead = true
                } else {
                    branch = revBranch
                }
            }
        }

        if let diffNames = runGit(
            args: ["-c", "core.quotepath=false", "diff", "--name-only"],
            cwd: normalized,
            timeoutSeconds: timeoutSeconds
        ) {
            var known = Set(changes.map(\.path))
            for rawPath in diffNames.components(separatedBy: .newlines) {
                let p = normalizeRelPath(rawPath.trimmingCharacters(in: .whitespacesAndNewlines))
                guard !p.isEmpty, known.insert(p).inserted else { continue }
                changes.append(GitFileChange(path: p, kind: .modified, isStaged: false, isUnstaged: true))
            }
        }

        let (isWorktree, worktreePath) = detectWorktree(projectPath: normalized, timeoutSeconds: timeoutSeconds)

        return GitStatusSnapshot(
            projectPath: normalized,
            branch: branch,
            upstream: upstream,
            ahead: ahead,
            behind: behind,
            isDetachedHead: isDetachedHead,
            isWorktree: isWorktree,
            worktreePath: worktreePath,
            changes: changes,
            capturedAt: Date()
        )
    }

    /// Runs full git + spec governance analysis, identifying modified files with zero matching spec coverage.
    /// When `gitPath` points to an existing task worktree directory, git status is captured from `gitPath`
    /// while `.trellis/spec/` rules continue to load from `projectPath`.
    public static func analyzeGovernance(
        projectPath: String,
        gitPath: String? = nil,
        referencedSpecPaths: [String] = [],
        timeoutSeconds: Double = 3.0
    ) -> SpecGovernanceReport {
        let normalizedProject = ConfigStore.normalizePath(projectPath)
        let resolvedGit = ConfigStore.resolvePath(gitPath, relativeTo: normalizedProject)
        let explicitGitRequested = resolvedGit != nil && resolvedGit != normalizedProject
        let effectiveGitPath = resolvedGit ?? normalizedProject

        let gitStatus: GitStatusSnapshot
        if explicitGitRequested {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: effectiveGitPath, isDirectory: &isDir), isDir.boolValue {
                gitStatus = captureGitStatus(projectPath: effectiveGitPath, timeoutSeconds: timeoutSeconds)
            } else {
                gitStatus = GitStatusSnapshot(projectPath: effectiveGitPath, isWorktree: false, capturedAt: Date())
            }
        } else {
            gitStatus = captureGitStatus(projectPath: normalizedProject, timeoutSeconds: timeoutSeconds)
        }

        let modifiedFiles = gitStatus.isValidRepository ? gitStatus.modifiedPaths : []
        let specs = scanSpecs(
            projectPath: projectPath,
            modifiedFiles: modifiedFiles,
            referencedSpecPaths: referencedSpecPaths
        )

        var covered = Set<String>()
        for spec in specs {
            for path in spec.matchedModifiedFiles {
                covered.insert(path)
            }
        }

        let uncovered = modifiedFiles.filter { path in
            let norm = normalizeRelPath(path)
            if norm.hasPrefix(".trellis/") { return false }
            return !covered.contains(norm)
        }

        return SpecGovernanceReport(
            specs: specs,
            gitStatus: gitStatus,
            uncoveredModifiedFiles: uncovered
        )
    }

    /// Counts commits on `branch` beyond `baseBranch`, taking the minimum across `origin/<baseBranch>`
    /// and `<baseBranch>` (whichever refs exist) so stale local or remote tracking bases never inflate
    /// the count and already-pushed feature branches still report their commits accurately.
    public static func countCommitsAhead(
        projectPath: String,
        baseBranch: String,
        branch: String,
        timeoutSeconds: Double = 1.5
    ) -> Int? {
        let trimmedBase = baseBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBranch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSafeGitRef(trimmedBase),
              isSafeGitRef(trimmedBranch),
              trimmedBase != trimmedBranch
        else { return nil }

        let normalized = ConfigStore.normalizePath(projectPath)
        let baseCandidates: [String]
        if trimmedBase.hasPrefix("origin/") || trimmedBase.hasPrefix("refs/") {
            baseCandidates = [trimmedBase]
        } else {
            baseCandidates = ["origin/\(trimmedBase)", trimmedBase]
        }

        var bestCount: Int?
        for baseRef in baseCandidates {
            if let count = revListCount(
                from: baseRef,
                to: trimmedBranch,
                in: normalized,
                timeoutSeconds: timeoutSeconds
            ) {
                bestCount = bestCount.map { min($0, count) } ?? count
            }
        }
        return bestCount
    }

    /// Counts commits on `branch` reachable after `startCommit` (`git rev-list --count <startCommit>..<branch>`).
    public static func countCommitsSince(
        projectPath: String,
        startCommit: String,
        branch: String,
        timeoutSeconds: Double = 1.5
    ) -> Int? {
        let trimmedStart = startCommit.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBranch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSafeGitRef(trimmedStart), isSafeGitRef(trimmedBranch) else {
            return nil
        }
        let normalized = ConfigStore.normalizePath(projectPath)
        return revListCount(
            from: trimmedStart,
            to: trimmedBranch,
            in: normalized,
            timeoutSeconds: timeoutSeconds
        )
    }

    private static func revListCount(
        from startRef: String,
        to endRef: String,
        in normalizedProjectPath: String,
        timeoutSeconds: Double
    ) -> Int? {
        guard let out = runGit(
            args: ["rev-list", "--count", "\(startRef)..\(endRef)"],
            cwd: normalizedProjectPath,
            timeoutSeconds: timeoutSeconds
        ) else {
            return nil
        }
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let count = Int(trimmed), count >= 0 else {
            return nil
        }
        return count
    }

    public static func isSafeGitRef(_ ref: String) -> Bool {
        guard !ref.isEmpty,
              !ref.hasPrefix("-"),
              !ref.hasPrefix("/"),
              !ref.hasPrefix("."),
              !ref.hasSuffix("/"),
              !ref.hasSuffix("."),
              !ref.hasSuffix(".lock"),
              !ref.contains(".."),
              !ref.contains("@{"),
              !ref.contains("//")
        else { return false }

        let forbidden: Set<Character> = [" ", "\t", "\n", "\r", "\\", "~", "^", ":", "?", "*", "["]
        return !ref.contains { ch in
            forbidden.contains(ch) || ch.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
        }
    }

    /// Counts real physical lines (matching `wc -l` and Python `len(text.splitlines())`):
    /// empty content returns `0`; a single trailing newline does not add an extra line.
    public static func countPhysicalLines(_ content: String) -> Int {
        guard !content.isEmpty else { return 0 }
        let normalized = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var parts = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        if parts.last?.isEmpty == true {
            parts.removeLast()
        }
        return parts.count
    }

    // MARK: - Private Helpers

    private static func isEmptySpecTemplate(content: String) -> Bool {
        let lines = content.components(separatedBy: .newlines)
        var inHtmlComment = false
        var inFrontmatter = false
        var sawPlaceholder = false
        var substantiveLines = 0

        for (idx, rawLine) in lines.enumerated() {
            let t = rawLine.trimmingCharacters(in: .whitespaces)
            if idx == 0 && t == "---" {
                inFrontmatter = true
                continue
            }
            if inFrontmatter {
                if t == "---" || t == "..." { inFrontmatter = false }
                continue
            }

            let cleaned = stripHTMLComments(from: rawLine, inComment: &inHtmlComment).trimmingCharacters(in: .whitespaces)
            if cleaned.isEmpty { continue }

            let lower = cleaned.lowercased()
            if lower.contains("(to be filled")
                || lower.contains("to be filled by the team")
                || lower.contains("| to fill |")
                || lower.hasSuffix("| to fill")
            {
                sawPlaceholder = true
                continue
            }

            if cleaned.hasPrefix("#") || cleaned == "---" || cleaned.hasPrefix(">") {
                continue
            }

            substantiveLines += 1
        }

        return (sawPlaceholder && substantiveLines < 12) || substantiveLines < 5
    }

    private static func stripHTMLComments(from line: String, inComment: inout Bool) -> String {
        var output = ""
        var remaining = line[...]
        while !remaining.isEmpty {
            if inComment {
                if let endRange = remaining.range(of: "-->") {
                    inComment = false
                    remaining = remaining[endRange.upperBound...]
                } else {
                    break
                }
            } else if let startRange = remaining.range(of: "<!--") {
                output.append(contentsOf: remaining[..<startRange.lowerBound])
                inComment = true
                remaining = remaining[startRange.upperBound...]
            } else {
                output.append(contentsOf: remaining)
                break
            }
        }
        return output
    }

    private static func globToRegex(_ pattern: String) -> String {
        "^\(globSegmentToRegex(Array(pattern)))$"
    }

    private static func globSegmentToRegex(_ chars: [Character]) -> String {
        var regex = ""
        var i = 0

        while i < chars.count {
            let c = chars[i]
            if c == "*" {
                if i + 1 < chars.count && chars[i + 1] == "*" {
                    if i + 2 < chars.count && chars[i + 2] == "/" {
                        regex += "(?:.*/)?"
                        i += 3
                    } else {
                        regex += ".*"
                        i += 2
                    }
                } else {
                    regex += "[^/]*"
                    i += 1
                }
            } else if c == "?" {
                regex += "[^/]"
                i += 1
            } else if c == "{" {
                if let closeIdx = findMatchingBrace(in: chars, from: i) {
                    let inner = Array(chars[(i + 1)..<closeIdx])
                    let alternatives = splitTopLevelBraceAlternatives(inner)
                    let rendered = alternatives.map { globSegmentToRegex($0) }.joined(separator: "|")
                    regex += "(?:\(rendered))"
                    i = closeIdx + 1
                } else {
                    regex += "\\{"
                    i += 1
                }
            } else if ".+^$()|[]\\}".contains(c) {
                regex += "\\\(c)"
                i += 1
            } else {
                regex.append(c)
                i += 1
            }
        }

        return regex
    }

    private static func findMatchingBrace(in chars: [Character], from openIndex: Int) -> Int? {
        var depth = 0
        for idx in openIndex..<chars.count {
            if chars[idx] == "{" { depth += 1 }
            else if chars[idx] == "}" {
                depth -= 1
                if depth == 0 { return idx }
            }
        }
        return nil
    }

    private static func splitTopLevelBraceAlternatives(_ chars: [Character]) -> [[Character]] {
        var result: [[Character]] = []
        var current: [Character] = []
        var depth = 0
        for ch in chars {
            if ch == "{" {
                depth += 1
                current.append(ch)
            } else if ch == "}" {
                depth = max(0, depth - 1)
                current.append(ch)
            } else if ch == "," && depth == 0 {
                result.append(current)
                current = []
            } else {
                current.append(ch)
            }
        }
        result.append(current)
        return result
    }

    private static func normalizeRelPath(_ path: String) -> String {
        var norm = path.replacingOccurrences(of: "\\", with: "/")
        while norm.hasPrefix("./") {
            norm = String(norm.dropFirst(2))
        }
        return norm
    }

    private static func parsePorcelainBranchHeader(_ header: String) -> (
        branch: String?,
        upstream: String?,
        ahead: Int,
        behind: Int,
        isDetached: Bool
    ) {
        if header.hasPrefix("HEAD (no branch)") || header.hasPrefix("HEAD (detached") {
            return (nil, nil, 0, 0, true)
        }
        if header.hasPrefix("No commits yet on ") {
            let name = String(header.dropFirst("No commits yet on ".count)).trimmingCharacters(in: .whitespaces)
            return (name.isEmpty ? nil : name, nil, 0, 0, false)
        }

        var ahead = 0
        var behind = 0
        var core = header

        if let bracketOpen = header.lastIndex(of: "["), let bracketClose = header.lastIndex(of: "]"),
           bracketOpen < bracketClose
        {
            let inside = String(header[header.index(after: bracketOpen)..<bracketClose])
            core = String(header[..<bracketOpen]).trimmingCharacters(in: .whitespaces)
            for part in inside.split(separator: ",") {
                let item = part.trimmingCharacters(in: .whitespaces)
                if item.hasPrefix("ahead "), let n = Int(item.dropFirst(6)) {
                    ahead = n
                } else if item.hasPrefix("behind "), let n = Int(item.dropFirst(7)) {
                    behind = n
                }
            }
        }

        if let dots = core.range(of: "...") {
            let branch = String(core[..<dots.lowerBound]).trimmingCharacters(in: .whitespaces)
            let upstream = String(core[dots.upperBound...]).trimmingCharacters(in: .whitespaces)
            return (branch.isEmpty ? nil : branch, upstream.isEmpty ? nil : upstream, ahead, behind, false)
        }

        let trimmed = core.trimmingCharacters(in: .whitespaces)
        return (trimmed.isEmpty ? nil : trimmed, nil, ahead, behind, false)
    }

    private static func parsePorcelainChangeLine(_ line: String) -> GitFileChange? {
        guard line.count >= 4 else { return nil }
        let idx0 = line.startIndex
        let idx1 = line.index(after: idx0)
        let idx2 = line.index(after: idx1)
        let idx3 = line.index(after: idx2)

        let x = line[idx0]
        let y = line[idx1]
        let rawPath = unquoteGitPath(String(line[idx3...]).trimmingCharacters(in: .whitespaces))
        guard !rawPath.isEmpty else { return nil }

        if x == "?" && y == "?" {
            return GitFileChange(path: normalizeRelPath(rawPath), kind: .untracked, isStaged: false, isUnstaged: true)
        }
        if x == "!" && y == "!" {
            return nil
        }

        var finalPath = rawPath
        var originalPath: String?
        if let arrow = rawPath.range(of: " -> ") {
            originalPath = normalizeRelPath(unquoteGitPath(String(rawPath[..<arrow.lowerBound])))
            finalPath = normalizeRelPath(unquoteGitPath(String(rawPath[arrow.upperBound...])))
        } else {
            finalPath = normalizeRelPath(rawPath)
        }

        let isStaged = x != " " && x != "?"
        let isUnstaged = y != " " && y != "?"
        let kind: GitChangeKind
        if x == "U" || y == "U" || (x == "A" && y == "A") || (x == "D" && y == "D") {
            kind = .conflicted
        } else if x == "R" || y == "R" || originalPath != nil {
            kind = .renamed
        } else if x == "D" || y == "D" {
            kind = .deleted
        } else if x == "A" || y == "A" {
            kind = .added
        } else {
            kind = .modified
        }

        return GitFileChange(
            path: finalPath,
            originalPath: originalPath,
            kind: kind,
            isStaged: isStaged,
            isUnstaged: isUnstaged
        )
    }

    private static func unquoteGitPath(_ path: String) -> String {
        guard path.count >= 2, path.hasPrefix("\""), path.hasSuffix("\"") else { return path }
        return String(path.dropFirst().dropLast())
    }

    private static func detectWorktree(projectPath: String, timeoutSeconds: Double) -> (Bool, String?) {
        let dotGit = (projectPath as NSString).appendingPathComponent(".git")
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDir) {
            if !isDir.boolValue {
                return WorktreeResolver.resolveMainWorktreeRoot(for: projectPath) != nil
                    ? (true, projectPath)
                    : (false, nil)
            }
            return (false, nil)
        }

        guard let out = runGit(
            args: ["rev-parse", "--git-dir", "--git-common-dir"],
            cwd: projectPath,
            timeoutSeconds: timeoutSeconds
        ) else {
            return (false, nil)
        }
        let lines = out.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard lines.count >= 2 else { return (false, nil) }
        let gitDir = ConfigStore.normalizePath(
            URL(fileURLWithPath: lines[0], relativeTo: URL(fileURLWithPath: projectPath)).standardizedFileURL.path
        )
        let commonDir = ConfigStore.normalizePath(
            URL(fileURLWithPath: lines[1], relativeTo: URL(fileURLWithPath: projectPath)).standardizedFileURL.path
        )
        if gitDir != commonDir {
            if gitDir.contains("/.git/modules/") || WorktreeResolver.resolveMainWorktreeRoot(for: projectPath) == nil {
                return (false, nil)
            }
            return (true, projectPath)
        }
        return (false, nil)
    }

    private static func runGit(args: [String], cwd: String, timeoutSeconds: Double) -> String? {
        var env = ProcessInfo.processInfo.environment
        env["LC_ALL"] = "C"
        let result = SubprocessRunner.run(
            executable: "/usr/bin/git",
            arguments: args,
            currentDirectory: cwd,
            environment: env,
            timeoutSeconds: timeoutSeconds
        )
        return result.succeeded ? result.stdout : nil
    }
}
