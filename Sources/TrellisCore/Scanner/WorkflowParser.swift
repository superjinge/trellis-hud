import Foundation

/// Resolves and parses the active Trellis workflow definition (`.trellis/workflows/<id>.md` or `.trellis/workflow.md`),
/// mirroring Trellis's `workflow_selection.py` precedence and `## Phase Index` structure.
public enum WorkflowParser: Sendable {
    private static let maxWorkflowBytes = 512 * 1024

    // MARK: - Workflow Resolution (Parity with Trellis `workflow_selection.py`)

    /// Resolves the active workflow file for a task using exact Trellis precedence:
    /// 1. Per-task pin (`task.json` `workflow`) -> `.trellis/workflows/<id>.md` (warns on invalid/missing, then falls through)
    /// 2. Personal override (`.trellis/.developer` `workflow=`) -> `.trellis/workflows/<id>.md` (silent fall-through)
    /// 3. Team default (`.trellis/config.yaml` `default_workflow:`) -> `.trellis/workflows/<id>.md` (silent fall-through)
    /// 4. Global `.trellis/workflow.md` -> falls back to `WorkflowDefinition.canonicalFallback` if absent.
    public static func resolveWorkflowDefinition(
        projectPath: String,
        taskWorkflow: String?,
        developerWorkflow: String?,
        configWorkflow: String?
    ) -> (definition: WorkflowDefinition, warning: String?) {
        let normalizedProject = ConfigStore.normalizePath(projectPath)
        var warning: String?

        // 1. Per-task pin
        if let rawPin = taskWorkflow?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPin.isEmpty {
            if !isValidWorkflowId(rawPin) {
                warning = "Invalid task workflow id '\(rawPin)'; falling back to default workflow"
            } else if let variantPath = existingVariantPath(projectPath: normalizedProject, workflowId: rawPin),
                      let markdown = readLimitedUTF8(path: variantPath) {
                let relPath = ".trellis/workflows/\(rawPin).md"
                let def = parseWorkflow(markdown: markdown, workflowId: rawPin, sourcePath: relPath)
                return (def, def.warning)
            } else {
                warning = "Workflow '\(rawPin)' not found at .trellis/workflows/\(rawPin).md; falling back to default workflow"
            }
        }

        // 2. Personal override -> 3. Team default (silent fall-through on miss, matching Trellis)
        for candidate in [developerWorkflow, configWorkflow] {
            guard let id = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  isValidWorkflowId(id),
                  let variantPath = existingVariantPath(projectPath: normalizedProject, workflowId: id),
                  let markdown = readLimitedUTF8(path: variantPath)
            else { continue }
            let relPath = ".trellis/workflows/\(id).md"
            var def = parseWorkflow(markdown: markdown, workflowId: id, sourcePath: relPath)
            let combinedWarning = mergeWarnings(warning, def.warning)
            def.warning = combinedWarning
            return (def, combinedWarning)
        }

        // 4. Global `.trellis/workflow.md`
        let globalPath = (normalizedProject as NSString).appendingPathComponent(".trellis/workflow.md")
        if let markdown = readLimitedUTF8(path: globalPath) {
            var def = parseWorkflow(markdown: markdown, workflowId: nil, sourcePath: ".trellis/workflow.md")
            let combinedWarning = mergeWarnings(warning, def.warning)
            def.warning = combinedWarning
            return (def, combinedWarning)
        }

        var fallback = WorkflowDefinition.canonicalFallback
        fallback.warning = warning
        return (fallback, warning)
    }

    public static func isValidWorkflowId(_ id: String) -> Bool {
        !id.isEmpty && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    // MARK: - Frontmatter Capabilities (Parity with Trellis `workflow_syntax.py`)

    /// Extracts leading YAML frontmatter capability booleans and returns the remaining markdown body.
    /// Supports UTF-8 BOM, `---` / `...` closing delimiters, inline ` #` comments outside quotes,
    /// matching outer quotes, and YAML boolean scalars (`true/yes/on/1`, `false/no/off/0`).
    /// Unclosed or absent frontmatter returns empty capabilities and the original markdown untouched.
    static func parseFrontmatterCapabilities(
        from markdown: String
    ) -> (capabilities: WorkflowFrontmatterCapabilities, body: String) {
        let withoutBOM = markdown.hasPrefix("\u{FEFF}") ? String(markdown.dropFirst()) : markdown
        let normalized = withoutBOM
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        guard let first = lines.first, first.trimmingCharacters(in: .whitespaces) == "---" else {
            return (WorkflowFrontmatterCapabilities(), markdown)
        }

        var closeIndex: Int?
        for idx in 1..<lines.count {
            let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
            if trimmed == "---" || trimmed == "..." {
                closeIndex = idx
                break
            }
        }
        guard let closeIdx = closeIndex else {
            return (WorkflowFrontmatterCapabilities(), markdown)
        }

        var capabilities = WorkflowFrontmatterCapabilities()
        for rawLine in lines[1..<closeIdx] {
            let stripped = rawLine.trimmingCharacters(in: .whitespaces)
            guard !stripped.isEmpty,
                  !stripped.hasPrefix("#"),
                  let colonIdx = stripped.firstIndex(of: ":") else {
                continue
            }
            let key = String(stripped[..<colonIdx]).trimmingCharacters(in: .whitespaces)
            let rawValue = String(stripped[stripped.index(after: colonIdx)...])
            switch key {
            case "require_context_manifests":
                if let parsed = parseYAMLScalarBool(rawValue) {
                    capabilities.requireContextManifests = parsed
                }
            case "require_branch_on_archive":
                if let parsed = parseYAMLScalarBool(rawValue) {
                    capabilities.requireBranchOnArchive = parsed
                }
            case "subagents":
                if let parsed = parseYAMLScalarBool(rawValue) {
                    capabilities.subagents = parsed
                }
            default:
                continue
            }
        }

        let body = lines[(closeIdx + 1)...].joined(separator: "\n")
        return (capabilities, body)
    }

    // MARK: - Markdown Parsing (`## Phase Index`)

    /// Parses phases, steps, and the `[workflow-state:in_progress]` `Flow:` line from a Trellis workflow markdown document.
    public static func parseWorkflow(
        markdown: String,
        workflowId: String?,
        sourcePath: String
    ) -> WorkflowDefinition {
        let (capabilities, body) = parseFrontmatterCapabilities(from: markdown)
        let lines = body.components(separatedBy: .newlines)

        // Locate `## Phase Index` slice (stops at next `## ` heading)
        var startIndex: Int?
        var endIndex = lines.count
        var inOuterFence = false
        var outerFenceChar: Character = "`"

        for (idx, rawLine) in lines.enumerated() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if let fc = fenceCharacter(for: trimmed) {
                if !inOuterFence {
                    inOuterFence = true
                    outerFenceChar = fc
                } else if fc == outerFenceChar {
                    inOuterFence = false
                }
                continue
            }
            if inOuterFence { continue }

            if startIndex == nil {
                if trimmed.lowercased() == "## phase index" {
                    startIndex = idx + 1
                }
            } else if trimmed.hasPrefix("## ") {
                endIndex = idx
                break
            }
        }

        let sectionLines: ArraySlice<String>
        if let start = startIndex, start < endIndex {
            sectionLines = lines[start..<endIndex]
        } else {
            // Fallback for custom workflows without `## Phase Index`: scan whole document for `## Phase N:`
            return parseFromTopLevelPhaseHeadings(
                lines: lines,
                workflowId: workflowId,
                sourcePath: sourcePath,
                capabilities: capabilities
            )
        }

        var phases: [WorkflowPhaseDefinition] = []
        var seenPhaseIds = Set<String>()
        var activePhaseIndex: Int?
        var inFence = false
        var fenceChar: Character = "`"
        var activeWorkflowStateTag: String?
        var inContinuationBlock = false
        var inProgressFlowSummary: String?

        for rawLine in sectionLines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            // Handle fenced code blocks when not inside a workflow-state block
            if activeWorkflowStateTag == nil && !inContinuationBlock {
                if let fc = fenceCharacter(for: trimmed) {
                    if !inFence {
                        inFence = true
                        fenceChar = fc
                    } else if fc == fenceChar {
                        inFence = false
                    }
                    continue
                }
                if inFence { continue }
            }

            // Track `[trellis-continuation]` blocks
            if trimmed == "[trellis-continuation]" {
                inContinuationBlock = true
                continue
            }
            if trimmed == "[/trellis-continuation]" {
                inContinuationBlock = false
                continue
            }
            if inContinuationBlock { continue }

            // Track `[workflow-state:STATUS]...[/workflow-state:STATUS]` blocks
            if let openStatus = parseWorkflowStateOpen(trimmed) {
                activeWorkflowStateTag = openStatus
                continue
            }
            if let currentTag = activeWorkflowStateTag {
                if trimmed == "[/workflow-state:\(currentTag)]" {
                    activeWorkflowStateTag = nil
                    continue
                }
                if currentTag == "in_progress" && inProgressFlowSummary == nil {
                    if let flow = extractFlowLine(trimmed) {
                        inProgressFlowSummary = flow
                    }
                }
                continue
            }

            // Parse `### Phase N: Title`
            if let header = parsePhaseHeading(trimmed, expectedPrefix: "### ") {
                let mapped = mapToWorkflowPhase(number: header.number, title: header.title)
                let baseId = "phase-\(header.number)"
                let uniqueId = seenPhaseIds.insert(baseId).inserted ? baseId : "\(baseId)-\(phases.count)"
                phases.append(
                    WorkflowPhaseDefinition(
                        id: uniqueId,
                        number: header.number,
                        title: header.title,
                        mappedPhase: mapped,
                        steps: []
                    )
                )
                activePhaseIndex = phases.count - 1
                continue
            }

            // Any other `### ` subsection closes the current phase step list
            if trimmed.hasPrefix("### ") {
                activePhaseIndex = nil
                continue
            }

            // Parse step bullet `- <id> <title> ...`
            if let phaseIdx = activePhaseIndex, let step = parseStepBullet(trimmed) {
                phases[phaseIdx].steps.append(step)
            }
        }

        var parseWarnings: [String] = []
        if let unclosedTag = activeWorkflowStateTag {
            parseWarnings.append("Unclosed [workflow-state:\(unclosedTag)] block in \(sourcePath)")
        }
        if inContinuationBlock {
            parseWarnings.append("Unclosed [trellis-continuation] block in \(sourcePath)")
        }
        let parseWarning = parseWarnings.isEmpty ? nil : parseWarnings.joined(separator: "; ")

        guard !phases.isEmpty else {
            return WorkflowDefinition(
                id: workflowId,
                sourcePath: sourcePath,
                phases: WorkflowDefinition.canonicalFallback.phases,
                inProgressFlowSummary: inProgressFlowSummary,
                isParsedFromFile: false,
                warning: parseWarning,
                capabilities: capabilities
            )
        }

        return WorkflowDefinition(
            id: workflowId,
            sourcePath: sourcePath,
            phases: phases,
            inProgressFlowSummary: inProgressFlowSummary,
            isParsedFromFile: true,
            warning: parseWarning,
            capabilities: capabilities
        )
    }

    // MARK: - Honest Durable Step State Evaluation

    /// Evaluates each parsed workflow step using only durable filesystem/git facts (never fabricates completion).
    public static func evaluateStepStates(
        for task: TaskSnapshot,
        allTasks: [TaskSnapshot] = []
    ) -> [String: WorkflowStepState] {
        var states: [String: WorkflowStepState] = [:]
        let isArchived = task.archived
        let hasRecordedCommit = !(task.record.commit?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let isCommittedAndClean = (task.committedOnBranchCount > 0 && task.isTaskBranchClean == true)
            || (hasRecordedCommit && task.isTaskBranchClean == true)

        let implChecklist = task.checklist.filter { $0.sourceFile == "implement.md" }
        let allImplChecklistDone = !implChecklist.isEmpty && implChecklist.allSatisfy(\.isCompleted)
        let readyForVerification = allImplChecklistDone
            || task.artifacts.reportCount > 0
            || task.record.status.lowercased() == "review"

        for phaseDef in task.workflowDefinition.phases {
            let mapped = phaseDef.mappedPhase

            // Archived: all non-optional steps are done
            if isArchived {
                for step in phaseDef.steps {
                    if step.requirement == .optional || step.requirement == .onDemand {
                        states[step.id] = isOptionalStepEvidenced(stepId: step.id, artifacts: task.artifacts) ? .done : .optional
                    } else {
                        states[step.id] = .done
                    }
                }
                continue
            }

            // Completed phases strictly before the current phase
            if mapped.order < task.phase.order {
                for step in phaseDef.steps {
                    if step.requirement == .optional || step.requirement == .onDemand {
                        states[step.id] = isOptionalStepEvidenced(stepId: step.id, artifacts: task.artifacts) ? .done : .optional
                    } else {
                        states[step.id] = .done
                    }
                }
                continue
            }

            // Future phases strictly after the current phase
            if mapped.order > task.phase.order {
                for step in phaseDef.steps {
                    states[step.id] = (step.requirement == .optional || step.requirement == .onDemand) ? .optional : .pending
                }
                continue
            }

            // Current phase step-by-step evaluation
            switch mapped {
            case .plan:
                let isUmbrella = TaskHierarchy.isUmbrellaParent(task, in: allTasks)
                let requiresContext = task.workflowDefinition.requiresContextCuration && !isUmbrella
                let needsContextCuration = requiresContext
                    && (task.artifacts.hasImplContextManifest || task.artifacts.hasCheckContextManifest)
                    && (task.artifacts.implContextCount == 0 || task.artifacts.checkContextCount == 0)
                let contextReady = task.artifacts.implContextCount > 0 && task.artifacts.checkContextCount > 0

                for step in phaseDef.steps {
                    let normId = step.id.lowercased()
                    if normId == "1.0" {
                        states[step.id] = .done
                    } else if normId == "1.1" {
                        states[step.id] = task.artifacts.hasPrd ? .done : .active
                    } else if normId == "1.2" {
                        states[step.id] = task.artifacts.researchCount > 0 ? .done : .optional
                    } else if normId == "1.3" {
                        if contextReady {
                            states[step.id] = .done
                        } else if isUmbrella {
                            states[step.id] = .optional
                        } else if task.artifacts.hasPrd && needsContextCuration {
                            states[step.id] = .active
                        } else if !task.artifacts.hasImplContextManifest && !task.artifacts.hasCheckContextManifest {
                            states[step.id] = .optional
                        } else {
                            states[step.id] = .pending
                        }
                    } else if normId == "1.4" {
                        if task.artifacts.hasPrd && !needsContextCuration {
                            states[step.id] = .active
                        } else {
                            states[step.id] = .pending
                        }
                    } else if step.requirement == .optional || step.requirement == .onDemand {
                        states[step.id] = .optional
                    } else {
                        states[step.id] = .pending
                    }
                }

            case .execute:
                var highlightedVerification = false
                for step in phaseDef.steps {
                    let normId = step.id.lowercased()
                    if step.requirement == .optional || step.requirement == .onDemand {
                        states[step.id] = .optional
                    } else if normId.hasPrefix("2.1") {
                        states[step.id] = readyForVerification ? .done : .active
                    } else if normId.hasPrefix("2.2") {
                        if readyForVerification && !highlightedVerification {
                            states[step.id] = .active
                            highlightedVerification = true
                        } else {
                            states[step.id] = .pending
                        }
                    } else {
                        states[step.id] = .pending
                    }
                }

            case .finish:
                for step in phaseDef.steps {
                    let normId = step.id.lowercased()
                    if step.requirement == .optional || step.requirement == .onDemand {
                        states[step.id] = .optional
                    } else if normId == "3.4" {
                        states[step.id] = isCommittedAndClean ? .done : .active
                    } else if normId == "3.5" {
                        states[step.id] = isCommittedAndClean ? .active : .pending
                    } else {
                        // Steps like 3.3 (Spec update) and 3.6 (文档补齐) have no durable per-task flag;
                        // show honestly as pending so the user can double-check before archiving.
                        states[step.id] = .pending
                    }
                }

            case .archive:
                for step in phaseDef.steps {
                    states[step.id] = .done
                }
            }
        }

        return states
    }

    // MARK: - Private Parsing Helpers

    private static func existingVariantPath(projectPath: String, workflowId: String) -> String? {
        let candidate = (projectPath as NSString).appendingPathComponent(".trellis/workflows/\(workflowId).md")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        return candidate
    }

    private static func readLimitedUTF8(path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        let slice = data.count > maxWorkflowBytes
            ? ProjectScanner.truncateUTF8(data, maxBytes: maxWorkflowBytes)
            : data
        return String(data: slice, encoding: .utf8) ?? String(decoding: slice, as: UTF8.self)
    }

    private static func mergeWarnings(_ first: String?, _ second: String?) -> String? {
        switch (first, second) {
        case (nil, nil): return nil
        case (let a?, nil): return a
        case (nil, let b?): return b
        case (let a?, let b?): return "\(a); \(b)"
        }
    }

    private static func stripInlineComment(_ value: String) -> String {
        var inQuote: Character?
        var idx = value.startIndex
        while idx < value.endIndex {
            let ch = value[idx]
            if let q = inQuote {
                if ch == q {
                    inQuote = nil
                }
            } else if ch == "\"" || ch == "'" {
                inQuote = ch
            } else if ch == "#" {
                if idx == value.startIndex || value[value.index(before: idx)].isWhitespace {
                    return String(value[..<idx])
                }
            }
            idx = value.index(after: idx)
        }
        return value
    }

    private static func unquoteScalar(_ value: String) -> String {
        guard value.count >= 2,
              let first = value.first,
              let last = value.last,
              first == last,
              first == "\"" || first == "'" else {
            return value
        }
        return String(value.dropFirst().dropLast())
    }

    private static func parseYAMLScalarBool(_ raw: String) -> Bool? {
        let stripped = stripInlineComment(raw).trimmingCharacters(in: .whitespaces)
        let cleaned = unquoteScalar(stripped).trimmingCharacters(in: .whitespaces).lowercased()
        switch cleaned {
        case "true", "yes", "on", "1":
            return true
        case "false", "no", "off", "0":
            return false
        default:
            return nil
        }
    }

    private static func parseFromTopLevelPhaseHeadings(
        lines: [String],
        workflowId: String?,
        sourcePath: String,
        capabilities: WorkflowFrontmatterCapabilities
    ) -> WorkflowDefinition {
        var phases: [WorkflowPhaseDefinition] = []
        var seenPhaseIds = Set<String>()
        var activePhaseIndex: Int?
        var inFence = false
        var fenceChar: Character = "`"

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if let fc = fenceCharacter(for: trimmed) {
                if !inFence {
                    inFence = true
                    fenceChar = fc
                } else if fc == fenceChar {
                    inFence = false
                }
                continue
            }
            if inFence { continue }

            if let header = parsePhaseHeading(trimmed, expectedPrefix: "## ") {
                let mapped = mapToWorkflowPhase(number: header.number, title: header.title)
                let baseId = "phase-\(header.number)"
                let uniqueId = seenPhaseIds.insert(baseId).inserted ? baseId : "\(baseId)-\(phases.count)"
                phases.append(
                    WorkflowPhaseDefinition(
                        id: uniqueId,
                        number: header.number,
                        title: header.title,
                        mappedPhase: mapped,
                        steps: []
                    )
                )
                activePhaseIndex = phases.count - 1
                continue
            }
            if trimmed.hasPrefix("## ") {
                activePhaseIndex = nil
                continue
            }
            if let phaseIdx = activePhaseIndex, trimmed.hasPrefix("#### ") {
                let body = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                if let step = parseStepContent(body) {
                    phases[phaseIdx].steps.append(step)
                }
            }
        }

        guard !phases.isEmpty else {
            return WorkflowDefinition(
                id: workflowId,
                sourcePath: sourcePath,
                phases: WorkflowDefinition.canonicalFallback.phases,
                inProgressFlowSummary: nil,
                isParsedFromFile: false,
                capabilities: capabilities
            )
        }

        return WorkflowDefinition(
            id: workflowId,
            sourcePath: sourcePath,
            phases: phases,
            inProgressFlowSummary: nil,
            isParsedFromFile: true,
            capabilities: capabilities
        )
    }

    private static func fenceCharacter(for trimmed: String) -> Character? {
        if trimmed.hasPrefix("```") { return "`" }
        if trimmed.hasPrefix("~~~") { return "~" }
        return nil
    }

    private static func parseWorkflowStateOpen(_ trimmed: String) -> String? {
        guard trimmed.hasPrefix("[workflow-state:"), trimmed.hasSuffix("]") else { return nil }
        let inner = String(trimmed.dropFirst("[workflow-state:".count).dropLast())
        guard !inner.isEmpty,
              inner.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
        else { return nil }
        return inner
    }

    private static func extractFlowLine(_ trimmed: String) -> String? {
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("flow:") else { return nil }
        let raw = String(trimmed.dropFirst("flow:".count))
            .replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : raw
    }

    private static func parsePhaseHeading(
        _ trimmed: String,
        expectedPrefix: String
    ) -> (number: Int, title: String)? {
        guard trimmed.hasPrefix(expectedPrefix) else { return nil }
        let rest = String(trimmed.dropFirst(expectedPrefix.count)).trimmingCharacters(in: .whitespaces)
        guard rest.lowercased().hasPrefix("phase ") else { return nil }
        let afterPhase = rest.dropFirst("phase ".count).trimmingCharacters(in: .whitespaces)

        var digits = ""
        var idx = afterPhase.startIndex
        while idx < afterPhase.endIndex, afterPhase[idx].isASCII && afterPhase[idx].isNumber {
            digits.append(afterPhase[idx])
            idx = afterPhase.index(after: idx)
        }
        guard let number = Int(digits), number > 0 else { return nil }

        var titleSlice = String(afterPhase[idx...]).trimmingCharacters(in: .whitespaces)
        if let first = titleSlice.first, first == ":" || first == "：" || first == "-" || first == "—" {
            titleSlice = String(titleSlice.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        let title = titleSlice.isEmpty ? "Phase \(number)" : titleSlice
        return (number, title)
    }

    private static func mapToWorkflowPhase(number: Int, title: String) -> WorkflowPhase {
        let lower = title.lowercased()
        if lower.contains("plan") || lower.contains("规划") { return .plan }
        if lower.contains("exec") || lower.contains("impl") || lower.contains("verif")
            || lower.contains("执行") || lower.contains("实施") || lower.contains("验证") {
            return .execute
        }
        if lower.contains("finish") || lower.contains("wrap") || lower.contains("收尾") || lower.contains("完成") {
            return .finish
        }
        switch number {
        case 1: return .plan
        case 2: return .execute
        default: return .finish
        }
    }

    private static func parseStepBullet(_ trimmed: String) -> WorkflowStepDefinition? {
        guard let first = trimmed.first, first == "-" || first == "*" else { return nil }
        let content = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
        return parseStepContent(content)
    }

    private static func parseStepContent(_ content: String) -> WorkflowStepDefinition? {
        // Expect leading step id like `1.0`, `2.2a`, `3.6` followed by whitespace
        let parts = content.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
        guard parts.count == 2 else { return nil }
        let stepId = String(parts[0])
        guard isValidStepId(stepId) else { return nil }

        let remainder = String(parts[1]).trimmingCharacters(in: .whitespaces)
        var requirement: WorkflowStepRequirement = .info
        var isRepeatable = false

        // Extract `[required · once]` / `[optional · repeatable]` / `[on demand]` tag (backticked or plain)
        if let tagRange = findMetadataTagRange(in: remainder) {
            let tagText = String(remainder[tagRange])
                .trimmingCharacters(in: CharacterSet(charactersIn: "`[] "))
                .lowercased()
            if tagText.contains("required") {
                requirement = .required
            } else if tagText.contains("optional") {
                requirement = .optional
            } else if tagText.contains("on demand") || tagText.contains("on-demand") {
                requirement = .onDemand
            }
            if tagText.contains("repeatable") {
                isRepeatable = true
            }

            let prefix = String(remainder[..<tagRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let suffix = String(remainder[tagRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            let detail = cleanDetail(suffix)
            let title = cleanTitle(prefix)
            guard !title.isEmpty else { return nil }
            return WorkflowStepDefinition(
                id: stepId,
                title: title,
                detail: detail,
                requirement: requirement,
                isRepeatable: isRepeatable
            )
        }

        // No metadata tag: split optional trailing parenthetical `(detail)` if present
        let title = cleanTitle(remainder)
        guard !title.isEmpty else { return nil }
        return WorkflowStepDefinition(
            id: stepId,
            title: title,
            detail: nil,
            requirement: requirement,
            isRepeatable: isRepeatable
        )
    }

    private static func isValidStepId(_ raw: String) -> Bool {
        let dotParts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard dotParts.count == 2,
              !dotParts[0].isEmpty,
              dotParts[0].allSatisfy({ $0.isASCII && $0.isNumber })
        else { return false }

        let minor = dotParts[1]
        guard !minor.isEmpty else { return false }
        var seenDigit = false
        var seenLetter = false
        for ch in minor {
            if ch.isASCII && ch.isNumber {
                if seenLetter { return false }
                seenDigit = true
            } else if ch.isASCII && ch.isLetter {
                if !seenDigit || seenLetter { return false }
                seenLetter = true
            } else {
                return false
            }
        }
        return seenDigit
    }

    private static func findMetadataTagRange(in text: String) -> Range<String.Index>? {
        guard let openBracket = text.firstIndex(of: "["),
              let closeBracket = text[openBracket...].firstIndex(of: "]")
        else { return nil }

        var lower = openBracket
        var upper = text.index(after: closeBracket)
        if lower > text.startIndex {
            let before = text.index(before: lower)
            if text[before] == "`" && upper < text.endIndex && text[upper] == "`" {
                lower = before
                upper = text.index(after: upper)
            }
        }
        return lower..<upper
    }

    private static func cleanTitle(_ raw: String) -> String {
        raw.replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: " \t—-"))
    }

    private static func cleanDetail(_ raw: String) -> String? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("—") || cleaned.hasPrefix("-") {
            cleaned = String(cleaned.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if cleaned.hasPrefix("(") && cleaned.hasSuffix(")") && cleaned.count >= 2 {
            cleaned = String(cleaned.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        cleaned = cleaned.replacingOccurrences(of: "`", with: "")
        guard !cleaned.isEmpty else { return nil }
        if cleaned.count > 96 {
            return String(cleaned.prefix(96)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return cleaned
    }

    private static func isOptionalStepEvidenced(stepId: String, artifacts: TaskArtifacts) -> Bool {
        if stepId == "1.2" {
            return artifacts.researchCount > 0
        }
        return false
    }
}
