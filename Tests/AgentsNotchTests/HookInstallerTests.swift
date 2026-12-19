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

    @Test func openCodePluginReflectsAnswerMode() async throws {
        let url = AgentProvider.openCode.hooksURL(home: home)
        try await installer.install(.openCode, answering: false)
        #expect(try String(contentsOf: url, encoding: .utf8).contains("const answering = false"))
        try await installer.install(.openCode, answering: true)
        let source = try String(contentsOf: url, encoding: .utf8)
        #expect(source.contains("const answering = true"))
        #expect(source.contains("\"--answer\""))
    }

    @Test func refreshLeavesUninstalledProvidersAlone() async throws {
        #expect(try await installer.refresh(.cursor, answering: false) == false)
        #expect(!FileManager.default.fileExists(atPath: AgentProvider.cursor.hooksURL(home: home).path))
    }

    @Test func detectedProvidersMatchExistingConfigDirectories() throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".cursor"), withIntermediateDirectories: true)
        #expect(installer.detectedProviders() == [.claudeCode, .cursor])
    }

    @Test func relaySelfTestVerifiesExecutableAndPassiveOutput() throws {
        let missing = home.appendingPathComponent("missing-relay")
        if case .failed = Integrations.runRelayTest(relay: missing, provider: .codex) {
            // Expected failure when relay is absent.
        } else {
            Issue.record("Expected failure for missing relay")
        }

        let relay = home.appendingPathComponent("ok-relay")
        try Data("#!/bin/sh\ncat >/dev/null\nprintf '{}\\n'\n".utf8).write(to: relay)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: relay.path)
        if case .passed = Integrations.runRelayTest(relay: relay, provider: .codex) {
            // Expected success when relay returns the provider's passive response.
        } else {
            Issue.record("Expected relay self-test to pass")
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
        let url = AgentProvider.cursor.hooksURL(home: home)
        let original = Data("{}".utf8)
        let edited = #"{"version":1,"hooks":{}}"#
        try writeSettings(.cursor, edited)
        for replacement: Data? in [Data("new settings".utf8), nil] {
            #expect(throws: HookInstaller.Failure.self) { try HookInstaller.replace(at: url, original: original, updated: replacement) }
            #expect(try Data(contentsOf: url) == Data(edited.utf8))
        }
    }

    @Test func unreadableSettingsCannotBeReplacedInAWritableDirectory() async throws {
        let url = AgentProvider.cursor.hooksURL(home: home)
        let original = #"{"custom":"keep"}"#
        try writeSettings(.cursor, original)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        await #expect(throws: (any Error).self) { try await installer.install(.cursor, answering: false) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #expect(try Data(contentsOf: url) == Data(original.utf8))
    }
}
