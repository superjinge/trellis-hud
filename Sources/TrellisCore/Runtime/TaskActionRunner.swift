import Foundation
import os

/// Runs Trellis task lifecycle scripts (`validate`, `start`, `archive`) and channel commands asynchronously
/// without blocking the main thread, handling macOS `.app` minimal `PATH`, cached Python probing, ANSI stripping,
/// concurrent pipe draining (`SubprocessRunner`), and backward-compatible archive flags.
public struct TaskActionRunner: Sendable {
    public static let archiveFlagProfiles: [[String]] = [
        ["--no-commit", "--skip-branch-validation"],
        ["--no-commit"],
    ]

    private struct CachedPython: Sendable {
        let path: String
        let expiresAt: Date
    }

    private static let pythonCacheTTLSeconds: TimeInterval = 600
    private static let cachedPythonLock = OSAllocatedUnfairLock<CachedPython?>(initialState: nil)

    public init() {}

    // MARK: - Pure Validation & Formatting Helpers

    public static func validateActiveTaskName(_ taskDir: String) throws {
        let trimmed = taskDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty
            || trimmed != taskDir
            || trimmed == "."
            || trimmed == ".."
            || trimmed.contains("/")
            || trimmed.contains("\\")
            || trimmed.hasPrefix("archive") {
            throw NSError(domain: "TaskActionRunner", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Invalid active task directory name: \(taskDir)",
            ])
        }
    }

    public static func stripANSI(_ input: String) -> String {
        var result = ""
        result.reserveCapacity(input.count)
        let scalars = Array(input.unicodeScalars)
        var i = 0
        while i < scalars.count {
            if scalars[i].value == 0x1B, i + 1 < scalars.count, scalars[i + 1] == "[" {
                i += 2
                while i < scalars.count {
                    let v = scalars[i].value
                    i += 1
                    if v >= 0x40 && v <= 0x7E {
                        break
                    }
                }
                continue
            }
            result.unicodeScalars.append(scalars[i])
            i += 1
        }
        return result
    }

    public static func ensurePathEntries(
        currentPath: String?,
        required: [String] = ["/opt/homebrew/bin", "/usr/local/bin"]
    ) -> String {
        var entries = (currentPath ?? "")
            .split(separator: ":")
            .map(String.init)
            .filter { !$0.isEmpty }
        for dir in required where !entries.contains(dir) {
            entries.append(dir)
        }
        return entries.joined(separator: ":")
    }

    public static func augmentedEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        prependingDir: String? = nil
    ) -> [String: String] {
        var env = base
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var current = env["PATH"] ?? ""
        if let prependingDir, !prependingDir.isEmpty {
            let existing = current.split(separator: ":").map(String.init)
            if !existing.contains(prependingDir) {
                current = current.isEmpty ? prependingDir : "\(prependingDir):\(current)"
            }
        }
        env["PATH"] = ensurePathEntries(
            currentPath: current,
            required: ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin"]
        )
        return env
    }

    public static func isUnrecognizedArgumentsError(_ output: String) -> Bool {
        output.lowercased().contains("unrecognized arguments")
    }

    /// Resolves and caches a verified Python 3 executable with a bounded TTL.
    /// Failed probes are not cached so recovery happens immediately on the next call.
    public static func resolvePythonCommand() -> String {
        let now = Date()
        if let cached = cachedPythonLock.withLock({ $0 }), cached.expiresAt > now {
            return cached.path
        }
        let env = augmentedEnvironment()
        let candidates = [
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/usr/bin/python3",
        ]
        for path in candidates {
            if SubprocessRunner.probeExecutable(path, arguments: ["--version"], environment: env, timeoutSeconds: 3.0) {
                let entry = CachedPython(path: path, expiresAt: now.addingTimeInterval(pythonCacheTTLSeconds))
                cachedPythonLock.withLock { $0 = entry }
                return path
            }
        }
        cachedPythonLock.withLock { $0 = nil }
        return "/usr/bin/python3"
    }

    public static func resolveTrellisCLI() -> String? {
        TrellisCLIResolver.resolveExecutable()
    }

    /// Resolves the installed global `trellis` CLI version cleanly by running `trellis --version` in `/tmp`
    /// so outdated project banners never pollute the output. Cached via `TrellisCLIResolver` unless `forceRefresh` is true.
    public static func resolveInstalledTrellisVersion(forceRefresh: Bool = false) -> String? {
        TrellisCLIResolver.resolveInstalledVersion(forceRefresh: forceRefresh)
    }

    // MARK: - Task Actions

    public func validateTask(projectPath: String, taskDir: String) async -> ActionResult {
        await runTaskScript(
            action: .validate,
            projectPath: projectPath,
            taskDir: taskDir,
            arguments: ["validate", taskDir]
        )
    }

    public func startTask(
        projectPath: String,
        taskDir: String,
        allowEmptyContext: Bool = false
    ) async -> ActionResult {
        var args = ["start", taskDir]
        if allowEmptyContext {
            args.append("--allow-empty-context")
        }
        return await runTaskScript(
            action: .start,
            projectPath: projectPath,
            taskDir: taskDir,
            arguments: args
        )
    }

    /// Archives an active task using `--no-commit --skip-branch-validation`, falling back cleanly on older `task.py`.
    public func archiveTask(projectPath: String, taskDir: String) async -> ActionResult {
        let start = Date()
        do {
            try Self.validateActiveTaskName(taskDir)
            let scriptPath = try locateTaskScript(projectPath: projectPath, taskDir: taskDir)
            let python = Self.resolvePythonCommand()
            let env = Self.augmentedEnvironment()

            return await Self.runArchiveWithFallback { flags in
                await Self.runProcess(
                    action: .archive,
                    executable: python,
                    arguments: [scriptPath, "archive", taskDir] + flags,
                    cwd: projectPath,
                    environment: env,
                    timeoutSeconds: 30.0
                )
            }
        } catch {
            return ActionResult(
                success: false,
                action: .archive,
                exitCode: 1,
                stderr: error.localizedDescription,
                message: error.localizedDescription,
                durationMs: Int(Date().timeIntervalSince(start) * 1000)
            )
        }
    }

    /// Pure fallback orchestrator (async, unit-testable).
    /// Never drops `--no-commit` so HUD archive actions cannot silently create commits.
    public static func runArchiveWithFallback(
        _ runner: @Sendable ([String]) async -> ActionResult
    ) async -> ActionResult {
        var lastResult = ActionResult(success: false, action: .archive, exitCode: 1, message: "Archive failed")
        for (idx, flags) in archiveFlagProfiles.enumerated() {
            let result = await runner(flags)
            if result.success {
                return result
            }
            lastResult = result
            let hasNext = idx + 1 < archiveFlagProfiles.count
            let combined = "\(result.stdout)\n\(result.stderr)\n\(result.message)"
            if isUnrecognizedArgumentsError(combined) {
                if hasNext {
                    continue
                }
                return ActionResult(
                    success: false,
                    action: .archive,
                    exitCode: result.exitCode,
                    stdout: result.stdout,
                    stderr: result.stderr,
                    message: "This workspace's task.py does not support --no-commit; run Trellis Update before archiving from the HUD.",
                    durationMs: result.durationMs
                )
            }
            return result
        }
        return lastResult
    }

    // MARK: - Spec Health & Safe Trellis Upgrade Actions

    /// Runs `python3 .trellis/scripts/task.py spec-check [--drift]` for the given project,
    /// falling back automatically to `spec-check` if an older `task.py` rejects `--drift`.
    public func runSpecCheck(projectPath: String, checkDrift: Bool = true) async -> ActionResult {
        let start = Date()
        let normalized = ConfigStore.normalizePath(projectPath)
        guard let scriptPath = projectTaskScriptPath(normalizedProjectPath: normalized) else {
            return missingTaskScriptResult(action: .specCheck, start: start)
        }
        let python = Self.resolvePythonCommand()
        let env = Self.augmentedEnvironment()

        var result = await Self.runProcess(
            action: .specCheck,
            executable: python,
            arguments: checkDrift ? [scriptPath, "spec-check", "--drift"] : [scriptPath, "spec-check"],
            cwd: normalized,
            environment: env,
            timeoutSeconds: 15.0
        )
        if checkDrift && !result.success {
            let combined = "\(result.stdout)\n\(result.stderr)\n\(result.message)"
            let lower = combined.lowercased()
            let driftUnsupported = Self.isUnrecognizedArgumentsError(combined)
                || (lower.contains("--drift") && (lower.contains("unrecognized") || lower.contains("unknown")))
            if driftUnsupported {
                result = await Self.runProcess(
                    action: .specCheck,
                    executable: python,
                    arguments: [scriptPath, "spec-check"],
                    cwd: normalized,
                    environment: env,
                    timeoutSeconds: 15.0
                )
            }
        }
        return mapUnsupportedSubcommand(
            result,
            action: .specCheck,
            subcommand: "spec-check",
            upgradeMessage: "This workspace's task.py predates spec-check — run Trellis Update first."
        )
    }

    /// Runs `python3 .trellis/scripts/task.py workflow-check` for the given project.
    public func runWorkflowCheck(projectPath: String) async -> ActionResult {
        let start = Date()
        let normalized = ConfigStore.normalizePath(projectPath)
        guard let scriptPath = projectTaskScriptPath(normalizedProjectPath: normalized) else {
            return missingTaskScriptResult(action: .workflowCheck, start: start)
        }
        let result = await Self.runProcess(
            action: .workflowCheck,
            executable: Self.resolvePythonCommand(),
            arguments: [scriptPath, "workflow-check"],
            cwd: normalized,
            environment: Self.augmentedEnvironment(),
            timeoutSeconds: 15.0
        )
        return mapUnsupportedSubcommand(
            result,
            action: .workflowCheck,
            subcommand: "workflow-check",
            upgradeMessage: "This workspace's task.py predates workflow-check — run Trellis Update first."
        )
    }

    private func projectTaskScriptPath(normalizedProjectPath: String) -> String? {
        let scriptPath = URL(fileURLWithPath: normalizedProjectPath)
            .appendingPathComponent(".trellis/scripts/task.py").path
        return FileManager.default.fileExists(atPath: scriptPath) ? scriptPath : nil
    }

    private func missingTaskScriptResult(action: ActionKind, start: Date) -> ActionResult {
        ActionResult(
            success: false,
            action: action,
            exitCode: 1,
            message: "Missing .trellis/scripts/task.py in project",
            durationMs: Int(Date().timeIntervalSince(start) * 1000)
        )
    }

    private func mapUnsupportedSubcommand(
        _ result: ActionResult,
        action: ActionKind,
        subcommand: String,
        upgradeMessage: String
    ) -> ActionResult {
        guard !result.success else { return result }
        let combined = "\(result.stdout)\n\(result.stderr)\n\(result.message)".lowercased()
        if combined.contains("invalid choice: '\(subcommand)'") || combined.contains("unrecognized arguments") {
            return ActionResult(
                success: false,
                action: action,
                exitCode: result.exitCode,
                stdout: result.stdout,
                stderr: result.stderr,
                message: upgradeMessage,
                durationMs: result.durationMs
            )
        }
        return result
    }

    /// Runs read-only `trellis update --dry-run --migrate --diff` to preview template changes and unified diffs.
    /// Automatically falls back without `--diff` if an older global CLI does not recognize the flag.
    public func previewTrellisUpdate(projectPath: String, includeDiff: Bool = true) async -> ActionResult {
        guard let trellis = Self.resolveTrellisCLI() else {
            return ActionResult(
                success: false,
                action: .trellisUpdateDryRun,
                exitCode: 127,
                message: "trellis CLI not found in PATH"
            )
        }
        let binDir = URL(fileURLWithPath: trellis).deletingLastPathComponent().path
        var env = Self.augmentedEnvironment(prependingDir: binDir)
        env["NO_COLOR"] = "1"
        let normalized = ConfigStore.normalizePath(projectPath)
        var args = ["update", "--dry-run", "--migrate"]
        if includeDiff {
            args.append("--diff")
        }
        let result = await Self.runProcess(
            action: .trellisUpdateDryRun,
            executable: trellis,
            arguments: args,
            cwd: normalized,
            environment: env,
            timeoutSeconds: 30.0
        )
        if includeDiff && !result.success {
            let combined = "\(result.stdout)\n\(result.stderr)\n\(result.message)".lowercased()
            if combined.contains("unknown option") && combined.contains("--diff") {
                return await Self.runProcess(
                    action: .trellisUpdateDryRun,
                    executable: trellis,
                    arguments: ["update", "--dry-run", "--migrate"],
                    cwd: normalized,
                    environment: env,
                    timeoutSeconds: 30.0
                )
            }
        }
        return result
    }

    /// Runs non-destructive `trellis update --skip-all --migrate` (auto-updates unmodified templates,
    /// applies safe migrations, rotates old backups, and preserves all user-modified files).
    public func runSafeTrellisUpdate(projectPath: String) async -> ActionResult {
        guard let trellis = Self.resolveTrellisCLI() else {
            return ActionResult(
                success: false,
                action: .trellisUpdateSafe,
                exitCode: 127,
                message: "trellis CLI not found in PATH"
            )
        }
        let binDir = URL(fileURLWithPath: trellis).deletingLastPathComponent().path
        var env = Self.augmentedEnvironment(prependingDir: binDir)
        env["NO_COLOR"] = "1"
        let normalized = ConfigStore.normalizePath(projectPath)
        return await Self.runProcess(
            action: .trellisUpdateSafe,
            executable: trellis,
            arguments: ["update", "--skip-all", "--migrate"],
            cwd: normalized,
            environment: env,
            timeoutSeconds: 60.0
        )
    }

    /// Runs non-destructive `trellis update --create-new --migrate` (auto-updates unmodified templates
    /// and writes `<path>.new` beside user-modified files so AI or the user can merge cleanly).
    public func runCreateNewTrellisUpdate(projectPath: String) async -> ActionResult {
        guard let trellis = Self.resolveTrellisCLI() else {
            return ActionResult(
                success: false,
                action: .trellisUpdateCreateNew,
                exitCode: 127,
                message: "trellis CLI not found in PATH"
            )
        }
        let binDir = URL(fileURLWithPath: trellis).deletingLastPathComponent().path
        var env = Self.augmentedEnvironment(prependingDir: binDir)
        env["NO_COLOR"] = "1"
        let normalized = ConfigStore.normalizePath(projectPath)
        return await Self.runProcess(
            action: .trellisUpdateCreateNew,
            executable: trellis,
            arguments: ["update", "--create-new", "--migrate"],
            cwd: normalized,
            environment: env,
            timeoutSeconds: 60.0
        )
    }

    /// Extracts only `.new` template copies actually written to disk (`✓ Created: <path>.new`)
    /// by `trellis update --create-new`.
    public static func extractCreatedNewFilePaths(from updateOutput: String) -> [String] {
        var seen = Set<String>()
        var paths: [String] = []
        for rawLine in updateOutput.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("✓ Created: ") else { continue }
            let raw = String(trimmed.dropFirst("✓ Created: ".count)).trimmingCharacters(in: .whitespaces)
            guard raw.hasSuffix(".new") else { continue }
            let path = String(raw.dropLast(4)).trimmingCharacters(in: .whitespaces)
            if !path.isEmpty, seen.insert(path).inserted {
                paths.append(path)
            }
        }
        return paths
    }

    /// Extracts user-modified template paths listed under the `Modified by you` preview section,
    /// ignoring skipped deletion / legacy skill lines (`? ... (modified, skipped)` etc.).
    public static func extractModifiedPreviewPaths(from updateOutput: String) -> [String] {
        var seen = Set<String>()
        var paths: [String] = []
        var inModifiedSection = false
        for rawLine in updateOutput.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                inModifiedSection = false
                continue
            }
            if trimmed.hasPrefix("Modified by you") {
                inModifiedSection = true
                continue
            }
            guard inModifiedSection else { continue }
            guard trimmed.hasPrefix("? ") else {
                inModifiedSection = false
                continue
            }
            let candidate = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            if candidate.isEmpty || candidate.contains(" (") || candidate.hasSuffix("/") {
                continue
            }
            if seen.insert(candidate).inserted {
                paths.append(candidate)
            }
        }
        return paths
    }

    /// Extracts user-modified preview paths (`? <path>` under `Modified by you`) and created `.new` files
    /// (`✓ Created: <path>.new`) from `trellis update` output.
    /// Callers acting on `.new` files written to disk should prefer `extractCreatedNewFilePaths(from:)`.
    public static func extractConflictPaths(from updateOutput: String) -> [String] {
        var seen = Set<String>()
        var paths: [String] = []
        for path in extractModifiedPreviewPaths(from: updateOutput) + extractCreatedNewFilePaths(from: updateOutput) {
            if seen.insert(path).inserted {
                paths.append(path)
            }
        }
        return paths
    }

    /// Builds a structured AI merge prompt for `.new` template copies generated by `trellis update --create-new`.
    public static func buildMergeNewFilesPrompt(projectName: String, conflictPaths: [String]) -> String {
        var lines: [String] = [
            "我刚在项目 \(projectName) 中执行了 `trellis update --create-new --migrate`，以下本地修改过的文件旁生成了 `.new` 新模板副本：",
        ]
        if conflictPaths.isEmpty {
            lines.append("- （请先扫描项目下所有由 Trellis 生成的 `*.new` 文件）")
        } else {
            for path in conflictPaths {
                lines.append("- `\(path)` ↔ `\(path).new`")
            }
        }
        lines.append("")
        lines.append("请帮我逐个对比原文件与 `.new` 的差异：")
        lines.append("1. 完整保留我原有的项目定制配置/规则（不要丢失本地修改）；")
        lines.append("2. 合入 `.new` 中新版本模板的新增字段、修复或说明；")
        lines.append("3. 合并确认无误后删除对应的 `*.new` 文件，并汇报每个文件合入了哪些变化。")
        return lines.joined(separator: "\n")
    }

    /// Builds a combined multi-workspace AI merge prompt with absolute paths for all projects
    /// that generated `.new` files during a batch `trellis update --create-new --migrate` run.
    public static func buildBatchMergeNewFilesPrompt(items: [BatchProjectUpdateItem]) -> String {
        let withConflicts = items.filter { !$0.conflictPaths.isEmpty }
        var lines: [String] = [
            "我刚通过 Trellis HUD 批量执行了 `trellis update --create-new --migrate`，以下工作区中存在本地修改过的模板文件，已在原文件旁生成对应的 `.new` 副本：",
        ]

        if withConflicts.isEmpty {
            lines.append("- （暂无需要人工/AI 合并的 `.new` 文件）")
        } else {
            for item in withConflicts {
                let normalizedRoot = ConfigStore.normalizePath(item.projectPath)
                lines.append("")
                lines.append("### \(item.projectName) (`\(normalizedRoot)`)")
                for rel in item.conflictPaths {
                    let absOrig = URL(fileURLWithPath: normalizedRoot).appendingPathComponent(rel).path
                    lines.append("- `\(absOrig)` ↔ `\(absOrig).new`")
                }
            }
        }

        lines.append("")
        lines.append("请逐个工作区、逐个文件对比原文件与 `.new` 的差异并替我决策合并：")
        lines.append("1. 保留每个工作区原有的本地定制配置/规则（不要覆盖丢失）；")
        lines.append("2. 合入 `.new` 模板中的新版本改进、新增字段与修复；")
        lines.append("3. 确认无误后删除对应的 `*.new` 文件，最后按工作区汇总每个文件的合并决策与改动。")
        return lines.joined(separator: "\n")
    }

    // MARK: - Channel Worker & Messaging Actions (Exact Trellis CLI Parity)

    public static func buildChannelInterruptArgs(
        channel: String,
        scope: ChannelScope,
        worker: String,
        asSender: String,
        textFilePath: String
    ) -> [String] {
        var args = ["channel", "interrupt", channel, "--as", asSender, "--to", worker]
        if scope == .global {
            args.append(contentsOf: ["--scope", "global"])
        }
        args.append(contentsOf: ["--text-file", textFilePath])
        return args
    }

    public static func buildChannelKillArgs(
        channel: String,
        scope: ChannelScope,
        worker: String,
        force: Bool
    ) -> [String] {
        var args = ["channel", "kill", channel, "--as", worker]
        if scope == .global {
            args.append(contentsOf: ["--scope", "global"])
        }
        if force {
            args.append("--force")
        }
        return args
    }

    public static func buildChannelSendArgs(
        channel: String,
        scope: ChannelScope,
        asSender: String,
        toWorkers: [String],
        textFilePath: String
    ) -> [String] {
        var args = ["channel", "send", channel, "--as", asSender]
        let recipients = toWorkers
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !recipients.isEmpty {
            args.append(contentsOf: ["--to", recipients.joined(separator: ",")])
        }
        if scope == .global {
            args.append(contentsOf: ["--scope", "global"])
        }
        args.append(contentsOf: ["--text-file", textFilePath])
        return args
    }

    public static func buildChannelPostArgs(
        channel: String,
        scope: ChannelScope,
        asSender: String,
        thread: String,
        action: String,
        status: String? = nil,
        summary: String? = nil,
        textFilePath: String? = nil
    ) -> [String] {
        var args = ["channel", "post", channel, action, "--as", asSender, "--thread", thread]
        if scope == .global {
            args.append(contentsOf: ["--scope", "global"])
        }
        if let status = status?.trimmingCharacters(in: .whitespacesAndNewlines), !status.isEmpty {
            args.append(contentsOf: ["--status", status])
        }
        if let summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            args.append(contentsOf: ["--summary", summary])
        }
        if let textFilePath, !textFilePath.isEmpty {
            args.append(contentsOf: ["--text-file", textFilePath])
        }
        return args
    }

    private static func writeSecureTempTextFile(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trellis-hud-msg-\(UUID().uuidString).txt")
        let data = Data(text.utf8)
        let ok = FileManager.default.createFile(
            atPath: url.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        )
        guard ok else {
            throw NSError(domain: "TaskActionRunner", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "Failed to write temporary message file",
            ])
        }
        return url
    }

    public func interruptWorker(
        projectPath: String,
        channel: String,
        scope: ChannelScope = .project,
        worker: String,
        asSender: String = "hud",
        message: String = "Pause current turn and await updated instructions."
    ) async -> ActionResult {
        guard let trellis = Self.resolveTrellisCLI() else {
            return ActionResult(success: false, action: .interruptWorker, exitCode: 127, message: "trellis CLI not found in PATH")
        }
        let body = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else {
            return ActionResult(success: false, action: .interruptWorker, exitCode: 2, message: "Interrupt message cannot be empty")
        }
        let tmpFile: URL
        do {
            tmpFile = try Self.writeSecureTempTextFile(body)
        } catch {
            return ActionResult(success: false, action: .interruptWorker, exitCode: 1, message: error.localizedDescription)
        }
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        let binDir = URL(fileURLWithPath: trellis).deletingLastPathComponent().path
        let args = Self.buildChannelInterruptArgs(
            channel: channel,
            scope: scope,
            worker: worker,
            asSender: asSender,
            textFilePath: tmpFile.path
        )
        return await Self.runProcess(
            action: .interruptWorker,
            executable: trellis,
            arguments: args,
            cwd: projectPath,
            environment: Self.augmentedEnvironment(prependingDir: binDir),
            timeoutSeconds: 15.0
        )
    }

    public func killWorker(
        projectPath: String,
        channel: String,
        scope: ChannelScope = .project,
        worker: String,
        force: Bool = false
    ) async -> ActionResult {
        guard let trellis = Self.resolveTrellisCLI() else {
            return ActionResult(success: false, action: .killWorker, exitCode: 127, message: "trellis CLI not found in PATH")
        }
        let binDir = URL(fileURLWithPath: trellis).deletingLastPathComponent().path
        let args = Self.buildChannelKillArgs(
            channel: channel,
            scope: scope,
            worker: worker,
            force: force
        )
        return await Self.runProcess(
            action: .killWorker,
            executable: trellis,
            arguments: args,
            cwd: projectPath,
            environment: Self.augmentedEnvironment(prependingDir: binDir),
            timeoutSeconds: 20.0
        )
    }

    public func sendChannelMessage(
        projectPath: String,
        channel: String,
        scope: ChannelScope = .project,
        asSender: String = "hud",
        toWorkers: [String] = [],
        text: String
    ) async -> ActionResult {
        guard let trellis = Self.resolveTrellisCLI() else {
            return ActionResult(success: false, action: .sendChannelMessage, exitCode: 127, message: "trellis CLI not found in PATH")
        }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else {
            return ActionResult(success: false, action: .sendChannelMessage, exitCode: 2, message: "Message cannot be empty")
        }
        let tmpFile: URL
        do {
            tmpFile = try Self.writeSecureTempTextFile(body)
        } catch {
            return ActionResult(success: false, action: .sendChannelMessage, exitCode: 1, message: error.localizedDescription)
        }
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        let binDir = URL(fileURLWithPath: trellis).deletingLastPathComponent().path
        let args = Self.buildChannelSendArgs(
            channel: channel,
            scope: scope,
            asSender: asSender,
            toWorkers: toWorkers,
            textFilePath: tmpFile.path
        )
        return await Self.runProcess(
            action: .sendChannelMessage,
            executable: trellis,
            arguments: args,
            cwd: projectPath,
            environment: Self.augmentedEnvironment(prependingDir: binDir),
            timeoutSeconds: 15.0
        )
    }

    public func postForumThread(
        projectPath: String,
        channel: String,
        scope: ChannelScope = .project,
        asSender: String = "hud",
        thread: String,
        action: String,
        status: String? = nil,
        summary: String? = nil,
        text: String? = nil
    ) async -> ActionResult {
        guard let trellis = Self.resolveTrellisCLI() else {
            return ActionResult(success: false, action: .postChannelThread, exitCode: 127, message: "trellis CLI not found in PATH")
        }
        var tmpFile: URL?
        defer {
            if let tmpFile {
                try? FileManager.default.removeItem(at: tmpFile)
            }
        }
        if let rawText = text?.trimmingCharacters(in: .whitespacesAndNewlines), !rawText.isEmpty {
            do {
                tmpFile = try Self.writeSecureTempTextFile(rawText)
            } catch {
                return ActionResult(success: false, action: .postChannelThread, exitCode: 1, message: error.localizedDescription)
            }
        }
        let binDir = URL(fileURLWithPath: trellis).deletingLastPathComponent().path
        let args = Self.buildChannelPostArgs(
            channel: channel,
            scope: scope,
            asSender: asSender,
            thread: thread,
            action: action,
            status: status,
            summary: summary,
            textFilePath: tmpFile?.path
        )
        return await Self.runProcess(
            action: .postChannelThread,
            executable: trellis,
            arguments: args,
            cwd: projectPath,
            environment: Self.augmentedEnvironment(prependingDir: binDir),
            timeoutSeconds: 15.0
        )
    }

    // MARK: - Subprocess Execution

    private func runTaskScript(
        action: ActionKind,
        projectPath: String,
        taskDir: String,
        arguments: [String]
    ) async -> ActionResult {
        do {
            try Self.validateActiveTaskName(taskDir)
            let scriptPath = try locateTaskScript(projectPath: projectPath, taskDir: taskDir)
            return await Self.runProcess(
                action: action,
                executable: Self.resolvePythonCommand(),
                arguments: [scriptPath] + arguments,
                cwd: projectPath,
                environment: Self.augmentedEnvironment(),
                timeoutSeconds: 30.0
            )
        } catch {
            return ActionResult(
                success: false,
                action: action,
                exitCode: 1,
                stderr: error.localizedDescription,
                message: error.localizedDescription
            )
        }
    }

    private func locateTaskScript(projectPath: String, taskDir: String) throws -> String {
        let fm = FileManager.default
        let projectURL = URL(fileURLWithPath: ConfigStore.expandHome(projectPath), isDirectory: true)
        let taskURL = projectURL.appendingPathComponent(".trellis/tasks/\(taskDir)", isDirectory: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: taskURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw NSError(domain: "TaskActionRunner", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Task directory not found: \(taskDir)",
            ])
        }
        let taskJSON = taskURL.appendingPathComponent("task.json")
        guard fm.fileExists(atPath: taskJSON.path) else {
            throw NSError(domain: "TaskActionRunner", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Task missing task.json: \(taskDir)",
            ])
        }
        let scriptURL = projectURL.appendingPathComponent(".trellis/scripts/task.py")
        guard fm.fileExists(atPath: scriptURL.path) else {
            throw NSError(domain: "TaskActionRunner", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Missing Trellis script: \(scriptURL.path)",
            ])
        }
        return scriptURL.path
    }

    private static func runProcess(
        action: ActionKind,
        executable: String,
        arguments: [String],
        cwd: String,
        environment: [String: String],
        timeoutSeconds: Double
    ) async -> ActionResult {
        let start = Date()
        let result = await SubprocessRunner.runAsync(
            executable: executable,
            arguments: arguments,
            currentDirectory: cwd,
            environment: environment,
            timeoutSeconds: timeoutSeconds
        )
        let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
        let cleanOut = stripANSI(result.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanErr = stripANSI(result.stderr).trimmingCharacters(in: .whitespacesAndNewlines)

        let message: String
        if result.timedOut {
            message = "Timed out after \(Int(timeoutSeconds))s"
        } else {
            message = (cleanErr.isEmpty ? cleanOut : cleanErr)
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty } ?? (result.succeeded ? "Completed" : "Exit status \(result.exitCode)")
        }

        return ActionResult(
            success: result.succeeded,
            action: action,
            exitCode: result.exitCode,
            stdout: cleanOut,
            stderr: cleanErr,
            message: message,
            durationMs: elapsedMs
        )
    }
}
