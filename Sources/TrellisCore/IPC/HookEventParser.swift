import Foundation

public struct HookOverrides: Sendable, Equatable {
    public var agent: String?
    public var event: String?
    public var session: String?
    public var project: String?
    public var task: String?

    public init(
        agent: String? = nil,
        event: String? = nil,
        session: String? = nil,
        project: String? = nil,
        task: String? = nil
    ) {
        self.agent = agent
        self.event = event
        self.session = session
        self.project = project
        self.task = task
    }
}

/// Pure stdout response policy for command hooks across supported agents.
public enum HookResponsePolicy: Sendable {
    /// Returns the required stdout JSON payload for a hook invocation, or `nil` when stdout should stay empty.
    ///
    /// - Passive Antigravity lifecycle events (`SessionStart`, `PreInvocation`, `PostInvocation`, `PostToolUse`, `Stop`)
    ///   and Cursor command hooks expect fail-open `{}`.
    /// - HUD no longer installs Antigravity `PreToolUse` hooks (a monitoring HUD must never gate or auto-allow tools).
    ///   If an older config still invokes `--event PreToolUse`, emit fail-safe `{"decision":"ask"}` rather than
    ///   `{"decision":"allow"}` so host permission/sandbox policies are never bypassed.
    public static func stdoutResponse(agent: String?, eventName: String?) -> String? {
        guard let lowerAgent = agent?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !lowerAgent.isEmpty else {
            return nil
        }
        switch lowerAgent {
        case "cursor":
            return "{}"
        case "antigravity":
            let lowerEvent = eventName?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? ""
            if lowerEvent == "pretooluse" || lowerEvent == "pre_tool_use" {
                return #"{"decision":"ask"}"#
            }
            return "{}"
        default:
            return nil
        }
    }

    /// Best-effort event name extraction used even when full payload parsing fails.
    public static func inferEventName(overrides: HookOverrides, rawInput: String) -> String? {
        if let explicit = overrides.event?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        guard let data = rawInput.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        for key in ["hookEventName", "hook_event_name", "event_name", "event"] {
            if let value = obj[key] as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }
        if obj["toolCall"] != nil || obj["tool_call"] != nil {
            return "PreToolUse"
        }
        return nil
    }
}

/// Parses stdin JSON payloads from Claude Code, Codex, Cursor, Pi, OpenCode, DSH, and Antigravity hooks.
public enum HookEventParser {
    private static let nativeToolToAction: [String: TrellisAction] = [
        "trellis-create": .create,
        "trellis-brainstorm": .brainstorm,
        "trellis-research": .research,
        "trellis-prd": .prd,
        "trellis-context": .context,
        "trellis-implement": .implement,
        "trellis-check": .check,
        "trellis-rollback": .rollback,
        "trellis-break-loop": .breakLoop,
        "trellis-update-spec": .updateSpec,
        "trellis-archive": .archive,
        "swarm": .swarm,
    ]

    private static let skillToAction: [String: TrellisAction] = [
        "trellis-brainstorm": .brainstorm,
        "trellis-research": .research,
        "trellis-implement": .implement,
        "trellis-check": .check,
        "trellis-break-loop": .breakLoop,
        "trellis-update-spec": .updateSpec,
        "trellis-decompose": .decompose,
    ]

    public static func classifyTool(
        toolName: String,
        command: String,
        skill: String,
        toolInput: ToolActivityInput? = nil
    ) -> TrellisAction? {
        let trimmedTool = toolName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let action = nativeToolToAction[trimmedTool] {
            return action
        }
        if trimmedTool == "invoke_subagent" || trimmedTool == "trellis_subagent" {
            if let action = actionForSubagentType(toolInput?.subagentType) {
                return action
            }
        }
        let trimmedSkill = skill.trimmingCharacters(in: .whitespacesAndNewlines)
        if let action = skillToAction[trimmedSkill] {
            return action
        }

        let segments = command.split { ["&", "|", ";", "\n", "\r"].contains($0) }
        for segment in segments {
            let tokens = segment
                .split(whereSeparator: \.isWhitespace)
                .map { stripQuotes(String($0)).replacingOccurrences(of: "\\", with: "/") }

            if tokens.contains(where: { $0 == "get_context.py" || $0.hasSuffix("/get_context.py") }) {
                return .context
            }
            for (idx, token) in tokens.enumerated() {
                if (token == "task.py" || token.hasSuffix("/task.py")), idx + 1 < tokens.count {
                    if let action = actionForTaskSubcommand(tokens[idx + 1]) {
                        return action
                    }
                }
            }
        }
        return nil
    }

    private static func actionForSubagentType(_ raw: String?) -> TrellisAction? {
        guard let lower = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !lower.isEmpty else {
            return nil
        }
        switch lower {
        case "trellis-implement", "implement": return .implement
        case "trellis-check", "check": return .check
        case "trellis-research", "research": return .research
        default: return nil
        }
    }

    private static func actionForTaskSubcommand(_ subcommand: String) -> TrellisAction? {
        switch subcommand {
        case "create": return .create
        case "start", "activate": return .activate
        case "add-context", "context": return .context
        case "archive", "finish-work": return .archive
        case "rollback": return .rollback
        default: return nil
        }
    }

    public static func extractTaskDir(from text: String) -> String? {
        let trimChars = CharacterSet(charactersIn: "'\"()[]{}<>,;")
        for raw in text.split(whereSeparator: \.isWhitespace) {
            let token = String(raw)
                .trimmingCharacters(in: trimChars)
                .replacingOccurrences(of: "\\", with: "/")
            let parts = token.split(separator: "/").map(String.init)
            guard parts.count >= 3 else { continue }
            for i in 0...(parts.count - 3) {
                if parts[i] == ".trellis" && parts[i + 1] == "tasks" {
                    let candidate = parts[i + 2]
                    if !candidate.isEmpty && candidate != "archive" && candidate != "." && candidate != ".." {
                        return candidate
                    }
                }
            }
        }
        return nil
    }

    private static let subagentToolNames: Set<String> = [
        "invoke_subagent",
        "trellis_subagent",
        "swarm",
        "agent",
        "subagent",
        "task",
    ]

    public static func isSubagentOrSwarmTool(_ toolName: String?) -> Bool {
        guard let lower = toolName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !lower.isEmpty else {
            return false
        }
        return subagentToolNames.contains(lower)
    }

    public static func parsePayload(
        _ input: String,
        overrides: HookOverrides = HookOverrides(),
        now: Int64 = Int64(Date().timeIntervalSince1970)
    ) throws -> HookEvent {
        let normalizedInput = input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : input
        guard let data = normalizedInput.data(using: .utf8),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "HookEventParser", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Hook payload must be a JSON object",
            ])
        }

        let command = commandFromPayload(json)
        let inputText = toolInputText(json)
        let toolName = toolNameFromPayload(json)
        let toolInput = toolActivityInput(json, toolName: toolName)
        let skill = stringValue(json, keys: ["skill", "skill_name", "skillName"]) ?? ""

        let rawProject = overrides.project
            ?? nonEmptyString(json, keys: ["cwd", "project", "projectPath", "workspace"])
            ?? resolveWorkspaceRoot(json, toolInput: toolInput, command: command)
            ?? FileManager.default.currentDirectoryPath
        let project = projectRootForPath(rawProject)

        let sessionId = overrides.session
            ?? nonEmptyString(json, keys: ["session_id", "sessionId", "session", "conversation_id", "conversationId"])
            ?? "unknown-session"

        let explicitTask = overrides.task
            ?? nonEmptyString(json, keys: ["task_id", "taskId", "current_task", "currentTask"]).map {
                extractTaskDir(from: $0) ?? $0
            }

        let taskId = explicitTask
            ?? taskDirFromPayload(project: project, input: command)
            ?? taskDirFromPayload(project: project, input: inputText)
            ?? extractTaskArg(command: command, toolName: toolName)
            ?? runtimeTaskForSession(project: project, sessionId: sessionId)
            ?? runtimeTaskForProject(project: project)
            ?? currentTaskFallback(project: project)
            ?? taskDirFromPayload(project: project, input: normalizedInput)

        let timestamp = int64Value(json, keys: ["timestamp"]) ?? now

        let eventName = overrides.event
            ?? nonEmptyString(json, keys: ["hook_event_name", "hookEventName", "event_name", "event"])
            ?? "SessionStart"

        let agentKind = overrides.agent
            ?? nonEmptyString(json, keys: ["agent", "agent_kind", "agentKind"])
            ?? "unknown"

        let activity: String?
        if !command.isEmpty {
            activity = command
        } else if !inputText.isEmpty {
            activity = inputText
        } else {
            activity = nonEmptyString(json, keys: ["prompt", "lastUserInput", "last_user_input", "message", "input"]) ?? toolName
        }

        let action = classifyTool(toolName: toolName ?? "", command: command, skill: skill, toolInput: toolInput)
        let isError = boolValue(json, keys: ["is_error", "isError"])

        return HookEvent(
            sessionId: sessionId,
            agentKind: agentKind,
            project: project,
            taskId: taskId,
            eventName: eventName,
            toolName: toolName,
            toolInput: toolInput,
            activity: activity,
            action: action,
            isError: isError,
            timestamp: timestamp
        )
    }

    // MARK: - Helpers

    private static func stripQuotes(_ s: String) -> String {
        s.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
    }

    private static func stringValue(_ dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String {
                return value
            }
        }
        return nil
    }

    private static func nonEmptyString(_ dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String, !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func int64Value(_ dict: [String: Any], keys: [String]) -> Int64? {
        for key in keys {
            if let value = dict[key] as? Int64 {
                return normalizeTimestampSeconds(value)
            }
            if let value = dict[key] as? Int {
                return normalizeTimestampSeconds(Int64(value))
            }
            if let value = dict[key] as? Double, value.isFinite,
               value >= Double(Int64.min), value <= Double(Int64.max) {
                return normalizeTimestampSeconds(Int64(value))
            }
        }
        return nil
    }

    private static func normalizeTimestampSeconds(_ raw: Int64) -> Int64 {
        raw > 1_000_000_000_000 ? raw / 1_000 : raw
    }

    private static func boolValue(_ dict: [String: Any], keys: [String]) -> Bool {
        for key in keys {
            if let value = dict[key] as? Bool {
                return value
            }
        }
        if let response = dict["tool_response"] as? [String: Any] {
            for key in keys {
                if let value = response[key] as? Bool {
                    return value
                }
            }
        }
        if let call = toolCallObject(dict),
           let result = call["result"] as? [String: Any] {
            for key in keys {
                if let value = result[key] as? Bool {
                    return value
                }
            }
        }
        return false
    }

    private static func decodeWorkspacePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("file://"),
           let url = URL(string: trimmed),
           url.isFileURL {
            return url.path
        }
        return trimmed
    }

    private static func workspaceRoots(_ dict: [String: Any]) -> [String] {
        var roots: [String] = []
        for key in ["workspace_roots", "workspacePaths", "workspace_paths"] {
            guard let items = dict[key] as? [Any] else { continue }
            for item in items {
                if let s = item as? String {
                    let decoded = decodeWorkspacePath(s)
                    if !decoded.isEmpty {
                        roots.append(decoded)
                    }
                }
            }
        }
        return roots
    }

    private static func extractCommandAbsolutePaths(_ command: String) -> [String] {
        var paths: [String] = []
        // Capture simple quoted absolute paths (including spaces) before whitespace splitting.
        var idx = command.startIndex
        while idx < command.endIndex {
            let ch = command[idx]
            if ch == "\"" || ch == "'" {
                let next = command.index(after: idx)
                if let close = command[next...].firstIndex(of: ch) {
                    let inner = String(command[next..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if inner.hasPrefix("/") && inner != "/" {
                        paths.append(inner)
                    }
                    idx = command.index(after: close)
                    continue
                }
            }
            idx = command.index(after: idx)
        }
        let trimChars = CharacterSet(charactersIn: "'\"()[]{}<>,;=:")
        for raw in command.split(whereSeparator: \.isWhitespace) {
            let token = String(raw).trimmingCharacters(in: trimChars)
            if token.hasPrefix("/") && token != "/" {
                paths.append(token)
            }
        }
        return paths
    }

    private static func resolveWorkspaceRoot(
        _ dict: [String: Any],
        toolInput: ToolActivityInput?,
        command: String
    ) -> String? {
        let roots = workspaceRoots(dict)
        guard !roots.isEmpty else { return nil }
        if roots.count == 1 { return roots[0] }

        // 1. Prefer the workspace root matching the target filePath or an absolute path in command (longest prefix wins).
        var candidatePaths: [String] = []
        if let fp = toolInput?.filePath?.trimmingCharacters(in: .whitespacesAndNewlines) {
            let decoded = decodeWorkspacePath(fp)
            if decoded.hasPrefix("/") && decoded != "/" {
                candidatePaths.append(decoded)
            }
        }
        if !command.isEmpty {
            candidatePaths.append(contentsOf: extractCommandAbsolutePaths(command))
        }

        if !candidatePaths.isEmpty {
            let normalizedRoots = roots.map { (raw: $0, norm: ConfigStore.normalizePath($0)) }
            var bestMatch: (raw: String, length: Int)?
            for candidate in candidatePaths {
                let normCandidate = ConfigStore.normalizePath(candidate)
                for entry in normalizedRoots {
                    let matches = normCandidate == entry.norm
                        || normCandidate.hasPrefix(entry.norm == "/" ? "/" : entry.norm + "/")
                    if matches && (bestMatch == nil || entry.norm.count > bestMatch!.length) {
                        bestMatch = (entry.raw, entry.norm.count)
                    }
                }
            }
            if let bestMatch {
                return bestMatch.raw
            }
        }

        // 2. Otherwise prefer the first workspace root that belongs to a Trellis project.
        if let trellisRoot = roots.first(where: { WorktreeResolver.resolveTrellisProject(for: $0) != nil }) {
            return trellisRoot
        }

        return roots[0]
    }

    private static func toolCallObject(_ dict: [String: Any]) -> [String: Any]? {
        (dict["toolCall"] as? [String: Any]) ?? (dict["tool_call"] as? [String: Any])
    }

    private static func toolNameFromPayload(_ dict: [String: Any]) -> String? {
        if let direct = nonEmptyString(dict, keys: ["tool_name", "toolName", "tool"]) {
            return direct
        }
        if let call = toolCallObject(dict) {
            return nonEmptyString(call, keys: ["name", "tool_name", "toolName"])
        }
        return nil
    }

    private static func toolInputObject(_ dict: [String: Any]) -> Any? {
        if let direct = dict["tool_input"] ?? dict["toolInput"] {
            return direct
        }
        if let call = toolCallObject(dict) {
            return call["args"] ?? call["input"] ?? call["arguments"]
        }
        return nil
    }

    private static func toolActivityInput(_ dict: [String: Any], toolName: String?) -> ToolActivityInput? {
        guard let input = toolInputObject(dict) as? [String: Any] else { return nil }
        let lowerTool = toolName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let isSubagentOrSwarm = Self.isSubagentOrSwarmTool(lowerTool)
        let subagentType = nonEmptyString(input, keys: ["subagent_type", "subagentType", "TypeName", "agent"])
        let role = nonEmptyString(input, keys: ["Role", "role"])
        let swarmAction = nonEmptyString(input, keys: ["action"])
        let swarmName = nonEmptyString(input, keys: ["name"])
        let brief = nonEmptyString(input, keys: ["brief"])

        var description = nonEmptyString(input, keys: ["description", "toolSummary"])
        if description == nil && isSubagentOrSwarm {
            if lowerTool == "swarm", let swarmAction, let swarmName {
                description = "swarm \(swarmAction): \(swarmName)"
            } else if let role, let subagentType {
                description = "\(role) (\(subagentType))"
            } else if let role {
                description = role
            } else if let brief {
                description = brief
            } else if let subagentType {
                description = subagentType
            }
        }

        let value = ToolActivityInput(
            filePath: nonEmptyString(input, keys: ["file_path", "filePath", "path", "Path", "target", "to", "dest", "destination"]),
            command: nonEmptyString(input, keys: ["command", "cmd", "script", "CommandLine"]),
            description: description,
            pattern: nonEmptyString(input, keys: ["pattern"]),
            query: nonEmptyString(input, keys: ["query"]),
            url: nonEmptyString(input, keys: ["url"]),
            prompt: nonEmptyString(input, keys: ["prompt", "Prompt", "brief"]),
            subagentType: subagentType
        )
        return value.isEmpty ? nil : value
    }

    private static func commandFromPayload(_ dict: [String: Any]) -> String {
        if let input = toolInputObject(dict) {
            if let s = input as? String {
                return s
            }
            if let obj = input as? [String: Any],
               let cmd = nonEmptyString(obj, keys: ["command", "cmd", "script", "CommandLine"]) {
                return cmd
            }
        }
        return nonEmptyString(dict, keys: ["command", "cmd"]) ?? ""
    }

    private static func toolInputText(_ dict: [String: Any]) -> String {
        guard let input = toolInputObject(dict) else { return "" }
        if let s = input as? String {
            return s
        }
        if let obj = input as? [String: Any] {
            if let text = nonEmptyString(obj, keys: [
                "command", "cmd", "script", "CommandLine",
                "file_path", "filePath", "path", "Path",
                "pattern", "query", "url", "prompt", "description", "toolSummary",
            ]) {
                return text
            }
            if let data = try? JSONSerialization.data(withJSONObject: obj),
               let encoded = String(data: data, encoding: .utf8) {
                return encoded
            }
        }
        return ""
    }

    private static func projectRootForPath(_ path: String) -> String {
        WorktreeResolver.resolveTrellisProject(for: path)?.trellisRoot
            ?? ConfigStore.normalizePath(path)
    }

    private static func looksLikeTaskId(_ value: String) -> Bool {
        guard !value.contains("/"), !value.contains("\\"), !value.contains("..") else { return false }
        let parts = value.split(separator: "-", maxSplits: 1)
        guard parts.count == 2 else { return false }
        let prefix = parts[0]
        return prefix.count == 2 && prefix.allSatisfy(\.isNumber) && !parts[1].isEmpty
    }

    private static func extractTaskArg(command: String, toolName: String?) -> String? {
        let trimChars = CharacterSet(charactersIn: "'\"()[]{}<>,;")
        let tokens = command.split(whereSeparator: \.isWhitespace).map {
            String($0).trimmingCharacters(in: trimChars).replacingOccurrences(of: "\\", with: "/")
        }
        let trellisTool = toolName.flatMap { $0.hasPrefix("trellis-") ? $0 : nil }
        for (idx, token) in tokens.enumerated() {
            let isTrellisTool = trellisTool.map { token == $0 } ?? false
            let isTaskScript = token == "task.py" || token.hasSuffix("/task.py")
            if !isTrellisTool && !isTaskScript { continue }
            let targetIndex = idx + (isTaskScript ? 2 : 1)
            if targetIndex < tokens.count && looksLikeTaskId(tokens[targetIndex]) {
                return tokens[targetIndex]
            }
        }
        return nil
    }

    private static func taskDirFromPayload(project: String, input: String) -> String? {
        guard !project.isEmpty, !input.isEmpty else { return nil }
        let fm = FileManager.default
        let trimChars = CharacterSet(charactersIn: "'\"()[]{}<>,;")
        let normalizedProject = ConfigStore.normalizePath(project)

        for raw in input.split(whereSeparator: \.isWhitespace) {
            let token = String(raw).trimmingCharacters(in: trimChars).replacingOccurrences(of: "\\", with: "/")
            guard let task = extractTaskDir(from: token) else { continue }
            guard tokenBelongsToProject(normalizedProject: normalizedProject, token: token) else { continue }
            let taskPath = URL(fileURLWithPath: project)
                .appendingPathComponent(".trellis/tasks/\(task)", isDirectory: true)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: taskPath.path, isDirectory: &isDir), isDir.boolValue {
                return task
            }
        }
        return nil
    }

    private static func tokenBelongsToProject(normalizedProject: String, token: String) -> Bool {
        guard let range = token.range(of: ".trellis/tasks/") else { return false }
        let prefix = String(token[..<range.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if prefix.isEmpty || prefix == "." {
            return true
        }
        let rawPrefix = String(token[..<range.lowerBound])
        guard rawPrefix.hasPrefix("/") else { return false }
        let lowerTarget = normalizedProject.lowercased()
        if ConfigStore.normalizePath(rawPrefix).lowercased() == lowerTarget {
            return true
        }
        return WorktreeResolver.resolveTrellisProject(for: rawPrefix)?.trellisRoot.lowercased() == lowerTarget
    }

    private static func runtimeTaskForSession(project: String, sessionId: String) -> String? {
        guard !project.isEmpty, !sessionId.isEmpty, sessionId != "unknown-session" else { return nil }
        let fm = FileManager.default
        let sessionsDir = URL(fileURLWithPath: project).appendingPathComponent(".trellis/.runtime/sessions", isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(at: sessionsDir, includingPropertiesForKeys: nil) else {
            return nil
        }
        for url in entries where url.pathExtension == "json" {
            let stem = url.deletingPathExtension().lastPathComponent
            let matchesSession = url.lastPathComponent == sessionId
                || stem == sessionId
                || stem.hasSuffix("_\(sessionId)")
                || stem.hasSuffix("-\(sessionId)")
            guard matchesSession else { continue }
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let currentTask = nonEmptyString(obj, keys: ["current_task", "currentTask"]),
                  let task = extractTaskDir(from: currentTask) ?? (looksLikeTaskId(currentTask) ? currentTask : nil) else {
                continue
            }
            let taskPath = URL(fileURLWithPath: project).appendingPathComponent(".trellis/tasks/\(task)", isDirectory: true)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: taskPath.path, isDirectory: &isDir), isDir.boolValue {
                return task
            }
        }
        return nil
    }

    private static func runtimeTaskForProject(project: String) -> String? {
        guard !project.isEmpty else { return nil }
        let fm = FileManager.default
        let sessionsDir = URL(fileURLWithPath: project).appendingPathComponent(".trellis/.runtime/sessions", isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(at: sessionsDir, includingPropertiesForKeys: nil) else {
            return nil
        }
        var candidates: [(String, String)] = []
        for url in entries where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let currentTask = nonEmptyString(obj, keys: ["current_task", "currentTask"]),
                  let task = extractTaskDir(from: currentTask) ?? (looksLikeTaskId(currentTask) ? currentTask : nil) else {
                continue
            }
            let taskPath = URL(fileURLWithPath: project).appendingPathComponent(".trellis/tasks/\(task)", isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: taskPath.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let lastSeen = nonEmptyString(obj, keys: ["last_seen_at", "lastSeenAt"]) ?? ""
            candidates.append((lastSeen, task))
        }
        return candidates.max(by: { $0.0 < $1.0 })?.1
    }

    private static func currentTaskFallback(project: String) -> String? {
        guard !project.isEmpty else { return nil }
        let pointer = URL(fileURLWithPath: project).appendingPathComponent(".trellis/.current-task")
        guard let raw = try? String(contentsOf: pointer, encoding: .utf8) else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let task = extractTaskDir(from: text) ?? (looksLikeTaskId(text) ? text : nil)
        guard let task else { return nil }
        let taskPath = URL(fileURLWithPath: project).appendingPathComponent(".trellis/tasks/\(task)", isDirectory: true)
        var isDir: ObjCBool = false
        return (FileManager.default.fileExists(atPath: taskPath.path, isDirectory: &isDir) && isDir.boolValue) ? task : nil
    }
}
