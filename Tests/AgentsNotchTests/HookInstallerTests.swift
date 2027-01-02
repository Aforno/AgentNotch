import AgentsNotchCore
import Foundation
import Testing
@testable import AgentsNotch

struct HookInstallerTests {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("installer-\(UUID().uuidString)")
    let installer: HookInstaller

    init() throws {
        let relay = home.appendingPathComponent("bundle/agentnotch-hook")
        try FileManager.default.createDirectory(at: relay.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: relay)
        installer = HookInstaller(home: home, bundledRelay: relay)
    }

    private func settings(_ provider: AgentProvider) throws -> [String: Any] {
        let data = try Data(contentsOf: provider.hooksURL(home: home))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func writeSettings(_ provider: AgentProvider, _ json: String) throws {
        let url = provider.hooksURL(home: home)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)
    }

    @Test func installKeepsTheUsersOwnHooksAndUninstallRemovesOnlyOurs() async throws {
        try writeSettings(.claudeCode, #"{"model":"opus","hooks":{"Stop":[{"hooks":[{"type":"command","command":"say done"}]}]}}"#)
        try await installer.install(.claudeCode, answering: false)
        #expect(try installer.isInstalled(.claudeCode))
        let installed = try settings(.claudeCode)
        #expect(installed["model"] as? String == "opus")
        let stop = try #require((installed["hooks"] as? [String: Any])?["Stop"] as? [[String: Any]])
        #expect(stop.count == 2)
        #expect(FileManager.default.isExecutableFile(atPath: installer.relay.path))

        try await installer.uninstall(.claudeCode)
        #expect(!(try installer.isInstalled(.claudeCode)))
        let hooks = try #require(try settings(.claudeCode)["hooks"] as? [String: Any])
        #expect(hooks.keys.sorted() == ["Stop"])
    }

    @Test func codexRefreshReplacesOnlyTheLegacyRelay() async throws {
        let legacy = home.appendingPathComponent(".agentsnotch/bin/agentsnotch-hook").path
        try writeSettings(.codex, #"{"hooks":{"Stop":[{"hooks":[{"command":"'\#(legacy)'"},{"command":"'\#(legacy)' custom"}]}]}}"#)
        #expect(try await installer.refresh(.codex, answering: false))
        let hooks = try #require(try settings(.codex)["hooks"] as? [String: Any])
        let groups = try #require(hooks["Stop"] as? [[String: Any]])
        let commands = groups.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }.compactMap { $0["command"] as? String }
        #expect(commands == ["'\(legacy)' custom", "'\(installer.relay.path)' '--provider' 'codex'"])
    }

    @Test func reinstallingIsANoOp() async throws {
        try await installer.install(.codex, answering: true)
        let url = AgentProvider.codex.hooksURL(home: home)
        let first = try Data(contentsOf: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: url.path)
        try await installer.install(.codex, answering: true)
        #expect(try Data(contentsOf: url) == first)
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date == Date(timeIntervalSince1970: 1_000))
    }

    @Test func answerModeSplitsClaudePreToolUse() async throws {
        try await installer.install(.claudeCode, answering: true)
        let hooks = try #require(try settings(.claudeCode)["hooks"] as? [String: Any])
        let preToolUse = try #require(hooks["PreToolUse"] as? [[String: Any]])
        #expect(preToolUse.compactMap { $0["matcher"] as? String } == ["^(?!AskUserQuestion$|ExitPlanMode$).*",
                                                                       "AskUserQuestion|ExitPlanMode"])
        let blocking = try #require((preToolUse[1]["hooks"] as? [[String: Any]])?.first)
        #expect(blocking["async"] as? Bool == false)
        #expect((blocking["args"] as? [String])?.contains("--answer") == true)
    }

    @Test func claudeRefreshEnablesInterruptOnlyAfterUpgrade() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let launcher = home.appendingPathComponent(".local/bin/claude")
        let versions = home.appendingPathComponent(".local/share/claude/versions")
        try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: versions, withIntermediateDirectories: true)
        try await installer.install(.claudeCode, answering: false)
        for version in ["2.1.334", "2.1.335"] {
            let binary = versions.appendingPathComponent(version)
            try Data().write(to: binary)
            try FileManager.default.createSymbolicLink(at: launcher, withDestinationURL: binary)
            #expect(try await installer.refresh(.claudeCode, answering: false))
            let hooks = try #require(try settings(.claudeCode)["hooks"] as? [String: Any])
            #expect((hooks["Interrupt"] != nil) == (version == "2.1.335"))
            #expect(hooks["Stop"] != nil)
            try FileManager.default.removeItem(at: launcher)
        }
    }

    @Test func claudeRefreshAddsOnePassiveInterruptAndKeepsCustomHooks() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try writeSettings(.claudeCode, #"""
        {"model":"opus","hooks":{
          "Stop":[{"hooks":[{"type":"command","command":"\#(installer.relay.path)","args":["--provider","claude-code"]}]}],
          "Interrupt":[{"matcher":"user","hooks":[{"type":"command","command":"say stopped"}]}]
        }}
        """#)
        for answering in [false, true] {
            #expect(try await installer.refresh(.claudeCode, answering: answering))
            let root = try settings(.claudeCode)
            #expect(root["model"] as? String == "opus")
            let groups = try #require((root["hooks"] as? [String: Any])?["Interrupt"] as? [[String: Any]])
            #expect(groups.count == 2)
            #expect(groups.first?["matcher"] as? String == "user")
            #expect(groups.last?["matcher"] == nil)
            let handlers = groups.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
            #expect(handlers.compactMap { $0["command"] as? String } == ["say stopped", installer.relay.path])
            #expect(handlers.last?["args"] as? [String] == ["--provider", "claude-code"])
            #expect(handlers.last?["async"] as? Bool == true)
            #expect(handlers.last?["timeout"] as? Int == 5)
        }
        try await installer.uninstall(.claudeCode)
        let hooks = try #require(try settings(.claudeCode)["hooks"] as? [String: [[String: Any]]])
        #expect(hooks["Interrupt"]?.count == 1)
        #expect(hooks["Interrupt"]?.first?["matcher"] as? String == "user")
    }

    @Test func openCodePluginReflectsAnswerMode() async throws {
        let url = AgentProvider.openCode.hooksURL(home: home)
        let socket = home.appendingPathComponent(".agentnotch/agent.sock")
        let legacy = "// Managed by Agent Notch.\nexport const AgentNotchPlugin = async () => ({})"
        try writeSettings(.openCode, legacy)
        #expect(try await installer.refresh(.openCode, answering: false))
        let passive = try Data(contentsOf: url)
        #expect(passive == OpenCodePluginTemplate.data(socketURL: socket, answering: false))
        #expect(try await installer.refresh(.openCode, answering: true))
        let interactive = try Data(contentsOf: url)
        #expect(interactive != passive)
        #expect(interactive == OpenCodePluginTemplate.data(socketURL: socket, answering: true))
    }

    @Test func grokBuildRefreshesLegacyDesktopHooksAndIgnoresDuplicateTerminalCallbacks() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let desktop = home.appendingPathComponent(".cursor/hooks.json")
        try FileManager.default.createDirectory(at: desktop.deletingLastPathComponent(), withIntermediateDirectories: true)
        let legacy = #"{"version":1,"hooks":{"stop":[{"command":"say done"},{"command":"'\#(installer.relay.path)' '--provider' 'cursor'"}]}}"#
        try Data(legacy.utf8).write(to: desktop)
        #expect(try installer.isInstalled(.grok))
        #expect(!HookInstaller.isGrokInstalled(home: home))
        let callback = HookRequest(provider: "cursor", event: "stop", answer: false, parentPID: 0,
                                   environment: ["GROK_HOOK_EVENT": "Stop"], payload: Data(#"{"session_id":"s"}"#.utf8))
        #expect(HookMapper.intake(callback, home: home)?.events.first?.sessionId == "grok:s")

        #expect(try await installer.refresh(.grok, answering: false))
        #expect(installer.detectedProviders() == [.grok])
        #expect(HookInstaller.isGrokInstalled(home: home))
        #expect(HookMapper.intake(callback, home: home) == nil)
        func desktopHooks() throws -> [String: [[String: Any]]] {
            let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: desktop)) as? [String: Any])
            #expect(root["version"] as? Int == 1)
            return try #require(root["hooks"] as? [String: [[String: Any]]])
        }
        let hooks = try desktopHooks()
        #expect(hooks["stop"]?.count == 2)
        #expect(hooks["subagentStart"]?.first?["command"] as? String == "'\(installer.relay.path)' '--provider' 'cursor'")
        try await installer.uninstall(.grok)
        #expect(try !installer.isInstalled(.grok))
        #expect(try await installer.refresh(.grok, answering: false) == false)
        #expect(try desktopHooks()["stop"]?.compactMap { $0["command"] as? String } == ["say done"])
    }

    @Test @MainActor func startupMigratesTerminalOnlyGrokOnceAndKeepsDesktopHooks() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let terminal = AgentProvider.grok.hooksURL(home: home)
        try writeSettings(.grok, #"{"hooks":{"Stop":[{"hooks":[{"command":"'\#(installer.relay.path)' '--provider' 'grok'"}]}]}}"#)
        let desktop = home.appendingPathComponent(".cursor/hooks.json")
        try FileManager.default.createDirectory(at: desktop.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"version":1,"hooks":{"stop":[{"command":"say done"}]}}"#.utf8).write(to: desktop)

        let integrations = Integrations(installer: installer)
        await integrations.refreshAll(answering: false)
        #expect(integrations.status(of: .grok) == .awaitingEvent)
        let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: desktop)) as? [String: Any])
        let hooks = try #require(root["hooks"] as? [String: [[String: Any]]])
        #expect(hooks["stop"]?.compactMap { $0["command"] as? String } == [
            "say done", "'\(installer.relay.path)' '--provider' 'cursor'",
        ])

        let stamp = Date(timeIntervalSince1970: 1_000)
        for url in [terminal, desktop] {
            try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: url.path)
        }
        await integrations.refreshAll(answering: false)
        for url in [terminal, desktop] {
            #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date == stamp)
        }
    }

    @Test(arguments: [".cursor/hooks.json", ".grok/hooks/agentnotch.json"])
    func grokRemovalCleansHealthyFileAndReportsBrokenSibling(brokenPath: String) async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try await installer.install(.grok, answering: false)
        let broken = home.appendingPathComponent(brokenPath)
        let healthySpec = try #require(AgentProvider.grok.hookSpecs.first { $0.path != brokenPath })
        let healthy = home.appendingPathComponent(healthySpec.path)
        let original = try Data(contentsOf: broken)
        let malformed = Data("{".utf8)
        try malformed.write(to: broken)

        await #expect(throws: HookInstaller.Failure.self) { try await installer.uninstall(.grok) }
        #expect(try Data(contentsOf: broken) == malformed)
        let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: healthy)) as? [String: Any])
        #expect((root["hooks"] as? [String: Any])?.isEmpty == true)

        try original.write(to: broken)
        try await installer.uninstall(.grok)
        #expect(try !installer.isInstalled(.grok))
    }

    @Test func malformedDesktopHooksPreventPartialGrokBuildInstall() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let desktop = home.appendingPathComponent(".cursor/hooks.json")
        try FileManager.default.createDirectory(at: desktop.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{".utf8).write(to: desktop)
        await #expect(throws: HookInstaller.Failure.self) { try await installer.install(.grok, answering: false) }
        #expect(!FileManager.default.fileExists(atPath: AgentProvider.grok.hooksURL(home: home).path))
    }

    @Test func refreshLeavesUninstalledProvidersAlone() async throws {
        #expect(try await installer.refresh(.grok, answering: false) == false)
        #expect(!FileManager.default.fileExists(atPath: AgentProvider.grok.hooksURL(home: home).path))
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".cursor/hooks.json").path))
    }

    @Test func detectedProvidersMatchExistingConfigDirectories() throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".cursor"), withIntermediateDirectories: true)
        #expect(installer.detectedProviders() == [.claudeCode, .grok])
    }

    @Test(arguments: ["config", "antigravity", "antigravity-cli", "antigravity-ide"])
    func antigravityDoesNotImplyGeminiCLI(directory: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".gemini/\(directory)"), withIntermediateDirectories: true)
        #expect(installer.detectedProviders() == [.antigravity])
        try writeSettings(.geminiCLI, "{}")
        #expect(installer.detectedProviders() == [.antigravity, .geminiCLI])
    }

    @Test func antigravityRefreshAddsOnePassiveStartAndLeavesLegacyGeminiAlone() async throws {
        defer { try? FileManager.default.removeItem(at: home) }
        try writeSettings(.geminiCLI, #"{"model":{"name":"custom"}}"#)
        try await installer.install(.geminiCLI, answering: false)
        let legacy = AgentProvider.geminiCLI.hooksURL(home: home)
        let original = try Data(contentsOf: legacy)
        #expect(try await installer.refresh(.antigravity, answering: false) == false)

        let command = "'\(installer.relay.path)' '--provider' 'antigravity' '--event'"
        try writeSettings(.antigravity, #"""
        {"custom":{"Stop":[{"type":"command","command":"say done"}]},
         "agentnotch":{"PreInvocation":[{"type":"command","command":"\#(command) 'PreInvocation'"}]}}
        """#)
        for _ in 0..<2 { #expect(try await installer.refresh(.antigravity, answering: true)) }
        let hooks = try #require(try settings(.antigravity)["agentnotch"] as? [String: [[String: Any]]])
        #expect(hooks.keys.sorted() == ["PostToolUse", "PreInvocation", "SessionStart", "Stop"])
        for name in ["SessionStart", "PreInvocation", "Stop"] {
            #expect(hooks[name]?.compactMap { $0["command"] as? String } == ["\(command) '\(name)'"])
        }
        let group = try #require(hooks["PostToolUse"]?.first)
        #expect(group["matcher"] as? String == ".*")
        #expect((group["hooks"] as? [[String: Any]])?.first?["command"] as? String == "\(command) 'PostToolUse'")
        try await installer.uninstall(.antigravity)
        #expect(try settings(.antigravity).keys.sorted() == ["custom"])
        #expect(try Data(contentsOf: legacy) == original)
        #expect(try installer.isInstalled(.geminiCLI))
    }

    @Test func relaySelfTestReportsMissingExecutable() {
        let missing = home.appendingPathComponent("missing-relay")
        if case .passed = Integrations.runRelayTest(relay: missing, provider: .codex) {
            Issue.record("Expected failure for missing relay")
        }
    }

    @Test func malformedSettingsAreNeverOverwritten() async throws {
        try writeSettings(.geminiCLI, "{ not json")
        await #expect(throws: HookInstaller.Failure.self) { try await installer.install(.geminiCLI, answering: false) }
        #expect(try Data(contentsOf: AgentProvider.geminiCLI.hooksURL(home: home)) == Data("{ not json".utf8))
    }

    @Test func refreshUpgradesEscapedLegacyCommandAndPreservesForeignHandlers() async throws {
        let path = installer.relay.path
        let userCommands = ["echo '\(path)'", "'\(path)' --provider 'cursor'"]
        let commands = ["'\(path)' --provider 'codex'"] + userCommands
        let group = ["hooks": commands.map { ["type": "command", "command": $0] }]
        let legacy = try JSONSerialization.data(withJSONObject: ["hooks": ["Stop": [group]]], options: .prettyPrinted)
        #expect(!String(decoding: legacy, as: UTF8.self).contains(path))
        try writeSettings(.codex, String(decoding: legacy, as: UTF8.self))
        #expect(try await installer.refresh(.codex, answering: false))
        #expect(FileManager.default.isExecutableFile(atPath: path))
        try await installer.uninstall(.codex)
        let hooks = try #require(try settings(.codex)["hooks"] as? [String: [[String: [[String: String]]]]])
        #expect(hooks["Stop"]?.first?["hooks"]?.compactMap { $0["command"] } == userCommands)
        #expect(!(try installer.isInstalled(.codex)))
    }

    @Test func invalidEventShapePreservesOriginalBytes() async throws {
        let json = #"{"model":"opus","hooks":{"Stop":{"command":"say done"}}}"#
        try writeSettings(.claudeCode, json)
        await #expect(throws: HookInstaller.Failure.self) { try await installer.install(.claudeCode, answering: false) }
        #expect(try Data(contentsOf: AgentProvider.claudeCode.hooksURL(home: home)) == Data(json.utf8))
    }

    @Test func blockedPluginRemovalIsReported() async throws {
        try await installer.install(.openCode, answering: false)
        let directory = AgentProvider.openCode.hooksURL(home: home).deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory) }
        await #expect(throws: (any Error).self) { try await installer.uninstall(.openCode) }
        #expect(try installer.isInstalled(.openCode))
    }

    @Test func concurrentSettingsEditSurvivesReplacementAndRemoval() throws {
        let url = AgentProvider.grok.hooksURL(home: home)
        let original = Data("{}".utf8)
        let edited = #"{"version":1,"hooks":{}}"#
        try writeSettings(.grok, edited)
        for replacement: Data? in [Data("new settings".utf8), nil] {
            #expect(throws: HookInstaller.Failure.self) { try HookInstaller.replace(at: url, original: original, updated: replacement) }
            #expect(try Data(contentsOf: url) == Data(edited.utf8))
        }
    }

    @Test func unreadableSettingsCannotBeReplacedInAWritableDirectory() async throws {
        let url = AgentProvider.grok.hooksURL(home: home)
        let original = #"{"custom":"keep"}"#
        try writeSettings(.grok, original)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        await #expect(throws: (any Error).self) { try await installer.install(.grok, answering: false) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #expect(try Data(contentsOf: url) == Data(original.utf8))
    }
}
