#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RELAY="${AGENTNOTCH_RELAY:-$HOME/.agentnotch/bin/agentnotch-hook}"
FIXTURES_DIR="$ROOT_DIR/Tests/AgentsNotchTests/Fixtures"
SESSION_ID="sim-$(date +%s)"

usage() {
  cat <<'EOF'
Usage: ./script/simulate_notch.sh <scenario>

Replays scrubbed test fixtures or synthetic hook payloads through the local
agentnotch-hook relay so every notch presentation can be inspected visually.

Scenarios:
  fixtures    Replay all scrubbed fixtures in Tests/AgentsNotchTests/Fixtures/
  running     Start an active Claude Code session running a tool
  permission  Open a blocking permission prompt (requires Answer from the notch)
  plan        Open a blocking ExitPlanMode prompt
  questions   Open a blocking AskUserQuestion prompt
  finished    Start and complete a top-level session (triggers the Finished pill)
  failed      Start and fail a top-level session
  subagent    Start a parent session with an active child subagent
  queue       Open two concurrent blocking permission prompts to test paging

Environment:
  AGENTNOTCH_RELAY   Path to agentnotch-hook (default: ~/.agentnotch/bin/agentnotch-hook)
EOF
}

if [[ $# -ne 1 ]]; then
  usage
  exit 1
fi

if [[ ! -x "$RELAY" ]]; then
  echo "Relay not found or not executable at: $RELAY" >&2
  echo "Launch Agent Notch and install a provider, or set AGENTNOTCH_RELAY." >&2
  exit 1
fi

send_hook() {
  local provider="$1"
  local answer_flag="${2:-}"
  if [[ "$answer_flag" == "--answer" ]]; then
    "$RELAY" --provider "$provider" --answer
  else
    "$RELAY" --provider "$provider"
  fi
}

case "$1" in
  fixtures)
    find "$FIXTURES_DIR" -name '*.json' | sort | while IFS= read -r file; do
      rel="${file#"$FIXTURES_DIR"/}"
      provider="${rel%%/*}"
      echo "Replaying $rel ($provider)"
      send_hook "$provider" < "$file" >/dev/null
      sleep 0.4
    done
    ;;
  running)
    send_hook claude-code >/dev/null <<EOF
{"hook_event_name":"UserPromptSubmit","session_id":"$SESSION_ID","cwd":"/Users/demo/AgentNotch","prompt":"Refactor notch layout"}
EOF
    send_hook claude-code >/dev/null <<EOF
{"hook_event_name":"PreToolUse","session_id":"$SESSION_ID","cwd":"/Users/demo/AgentNotch","tool_name":"Bash","tool_input":{"command":"swift test"}}
EOF
    echo "Sent active session $SESSION_ID"
    ;;
  permission)
    send_hook claude-code >/dev/null <<EOF
{"hook_event_name":"UserPromptSubmit","session_id":"$SESSION_ID","cwd":"/Users/demo/AgentNotch","prompt":"Clean build directory"}
EOF
    echo "Waiting for notch reply on $SESSION_ID..."
    send_hook claude-code --answer <<EOF
{"hook_event_name":"PermissionRequest","session_id":"$SESSION_ID","cwd":"/Users/demo/AgentNotch","tool_name":"Bash","tool_input":{"command":"rm -rf .build"}}
EOF
    ;;
  plan)
    send_hook claude-code >/dev/null <<EOF
{"hook_event_name":"UserPromptSubmit","session_id":"$SESSION_ID","cwd":"/Users/demo/AgentNotch","prompt":"Plan release automation"}
EOF
    echo "Waiting for plan reply on $SESSION_ID..."
    send_hook claude-code --answer <<EOF
{"hook_event_name":"PreToolUse","session_id":"$SESSION_ID","cwd":"/Users/demo/AgentNotch","tool_name":"ExitPlanMode","tool_input":{"plan":"1. Add tests\n2. Update docs\n3. Tag release"}}
EOF
    ;;
  questions)
    send_hook claude-code >/dev/null <<EOF
{"hook_event_name":"UserPromptSubmit","session_id":"$SESSION_ID","cwd":"/Users/demo/AgentNotch","prompt":"Configure storage"}
EOF
    echo "Waiting for question reply on $SESSION_ID..."
    send_hook claude-code --answer <<EOF
{"hook_event_name":"PreToolUse","session_id":"$SESSION_ID","cwd":"/Users/demo/AgentNotch","tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Which database should we use?","header":"Storage","multiSelect":false,"options":[{"label":"SQLite"},{"label":"Postgres"}]}]}}
EOF
    ;;
  finished)
    send_hook claude-code >/dev/null <<EOF
{"hook_event_name":"UserPromptSubmit","session_id":"$SESSION_ID","cwd":"/Users/demo/AgentNotch","prompt":"Run verification"}
EOF
    sleep 0.5
    send_hook claude-code >/dev/null <<EOF
{"hook_event_name":"Stop","session_id":"$SESSION_ID","cwd":"/Users/demo/AgentNotch","last_assistant_message":"All checks passed."}
EOF
    echo "Completed session $SESSION_ID"
    ;;
  failed)
    send_hook claude-code >/dev/null <<EOF
{"hook_event_name":"UserPromptSubmit","session_id":"$SESSION_ID","cwd":"/Users/demo/AgentNotch","prompt":"Deploy preview"}
EOF
    sleep 0.5
    send_hook claude-code >/dev/null <<EOF
{"hook_event_name":"StopFailure","session_id":"$SESSION_ID","cwd":"/Users/demo/AgentNotch","error":"server_error"}
EOF
    echo "Failed session $SESSION_ID"
    ;;
  subagent)
    send_hook claude-code >/dev/null <<EOF
{"hook_event_name":"UserPromptSubmit","session_id":"$SESSION_ID","cwd":"/Users/demo/AgentNotch","prompt":"Audit hooks"}
EOF
    send_hook claude-code >/dev/null <<EOF
{"hook_event_name":"SubagentStart","session_id":"$SESSION_ID","agent_id":"reviewer","agent_type":"code-reviewer","cwd":"/Users/demo/AgentNotch"}
EOF
    echo "Started parent $SESSION_ID with child reviewer"
    ;;
  queue)
    for n in 1 2; do
      id="${SESSION_ID}-${n}"
      send_hook claude-code >/dev/null <<EOF
{"hook_event_name":"UserPromptSubmit","session_id":"$id","cwd":"/Users/demo/repo-$n","prompt":"Task $n"}
EOF
      send_hook claude-code --answer <<EOF &
{"hook_event_name":"PermissionRequest","session_id":"$id","cwd":"/Users/demo/repo-$n","tool_name":"Bash","tool_input":{"command":"echo task-$n"}}
EOF
    done
    echo "Queued two blocking prompts; waiting for replies..."
    wait
    ;;
  -h|--help|help)
    usage
    ;;
  *)
    echo "Unknown scenario: $1" >&2
    usage
    exit 1
    ;;
esac
