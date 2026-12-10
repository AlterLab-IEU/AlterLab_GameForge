#!/usr/bin/env bash
# GameForge hook test suite.
# Runs every hook under POSIX sh against fixture projects and checks its output.
# Each case runs three times, once per JSON parser in lib/common.sh: whatever the caller's
# PATH offers (usually jq), python3 without jq, and the sed-only fallback.
#
# Usage: bash tests/hooks.test.sh [-v]
# GF_TEST_PARSERS="full" (or "python", "fallback") limits the run to those parsers.

set -u
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
HOOKS="$REPO/hooks"
VERBOSE=${1:-}
PASS=0; FAIL=0; SKIP=0
WORK=$(mktemp -d "${TMPDIR:-/tmp}/gameforge-hooks.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

# Git for Windows turns `ln -s` into a copy unless asked for native symlinks, and the symlink
# cases need real ones. Where the platform cannot make them, those cases are skipped and counted.
export MSYS="${MSYS:+$MSYS }winsymlinks:nativestrict"
ln -s "$WORK" "$WORK/.symlink-probe" 2>/dev/null
CAN_SYMLINK=no; [ -L "$WORK/.symlink-probe" ] && CAN_SYMLINK=yes

# make_bin <dir> <tool...>: a PATH directory holding only the named tools.
# Each entry is a two-line script that execs the real binary, not a symlink: Git for Windows
# turns `ln -s` into a copy, and a copied sh.exe or git.exe cannot load the DLLs that sit
# next to the original, so every hook run from that PATH would silently print nothing.
#
# Every tool except the shells runs with the caller's PATH. The hook itself still sees only this
# directory, so parser isolation holds, but a tool that is itself a wrapper which runs "the next
# <tool> on PATH" (hosted Claude Code sessions put an rm guard first on PATH) finds the real
# binary instead of this shim, which would exec the wrapper again forever.
SH_PATH=$(command -v sh)
CALLER_PATH=$(printf '%s' "$PATH" | sed "s/'/'\\\\''/g")
make_bin() {
  local dir=$1 tool p; shift
  mkdir -p "$dir"
  for tool in "$@"; do
    p=$(command -v "$tool" 2>/dev/null) || continue
    case "$p" in /*) ;; *) continue ;; esac   # shell builtins such as printf have no path
    case "$tool" in
      sh|dash|bash) printf '#!%s\nexec '\''%s'\'' "$@"\n' "$SH_PATH" "$p" > "$dir/$tool" ;;
      *) printf '#!%s\nPATH='\''%s'\'' exec '\''%s'\'' "$@"\n' "$SH_PATH" "$CALLER_PATH" "$p" > "$dir/$tool" ;;
    esac
    chmod +x "$dir/$tool"
  done
}
CORE_TOOLS="sh dash bash cat sed awk grep tr head tail wc date ls mkdir mv rm find dirname basename git env sort cut uniq touch"
# shellcheck disable=SC2086
make_bin "$WORK/fallback-bin" $CORE_TOOLS           # no jq, no python3: the sed fallback
# shellcheck disable=SC2086
make_bin "$WORK/python-bin" $CORE_TOOLS python3     # no jq: the python3 parser

ok()   { PASS=$((PASS + 1)); [ -n "$VERBOSE" ] && echo "  ok   $1"; return 0; }
skip() { SKIP=$((SKIP + 1)); echo "  skip $1"; return 0; }
bad()  { FAIL=$((FAIL + 1)); echo "  FAIL $1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; return 0; }

# run_hook <mode> <hook> <dir> <json>  -> stdout of the hook
# Modes: full (the caller's PATH, usually jq), python (python3, no jq), fallback (neither).
run_hook() {
  local mode=$1 hook=$2 dir=$3 json=$4
  if [ "$mode" = full ]; then
    (cd "$dir" && printf '%s' "$json" | env CLAUDE_PLUGIN_ROOT="$REPO" CLAUDE_PROJECT_DIR="$dir" ${EXTRA_ENV:-} sh "$HOOKS/$hook" 2>&1)
  else
    (cd "$dir" && printf '%s' "$json" | env -i HOME="$HOME" PATH="$WORK/$mode-bin" CLAUDE_PLUGIN_ROOT="$REPO" CLAUDE_PROJECT_DIR="$dir" ${EXTRA_ENV:-} sh "$HOOKS/$hook" 2>&1)
  fi
}

# Data reaches python3 on stdin, never argv: on Windows, MSYS rewrites POSIX-looking
# arguments for native programs (/tmp/x becomes C:/Users/.../Temp/x), so a path passed
# as an argument no longer matches CLAUDE_PROJECT_DIR. Bytes in and out, so neither the
# console code page nor CRLF translation can touch the data.
py_json_get() {   # py_json_get <key> <key>... < json  -> value at that path, or nothing
  python3 -c '
import json, sys
d = json.load(sys.stdin.buffer)
for k in sys.argv[1:]:
    d = d[k]
sys.stdout.buffer.write(str(d).encode("utf-8"))
' "$@" 2>/dev/null
}
expect_empty()    { [ -z "$2" ] && ok "$1" || bad "$1" "expected no output, got: $(printf '%s' "$2" | head -c 300)"; }
expect_contains() { case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "expected to contain [$3], got: $(printf '%s' "$2" | head -c 400)" ;; esac; }
expect_json()     { printf '%s' "$2" | python3 -c 'import json,sys; json.load(sys.stdin.buffer)' 2>/dev/null && ok "$1" || bad "$1" "invalid JSON: $(printf '%s' "$2" | head -c 300)"; }
expect_decision() {
  local got
  got=$(printf '%s' "$2" | py_json_get hookSpecificOutput permissionDecision)
  [ "$got" = "$3" ] && ok "$1" || bad "$1" "expected decision $3, got [${got:-none}] from: $(printf '%s' "$2" | head -c 300)"
}
# Tool events as Claude Code sends them: raw UTF-8 JSON (no \u escapes) on stdin.
tool_ev() {   # tool_ev <Tool> <field> <value> <extra tool_input fields as JSON>
  printf '%s' "$3" | python3 -c '
import json, sys
ev = {"tool_name": sys.argv[1], "tool_input": {sys.argv[2]: sys.stdin.buffer.read().decode("utf-8")}}
ev["tool_input"].update(json.loads(sys.argv[3]))
sys.stdout.buffer.write(json.dumps(ev, ensure_ascii=False).encode("utf-8"))
' "$1" "$2" "$4"
}
bash_ev() { tool_ev Bash command "$1" '{}'; }
file_ev() { tool_ev Edit file_path "$1" '{"old_string":"a","new_string":"b"}'; }

new_dir() { local d="$WORK/$1-$RANDOM$RANDOM"; mkdir -p "$d"; printf '%s' "$d"; }
git_init() { git -C "$1" init -q && git -C "$1" config user.email t@t && git -C "$1" config user.name t && git -C "$1" commit -q --allow-empty -m "chore: init"; }

fixture() {
  local kind=$1 d
  d=$(new_dir "$kind")
  case "$kind" in
    empty) ;;
    godot) printf 'config_version=5\n[application]\nconfig/features=PackedStringArray("4.5", "Forward Plus")\n' > "$d/project.godot" ;;
    unity) mkdir -p "$d/ProjectSettings" "$d/Assets/Scripts"; printf 'm_EditorVersion: 6000.2.6f1\nm_EditorVersionWithRevision: x\n' > "$d/ProjectSettings/ProjectVersion.txt" ;;
    unreal) printf '{\n  "FileVersion": 3,\n  "EngineAssociation": "5.6",\n  "Modules": []\n}\n' > "$d/Shooter.uproject" ;;
    threejs) printf '{\n  "dependencies": {\n    "three": "^0.181.0"\n  }\n}\n' > "$d/package.json" ;;
    r3f) printf '{\n  "dependencies": {\n    "@react-three/fiber": "^9.4.0",\n    "three": "^0.181.0"\n  }\n}\n' > "$d/package.json" ;;
    phaser) printf '{ "dependencies": { "phaser": "^4.0.0" } }\n' > "$d/package.json" ;;
    littlejs) printf '{ "dependencies": { "littlejsengine": "^1.29.1" } }\n' > "$d/package.json" ;;
    kaboom) printf '{ "dependencies": { "kaboom": "^3000.1.17" } }\n' > "$d/package.json" ;;
    plainweb) printf '{ "dependencies": { "react": "^19.0.0" } }\n' > "$d/package.json" ;;
  esac
  printf '%s' "$d"
}

for MODE in ${GF_TEST_PARSERS:-full python fallback}; do
  echo "[$MODE parser]"
  EXTRA_ENV=""

  # --- session-start -------------------------------------------------------------
  d=$(fixture empty);    expect_empty    "session-start: silent in empty non-game dir" "$(run_hook $MODE session-start.sh "$d" '{"source":"startup"}')"
  d=$(fixture plainweb); expect_empty    "session-start: silent in non-game web app" "$(run_hook $MODE session-start.sh "$d" '{"source":"startup"}')"
  d=$(fixture godot);    out=$(run_hook $MODE session-start.sh "$d" '{"source":"startup"}')
  expect_contains "session-start: detects Godot version" "$out" "Engine: Godot 4.5"
  expect_contains "session-start: routes Godot specialist" "$out" "/gameforge:game-godot-specialist"
  d=$(fixture unity);    expect_contains "session-start: detects Unity version" "$(run_hook $MODE session-start.sh "$d" '{"source":"startup"}')" "Unity 6000.2.6f1"
  d=$(fixture unreal);   expect_contains "session-start: detects Unreal version" "$(run_hook $MODE session-start.sh "$d" '{"source":"startup"}')" "Unreal Engine 5.6"
  d=$(fixture threejs);  out=$(run_hook $MODE session-start.sh "$d" '{"source":"startup"}')
  expect_contains "session-start: detects Three.js version" "$out" "Three.js 0.181.0"
  expect_contains "session-start: routes Three.js specialist" "$out" "game-threejs-specialist"
  d=$(fixture r3f);      expect_contains "session-start: detects R3F" "$(run_hook $MODE session-start.sh "$d" '{"source":"startup"}')" "React Three Fiber 9.4.0 / three 0.181.0"
  d=$(fixture phaser);   expect_contains "session-start: routes 2D web specialist" "$(run_hook $MODE session-start.sh "$d" '{"source":"startup"}')" "game-web2d-specialist"
  d=$(fixture littlejs); expect_contains "session-start: detects LittleJS" "$(run_hook $MODE session-start.sh "$d" '{"source":"startup"}')" "LittleJS 1.29.1 -> route engine questions to /gameforge:game-web2d-specialist"
  d=$(fixture kaboom);   expect_contains "session-start: flags legacy Kaboom" "$(run_hook $MODE session-start.sh "$d" '{"source":"startup"}')" "Kaplay is the maintained successor"

  d=$(fixture godot); mkdir -p "$d/production/session-state"
  printf 'Snapshot taken earlier.\nBranch: feature/dash\n' > "$d/production/session-state/compact-snapshot.md"
  printf 'Working on: dash ability\n' > "$d/production/session-state/active.md"
  out=$(run_hook $MODE session-start.sh "$d" '{"source":"compact"}')
  expect_contains "session-start(compact): announces restore" "$out" "Context restored after compaction"
  expect_contains "session-start(compact): injects snapshot" "$out" "Branch: feature/dash"
  expect_contains "session-start: injects active.md" "$out" "Working on: dash ability"
  printf '{"timestamp":"t0","error":"rate_limit"}\n' > "$d/production/session-state/recovery.json"
  out=$(run_hook $MODE session-start.sh "$d" '{"source":"startup"}')
  expect_contains "session-start: reports recovery note" "$out" "rate_limit"
  [ -f "$d/production/session-state/recovery.last.json" ] && ok "session-start: archives recovery note" || bad "session-start: archives recovery note"
  d=$(fixture godot); EXTRA_ENV="GAMEFORGE_HOOKS=off"
  expect_empty "session-start: GAMEFORGE_HOOKS=off disables" "$(run_hook $MODE session-start.sh "$d" '{"source":"startup"}')"
  EXTRA_ENV=""

  # --- validate-commit -------------------------------------------------------------
  d=$(fixture godot); git_init "$d"; mkdir -p "$d/.gameforge"
  expect_empty    "validate-commit: ignores non-commit commands" "$(run_hook $MODE validate-commit.sh "$d" "$(bash_ev 'ls -la')")"
  out=$(run_hook $MODE validate-commit.sh "$d" "$(bash_ev 'git commit -m "added stuff"')")
  expect_json     "validate-commit: deny output is valid JSON" "$out"
  expect_decision "validate-commit: denies non-conventional subject" "$out" deny
  expect_empty    "validate-commit: allows conventional subject" "$(run_hook $MODE validate-commit.sh "$d" "$(bash_ev 'git commit -m "feat(player): add air dash"')")"
  expect_empty    "validate-commit: allows game type" "$(run_hook $MODE validate-commit.sh "$d" "$(bash_ev 'git add -A && git commit -m "balance(combat): lower parry window"')")"
  expect_empty    "validate-commit: ignores git -C global option" "$(run_hook $MODE validate-commit.sh "$d" "$(bash_ev 'git -C . commit -m "fix: clamp fall speed"')")"
  expect_empty    "validate-commit: skips --amend --no-edit" "$(run_hook $MODE validate-commit.sh "$d" "$(bash_ev 'git commit --amend --no-edit')")"
  heredoc_bad=$'git commit -m "$(cat <<\'EOF\'\nUpdated the player\n\nLonger body here.\nEOF\n)"'
  heredoc_ok=$'git commit -m "$(cat <<\'EOF\'\nrefactor(input): move bindings to InputMap\n\nBody.\nEOF\n)"'
  expect_decision "validate-commit: denies bad heredoc subject" "$(run_hook $MODE validate-commit.sh "$d" "$(bash_ev "$heredoc_bad")")" deny
  expect_empty    "validate-commit: allows good heredoc subject" "$(run_hook $MODE validate-commit.sh "$d" "$(bash_ev "$heredoc_ok")")"
  EXTRA_ENV="GAMEFORGE_COMMIT_CONVENTION=gameforge"
  expect_empty    "validate-commit: gameforge convention accepts improve:" "$(run_hook $MODE validate-commit.sh "$d" "$(bash_ev 'git commit -m "improve: sharpen dash feel"')")"
  expect_decision "validate-commit: gameforge convention rejects refactor:" "$(run_hook $MODE validate-commit.sh "$d" "$(bash_ev 'git commit -m "refactor: x"')")" deny
  EXTRA_ENV=""
  # Large files. Opt-in is left off in these repos so the message policy stays out of the way.
  big() { head -c $((21 * 1024 * 1024)) /dev/zero > "$1"; }
  lfs_ptr() { printf 'version https://git-lfs.github.com/spec/v1\noid sha256:%s\nsize 22020096\n' \
    0000000000000000000000000000000000000000000000000000000000000000 > "$1"; }
  commit_ev() { bash_ev "$1"; }
  d2=$(fixture godot); git_init "$d2"
  expect_empty    "validate-commit: no message policy without opt-in" "$(run_hook $MODE validate-commit.sh "$d2" "$(bash_ev 'git commit -m "whatever"')")"
  big "$d2/cinematic.bin"; git -C "$d2" add cinematic.bin
  out=$(run_hook $MODE validate-commit.sh "$d2" "$(commit_ev 'git commit -m "feat: add cinematic"')")
  expect_decision "validate-commit: blocks a staged large file" "$out" deny
  expect_contains "validate-commit: names the file and its size" "$out" "cinematic.bin (21 MB)"
  printf '*.bin filter=lfs diff=lfs merge=lfs -text\n' > "$d2/.gitattributes"
  expect_decision "validate-commit: still blocks a raw blob staged before LFS tracking" "$(run_hook $MODE validate-commit.sh "$d2" "$(commit_ev 'git commit -m "feat: add cinematic"')")" deny
  git -C "$d2" rm -q -f --cached cinematic.bin; lfs_ptr "$d2/cinematic.bin"; git -C "$d2" add .gitattributes cinematic.bin
  expect_empty    "validate-commit: allows a staged LFS pointer" "$(run_hook $MODE validate-commit.sh "$d2" "$(commit_ev 'git commit -m "feat: add cinematic"')")"
  if command -v git-lfs >/dev/null 2>&1; then   # the advised fix, with the real LFS clean filter
    d4=$(fixture godot); git_init "$d4"; git -C "$d4" lfs install --local >/dev/null 2>&1
    big "$d4/new.bin"; git -C "$d4" add new.bin
    git -C "$d4" lfs track "*.bin" >/dev/null 2>&1; git -C "$d4" add .gitattributes
    git -C "$d4" add --renormalize new.bin
    expect_empty  "validate-commit: git add --renormalize after lfs track clears a raw new file" "$(run_hook $MODE validate-commit.sh "$d4" "$(commit_ev 'git commit -m "feat: new"')")"
  else
    skip "validate-commit: git add --renormalize with real LFS (git-lfs not installed)"
  fi
  d4=$(fixture godot); git_init "$d4"; big "$d4/a.bin"; git -C "$d4" add a.bin; echo x > "$d4/a.bin"
  expect_decision "validate-commit: reads the index, not the shrunk working copy" "$(run_hook $MODE validate-commit.sh "$d4" "$(commit_ev 'git commit -m "feat: a"')")" deny
  d4=$(fixture godot); git_init "$d4"; echo x > "$d4/b.bin"; git -C "$d4" add b.bin; big "$d4/b.bin"
  expect_empty    "validate-commit: a small staged blob passes though the working copy grew" "$(run_hook $MODE validate-commit.sh "$d4" "$(commit_ev 'git commit -m "feat: b"')")"
  d4=$(fixture godot); git_init "$d4"; big "$d4/d.bin"
  expect_decision "validate-commit: blocks add and commit in one command" "$(run_hook $MODE validate-commit.sh "$d4" "$(commit_ev 'git add -A && git commit -m "feat: d"')")" deny
  expect_decision "validate-commit: blocks git add . && commit" "$(run_hook $MODE validate-commit.sh "$d4" "$(commit_ev 'git add . ; git commit -m "feat: d"')")" deny
  expect_empty    "validate-commit: add of another path ignores the large untracked file" "$(run_hook $MODE validate-commit.sh "$d4" "$(commit_ev 'git add project.godot && git commit -m "feat: d"')")"
  printf 'd.bin\n' > "$d4/.gitignore"
  expect_empty    "validate-commit: ignored large file is not staged by add -A" "$(run_hook $MODE validate-commit.sh "$d4" "$(commit_ev 'git add -A && git commit -m "feat: d"')")"
  d4=$(fixture godot); git_init "$d4"; big "$d4/d.bin"; printf '*.bin filter=lfs diff=lfs merge=lfs -text\n' > "$d4/.gitattributes"
  git -C "$d4" config filter.lfs.process ""; git -C "$d4" config filter.lfs.clean ""   # as on a machine without git lfs install
  expect_decision "validate-commit: LFS attribute without git-lfs set up still blocks" "$(run_hook $MODE validate-commit.sh "$d4" "$(commit_ev 'git add -A && git commit -m "feat: d"')")" deny
  git -C "$d4" config filter.lfs.clean "git-lfs clean -- %f"
  expect_empty    "validate-commit: LFS-cleaned file staged by add -A passes" "$(run_hook $MODE validate-commit.sh "$d4" "$(commit_ev 'git add -A && git commit -m "feat: d"')")"
  d4=$(fixture godot); git_init "$d4"; echo x > "$d4/e.bin"; git -C "$d4" add e.bin; git -C "$d4" commit -qm "feat: e0"; big "$d4/e.bin"
  expect_decision "validate-commit: blocks commit -a of a grown tracked file" "$(run_hook $MODE validate-commit.sh "$d4" "$(commit_ev 'git commit -am "feat: e"')")" deny
  expect_decision "validate-commit: blocks a pathspec commit" "$(run_hook $MODE validate-commit.sh "$d4" "$(commit_ev 'git commit -m "feat: e" e.bin')")" deny
  expect_empty    "validate-commit: plain commit leaves the unstaged file alone" "$(run_hook $MODE validate-commit.sh "$d4" "$(commit_ev 'git commit -m "feat: e"')")"
  EXTRA_ENV="GAMEFORGE_ALLOW_LARGE_FILES=1"
  expect_empty    "validate-commit: GAMEFORGE_ALLOW_LARGE_FILES=1 overrides" "$(run_hook $MODE validate-commit.sh "$d4" "$(commit_ev 'git commit -am "feat: e"')")"
  EXTRA_ENV=""
  d4=$(fixture godot); git_init "$d4"; mkdir -p "$d4/.gameforge"
  expect_decision "validate-commit: asks before --no-verify" "$(run_hook $MODE validate-commit.sh "$d4" "$(commit_ev 'git commit --no-verify -m "feat: x"')")" ask
  expect_decision "validate-commit: asks before -n in a flag cluster" "$(run_hook $MODE validate-commit.sh "$d4" "$(commit_ev 'git commit -nm "feat: x"')")" ask
  expect_decision "validate-commit: message denial wins over the no-verify ask" "$(run_hook $MODE validate-commit.sh "$d4" "$(commit_ev 'git commit -n -m "stuff"')")" deny
  d3=$(fixture plainweb); git_init "$d3"
  expect_empty    "validate-commit: silent in non-game repo" "$(run_hook $MODE validate-commit.sh "$d3" "$(bash_ev 'git commit -m "whatever"')")"

  # --- protect-generated -------------------------------------------------------------
  d=$(fixture godot)
  expect_decision "protect-generated: denies .godot/ cache" "$(run_hook $MODE protect-generated.sh "$d" "$(file_ev "$d/.godot/editor/state.cfg")")" deny
  expect_decision "protect-generated: denies Godot .uid" "$(run_hook $MODE protect-generated.sh "$d" "$(file_ev "$d/player.gd.uid")")" deny
  expect_empty    "protect-generated: allows GDScript" "$(run_hook $MODE protect-generated.sh "$d" "$(file_ev "$d/player.gd")")"
  d=$(fixture unity)
  expect_decision "protect-generated: denies Unity Library/" "$(run_hook $MODE protect-generated.sh "$d" "$(file_ev "$d/Library/ScriptAssemblies/x.json")")" deny
  expect_decision "protect-generated: asks before .meta edits" "$(run_hook $MODE protect-generated.sh "$d" "$(file_ev "$d/Assets/Scripts/Player.cs.meta")")" ask
  expect_empty    "protect-generated: allows C# scripts" "$(run_hook $MODE protect-generated.sh "$d" "$(file_ev "$d/Assets/Scripts/Player.cs")")"
  d=$(fixture unreal)
  expect_decision "protect-generated: denies .uasset" "$(run_hook $MODE protect-generated.sh "$d" "$(file_ev "$d/Content/Hero.uasset")")" deny
  d=$(fixture threejs)
  expect_decision "protect-generated: denies web build output" "$(run_hook $MODE protect-generated.sh "$d" "$(file_ev "$d/dist/index.js")")" deny
  d=$(fixture empty)
  expect_empty    "protect-generated: silent outside game projects" "$(run_hook $MODE protect-generated.sh "$d" "$(file_ev "$d/Library/x.txt")")"

  # --- subagent-track ----------------------------------------------------------------
  d=$(fixture godot); mkdir -p "$d/production/session-state"
  sa_ev() { printf '{"hook_event_name":"%s","session_id":"s1","agent_id":"%s","agent_type":"gameforge:game-designer"}' "$1" "$2"; }
  out=""
  for i in 1 2 3 4 5 6 7; do out=$(run_hook $MODE subagent-track.sh "$d" "$(sa_ev SubagentStart "a$i")"); done
  expect_contains "subagent-track: warns above parallel limit" "$out" "7 subagents are running"
  expect_json     "subagent-track: warning is valid JSON" "$out"
  expect_empty    "subagent-track: stop is silent" "$(run_hook $MODE subagent-track.sh "$d" "$(sa_ev SubagentStop a7)")"
  for i in 6 5; do run_hook $MODE subagent-track.sh "$d" "$(sa_ev SubagentStop "a$i")" >/dev/null; done
  expect_empty    "subagent-track: stops free slots (5 live, no warning)" "$(run_hook $MODE subagent-track.sh "$d" "$(sa_ev SubagentStart a8)")"
  [ "$(find "$d/production/session-state/agents/s1" -type f | wc -l | tr -d ' ')" = 5 ] && ok "subagent-track: stop removes the live marker" || bad "subagent-track: stop removes the live marker"
  grep -q 'START session=s1 agent=a1 type=gameforge:game-designer live=1' "$d/production/session-logs/agents.log" && ok "subagent-track: logs per-session live count" || bad "subagent-track: logs per-session live count"
  d=$(fixture godot); run_hook $MODE subagent-track.sh "$d" "$(sa_ev SubagentStart x)" >/dev/null
  [ ! -e "$d/production" ] && ok "subagent-track: writes nothing without opt-in" || bad "subagent-track: writes nothing without opt-in"

  # --- stop-failure / pre-compact / session-end ---------------------------------------
  d=$(fixture godot); git_init "$d"; mkdir -p "$d/production/session-state"
  git -C "$d" commit -q --allow-empty -m 'fix: handle "quoted" \ backslash'
  run_hook $MODE stop-failure.sh "$d" '{"session_id":"s9","error_type":"rate_limit"}' >/dev/null
  expect_json     "stop-failure: recovery note is valid JSON with tricky commit" "$(cat "$d/production/session-state/recovery/s9.json" 2>/dev/null)"
  expect_contains "stop-failure: records error type" "$(cat "$d/production/session-state/recovery/s9.json" 2>/dev/null)" '"error": "rate_limit"'
  printf '{\n  "pipeline": "sprint",\n  "status": "in_progress",\n  "steps": [\n    { "skill": "game-sprint-plan", "status": "completed" }\n  ]\n}\n' > "$d/production/session-state/pipeline-sprint.json"
  printf '{\n  "pipeline": "release",\n  "status": "completed"\n}\n' > "$d/production/session-state/pipeline-release.json"
  run_hook $MODE pre-compact.sh "$d" '{"trigger":"auto"}' >/dev/null
  snap=$(cat "$d/production/session-state/compact-snapshot.md" 2>/dev/null)
  expect_contains "pre-compact: writes snapshot" "$snap" "before auto compaction"
  expect_contains "pre-compact: lists active pipeline" "$snap" "Active pipeline: pipeline-sprint (in_progress)"
  case "$snap" in *pipeline-release*) bad "pre-compact: skips completed pipeline" ;; *) ok "pre-compact: skips completed pipeline" ;; esac
  run_hook $MODE session-end.sh "$d" '{"session_id":"s9","reason":"logout"}' >/dev/null
  expect_contains "session-end: logs reason" "$(cat "$d/production/session-logs/sessions.log" 2>/dev/null)" "reason=logout"
  d=$(fixture empty)
  run_hook $MODE pre-compact.sh "$d" '{"trigger":"auto"}' >/dev/null; run_hook $MODE session-end.sh "$d" '{}' >/dev/null; run_hook $MODE stop-failure.sh "$d" '{}' >/dev/null
  [ -z "$(ls -A "$d")" ] && ok "state hooks: create nothing in non-opted-in dir" || bad "state hooks: create nothing in non-opted-in dir" "$(ls -A "$d")"

  # --- recovery notes are per session --------------------------------------------------
  d=$(fixture godot); mkdir -p "$d/production/session-state"
  run_hook $MODE stop-failure.sh "$d" '{"session_id":"AAA","error_type":"overloaded"}' >/dev/null
  run_hook $MODE stop-failure.sh "$d" '{"session_id":"BBB","error_type":"rate_limit"}' >/dev/null
  [ -f "$d/production/session-state/recovery/AAA.json" ] && [ -f "$d/production/session-state/recovery/BBB.json" ] \
    && ok "recovery: a second failure keeps the first note" || bad "recovery: a second failure keeps the first note" "$(ls "$d/production/session-state/recovery" 2>&1)"
  out=$(run_hook $MODE session-start.sh "$d" '{"source":"startup","session_id":"CCC"}')
  expect_contains "recovery: an unrelated session lists other sessions' notes" "$out" "BBB: rate_limit"
  [ -f "$d/production/session-state/recovery/BBB.json" ] && ok "recovery: an unrelated session does not consume notes" || bad "recovery: an unrelated session does not consume notes"
  out=$(run_hook $MODE session-start.sh "$d" '{"source":"resume","session_id":"BBB"}')
  expect_contains "recovery: the failed session sees its own note on resume" "$out" "This session previously stopped on an API error (rate_limit"
  [ ! -e "$d/production/session-state/recovery/BBB.json" ] && [ -f "$d/production/session-logs/recovery/BBB.json" ] \
    && ok "recovery: the resumed session archives only its own note" || bad "recovery: the resumed session archives only its own note"
  [ -f "$d/production/session-state/recovery/AAA.json" ] && ok "recovery: other notes stay" || bad "recovery: other notes stay"

  # --- symlinks never lead state hooks outside the project ---------------------------------
  if [ "$CAN_SYMLINK" = yes ]; then
    o=$(new_dir outside); printf 'SECRET-LINE\n' > "$o/secret.txt"; printf 'keep me\n' > "$o/notes.txt"; printf 'keep me too\n' > "$o/rc.txt"
    d=$(fixture godot); git_init "$d"; mkdir -p "$d/.gameforge" "$d/production/session-state"
    ln -s "$o/secret.txt" "$d/production/session-state/active.md"
    ln -s "$o/rc.txt" "$d/production/session-state/compact-snapshot.md"
    out=$(run_hook $MODE session-start.sh "$d" '{"source":"compact"}')
    case "$out" in *SECRET-LINE*|*"keep me too"*) bad "symlink: session-start reads no linked file" "$out" ;; *) ok "symlink: session-start reads no linked file" ;; esac
    run_hook $MODE pre-compact.sh "$d" '{"trigger":"auto"}' >/dev/null
    [ "$(cat "$o/rc.txt")" = "keep me too" ] && [ -f "$d/production/session-state/compact-snapshot.md" ] && [ ! -L "$d/production/session-state/compact-snapshot.md" ] \
      && ok "symlink: pre-compact replaces a linked snapshot instead of writing through it" || bad "symlink: pre-compact replaces a linked snapshot instead of writing through it"
    mkdir -p "$d/production/session-state/recovery"; ln -s "$o/notes.txt" "$d/production/session-state/recovery/s1.json"
    run_hook $MODE stop-failure.sh "$d" '{"session_id":"s1","error_type":"rate_limit"}' >/dev/null
    [ "$(cat "$o/notes.txt")" = "keep me" ] && ok "symlink: stop-failure does not write through a linked note" || bad "symlink: stop-failure does not write through a linked note"
    d=$(fixture godot); mkdir -p "$d/.gameforge" "$d/production" "$o/logs"; ln -s "$o/logs" "$d/production/session-logs"
    run_hook $MODE session-end.sh "$d" '{"session_id":"s1","reason":"exit"}' >/dev/null
    run_hook $MODE subagent-track.sh "$d" "$(sa_ev SubagentStart x1)" >/dev/null
    [ -z "$(ls -A "$o/logs")" ] && ok "symlink: logs are not written into a linked folder" || bad "symlink: logs are not written into a linked folder" "$(ls -A "$o/logs")"
    d=$(fixture godot); mkdir -p "$o/state"; mkdir -p "$d/production"; ln -s "$o/state" "$d/production/session-state"
    run_hook $MODE stop-failure.sh "$d" '{"session_id":"s1","error_type":"x"}' >/dev/null
    [ -z "$(ls -A "$o/state")" ] && ok "symlink: a linked state folder does not opt a project in" || bad "symlink: a linked state folder does not opt a project in"
  else
    skip "symlink: 5 cases (ln -s cannot make a symlink on this platform)"
  fi

  # --- nested engine projects --------------------------------------------------------------
  d=$(fixture empty); mkdir -p "$d/.gameforge" "$d/godot/.godot" "$d/design"
  printf '{"engine": "godot", "engine_path": "godot"}\n' > "$d/.gameforge/project.json"
  printf 'config_version=5\nconfig/features=PackedStringArray("4.7")\n' > "$d/godot/project.godot"
  mkdir -p "$d/sandbox"; printf 'config/features=PackedStringArray("4.6")\n' > "$d/sandbox/project.godot"   # two candidates: only engine_path decides
  out=$(run_hook $MODE session-start.sh "$d" '{"source":"startup"}')
  expect_contains "nested: engine_path finds the project" "$out" "Engine: Godot 4.7 in godot/ -> route engine questions to /gameforge:game-godot-specialist"
  case "$out" in *"empty project"*) bad "nested: not reported as empty" "$out" ;; *) ok "nested: not reported as empty" ;; esac
  expect_decision "nested: protects godot/.godot/" "$(run_hook $MODE protect-generated.sh "$d" "$(file_ev "$d/godot/.godot/editor/state.cfg")")" deny
  expect_empty    "nested: root files outside the engine folder are not engine files" "$(run_hook $MODE protect-generated.sh "$d" "$(file_ev "$d/x.uid")")"
  mv "$d/sandbox" "$d/.sandbox-off"; printf '{"engine": "godot"}\n' > "$d/.gameforge/project.json"
  expect_contains "nested: a single engine project one level down is found once opted in" "$(run_hook $MODE session-start.sh "$d" '{"source":"startup"}')" "Godot 4.7 in godot/"
  d=$(fixture empty); mkdir -p "$d/godot"; printf 'config/features=PackedStringArray("4.7")\n' > "$d/godot/project.godot"
  expect_empty    "nested: no scan without opt-in" "$(run_hook $MODE session-start.sh "$d" '{"source":"startup"}')"
  d=$(fixture empty); mkdir -p "$d/.gameforge"; printf '{"engine": "unity", "engine_version": "6.3"}\n' > "$d/.gameforge/project.json"
  expect_contains "nested: configured engine routes before files exist" "$(run_hook $MODE session-start.sh "$d" '{"source":"startup"}')" "Unity 6.3 (from .gameforge/project.json; no engine files found) -> route engine questions to /gameforge:game-unity-specialist"

  # --- non-ASCII input under a non-UTF-8 code page --------------------------------------
  # Python before 3.15 decodes pipes with the Windows ANSI code page (cp1254 on Turkish
  # systems), where the second UTF-8 byte of Ş and Ğ is undefined. Guard hooks must still
  # see the path or command instead of failing open.
  EXTRA_ENV="PYTHONIOENCODING=cp1254"
  d=$(fixture godot)
  expect_decision "utf-8: protect-generated denies a non-ASCII .uid under cp1254" "$(run_hook $MODE protect-generated.sh "$d" "$(file_ev "$d/Şimşek.gd.uid")")" deny
  d=$(fixture godot); git_init "$d"; mkdir -p "$d/.gameforge"
  expect_decision "utf-8: validate-commit denies a Turkish non-conventional subject" "$(run_hook $MODE validate-commit.sh "$d" "$(bash_ev 'git commit -m "Şimşek yeteneği eklendi"')")" deny
  expect_empty    "utf-8: validate-commit allows a Turkish conventional subject" "$(run_hook $MODE validate-commit.sh "$d" "$(bash_ev 'git commit -m "feat(oyuncu): Şimşek yeteneği eklendi"')")"
  EXTRA_ENV=""
done

# --- hooks/git/large-files.sh as a real git pre-commit hook -------------------------------
d=$(new_dir githook); git_init "$d"
printf '#!/bin/sh\nexec sh "%s/hooks/git/large-files.sh"\n' "$REPO" > "$d/.git/hooks/pre-commit"; chmod +x "$d/.git/hooks/pre-commit"
head -c $((21 * 1024 * 1024)) /dev/zero > "$d/raw.bin"; git -C "$d" add raw.bin
if git -C "$d" commit -qm "feat: raw" >/dev/null 2>"$WORK/githook.err"; then bad "git hook: blocks a raw large blob"; else ok "git hook: blocks a raw large blob"; fi
expect_contains "git hook: explains how to fix it" "$(cat "$WORK/githook.err")" "git add --renormalize <file>"
mkdir -p "$d/.gameforge"; printf '{"lfs_threshold_mb": 50}\n' > "$d/.gameforge/project.json"
git -C "$d" commit -qm "feat: raw under a 50 MB threshold" >/dev/null 2>&1 && ok "git hook: honours lfs_threshold_mb" || bad "git hook: honours lfs_threshold_mb"

# --- hooks.json wiring -------------------------------------------------------------
python3 - "$REPO" <<'PY' && ok "hooks.json: valid and every command points at an existing script" || bad "hooks.json wiring"
import json, os, re, sys
repo = sys.argv[1]
with open(os.path.join(repo, "hooks", "hooks.json"), encoding="utf-8") as fh:
    cfg = json.load(fh)
for event, groups in cfg["hooks"].items():
    for g in groups:
        for h in g["hooks"]:
            m = re.search(r'\$\{CLAUDE_PLUGIN_ROOT\}/(hooks/[\w.-]+\.sh)', h["command"])
            assert m and os.path.isfile(os.path.join(repo, m.group(1))), (event, h)
PY

# --- No bashisms: every hook must run under dash -------------------------------------
if command -v dash >/dev/null 2>&1; then
  for f in "$HOOKS"/*.sh "$HOOKS"/lib/*.sh "$HOOKS"/git/*.sh; do
    dash -n "$f" 2>/dev/null && ok "posix: $(basename "$f") parses under dash" || bad "posix: $(basename "$f") parses under dash"
  done
fi

echo
echo "hooks: $PASS passed, $FAIL failed$([ "$SKIP" -gt 0 ] && printf ', %s skipped' "$SKIP")"
[ "$FAIL" -eq 0 ]
