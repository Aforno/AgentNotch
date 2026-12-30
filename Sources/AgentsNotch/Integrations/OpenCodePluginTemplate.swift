import AgentsNotchCore
import Foundation

/// Owns the generated OpenCode bridge source so provider configuration logic
/// does not also contain a second implementation language inline.
enum OpenCodePluginTemplate {
    static let marker = "// Managed by Agent Notch."

    static func isOwned(_ data: Data) -> Bool {
        let source = String(decoding: data, as: UTF8.self)
        return source.contains(marker)
            && source.contains("export const AgentNotchPlugin")
    }

    static func data(socketURL: URL = HookSocket.defaultURL, answering: Bool = false) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let encodedSocketPath = try? encoder.encode(socketURL.path)
        let socketLiteral = encodedSocketPath.map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
        let encodedKeys = try? encoder.encode(HookRequest.environmentKeys.sorted())
        let envKeysLiteral = encodedKeys.map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        let answerLiteral = answering ? "true" : "false"
        let source = """
        \(marker)
        // Reinstall from Agent Notch instead of editing this generated bridge.
        const socketPath = \(socketLiteral)
        const answering = \(answerLiteral)
        const envKeys = \(envKeysLiteral)
        const maxPayloadBytes = \(HookRequest.maximumPayloadBytes)
        const answerTimeoutMs = \(HookRequest.answerTimeoutSeconds * 1_000)
        const textEncoder = new TextEncoder()
        const textDecoder = new TextDecoder()

        const capturedEnvironment = () => {
          const env = {}
          for (const key of envKeys) {
            const value = process.env[key]
            if (typeof value === "string") env[key] = value
          }
          return env
        }

        const encodeFrame = (payload, answer) => {
          const payloadBytes = textEncoder.encode(JSON.stringify(payload))
          if (payloadBytes.byteLength > maxPayloadBytes) return null
          const headerBytes = textEncoder.encode(JSON.stringify({
            provider: "opencode",
            answer,
            parentPID: process.pid,
            environment: capturedEnvironment(),
          }))
          const frame = new Uint8Array(9 + headerBytes.byteLength + payloadBytes.byteLength)
          const view = new DataView(frame.buffer)
          frame[0] = \(HookSocket.v2Magic)
          view.setUint32(1, headerBytes.byteLength, false)
          view.setUint32(5, payloadBytes.byteLength, false)
          frame.set(headerBytes, 9)
          frame.set(payloadBytes, 9 + headerBytes.byteLength)
          return frame
        }

        const emit = (payload) => {
          if (!payload?.session_id) return
          const frame = encodeFrame(payload, false)
          if (!frame) return
          let offset = 0
          let closed = false
          let timer = null
          const closeOnce = (socket) => {
            if (closed) return
            closed = true
            if (timer) { clearTimeout(timer); timer = null }
            try { socket?.end() } catch { /* already closed */ }
          }
          const flush = (socket) => {
            while (offset < frame.byteLength) {
              const written = socket.write(frame.subarray(offset))
              if (written <= 0) return false
              offset += written
            }
            return true
          }
          try {
            Bun.connect({
              unix: socketPath,
              socket: {
                open(socket) {
                  socket.unref()
                  timer = setTimeout(() => closeOnce(socket), 3000)
                  if (typeof timer.unref === "function") timer.unref()
                  flush(socket)
                },
                drain(socket) { flush(socket) },
                data(socket) { closeOnce(socket) },
                close() { closed = true; if (timer) { clearTimeout(timer); timer = null } },
                error(socket) { closeOnce(socket) },
                connectError() { closed = true; if (timer) { clearTimeout(timer); timer = null } },
              },
            }).then((socket) => { socket?.unref?.() }).catch(() => {})
          } catch {
            // Monitoring is passive and must never interrupt OpenCode.
          }
        }

        const ask = (payload) => new Promise((resolve) => {
          if (!payload?.session_id) { resolve(null); return }
          const frame = encodeFrame(payload, true)
          if (!frame) { resolve(null); return }
          let offset = 0
          let settled = false
          let totalBytes = 0
          let activeSocket = null
          const chunks = []
          const finish = (value) => {
            if (settled) return
            settled = true
            clearTimeout(timer)
            try { activeSocket?.end() } catch { /* already closed */ }
            resolve(value)
          }
          const flush = (socket) => {
            while (offset < frame.byteLength) {
              const written = socket.write(frame.subarray(offset))
              if (written <= 0) return false
              offset += written
            }
            return true
          }
          const timer = setTimeout(() => finish(null), answerTimeoutMs)
          try {
            Bun.connect({
              unix: socketPath,
              socket: {
                open(socket) {
                  activeSocket = socket
                  flush(socket)
                },
                drain(socket) { flush(socket) },
                data(_socket, chunk) {
                  const bytes = chunk instanceof Uint8Array ? chunk : new Uint8Array(chunk)
                  totalBytes += bytes.byteLength
                  if (totalBytes > maxPayloadBytes) { finish(null); return }
                  chunks.push(bytes)
                },
                close() {
                  try {
                    const merged = new Uint8Array(totalBytes)
                    let pos = 0
                    for (const part of chunks) { merged.set(part, pos); pos += part.byteLength }
                    const parsed = JSON.parse(textDecoder.decode(merged))
                    const behavior = parsed?.hookSpecificOutput?.decision?.behavior
                    finish(behavior === "allow" || behavior === "deny" ? behavior : null)
                  } catch {
                    finish(null)
                  }
                },
                error() { finish(null) },
                connectError() { finish(null) },
              },
            }).catch(() => finish(null))
          } catch {
            finish(null)
          }
        })

        const textFromParts = (parts) => (parts ?? [])
          .filter((part) => part?.type === "text" && typeof part.text === "string")
          .map((part) => part.text)
          .join("\\n")

        const errorMessage = (error) => error?.data?.message ?? error?.message ?? String(error ?? "OpenCode session failed")

        export const AgentNotchPlugin = async ({ directory }) => ({
          event: async ({ event }) => {
            const properties = event?.properties ?? {}
            const info = properties.info ?? {}
            const sessionID = properties.sessionID ?? info.id
            const cwd = info.directory ?? directory

            switch (event?.type) {
              case "session.created":
                emit({
                  session_id: sessionID,
                  cwd,
                  hook_event_name: "SessionStart",
                  timestamp: info.time?.created,
                  parent_session_id: info.parentID,
                })
                break
              case "session.status":
                if (properties.status?.type === "busy") {
                  emit({ session_id: sessionID, cwd, hook_event_name: "UserPromptSubmit" })
                }
                break
              case "session.idle":
                emit({ session_id: sessionID, cwd, hook_event_name: "Stop" })
                break
              case "session.error":
                emit({
                  session_id: sessionID,
                  cwd,
                  hook_event_name: "StopFailure",
                  error: errorMessage(properties.error),
                })
                break
              case "permission.replied":
                const permissionReply = properties.reply ?? properties.response
                emit({
                  session_id: sessionID,
                  cwd,
                  hook_event_name: permissionReply === "reject" || permissionReply === "deny"
                    ? "PermissionDenied"
                    : "UserPromptSubmit",
                })
                break
              case "question.asked":
                emit({
                  session_id: sessionID,
                  cwd,
                  hook_event_name: "Notification",
                  notification_type: "agent_needs_input",
                  message: properties.questions?.[0]?.question ?? "OpenCode needs input",
                })
                break
              case "question.replied":
              case "question.rejected":
                emit({ session_id: sessionID, cwd, hook_event_name: "UserPromptSubmit" })
                break
              case "message.part.updated":
                if (properties.part?.type === "tool" && properties.part.state?.status === "error") {
                  emit({
                    session_id: sessionID ?? properties.part.sessionID,
                    cwd,
                    hook_event_name: "PostToolUseFailure",
                    tool_name: properties.part.tool,
                    tool_input: properties.part.state.input,
                    error: properties.part.state.error,
                    timestamp: properties.part.state.time?.end,
                  })
                }
                break
            }
          },
          "chat.message": async (input, output) => {
            emit({
              session_id: input.sessionID,
              cwd: directory,
              hook_event_name: "UserPromptSubmit",
              prompt: textFromParts(output.parts),
            })
          },
          "permission.ask": async (input, output) => {
            const payload = {
              session_id: input.sessionID,
              cwd: directory,
              hook_event_name: "PermissionRequest",
              tool_name: input.type ?? input.permission ?? input.title,
              tool_input: input.metadata,
              timestamp: input.time?.created,
            }
            if (answering && output) {
              const decision = await ask(payload)
              if (decision) output.status = decision
              return
            }
            emit(payload)
          },
          "tool.execute.before": async (input, output) => {
            emit({
              session_id: input.sessionID,
              cwd: directory,
              hook_event_name: "PreToolUse",
              tool_name: input.tool,
              tool_input: output.args,
            })
          },
          "tool.execute.after": async (input) => {
            emit({
              session_id: input.sessionID,
              cwd: directory,
              hook_event_name: "PostToolUse",
              tool_name: input.tool,
              tool_input: input.args,
            })
          },
        })
        """
        return Data((source + "\n").utf8)
    }
}
