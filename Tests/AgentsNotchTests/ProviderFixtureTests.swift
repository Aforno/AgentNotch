import AgentsNotchCore
import Foundation
import Testing
@testable import AgentsNotch

private let home = FileManager.default.temporaryDirectory.appendingPathComponent("fixtures-\(UUID().uuidString)")

/// A real hook payload captured from a provider release, scrubbed of personal data,
/// stored as `Fixtures/<provider>/<version>/<event>.json`. When a provider changes
/// its hook format, add a folder for the new version; Settings → Integrations offers
/// "Copy payload" for any hook the app could not read.
struct Fixture: CustomTestStringConvertible, Sendable {
    let path: String
    let payload: Data

    var provider: String { String(path.prefix { $0 != "/" }) }
    var testDescription: String { path }
    var request: HookRequest {
        HookRequest(provider: provider, event: nil, answer: false, parentPID: 0, environment: [:], payload: payload)
    }

    static let all: [Fixture] = {
        guard let root = Bundle.module.url(forResource: "Fixtures", withExtension: nil),
              let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        else { return [] }
        return files.compactMap { $0 as? URL }.filter { $0.pathExtension == "json" }.compactMap { url in
            let path = url.path.dropFirst(root.path.count + 1).dropLast(".json".count)
            return (try? Data(contentsOf: url)).map { Fixture(path: String(path), payload: $0) }
        }.sorted { $0.path < $1.path }
    }()

    /// The fixture at `provider/version/event`, without the extension.
    static func named(_ path: String) -> Fixture? { all.first { $0.path == path } }
}

struct ProviderFixtureTests {
    /// Guards the parameterized test below, which passes vacuously with no fixtures.
    @Test func fixturesAreBundled() {
        #expect(Set(Fixture.all.map(\.provider)) == ["claude-code", "cursor"])
    }

    @Test(arguments: Fixture.all)
    func everyCapturedPayloadIsReadable(_ fixture: Fixture) {
        let reading = HookMapper.read(fixture.request, home: home)
        #expect(reading.intake != nil)
        #expect(reading.unrecognized == nil)
    }

    /// The state and activity each captured payload shows. Nil state: the hook is read but shows nothing.
    @Test(arguments: [
        ("claude-code/2.1.337/SessionStart", AgentState.starting, nil),
        ("claude-code/2.1.337/UserPromptSubmit", .thinking, "Thinking"),
        ("claude-code/2.1.337/PreToolUse", .executingTool, "Running ls"),
        ("claude-code/2.1.337/PostToolUse", .running, "Finished command"),
        ("claude-code/2.1.337/Stop", .completed, "done"),
        ("claude-code/2.1.337/SessionEnd", .completed, "Session ended"),
        // Headless Cursor starts show only when the agent's argv says `--print`; tests have no process.
        ("cursor/2026.10.22/sessionStart", nil, nil),
        ("cursor/2026.10.22/preToolUse", .executingTool, "Running ls"),
        ("cursor/2026.10.22/postToolUse", .running, "Finished command"),
        ("cursor/2026.10.22/sessionEnd", .completed, "Session ended"),
    ] as [(String, AgentState?, String?)])
    func capturedPayloadsMap(path: String, state: AgentState?, activity: String?) throws {
        let fixture = try #require(Fixture.named(path), "Missing fixture \(path)")
        let event = HookMapper.intake(fixture.request, home: home)?.events.first
        #expect(event?.state == state)
        if let activity { #expect(event?.activity == activity) }
    }
}
