import AgentsNotchCore
import Foundation
import Testing
@testable import AgentsNotch

struct HookPipelineCacheTests {
    private func tempDir(_ prefix: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))")
    }

    @Test func mayHoldMatchesOnlyHoldableEventsAndLargeToolInputSkipsUnusedBlobs() throws {
        func req(
            _ provider: String?, event: String? = nil, answer: Bool = true,
            env: [String: String] = [:], json: String
        ) -> HookRequest {
            HookRequest(provider: provider, event: event, answer: answer, parentPID: 0, environment: env, payload: Data(json.utf8))
        }
        #expect(!HookMapper.mayHold(req("claude-code", answer: false, json: #"{"hook_event_name":"PermissionRequest"}"#)))
        #expect(!HookMapper.mayHold(req("claude-code", event: HookRequest.probeEvent, json: "{}")))
        #expect(!HookMapper.mayHold(
            req("claude-code", env: ["GROK_HOOK_EVENT": "PermissionRequest"], json: #"{"hook_event_name":"PermissionRequest"}"#)
        ))
        #expect(!HookMapper.mayHold(req("cursor", json: #"{"hook_event_name":"PermissionRequest"}"#)))
        #expect(HookMapper.mayHold(req("codex", json: #"{"hook_event_name":"PermissionRequest","tool_name":"Bash"}"#)))
        #expect(HookMapper.mayHold(req("opencode", json: #"{"hook_event_name":"PermissionRequest","tool_name":"bash"}"#)))
        #expect(HookMapper.mayHold(req("claude-code", event: "PermissionRequest", json: #"{"session_id":"s"}"#)))
        #expect(HookMapper.mayHold(req("claude-code", json: #"{"hook_event_name":"Elicitation"}"#)))
        #expect(!HookMapper.mayHold(req("codex", json: #"{"hook_event_name":"Elicitation"}"#)))
        #expect(HookMapper.mayHold(req("claude-code", json: #"{"hook_event_name":"PreToolUse","tool_name":"AskUserQuestion"}"#)))
        #expect(HookMapper.mayHold(req("claude-code", json: #"{"hook_event_name":"PreToolUse","tool_name":"ExitPlanMode"}"#)))
        #expect(!HookMapper.mayHold(req("codex", json: #"{"hook_event_name":"PreToolUse","tool_name":"AskUserQuestion"}"#)))
        #expect(!HookMapper.mayHold(req("claude-code", json: #"{"hook_event_name":"PostToolUse","tool_name":"AskUserQuestion"}"#)))
        #expect(!HookMapper.mayHold(req("claude-code", json: #"{"hook_event_name":"Stop"}"#)))

        let bigContent = String(repeating: "x", count: 262_144)
        let writeJSON = #"""
        {"hook_event_name":"PreToolUse","session_id":"s","tool_name":"Write",
         "tool_input":{"content":"\#(bigContent)","file_path":"/tmp/a.swift","extra":[1,2,3]}}
        """#
        let writeReq = req("claude-code", json: writeJSON)
        #expect(!HookMapper.mayHold(writeReq))
        let customOrigin = AgentOrigin(bundleIdentifier: "com.mitchellh.ghostty", processIdentifier: 999)
        let read = HookMapper.read(writeReq, home: tempDir("nomap"), precomputedOrigin: customOrigin)
        let intake = try #require(read.intake)
        #expect(intake.events.first?.file == "/tmp/a.swift")
        #expect(intake.events.first?.origin == customOrigin)
        #expect(intake.payload.toolInput?["content"] == nil)

        let planJSON = #"""
        {"hook_event_name":"PreToolUse","session_id":"s","tool_name":"ExitPlanMode",
         "tool_input":{"plan":"Step 1","customField":42}}
        """#
        let planIntake = try #require(HookMapper.intake(req("claude-code", json: planJSON), home: tempDir("plan")))
        #expect(planIntake.payload.toolInput?["customField"] == .number(42))
        let output = HookMapper.output(for: .allow, provider: .claudeCode, payload: planIntake.payload)
        let parsed = try #require(try JSONSerialization.jsonObject(with: output) as? [String: Any])
        let hookOut = try #require(parsed["hookSpecificOutput"] as? [String: Any])
        let updated = try #require(hookOut["updatedInput"] as? [String: Any])
        #expect(updated["customField"] as? Int == 42)
    }

    @Test func hookInstallerScopesAnswerFlagToBlockingHooksAndCachesGrokInstall() async throws {
        let dir = tempDir("inst")
        defer { try? FileManager.default.removeItem(at: dir) }
        let bundleRelay = dir.appendingPathComponent("bundle/agentnotch-hook")
        try FileManager.default.createDirectory(at: bundleRelay.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: bundleRelay)
        let installer = HookInstaller(home: dir, bundledRelay: bundleRelay)

        try await installer.install(.codex, answering: true)
        let codexData = try Data(contentsOf: AgentProvider.codex.hooksURL(home: dir))
        let codexRoot = try #require(try JSONSerialization.jsonObject(with: codexData) as? [String: Any])
        let codexHooks = try #require(codexRoot["hooks"] as? [String: [[String: [[String: Any]]]]])
        for (event, groups) in codexHooks {
            let cmd = try #require(groups.first?["hooks"]?.first?["command"] as? String)
            #expect(cmd.contains("--answer") == (event == "PermissionRequest"), "Codex \(event)")
        }

        try await installer.install(.claudeCode, answering: true)
        let claudeData = try Data(contentsOf: AgentProvider.claudeCode.hooksURL(home: dir))
        let claudeRoot = try #require(try JSONSerialization.jsonObject(with: claudeData) as? [String: Any])
        let claudeHooks = try #require(claudeRoot["hooks"] as? [String: [[String: Any]]])
        for (event, groups) in claudeHooks {
            for group in groups {
                let handlers = try #require(group["hooks"] as? [[String: Any]])
                for handler in handlers {
                    let args = try #require(handler["args"] as? [String])
                    let isAsync = try #require(handler["async"] as? Bool)
                    #expect(args.contains("--answer") == !isAsync, "Claude \(event)")
                    if event != "PermissionRequest", event != "Elicitation", event != "PreToolUse" {
                        #expect(!args.contains("--answer") && isAsync, "Claude passive \(event)")
                    }
                }
            }
        }

        try await installer.prepareRelay()
        #expect(try await installer.refresh(.codex, answering: false, syncRelay: false))
        let codexPassiveData = try Data(contentsOf: AgentProvider.codex.hooksURL(home: dir))
        let codexPassive = try #require(try JSONSerialization.jsonObject(with: codexPassiveData) as? [String: Any])
        let permGroups = try #require((codexPassive["hooks"] as? [String: Any])?["PermissionRequest"] as? [[String: Any]])
        let permHandlers = try #require(permGroups.first?["hooks"] as? [[String: Any]])
        let permCmd = try #require(permHandlers.first?["command"] as? String)
        #expect(!permCmd.contains("--answer"))

        #expect(!HookInstaller.isGrokInstalled(home: dir))
        try await installer.install(.grok, answering: false)
        #expect(HookInstaller.isGrokInstalled(home: dir))
        try await installer.uninstall(.grok)
        #expect(!HookInstaller.isGrokInstalled(home: dir))
    }

    @Test func codexTitleIncrementalAppendTruncationAndRotation() throws {
        let dir = tempDir("codexidx")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let index = dir.appendingPathComponent("session_index.jsonl")

        try Data("{\"id\":\"s1\",\"thread_name\":\"First\"}\n{\"id\":\"s2\",\"thread_name\":".utf8).write(to: index)
        #expect(ProviderContext.codexTitle("s1", home: dir) == "First")
        #expect(ProviderContext.codexTitle("s2", home: dir) == nil)

        let handle = try FileHandle(forWritingTo: index)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\"Second\"}\n{\"id\":\"s3\",\"thread_name\":\"Third\"}\n".utf8))
        try handle.close()
        #expect(ProviderContext.codexTitle("s1", home: dir) == "First")
        #expect(ProviderContext.codexTitle("s2", home: dir) == "Second")
        #expect(ProviderContext.codexTitle("s3", home: dir) == "Third")

        try Data("{\"id\":\"s1\",\"thread_name\":\"Truncated\"}\n".utf8).write(to: index)
        #expect(ProviderContext.codexTitle("s1", home: dir) == "Truncated")
        #expect(ProviderContext.codexTitle("s3", home: dir) == nil)

        try Data("{\"id\":\"s4\",\"thread_name\":\"Rotated\"}\n".utf8).write(to: index, options: .atomic)
        #expect(ProviderContext.codexTitle("s1", home: dir) == nil)
        #expect(ProviderContext.codexTitle("s4", home: dir) == "Rotated")
    }

    @Test func codexTitleLazyColdMissAndAppendUpdateAcrossLargeIndex() throws {
        let dir = tempDir("codexlazy")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let index = dir.appendingPathComponent("session_index.jsonl")

        var blob = Data()
        blob.reserveCapacity(1_500_000)
        blob.append(Data("{\"id\":\"early-session\",\"thread_name\":\"Early Title\"}\n".utf8))
        let filler = Data("{\"id\":\"other-session-0000\",\"thread_name\":\"Unrelated thread entry with padding text\"}\n".utf8)
        for _ in 0..<15_000 { blob.append(filler) }
        try blob.write(to: index)

        // Cold untitled miss scans bytes without parsing unrelated JSON lines, then caches nil.
        #expect(ProviderContext.codexTitle("live-session", home: dir) == nil)
        #expect(ProviderContext.codexTitle("live-session", home: dir) == nil)
        // A second session queried on the same unchanged file preserves the first cached entry.
        #expect(ProviderContext.codexTitle("early-session", home: dir) == "Early Title")
        #expect(ProviderContext.codexTitle("live-session", home: dir) == nil)

        // Appending a usable title resolves the previously cached miss incrementally; unusable titles don't clobber.
        let handle = try FileHandle(forWritingTo: index)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"id\":\"live-session\",\"thread_name\":\"Real Title\"}\n".utf8))
        try handle.write(contentsOf: Data("{\"id\":\"early-session\",\"thread_name\":\"Untitled task\"}\n".utf8))
        try handle.close()
        #expect(ProviderContext.codexTitle("live-session", home: dir) == "Real Title")
        #expect(ProviderContext.codexTitle("early-session", home: dir) == "Early Title")

        // Appending > 64 KiB at once still finds newly appended titles via backward scan.
        let jump = try FileHandle(forWritingTo: index)
        try jump.seekToEnd()
        for _ in 0..<1_000 { try jump.write(contentsOf: filler) }
        try jump.write(contentsOf: Data("{\"id\":\"live-session\",\"thread_name\":\"After Jump\"}\n".utf8))
        try jump.close()
        #expect(ProviderContext.codexTitle("live-session", home: dir) == "After Jump")
    }

    @Test func codexReviewerNegativeCachePicksUpAppendedTurnContext() throws {
        let dir = tempDir("codexrev")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let transcript = dir.appendingPathComponent("transcript.jsonl")
        try Data("{\"type\":\"response_item\",\"payload\":\"init\"}\n".utf8).write(to: transcript)

        func send(_ event: String, turn: String = "t1", reviewer: String = "") throws -> HookIntake {
            let json = #"""
            {"hook_event_name":"\#(event)","session_id":"s","turn_id":"\#(turn)",
             "transcript_path":"\#(transcript.path)","tool_name":"Bash","approvals_reviewer":"\#(reviewer)"}
            """#
            let req = HookRequest(provider: "codex", event: nil, answer: true, parentPID: 0, environment: [:], payload: Data(json.utf8))
            return try #require(HookMapper.intake(req, home: dir))
        }

        _ = try send("PreToolUse")
        _ = try send("PreToolUse")
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd()
        let autoReview = "{\"type\":\"turn_context\",\"payload\":{\"turn_id\":\"t1\",\"approvals_reviewer\":\"auto_review\"}}\n"
        try handle.write(contentsOf: Data(autoReview.utf8))
        try handle.close()
        _ = try send("PreToolUse")
        #expect(try send("PermissionRequest").events.isEmpty)

        let handle2 = try FileHandle(forWritingTo: transcript)
        try handle2.seekToEnd()
        try handle2.write(contentsOf: Data("{\"type\":\"turn_context\",\"payload\":{\"turn_id\":\"t2\"}}\n".utf8))
        try handle2.close()
        _ = try send("PreToolUse", turn: "t2")
        #expect(try send("PermissionRequest", turn: "t2").prompt != nil)

        // A turn_context with no reviewer is provisional, just like a missing context.
        let update = try FileHandle(forWritingTo: transcript)
        try update.seekToEnd()
        try update.write(contentsOf: Data(autoReview.replacingOccurrences(of: "t1", with: "t2").utf8))
        try update.close()
        #expect(try send("PermissionRequest", turn: "t2").events.isEmpty)
    }

    @Test func grokCachesSubagentSummaryAndSelectsNewestValidWorkflow() throws {
        let dir = tempDir("grokcache")
        defer { try? FileManager.default.removeItem(at: dir) }
        let bucket = dir.appendingPathComponent(".grok/sessions/%2Frepo")
        let parent = bucket.appendingPathComponent("parent1")
        let sub = parent.appendingPathComponent("subagents/child1")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data(#"{"parent_session_id":"parent1","description":"Explorer"}"#.utf8)
            .write(to: sub.appendingPathComponent("meta.json"))
        let summaryURL = parent.appendingPathComponent("summary.json")
        try Data(#"{"generated_title":"Initial Grok Task"}"#.utf8).write(to: summaryURL)

        let older = parent.appendingPathComponent("workflows/run-old")
        let newer = parent.appendingPathComponent("workflows/run-new")
        let broken = parent.appendingPathComponent("workflows/run-broken")
        for run in [older, newer, broken] { try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true) }
        let oldState = older.appendingPathComponent("state.json")
        let newState = newer.appendingPathComponent("state.json")
        let brokenState = broken.appendingPathComponent("state.json")
        try Data(#"{"state":{"run_id":"old","name":"Old","status":"running"}}"#.utf8).write(to: oldState)
        try Data(#"{"state":{"run_id":"new","name":"New","status":"completed"}}"#.utf8).write(to: newState)
        try Data("{ invalid json".utf8).write(to: brokenState)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: oldState.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000)], ofItemAtPath: newState.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 3_000)], ofItemAtPath: brokenState.path)

        let childReq = HookRequest(
            provider: "grok", event: "PreToolUse", answer: false, parentPID: 0, environment: [:],
            payload: Data(#"{"session_id":"child1","workspace_root":"/repo","cwd":"/repo","tool_name":"Read"}"#.utf8)
        )
        let childIntake = try #require(HookMapper.intake(childReq, home: dir))
        #expect(childIntake.payload.parentSessionId == "parent1")
        #expect(childIntake.payload.description == "Explorer")
        #expect(childIntake.events.first?.task == "Initial Grok Task")

        try Data(#"{"generated_title":"Updated Grok Task Title"}"#.utf8).write(to: summaryURL, options: .atomic)
        let childIntake2 = try #require(HookMapper.intake(childReq, home: dir))
        #expect(childIntake2.events.first?.task == "Updated Grok Task Title")

        let parentStop = HookRequest(
            provider: "grok", event: "Stop", answer: false, parentPID: 0, environment: [:],
            payload: Data(#"{"session_id":"parent1","cwd":"/repo"}"#.utf8)
        )
        let stopIntake = try #require(HookMapper.intake(parentStop, home: dir))
        #expect(stopIntake.events.last?.workflow?.id == "new")
    }

    @Test func grokSubagentMissingCacheRecoversAfterTTLWhenMetaArrivesInExistingParent() throws {
        let dir = tempDir("grokttl")
        defer { try? FileManager.default.removeItem(at: dir) }
        let parent = dir.appendingPathComponent(".grok/sessions/%2Frepo/parent1")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let payload = HookPayload(
            sessionId: "latechild", cwd: "/repo", workspaceRoot: "/repo", hookEventName: "PreToolUse", toolName: "Read"
        )
        // First lookup caches `.missing` while meta.json does not exist yet.
        let initial = ProviderContext.resolve(payload, provider: .grok, home: dir, now: 100, subagentMissingTTL: 4)
        #expect(initial.parentSessionId == nil)

        // Writing meta.json inside the existing parent does not touch the bucket directory's mtime.
        let sub = parent.appendingPathComponent("subagents/latechild")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data(#"{"parent_session_id":"parent1","description":"LateWorker"}"#.utf8)
            .write(to: sub.appendingPathComponent("meta.json"))

        // Within TTL, negative cache suppresses rescan; once TTL elapses, meta.json is discovered.
        let withinTTL = ProviderContext.resolve(payload, provider: .grok, home: dir, now: 102, subagentMissingTTL: 4)
        #expect(withinTTL.parentSessionId == nil)
        let afterTTL = ProviderContext.resolve(payload, provider: .grok, home: dir, now: 105, subagentMissingTTL: 4)
        #expect(afterTTL.parentSessionId == "parent1" && afterTTL.agentRole == "LateWorker")
    }
}
