#!/usr/bin/env bash
# Install smoke test: a fresh Claude Code profile adds this checkout as a marketplace, installs
# GameForge, and checks what Claude Code itself reports: the plugin is enabled and, where the CLI
# has `plugin details`, its skill, agent and hook-event counts match the filesystem. Then it runs the
# installed SessionStart and PreToolUse commands exactly as hooks.json declares them, in a Godot
# fixture. No credentials needed: nothing here calls a model.
#
# Usage: bash tests/install-smoke.sh   (needs `claude` on PATH)
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PROFILE=$(mktemp -d "${TMPDIR:-/tmp}/gameforge-profile.XXXXXX")
FIXTURE=$(mktemp -d "${TMPDIR:-/tmp}/gameforge-fixture.XXXXXX")
trap 'rm -rf "$PROFILE" "$FIXTURE"' EXIT
fail() { echo "FAIL $*" >&2; exit 1; }

export HOME=$PROFILE USERPROFILE=$PROFILE
echo "Claude Code $(claude --version)"
claude plugin marketplace add "$REPO"
claude plugin install gameforge@alterlab-gameforge
LIST=$(claude plugin list)
printf '%s\n' "$LIST" | grep -q 'gameforge@alterlab-gameforge' || fail "plugin not listed after install"
printf '%s\n' "$LIST" | grep -A4 'gameforge@alterlab-gameforge' | grep -qi 'enabled' || fail "plugin installed but not enabled"
ROOT=$(printf '%s\n' "$LIST" | grep -A4 'gameforge@alterlab-gameforge' | sed -n 's/^ *Read from: *//p' | head -n 1)
[ -n "$ROOT" ] || ROOT=$REPO
[ -f "$ROOT/hooks/hooks.json" ] || fail "installed plugin root $ROOT has no hooks/hooks.json"
echo "installed, enabled, read from $ROOT"

read -r SKILLS AGENTS EVENTS < <(python3 - "$REPO" <<'PY'
import json, pathlib, sys
r = pathlib.Path(sys.argv[1])
print(len(list(r.glob("skills/*/*/SKILL.md"))), len(list(r.glob("agents/*.md"))),
      len(json.loads((r / "hooks/hooks.json").read_text(encoding="utf-8"))["hooks"]))
PY
)
if claude plugin details --help >/dev/null 2>&1; then
  DETAILS=$(claude plugin details gameforge@alterlab-gameforge)
  for want in "Skills ($SKILLS)" "Agents ($AGENTS)" "Hooks ($EVENTS)"; do
    printf '%s\n' "$DETAILS" | grep -qF "$want" || fail "Claude Code reports no '$want': $(printf '%s\n' "$DETAILS" | grep -E 'Skills|Agents|Hooks')"
  done
  echo "Claude Code loads $SKILLS skills, $AGENTS agents, $EVENTS hook events"
else
  echo "this CLI has no 'plugin details'; inventory check skipped"
fi

# Run hook commands the way Claude Code does: the command string from hooks.json, with
# CLAUDE_PLUGIN_ROOT and CLAUDE_PROJECT_DIR set and the event JSON on stdin.
hook_cmd() {
  python3 - "$ROOT" "$1" "${2:-}" <<'PY'
import json, pathlib, sys
cfg = json.loads((pathlib.Path(sys.argv[1]) / "hooks/hooks.json").read_text(encoding="utf-8"))
for group in cfg["hooks"][sys.argv[2]]:
    if sys.argv[3] in ("", group.get("matcher", "")):
        print(group["hooks"][0]["command"]); break
PY
}
cd "$FIXTURE"
git init -q && git config user.email smoke@example.com && git config user.name smoke
printf 'config_version=5\n[application]\nconfig/features=PackedStringArray("4.7")\n' > project.godot
CMD=$(hook_cmd SessionStart)
OUT=$(printf '{"source":"startup","session_id":"smoke"}' | CLAUDE_PLUGIN_ROOT=$ROOT CLAUDE_PROJECT_DIR=$FIXTURE sh -c "$CMD")
printf '%s\n' "$OUT" | grep -q 'Engine: Godot 4.7 -> route engine questions to /gameforge:game-godot-specialist' \
  || fail "SessionStart briefing missing the engine line: $OUT"
echo "SessionStart: $(printf '%s\n' "$OUT" | head -n 2 | tr '\n' ' ')"

head -c $((21 * 1024 * 1024)) /dev/zero > raw.bin
CMD=$(hook_cmd PreToolUse Bash)
OUT=$(printf '{"tool_name":"Bash","tool_input":{"command":"git add -A && git commit -m \\"feat: raw\\""}}' \
  | CLAUDE_PLUGIN_ROOT=$ROOT CLAUDE_PROJECT_DIR=$FIXTURE sh -c "$CMD")
printf '%s\n' "$OUT" | grep -q '"permissionDecision":"deny"' || fail "PreToolUse did not deny a raw 21 MB commit: $OUT"
echo "PreToolUse: denies git add -A && git commit of a raw 21 MB file"
echo "install smoke test passed"
