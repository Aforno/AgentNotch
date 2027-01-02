import AgentsNotchCore
import Foundation

/// The app's reading of one hook invocation.
struct HookIntake: Sendable {
    var provider: AgentProvider
    var payload: HookPayload
    /// Usually one event; Grok may add an on-disk workflow snapshot.
    var events: [AgentEvent]
    /// Set when the hook should stay connected until the user answers.
    var prompt: PendingReply?

    mutating func makePassive() {
        prompt = nil
        if !events.isEmpty { events[0].pendingReply = nil }
    }
}

/// Turns raw provider hook JSON into events. Provider quirks live inline as
/// cases of one switch so every rule is visible in one place.
enum HookMapper {
    static func intake(_ request: HookRequest, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> HookIntake? {
        read(request, home: home).intake
    }

    /// Reads one hook: its intake, plus a drift report when a provider Agent Notch observes
    /// sent something it could not read. Deliberately skipped hooks, such as Grok's duplicate
    /// compatibility callbacks, return neither. An unknown event still yields an empty intake.
    static func read(
        _ request: HookRequest, home: URL = FileManager.default.homeDirectoryForCurrentUser, precomputedOrigin: AgentOrigin? = nil
    ) -> (intake: HookIntake?, unrecognized: UnrecognizedHook?) {
        guard let provider = provider(for: request, home: home) else { return (nil, nil) }
        let decoded = HookPayload.decode(from: request.payload)
        guard var payload = decoded.payload else {
            let event = decoded.rawEvent ?? request.event?.nonEmpty
            return (nil, UnrecognizedHook(provider: provider, event: event, problem: .unreadablePayload, payload: request.payload))
        }
        if payload.hookEventName.nonEmpty == nil { payload.hookEventName = request.event ?? "" }
        let unrecognized = payload.hook == nil
            ? UnrecognizedHook(provider: provider, event: payload.hookEventName.nonEmpty, problem: .unknownEvent,
                               payload: request.payload)
            : nil
        let origin = precomputedOrigin ?? ProcessInfoReader.origin(parentPID: request.parentPID, environment: request.environment)
        normalize(&payload, provider: provider, agentPID: origin?.processIdentifier)
        warmProjectIdentity(for: payload.cwd)
        // Keep the desktop ID namespace so saved conversations resume in place.
        let desktop = request.provider?.lowercased() == "cursor" && request.environment["GROK_HOOK_EVENT"] == nil
        let context = desktop ? ProviderContext() : ProviderContext.resolve(payload, provider: provider, home: home)
        payload.parentSessionId = context.parentSessionId ?? payload.parentSessionId
        payload.description = context.agentRole ?? payload.description

        var events: [AgentEvent] = []
        if var event = map(payload, provider: provider, requiresApproval: context.requiresApproval, desktop: desktop) {
            event.origin = origin
            event.applicationURL = request.environment["AGENTS_NOTCH_APPLICATION_URL"].flatMap(URL.init(string:))
                .flatMap { provider.allowsSessionURL($0) ? $0 : nil }
            if let title = context.title, context.titleIsOfficial || TaskTitle.displayable(event.task) == nil {
                event.task = title
                event.officialTitle = context.titleIsOfficial
            }
            events.append(event)
        }
        if var workflow = context.workflowEvent {
            // A turn end that settled the session wins over stale on-disk status. A nested
            // subagent's turn end maps to no event, so the parent's live workflow stands.
            if events.first?.state.isTerminal == true, workflow.state.isActive {
                workflow.state = .completed
            }
            events.append(workflow)
        }

        var prompt: PendingReply?
        if request.answer, events.first?.state == .waitingForUser, waitsForAnswer(payload, provider: provider) {
            prompt = pendingReply(for: payload)
            events[0].pendingReply = prompt
        }
        return (HookIntake(provider: provider, payload: payload, events: events, prompt: prompt), unrecognized)
    }

    /// Grok also runs Claude- and Cursor-compatible hooks. With Agent Notch's
    /// native Grok hooks installed those are duplicates; otherwise they are Grok's.
    /// Legacy Codex hook commands omit `--provider`.
    private static func provider(for request: HookRequest, home: URL) -> AgentProvider? {
        let named = request.provider.map { AgentProvider(hookName: $0.lowercased()) } ?? .codex
        guard request.environment["GROK_HOOK_EVENT"] != nil else { return named }
        if request.provider == nil { return .grok }
        guard named == .claudeCode || request.provider?.lowercased() == "cursor" else { return named }
        return HookInstaller.isGrokInstalled(home: home) ? nil : .grok
    }

    // MARK: Events

    static func map(_ payload: HookPayload, provider: AgentProvider, requiresApproval: Bool = true, desktop: Bool = false) -> AgentEvent? {
        let native = payload.agentId.map { "\(payload.sessionId):\($0)" } ?? payload.sessionId
        let parent = payload.parentSessionId ?? (payload.agentId == nil ? nil : payload.sessionId)
        let timestamp = payload.timestamp ?? Date()
        func sessionID(_ id: String) -> String { desktop ? "cursor:\(id)" : provider.sessionID(id) }
        func event(_ state: AgentState, _ activity: String, task: String? = nil) -> AgentEvent {
            AgentEvent(
                sessionId: sessionID(native), provider: provider, hook: payload.hook, state: state,
                activity: activity, timestamp: timestamp, task: task, cwd: payload.cwd, tool: payload.toolName,
                toolCallID: payload.toolCallID, promptId: payload.promptId, parentSessionId: parent.map(sessionID),
                agentRole: payload.description ?? payload.agentType
            )
        }
        // Grok reports nested turn ends under the parent's id; they must not stop the parent.
        let nestedGrokTurnEnd = provider == .grok && payload.agentType != nil && payload.agentId == nil
            && payload.parentSessionId == nil
        let tool = toolID(payload.toolName)

        switch payload.hook {
        case nil:
            return nil
        case .sessionStart:
            let starts = switch provider {
            // Ignore version probes and idle composers, but show headless runs.
            case .grok: payload.source == "print"
            default: !["resume", "compact", "compaction"].contains(normalized(payload.source))
            }
            let name = ProjectIdentity.name(of: payload.cwd) ?? (provider == .antigravity ? nil : "\(provider.displayName) session")
            return starts ? event(.starting, "Session started", task: name) : nil
        case .userPromptSubmit, .preInvocation:
            let prompt = provider == .grok ? payload.prompt.map(unwrapGrokQuery) : payload.prompt
            return event(.thinking, "Thinking", task: prompt.flatMap(TaskTitle.fromPrompt))
        case .preToolUse where tool == "askuserquestion" || tool == "ask_question":
            let question = payload.toolInput?["questions"]?.array?.lazy.compactMap { $0["question"]?.string?.nonEmpty }.first
            return event(.waitingForUser, question?.concise() ?? "Needs an answer")
        case .preToolUse where tool == "exitplanmode":
            return event(.waitingForUser, "Needs plan approval")
        case .preToolUse where tool == "ask_permission":
            return event(.waitingForUser, payload.toolInput?.string("Reason", "reason")?.nonEmpty?.concise() ?? "Needs approval")
        case .preToolUse, .postToolUse:
            return toolEvent(payload, provider: provider, base: event(.running, ""))
        case .postToolUseFailure:
            return event(.running, payload.error.map { "Tool failed: \($0.concise(76))" } ?? "Tool failed")
        case .permissionRequest:
            return requiresApproval ? event(.waitingForUser, approvalActivity(payload.toolName)) : nil
        case .permissionDenied:
            return event(.running, payload.reason?.concise() ?? "Tool permission denied")
        case .elicitation:
            return event(.waitingForUser, payload.message?.nonEmpty?.concise() ?? "Needs approval")
        case .elicitationResult:
            return event(.running, "Input received")
        case .notification:
            switch normalized(payload.notificationType) {
            // Claude's idle_prompt is a delayed ping after Stop; Grok's is a turn-end backstop.
            case "task_complete":
                return nestedGrokTurnEnd ? nil : event(.completed, payload.message?.nonEmpty?.concise() ?? "Task completed")
            case "idle_prompt" where provider == .grok:
                return nestedGrokTurnEnd ? nil : event(.completed, payload.message?.nonEmpty?.concise() ?? "Turn ended")
            case "permission_prompt", "elicitation_dialog", "elicitation_url_dialog", "toolpermission", "tool_permission":
                return event(.waitingForUser, payload.message?.nonEmpty?.concise() ?? "Needs approval")
            case "agent_needs_input":
                return event(.waitingForUser, payload.message?.nonEmpty?.concise() ?? "Waiting for input")
            default:
                return nil
            }
        case .stop, .sessionEnd:
            guard !nestedGrokTurnEnd || payload.hook == .sessionEnd else { return nil }
            if ["error", "failed", "failure", "aborted", "abort"].contains(normalized(payload.reason)) {
                return event(.failed, payload.error?.concise() ?? (payload.hook == .stop ? "Task failed" : "Session failed"))
            }
            let done = payload.hook == .stop ? payload.lastAssistantMessage?.nonEmpty?.concise() ?? "Task completed" : "Session ended"
            return event(.completed, done)
        case .stopFailure:
            return nestedGrokTurnEnd ? nil : event(.failed, stopFailureActivity(payload))
        case .stopCancelled:
            guard !nestedGrokTurnEnd else { return nil }
            return switch normalized(payload.reason) {
            case "max_turns": event(.failed, "Turn limit reached")
            case "no_progress": event(.failed, "Stopped: no progress")
            default: event(.completed, "Stopped")
            }
        case .subagentStart, .subagentStop:
            let started = payload.hook == .subagentStart
            // Grok fires these in the parent with the parent's id: keep it running, no fake child.
            if provider == .grok, payload.agentId == nil, parent == nil {
                return event(.running, started ? "Running subagents" : "Subagent completed")
            }
            guard started else { return event(.completed, "Subagent completed") }
            let role = payload.description ?? payload.agentType?.capitalized
            return event(.starting, "Subagent started", task: "\(role ?? provider.displayName) subagent")
        }
    }

    private static func toolEvent(_ payload: HookPayload, provider: AgentProvider, base: AgentEvent) -> AgentEvent {
        var event = base
        let done = payload.hook == .postToolUse
        let tool = toolID(payload.toolName)
        let display = displayName(ofTool: payload.toolName)
        let input = payload.toolInput
        let command = input?["command"]?.string
        let isEdit = ["apply_patch", "edit", "write", "multiedit", "notebookedit", "patch", "write_to_file",
                      "replace_file_content", "multi_replace_file_content", "search_replace"].contains(tool)
            || (provider == .antigravity && ["write_file", "edit_file"].contains(tool))
            || (provider == .geminiCLI && ["write_file", "replace"].contains(tool))
        if isEdit {
            event.file = input?.string("file_path", "filePath", "path") ?? command.flatMap(patchedFile)
        }
        event.state = done ? .running : isEdit ? .editing : .executingTool
        event.activity = switch (tool, done) {
        case ("update_plan", false): "Updating plan"
        case ("update_plan", true): "Plan updated"
        case ("create_goal", false): "Starting workflow"
        case ("create_goal", true): "Workflow started"
        case ("update_goal", false): "Updating workflow"
        case ("update_goal", true): "Workflow updated"
        case (_, true): isEdit ? "Finished editing" : "Finished \(display)"
        case _ where isEdit: event.file.map { "Editing \(URL(fileURLWithPath: $0).lastPathComponent)" } ?? "Editing files"
        case _ where display == "command" && command != nil: "Running \(command?.concise(76) ?? "")"
        default: "Using \(display)"
        }
        event.plan = codexPlan(input, tool: tool, at: base.timestamp)
        event.workflow = codexWorkflow(input, tool: tool, sessionId: base.sessionId)
        return event
    }

    private static func codexPlan(_ input: JSONValue?, tool: String?, at date: Date) -> AgentPlan? {
        guard tool == "update_plan", let entries = input?["plan"]?.array else { return nil }
        let steps = entries.enumerated().compactMap { index, entry -> AgentStep? in
            guard let title = entry["step"]?.string?.nonEmpty else { return nil }
            let status: StepStatus = switch normalized(entry["status"]?.string) {
            case "in_progress", "running": .inProgress
            case "completed", "complete", "done": .completed
            case "failed": .failed
            case "blocked": .blocked
            default: .pending
            }
            return AgentStep(id: "plan-step-\(index)", title: title, status: status)
        }
        guard !steps.isEmpty else { return nil }
        return AgentPlan(title: input?["title"]?.string?.nonEmpty, explanation: input?["explanation"]?.string?.nonEmpty,
                         steps: steps, updatedAt: date)
    }

    private static func codexWorkflow(_ input: JSONValue?, tool: String?, sessionId: String) -> WorkflowUpdate? {
        let id = input?.string("workflow_id", "id")?.nonEmpty ?? "goal:\(sessionId)"
        switch tool {
        case "create_goal":
            return WorkflowUpdate(id: id, title: input?["objective"]?.string?.nonEmpty ?? "Goal", status: .running)
        case "update_goal":
            let status: WorkflowStatus = switch input?["status"]?.string {
            case "complete", "completed": .completed
            case "blocked": .blocked
            case "failed": .failed
            case "waiting": .waiting
            default: .running
            }
            return WorkflowUpdate(id: id, status: status)
        default:
            return nil
        }
    }

    /// StopFailure: the rendered error the provider showed, else a friendly
    /// name for its error class so `rate_limit` never reaches the notch.
    private static func stopFailureActivity(_ payload: HookPayload) -> String {
        let classes = [
            "rate_limit": "Usage limit reached", "max_output_tokens": "Output limit reached",
            "authentication_failed": "Authentication failed", "invalid_request": "Invalid request",
            "server_error": "Server error", "overloaded": "Provider overloaded", "billing_error": "Billing error",
            "model_not_found": "Model not found", "oauth_org_not_allowed": "Organization not allowed",
            "account_on_hold": "Account on hold", "cloud_credential_error": "Cloud credential error",
        ]
        if let message = payload.lastAssistantMessage?.nonEmpty, classes[normalized(message) ?? ""] == nil {
            return message.concise()
        }
        return classes[normalized(payload.error) ?? ""] ?? payload.error?.concise() ?? "Turn failed"
    }

    private static func approvalActivity(_ toolName: String?) -> String {
        switch toolID(toolName) {
        case nil: "Needs approval"
        case "bash": "Needs command approval"
        case "apply_patch", "edit", "write": "Needs edit approval"
        case "askuserquestion": "Needs an answer"
        case "exitplanmode": "Needs plan approval"
        default: "Needs approval for \(displayName(ofTool: toolName))"
        }
    }

    // MARK: Answers

    /// Hooks that can block on a notch answer: approvals, elicitations, and
    /// Claude's interactive tools.
    private static func waitsForAnswer(_ payload: HookPayload, provider: AgentProvider) -> Bool {
        switch payload.hook {
        case .permissionRequest: provider.canAnswer
        case .elicitation: provider == .claudeCode
        case .preToolUse: provider == .claudeCode && ["askuserquestion", "exitplanmode"].contains(toolID(payload.toolName))
        default: false
        }
    }

    /// The notch prompt for a blocking hook, or nil when it cannot be shown
    /// faithfully and the provider's own prompt must stay authoritative.
    static func pendingReply(for payload: HookPayload) -> PendingReply? {
        let input = payload.toolInput
        switch (payload.hook, toolID(payload.toolName)) {
        case (.preToolUse, "askuserquestion"):
            let questions = (input?["questions"]?.array ?? []).compactMap { entry -> PromptQuestion? in
                guard let text = entry["question"]?.string, text.nonEmpty != nil else { return nil }
                let options = (entry["options"]?.array ?? []).compactMap { option in
                    (option.string ?? option.string("label", "title", "text")).flatMap { $0.nonEmpty == nil ? nil : PromptOption(label: $0) }
                }
                guard !options.isEmpty, options.count == entry["options"]?.array?.count,
                      Set(options.map(\.label)).count == options.count else { return nil }
                return PromptQuestion(text: text, header: entry["header"]?.string?.nonEmpty, options: options,
                                      allowsMultiple: entry["multiSelect"]?.bool ?? false)
            }
            guard (1...4).contains(questions.count), questions.count == input?["questions"]?.array?.count,
                  Set(questions.map(\.text)).count == questions.count else { return nil }
            return PendingReply(title: questions.count == 1 ? questions[0].text : "Answer \(questions.count) questions",
                                kind: .questions(questions))
        case (.preToolUse, "exitplanmode"):
            return PendingReply(title: "Exit plan mode and start editing?", kind: .plan(input?.string("plan", "allowedPrompts")))
        case (.elicitation, _):
            return PendingReply(title: (payload.message?.nonEmpty ?? payload.prompt?.nonEmpty ?? "Needs approval").concise(160),
                                kind: .elicitation)
        default:
            let command = input?["command"]?.string?.nonEmpty == nil ? nil : input?["command"]?.string
            let detail = command ?? input?.string("file_path", "filePath", "path")
                ?? payload.toolName.map { "Allow \(displayName(ofTool: $0))?" }
            return PendingReply(title: command == nil ? approvalActivity(payload.toolName) : "Allow this command?",
                                kind: .permission(detail: detail))
        }
    }

    /// The stdout JSON that delivers `decision` to the blocked provider hook.
    static func output(for decision: ReplyDecision, provider: AgentProvider, payload: HookPayload) -> Data {
        let allowed = decision == .allow
        let object: [String: Any]
        switch (provider, payload.hook, toolID(payload.toolName)) {
        case (_, .permissionRequest, _):
            let body: [String: Any] = allowed ? ["behavior": "allow"] : ["behavior": "deny", "message": "Denied from Agent Notch"]
            object = ["hookEventName": "PermissionRequest", "decision": body]
        case (.claudeCode, .preToolUse, "askuserquestion"):
            if case let .answers(answers) = decision, var input = payload.toolInput?.foundationObject as? [String: Any],
               validAnswers(answers, for: payload) {
                input["answers"] = answers.mapValues { $0.joined(separator: ", ") }
                object = ["hookEventName": "PreToolUse", "permissionDecision": "allow", "updatedInput": input]
            } else {
                object = ["hookEventName": "PreToolUse", "permissionDecision": "deny",
                          "permissionDecisionReason": "Denied from Agent Notch"]
            }
        case (.claudeCode, .preToolUse, "exitplanmode"):
            if allowed, let input = payload.toolInput?.foundationObject as? [String: Any] {
                object = ["hookEventName": "PreToolUse", "permissionDecision": "allow", "updatedInput": input]
            } else {
                object = ["hookEventName": "PreToolUse", "permissionDecision": "deny",
                          "permissionDecisionReason": "Plan approval denied from Agent Notch"]
            }
        case (.claudeCode, .elicitation, _):
            object = ["hookEventName": "Elicitation", "action": decision == .cancel ? "cancel" : "decline"]
        default:
            return HookRequest.passiveResponse(provider: provider.rawValue, event: nil)
        }
        let data = (try? JSONSerialization.data(withJSONObject: ["hookSpecificOutput": object], options: [.sortedKeys])) ?? Data("{}".utf8)
        return data + Data("\n".utf8)
    }

    /// Every question answered, only with offered labels, one each unless multi-select.
    private static func validAnswers(_ answers: [String: [String]], for payload: HookPayload) -> Bool {
        guard case let .questions(questions)? = pendingReply(for: payload)?.kind else { return false }
        return questions.allSatisfy { question in
            guard let selected = answers[question.text], !selected.isEmpty else { return false }
            let labels = Set(question.options.map(\.label))
            return selected.allSatisfy(labels.contains) && (question.allowsMultiple || selected.count == 1)
        }
    }

    // MARK: Text helpers

    /// `mcp__server__tool` → `tool`, lowercased.
    static func toolID(_ name: String?) -> String? {
        name.map { $0.components(separatedBy: "__").last?.lowercased() ?? $0.lowercased() }
    }

    static func displayName(ofTool name: String?) -> String {
        switch toolID(name) {
        case nil: "tool"
        case "bash", "shell", "run_shell_command", "run_terminal_command", "run_command": "command"
        case let tool?: tool.replacingOccurrences(of: "_", with: " ")
        }
    }

    private static func patchedFile(_ patch: String) -> String? {
        let prefixes = ["*** Update File: ", "*** Add File: ", "*** Delete File: "]
        return patch.split(whereSeparator: \.isNewline).lazy.compactMap { line in
            prefixes.first(where: line.hasPrefix).map { String(line.dropFirst($0.count)) }
        }.first
    }

    /// Grok wraps prompts in `<user_query>`; keep only the inner text.
    private static func unwrapGrokQuery(_ prompt: String) -> String {
        guard let open = prompt.range(of: "<user_query>", options: .caseInsensitive) else { return prompt }
        let close = prompt.range(of: "</user_query>", options: .caseInsensitive, range: open.upperBound..<prompt.endIndex)
        return String(prompt[open.upperBound..<(close?.lowerBound ?? prompt.endIndex)])
    }
}
