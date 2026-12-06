#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

if ! command -v rg >/dev/null 2>&1; then
  echo "repository check requires ripgrep (rg)" >&2
  exit 1
fi

required_files=(
  LICENSE
  README.md
  SECURITY.md
  CONTRIBUTING.md
  CHANGELOG.md
  THIRD_PARTY_NOTICES.md
  VERSION
  Resources/AgentsNotch.entitlements
  Resources/SparklePublicEDKey
  Package.resolved
  Casks/agent-notch.rb
  .github/workflows/ci.yml
  .github/workflows/release.yml
  .github/workflows/nightly.yml
)

for required_file in "${required_files[@]}"; do
  if [[ ! -s "$required_file" ]]; then
    echo "missing required public repository file: $required_file" >&2
    exit 1
  fi
done

if ! rg -q '^cask "agent-notch" do$' Casks/agent-notch.rb; then
  echo "Homebrew cask token must be agent-notch" >&2
  exit 1
fi
if ! rg -q '^  version "[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?"$' Casks/agent-notch.rb; then
  echo "Homebrew cask is missing a semantic version stanza" >&2
  exit 1
fi
if ! rg -q '^  sha256 "[0-9a-f]{64}"$' Casks/agent-notch.rb; then
  echo "Homebrew cask is missing a 64-character sha256 stanza" >&2
  exit 1
fi
if ! rg -q '^  auto_updates true$' Casks/agent-notch.rb; then
  echo "Homebrew cask must declare auto_updates because the app self-updates" >&2
  exit 1
fi
python3 - <<'PY'
import base64
from pathlib import Path
key = Path("Resources/SparklePublicEDKey").read_text().strip()
decoded = base64.b64decode(key)
if len(decoded) != 32:
    raise SystemExit("Resources/SparklePublicEDKey must decode to 32 bytes")
PY

for script in script/*.sh; do
  bash -n "$script"
  if [[ ! -x "$script" ]]; then
    echo "script is not executable: $script" >&2
    exit 1
  fi
done

for ignored_path in .build dist .firecrawl .grok; do
  if ! git check-ignore -q "$ignored_path/.agentnotch-ignore-check"; then
    echo "generated path is not ignored: $ignored_path" >&2
    exit 1
  fi
done

if git ls-files | grep -Eq '(^|/)(\.build|dist|\.firecrawl|\.grok)(/|$)'; then
  echo "generated build or scrape output is tracked" >&2
  exit 1
fi

if rg -n --hidden \
  -g '!.git/**' \
  -g '!.build/**' \
  -g '!dist/**' \
  -g '!.firecrawl/**' \
  '(AKIA[0-9A-Z]{16}|gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9_-]{20,}|xai-[A-Za-z0-9_-]{20,}|-----BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY-----)' \
  .; then
  echo "possible embedded credential found" >&2
  exit 1
fi

local_path_matches="$(
  rg -n --hidden \
    -g '!.git' \
    -g '!.git/**' \
    -g '!.build/**' \
    -g '!dist/**' \
    -g '!.firecrawl/**' \
    '/Users/[A-Za-z0-9._-]+' \
    . \
    | rg -v '/Users/(demo|me|example)(/|"|$)' \
    || true
)"
if [[ -n "$local_path_matches" ]]; then
  printf '%s\n' "$local_path_matches"
  echo "developer-specific absolute path found" >&2
  exit 1
fi

if rg -n --hidden \
  -g '!.git/**' \
  -g '!.build/**' \
  -g '!dist/**' \
  -g '!.firecrawl/**' \
  -g '*.swift' \
  -g '*.md' \
  -g '*.sh' \
  -g '*.yml' \
  -g '*.yaml' \
  -g '*.json' \
  -g '*.toml' \
  -g '*.rb' \
  '[[:blank:]]+$' \
  .; then
  echo "trailing whitespace found" >&2
  exit 1
fi

# UI code draws colours and type from Theme.swift. Raw white opacities,
# literal font sizes, and system hues drift into near-duplicate greys and
# one-off sizes, so they are allowed only in that file.
style_matches="$(
  rg -n \
    -g '*.swift' \
    -g '!Theme.swift' \
    '\.system\(size: *[0-9]|white\.opacity\(|Color\.accentColor|[(: ]\.(orange|green|red|blue)\b' \
    Sources/AgentsNotch/UI \
    || true
)"
if [[ -n "$style_matches" ]]; then
  printf '%s\n' "$style_matches"
  echo "raw colour or font size in UI code; use Palette / Fonts from Theme.swift" >&2
  exit 1
fi

# Guardrails against the shortcuts generated code reaches for. Each rule names
# the failure it prevents; fix the code rather than widening the pattern.
lint_failed=0
lint() {
  local message="$1"
  shift
  local matches
  matches="$(rg -n "$@" Sources Tests || true)"
  if [[ -n "$matches" ]]; then
    printf '%s\n' "$matches"
    echo "lint: $message" >&2
    lint_failed=1
  fi
}
lint "crash shortcuts: handle the failure instead of try!/as!/force unwrap/fatalError" \
  -P 'try!|as!|[\w)\]]!(\.|\s|\)|,|$)|\bfatalError\(|\bpreconditionFailure\('
lint "debug output left in: use os.Logger or remove it" -P '^\s*(print|debugPrint|dump|NSLog)\('
lint "unfinished stub" -P '\b(TODO|FIXME|HACK|XXX)\b|not implemented'
lint "swallowed error: an empty catch hides failures" -U 'catch\s*\{\s*\}'
lint "commented-out code: delete it, git remembers" \
  -P '^\s*//\s*(let|var|func|guard|return|import|self\.)\b'
lint "type erasure: keep concrete types (AnyView, as Any)" -P '\bAnyView\b|\bas Any\b'
lint "timing hack: wait on an event, not a clock" -P '\basyncAfter\(|Thread\.sleep|\busleep\('
lint "unsafe concurrency escape needs a justification comment on the line above" \
  -P --multiline '^(?!\s*///?.*\n)[^\n]*\n[^\n]*(@unchecked Sendable|nonisolated\(unsafe\))'
if rg -q -w protocol -g '*.swift' Sources; then
  python3 script/check_protocols.py || lint_failed=1
fi
long_files="$(find Sources Tests -name '*.swift' -exec awk 'END { if (NR > 400) print FILENAME ": " NR " lines" }' {} \;)"
if [[ -n "$long_files" ]]; then
  printf '%s\n' "$long_files"
  echo "lint: files stay under 400 lines; split by responsibility" >&2
  lint_failed=1
fi
long_lines="$(find Sources Tests -name '*.swift' -exec awk 'length > 150 { print FILENAME ":" FNR }' {} \;)"
if [[ -n "$long_lines" ]]; then
  printf '%s\n' "$long_lines"
  echo "lint: lines stay under 150 columns" >&2
  lint_failed=1
fi
if [[ "$lint_failed" -ne 0 ]]; then
  exit 1
fi

git diff --check
echo "Repository hygiene checks passed"
