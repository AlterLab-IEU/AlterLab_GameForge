# shellcheck shell=sh
# GameForge hook library -- POSIX sh, no bashisms, no hard dependency on jq.
#
# Every hook sources this file, reads its JSON event from stdin with gf_read_input,
# and calls gf_require_game_project (or gf_require_opt_in) before doing anything,
# so the plugin stays completely silent in repositories that are not game projects.
#
# Conventions
#   GF_INPUT        raw JSON event from Claude Code (stdin)
#   GF_ROOT         project root ($CLAUDE_PROJECT_DIR, else event cwd, else $PWD)
#   GF_ENGINE       detected engine id (godot, unity, unreal, threejs, r3f, babylon,
#                   playcanvas, phaser, pixi, kaplay, excalibur, littlejs, bevy, gamemaker,
#                   defold, love, web, none)
#   GF_ENGINE_LABEL human-readable engine + version, e.g. "Godot 4.5"
#   GF_ENGINE_DIR   engine project folder relative to GF_ROOT: "." or, for a nested project such
#                   as godot/, the folder named by "engine_path" in .gameforge/project.json
#   GF_PLUGIN       plugin root (hooks/, scripts/ ...)
#
# State files (production/, .gameforge/) are read and written only through gf_read_state,
# gf_write_state, gf_append_state and gf_mkdir_state. They refuse any path with a symlinked
# component, so a cloned repository cannot point a hook at a file outside the project.
#
# Opt-out: GAMEFORGE_HOOKS=off disables every GameForge hook.

# Resolved while sourcing, before gf_read_input changes directory; $0 is the hook script.
GF_PLUGIN=${CLAUDE_PLUGIN_ROOT:-$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)}

gf_read_input() {
  GF_INPUT=$(cat 2>/dev/null || true)
  [ "${GAMEFORGE_HOOKS:-on}" = "off" ] && exit 0
  GF_ROOT=${CLAUDE_PROJECT_DIR:-}
  if [ -z "$GF_ROOT" ]; then
    GF_ROOT=$(gf_json_get .cwd)
  fi
  [ -n "$GF_ROOT" ] || GF_ROOT=$(pwd)
  cd "$GF_ROOT" 2>/dev/null || exit 0
}

# gf_json_get <dotted.path> [json]  -> prints the string value (or compact JSON) or nothing.
# Uses jq, then python3, then a sed fallback that handles flat string fields.
gf_json_get() {
  _gf_path=$1
  _gf_json=${2-$GF_INPUT}
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$_gf_json" | jq -r "$_gf_path // empty | if type == \"string\" then . else tojson end" 2>/dev/null
    return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    # Bytes in, UTF-8 bytes out: Windows Python before 3.15 decodes pipes with the ANSI
    # code page, which mangles or rejects UTF-8 paths and messages.
    printf '%s' "$_gf_json" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin.buffer)
except Exception:
    sys.exit(0)
for k in sys.argv[1].lstrip(".").split("."):
    d = d.get(k) if isinstance(d, dict) else None
if d is not None:
    sys.stdout.buffer.write((d if isinstance(d, str) else json.dumps(d)).encode("utf-8", "replace"))
' "$_gf_path" 2>/dev/null
    return 0
  fi
  # Fallback: flat lookup of the last "key": "string" pair, honouring escaped quotes,
  # then decode the JSON string escapes.
  _gf_key=${_gf_path##*.}
  printf '%s' "$_gf_json" | tr '\n' ' ' \
    | sed -E -n 's/.*"'"$_gf_key"'"[[:space:]]*:[[:space:]]*"(([^"\\]|\\.)*)".*/\1/p' | head -n 1 \
    | awk '{
        out = ""
        for (i = 1; i <= length($0); i++) {
          c = substr($0, i, 1)
          if (c != "\\") { out = out c; continue }
          i++; n = substr($0, i, 1)
          if (n == "n") out = out "\n"
          else if (n == "t") out = out "\t"
          else if (n == "r") continue
          else if (n == "u") { out = out "?"; i += 4 }
          else out = out n
        }
        printf "%s", out
      }'
}

# gf_json_escape <string> -> JSON-safe string body (no surrounding quotes).
gf_json_escape() {
  printf '%s' "$1" \
    | tr '\t\r' '  ' \
    | tr -d '\000-\010\013\014\016-\037' \
    | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' \
    | awk 'BEGIN { ORS = "" } NR > 1 { print "\\n" } { print }'
}

gf_now() { date '+%Y-%m-%dT%H:%M:%S%z'; }

# Extract the version string of an npm dependency from package.json (best effort).
_gf_pkg_version() {
  # '|' delimiter: scoped package names such as @react-three/fiber contain '/'.
  sed -n 's|.*"'"$1"'"[[:space:]]*:[[:space:]]*"[~^>=<]*\([0-9][0-9A-Za-z.+-]*\)".*|\1|p' package.json 2>/dev/null | head -n 1
}

_gf_pkg_has() {
  grep -q "\"$1\"[[:space:]]*:" package.json 2>/dev/null
}

# --- State-file safety -------------------------------------------------------------------
# gf_path_safe <relative path>: true when the path is relative, has no ".." component, and no
# component that exists is a symlink. Components that do not exist yet are fine.
gf_path_safe() {
  case "$1" in ''|/*|*\\*) return 1 ;; esac
  _gf_rest=$1; _gf_acc=.
  while [ -n "$_gf_rest" ]; do
    case "$_gf_rest" in
      */*) _gf_c=${_gf_rest%%/*}; _gf_rest=${_gf_rest#*/} ;;
      *) _gf_c=$_gf_rest; _gf_rest= ;;
    esac
    case "$_gf_c" in ''|.) continue ;; ..) return 1 ;; esac
    _gf_acc=$_gf_acc/$_gf_c
    [ -L "$_gf_acc" ] && return 1
  done
  return 0
}

# gf_read_state <path>: print a regular, safe state file; nothing otherwise.
gf_read_state() {
  gf_path_safe "$1" && [ -f "$1" ] && cat "$1" 2>/dev/null
}

# gf_mkdir_state <dir>...: create state directories only along safe paths.
gf_mkdir_state() {
  for _gf_d in "$@"; do
    gf_path_safe "$_gf_d" || return 1
    mkdir -p "$_gf_d" 2>/dev/null || return 1
    gf_path_safe "$_gf_d" || return 1
  done
}

# gf_write_state <path> < content: write through a temp file and rename it into place. The folder
# must be safe; a symlink planted at <path> itself is replaced by the rename, never followed.
gf_write_state() {
  case "$(basename "$1")" in ''|.|..) return 1 ;; esac
  gf_path_safe "$(dirname "$1")" || return 1
  _gf_tmp="$1.tmp.$$"
  { [ -e "$_gf_tmp" ] || [ -L "$_gf_tmp" ]; } && return 1
  if cat > "$_gf_tmp" 2>/dev/null && mv -f "$_gf_tmp" "$1" 2>/dev/null; then return 0; fi
  rm -f "$_gf_tmp" 2>/dev/null
  return 1
}

# gf_append_state <path> <text>: append one line to a log file. Appending cannot replace a
# symlink, so a symlinked log (or folder) is refused.
gf_append_state() {
  gf_path_safe "$1" || return 1
  printf '%s\n' "$2" >> "$1" 2>/dev/null
}

# gf_safe_key <text>: a file-name-safe form of a session or agent id.
gf_safe_key() { printf '%s' "$1" | tr -c 'A-Za-z0-9_.-' '_'; }

# --- Engine detection ----------------------------------------------------------------------
# _gf_detect_here -> GF_ENGINE / GF_ENGINE_LABEL for the current directory.
_gf_detect_here() {
  GF_ENGINE=none
  GF_ENGINE_LABEL=""
  if [ -f project.godot ]; then
    GF_ENGINE=godot
    _v=$(sed -n 's/^config\/features=PackedStringArray("\([0-9][0-9.]*\)".*/\1/p' project.godot | head -n 1)
    GF_ENGINE_LABEL="Godot${_v:+ $_v}"
  elif [ -f ProjectSettings/ProjectVersion.txt ]; then
    GF_ENGINE=unity
    _v=$(sed -n 's/^m_EditorVersion:[[:space:]]*\([^[:space:]]*\).*/\1/p' ProjectSettings/ProjectVersion.txt | head -n 1)
    GF_ENGINE_LABEL="Unity${_v:+ $_v}"
  elif _gf_up=$(ls ./*.uproject 2>/dev/null | head -n 1) && [ -n "$_gf_up" ]; then
    GF_ENGINE=unreal
    _v=$(sed -n 's/.*"EngineAssociation"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$_gf_up" | head -n 1)
    GF_ENGINE_LABEL="Unreal Engine${_v:+ $_v}"
  elif [ -f package.json ]; then
    if _gf_pkg_has "@react-three/fiber"; then
      GF_ENGINE=r3f
      GF_ENGINE_LABEL="React Three Fiber $(_gf_pkg_version @react-three/fiber) / three $(_gf_pkg_version three)"
    elif _gf_pkg_has three; then
      GF_ENGINE=threejs; GF_ENGINE_LABEL="Three.js $(_gf_pkg_version three)"
    elif _gf_pkg_has "@babylonjs/core"; then
      GF_ENGINE=babylon; GF_ENGINE_LABEL="Babylon.js $(_gf_pkg_version @babylonjs/core)"
    elif _gf_pkg_has playcanvas; then
      GF_ENGINE=playcanvas; GF_ENGINE_LABEL="PlayCanvas $(_gf_pkg_version playcanvas)"
    elif _gf_pkg_has phaser; then
      GF_ENGINE=phaser; GF_ENGINE_LABEL="Phaser $(_gf_pkg_version phaser)"
    elif _gf_pkg_has "pixi.js"; then
      GF_ENGINE=pixi; GF_ENGINE_LABEL="PixiJS $(_gf_pkg_version pixi.js)"
    elif _gf_pkg_has kaplay; then
      GF_ENGINE=kaplay; GF_ENGINE_LABEL="Kaplay $(_gf_pkg_version kaplay)"
    elif _gf_pkg_has excalibur; then
      GF_ENGINE=excalibur; GF_ENGINE_LABEL="Excalibur $(_gf_pkg_version excalibur)"
    elif _gf_pkg_has littlejsengine; then
      GF_ENGINE=littlejs; GF_ENGINE_LABEL="LittleJS $(_gf_pkg_version littlejsengine)"
    elif _gf_pkg_has kaboom; then
      GF_ENGINE=kaplay; GF_ENGINE_LABEL="Kaboom $(_gf_pkg_version kaboom) (legacy; Kaplay is the maintained successor)"
    fi
  fi
  if [ "$GF_ENGINE" = none ]; then
    if [ -f Cargo.toml ] && grep -q '^bevy[[:space:]]*=' Cargo.toml 2>/dev/null; then
      GF_ENGINE=bevy; GF_ENGINE_LABEL="Bevy"
    elif ls ./*.yyp >/dev/null 2>&1; then
      GF_ENGINE=gamemaker; GF_ENGINE_LABEL="GameMaker"
    elif [ -f game.project ]; then
      GF_ENGINE=defold; GF_ENGINE_LABEL="Defold"
    elif [ -f main.lua ] && [ -f conf.lua ]; then
      GF_ENGINE=love; GF_ENGINE_LABEL="LOVE (Lua)"
    fi
  fi
  # Collapse whitespace left by empty version lookups.
  GF_ENGINE_LABEL=$(printf '%s' "$GF_ENGINE_LABEL" | sed -e 's/[[:space:]]\{2,\}/ /g' -e 's/[[:space:]]*$//' -e 's/ \/ three$//')
}

# _gf_detect_in <dir>: detect inside a subfolder; on success GF_ENGINE_DIR=<dir>.
_gf_detect_in() {
  gf_path_safe "$1" && [ -d "$1" ] || return 1
  _gf_here=$(pwd)
  cd "$1" 2>/dev/null || return 1
  _gf_detect_here
  cd "$_gf_here" || exit 0
  [ "$GF_ENGINE" != none ] && GF_ENGINE_DIR=$1
}

# gf_detect_engine -> sets GF_ENGINE, GF_ENGINE_LABEL and GF_ENGINE_DIR.
#   1. the project root;
#   2. "engine_path" in .gameforge/project.json (a nested project such as godot/ or client/);
#   3. in opted-in projects, a single engine project one folder down;
#   4. in opted-in projects, the "engine" id written by /gameforge:game-start.
gf_detect_engine() {
  GF_ENGINE_DIR=.
  _gf_detect_here
  [ "$GF_ENGINE" = none ] || return 0
  _gf_ep=$(gf_config engine_path | sed -e 's#^\./##' -e 's#/*$##')
  if [ -n "$_gf_ep" ] && [ "$_gf_ep" != . ]; then
    _gf_detect_in "$_gf_ep" && return 0
  fi
  gf_opted_in || return 0
  _gf_found=$(ls -d ./*/project.godot ./*/ProjectSettings/ProjectVersion.txt ./*/*.uproject 2>/dev/null \
    | sed -n 's#^\./\([^/]*\)/.*#\1#p' | sort -u)
  if [ -n "$_gf_found" ] && [ "$(printf '%s\n' "$_gf_found" | wc -l | tr -d ' ')" = 1 ]; then
    _gf_detect_in "$_gf_found" && return 0
  fi
  _gf_ce=$(gf_config engine)
  _gf_cv=$(gf_config engine_version)
  case "$_gf_ce" in
    godot) _gf_cl="Godot" ;; unity) _gf_cl="Unity" ;; unreal) _gf_cl="Unreal Engine" ;;
    threejs) _gf_cl="Three.js" ;; r3f) _gf_cl="React Three Fiber" ;; babylon) _gf_cl="Babylon.js" ;;
    playcanvas) _gf_cl="PlayCanvas" ;; phaser) _gf_cl="Phaser" ;; pixi) _gf_cl="PixiJS" ;;
    kaplay) _gf_cl="Kaplay" ;; excalibur) _gf_cl="Excalibur" ;; littlejs) _gf_cl="LittleJS" ;;
    bevy) _gf_cl="Bevy" ;; gamemaker) _gf_cl="GameMaker" ;; defold) _gf_cl="Defold" ;; love) _gf_cl="LOVE (Lua)" ;;
    *) return 0 ;;
  esac
  GF_ENGINE=$_gf_ce
  GF_ENGINE_LABEL="$_gf_cl${_gf_cv:+ $_gf_cv} (from .gameforge/project.json; no engine files found)"
}

# A directory is "opted in" once GameForge state exists (created by /gameforge:game-start).
# Symlinked state folders do not count, so a cloned repository cannot opt itself in through one.
gf_opted_in() {
  { [ -d .gameforge ] && [ ! -L .gameforge ]; } || \
    { [ -d production/session-state ] && gf_path_safe production/session-state; }
}

# Exit silently unless this looks like a game project (engine detected or opted in).
gf_require_game_project() {
  gf_detect_engine
  if [ "$GF_ENGINE" = none ] && ! gf_opted_in; then
    exit 0
  fi
}

# Exit silently unless GameForge state directories exist. Used by hooks that write files,
# so the plugin never creates directories in a project that has not opted in.
gf_require_opt_in() {
  gf_opted_in || exit 0
  gf_detect_engine
}

# Read a flat string key from .gameforge/project.json.
gf_config() {
  _gf_cfg=$(gf_read_state .gameforge/project.json) || return 0
  [ -n "$_gf_cfg" ] || return 0
  gf_json_get ".$1" "$_gf_cfg"
}

gf_git() { git "$@" 2>/dev/null; }

gf_in_git() { git rev-parse --git-dir >/dev/null 2>&1; }

# Emit a PreToolUse decision: gf_pretool_decision <allow|deny|ask> <reason>
gf_pretool_decision() {
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"%s","permissionDecisionReason":"%s"}}\n' \
    "$1" "$(gf_json_escape "$2")"
  exit 0
}
