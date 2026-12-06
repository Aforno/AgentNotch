import AgentsNotchCore
import Darwin
import Foundation

// A dumb pipe: forward stdin to the app and print whatever it answers. When the
// app is unreachable, print the provider's passive response so hooks never block.

signal(SIGPIPE, SIG_IGN)

let arguments = CommandLine.arguments
func argument(_ flag: String) -> String? {
    arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
}

let provider = argument("--provider")
let event = argument("--event")
let answer = arguments.contains("--answer")
/// Consume all input so providers can finish writing even when the payload exceeds the cap.
func readPayload() -> Data? {
    var data = Data()
    while let chunk = try? FileHandle.standardInput.read(upToCount: 65_536), !chunk.isEmpty {
        let remaining = HookRequest.maximumPayloadBytes + 1 - data.count
        data.append(chunk.prefix(remaining))
    }
    return data.count <= HookRequest.maximumPayloadBytes ? data : nil
}

var output = HookRequest.passiveResponse(provider: provider, event: event)
if let input = readPayload() {
    let request = HookRequest(
        provider: provider,
        event: event,
        answer: answer,
        parentPID: getppid(),
        environment: ProcessInfo.processInfo.environment,
        payload: input
    )
    let socketURL = argument("--socket").map(URL.init(fileURLWithPath:)) ?? HookSocket.defaultURL
    if let reply = HookSocket.send(request, to: socketURL, timeout: answer ? HookRequest.answerTimeoutSeconds : 3),
       !reply.isEmpty || provider == "claude-code" {
        output = reply
    }
}
FileHandle.standardOutput.write(output)
