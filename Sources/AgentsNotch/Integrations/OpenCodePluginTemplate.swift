import AgentsNotchCore
import Foundation

/// Owns the generated OpenCode bridge source so provider configuration logic
/// does not also contain a second implementation language inline.
enum OpenCodePluginTemplate {
    static let marker = "// Managed by Agent Notch."

    private static let entrypoint = #"export default { id: "agentnotch", setup, server }"#

    static func isOwned(_ data: Data) -> Bool {
        let source = String(decoding: data, as: UTF8.self)
        guard source.contains(marker) else { return false }
        return source.contains("export const AgentNotchPlugin") || source.contains(entrypoint)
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
          try {
            const payloadBytes = textEncoder.encode(JSON.stringify(payload))
            if (payloadBytes.byteLength > maxPayloadBytes) return null
            const headerBytes = textEncoder.encode(JSON.stringify({
              provider: "opencode",
              answer,
              parentPID: process.pid,
              environment: capturedEnvironment(),
            }))
            if (headerBytes.byteLength > \(HookSocket.maximumHeaderBytes)) return null
            const frame = new Uint8Array(9 + headerBytes.byteLength + payloadBytes.byteLength)
            const view = new DataView(frame.buffer)
            frame[0] = \(HookSocket.v2Magic)
            view.setUint32(1, headerBytes.byteLength, false)
            view.setUint32(5, payloadBytes.byteLength, false)
            frame.set(headerBytes, 9)
            frame.set(payloadBytes, 9 + headerBytes.byteLength)
            return frame
          } catch {
            // Non-JSON tool metadata must not interrupt OpenCode or change a permission decision.
            return null
          }
        }

        // Send each session's frames in order. Never wait for a user's decision before sending
        // the next hook: that hook may be a Stop that releases the outstanding permission.
        const writes = new Map()
        const send = async (payload, answer) => {
          const session = payload?.session_id
          if (!session) return null
          // A queued submit must not appear newer than a later provider-stamped permission.
          payload.timestamp ??= Date.now()
          const frame = encodeFrame(payload, answer)
          if (!frame) return null
          const previous = writes.get(session)
          let written
          const pending = new Promise((resolve) => { written = resolve })
          writes.set(session, pending)
          const release = () => {
            if (writes.get(session) === pending) writes.delete(session)
            written()
          }
          if (previous) await previous

          return new Promise((resolve) => {
            let offset = 0
            let settled = false
            let totalBytes = 0
            let activeSocket = null
            const chunks = []
            const finish = (value) => {
              if (settled) return
              settled = true
              clearTimeout(timer)
              release()
              try { activeSocket?.end() } catch { /* already closed */ }
              resolve(value)
            }
            let timer = setTimeout(() => finish(null), 3000)
            const flush = (socket) => {
              if (settled || offset === frame.byteLength) return
              try {
                while (offset < frame.byteLength) {
                  const n = socket.write(frame.subarray(offset))
                  if (n < 0) { finish(null); return }
                  if (n === 0) return
                  offset += n
                }
                release()
                if (answer) {
                  clearTimeout(timer)
                  timer = setTimeout(() => finish(null), answerTimeoutMs)
                } else {
                  socket.unref()
                  timer.unref?.()
                }
              } catch {
                finish(null)
              }
            }
            try {
              Bun.connect({
                unix: socketPath,
                socket: {
                  open(socket) {
                    if (settled) { socket.end(); return }
                    activeSocket = socket
                    flush(socket)
                  },
                  drain: flush,
                  data(_socket, chunk) {
                    if (!answer) { finish(null); return }
                    totalBytes += chunk.byteLength
                    if (totalBytes > maxPayloadBytes) { finish(null); return }
                    chunks.push(new Uint8Array(chunk))
                  },
                  close() {
                    if (settled || !answer) { finish(null); return }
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
        }

        const emit = (payload) => { void send(payload, false) }

        const textFromParts = (parts) => (parts ?? [])
          .filter((part) => part?.type === "text" && typeof part.text === "string")
          .map((part) => part.text)
          .join("\\n")

        const errorMessage = (error) => error?.data?.message ?? error?.message ?? String(error ?? "OpenCode session failed")

        const server = async ({ directory }) => ({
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
              const decision = await send(payload, true)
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

        // Idle also follows failures, so only execution outcomes settle turns.
        const lifecycle = {
          "session.created": "SessionStart",
          "session.inbox.delivered": "UserPromptSubmit",
          "session.execution.started": "UserPromptSubmit",
          "session.execution.succeeded": "Stop",
          "session.execution.failed": "StopFailure",
          "session.execution.interrupted": "Interrupt",
          "session.deleted": "SessionEnd",
          "form.created": "Notification",
          "form.replied": "UserPromptSubmit",
          "form.cancelled": "UserPromptSubmit",
          "permission.replied": "UserPromptSubmit",
        }

        const observe = async (ctx, signal) => {
          const prompts = new Map()
          const types = [...Object.keys(lifecycle), "session.inbox.enqueued", "session.inbox.cancelled"]
          const stream = ctx.event.subscribe({ signal, types })
          for await (const event of stream) {
            const { type, data, created, location } = event
            if (signal.aborted) return
            if (location && (location.directory !== ctx.location.directory ||
                location.workspaceID !== ctx.location.workspaceID)) continue
            const session = data.sessionID ?? data.form?.sessionID
            if (!session || session === "global") continue
            // A queued follow-up must not retire an outstanding permission. Only delivery
            // starts the new prompt. Bound retained title text even if cancellation is lost.
            if (type === "session.inbox.enqueued" && data.item?.type === "user") {
              if (prompts.size >= 128) prompts.delete(prompts.keys().next().value)
              prompts.set(data.inboxID, data.item.payload.text.slice(0, 1024))
            }
            const prompt = prompts.get(data.inboxID)
            if (type === "session.inbox.cancelled" || type === "session.inbox.delivered") prompts.delete(data.inboxID)
            const hook = lifecycle[type]
            if (!hook || (type === "session.inbox.delivered" && prompt === undefined)) continue
            emit({
              session_id: session,
              cwd: data.location?.directory ?? location?.directory ?? ctx.location.directory,
              hook_event_name: type === "permission.replied" && data.reply === "reject" ? "PermissionDenied" : hook,
              timestamp: created,
              parent_session_id: data.parentID,
              prompt,
              reason: data.reason,
              error: data.error && errorMessage(data.error),
              notification_type: data.form && "agent_needs_input",
              message: data.form?.fields?.[0]?.title || data.form?.title,
            })
          }
        }

        const setup = async (ctx) => {
          const cwd = ctx.location.directory
          for (const phase of ["execute.before", "execute.after"]) {
            await ctx.tool.hook(phase, (event) => {
              const failed = event.status === "error"
              emit({
                session_id: event.sessionID, cwd,
                hook_event_name: phase === "execute.before" ? "PreToolUse" : failed ? "PostToolUseFailure" : "PostToolUse",
                tool_name: event.tool, tool_input: event.input, tool_call_id: event.id,
                error: failed ? errorMessage(event.error) : undefined,
              })
            })
          }
          await ctx.permission.hook("evaluate", async (event) => {
            // Evaluation also runs for pre-approved actions. Only participate in actual prompts.
            if (event.effect !== "ask") return
            const payload = {
              session_id: event.sessionID, cwd, hook_event_name: "PermissionRequest",
              tool_name: event.action, tool_input: event.metadata, tool_call_id: event.source?.id,
            }
            if (!answering) return emit(payload)
            const decision = await send(payload, true)
            if (decision) event.effect = decision
          })
          const controller = new AbortController()
          let retry
          const subscribe = async () => {
            try {
              await observe(ctx, controller.signal)
            } catch (error) {
              if (!controller.signal.aborted) console.warn("Agent Notch event subscription failed", error)
            }
            if (!controller.signal.aborted) retry = setTimeout(subscribe, 1000)
          }
          void subscribe()
          return () => {
            controller.abort()
            clearTimeout(retry)
          }
        }

        // OpenCode 1.18.29+ calls server(), while OpenCode 2 calls setup().
        \(entrypoint)
        """
        return Data((source + "\n").utf8)
    }
}
