#!/bin/sh
# GameForge -- SessionStart (startup | resume | clear | compact | fork)
#
# Injects a short project briefing into Claude's context: engine + version, phase,
# git position, saved session state, recovery notes after an API failure, and
# coverage gaps with the skill that closes each one. On `compact` it also restores
# the snapshot written by pre-compact.sh.
#
# SessionStart stdout on exit 0 is added to Claude's context, so this hook prints
# plain text. It prints nothing at all outside game projects. State files are read only
# through gf_read_state, which refuses symlinks, so a cloned repository cannot pull a file
# from outside the project into the briefing.

. "${CLAUDE_PLUGIN_ROOT:-$(dirname "$0")/..}/hooks/lib/common.sh"
gf_read_input
gf_require_game_project

SOURCE=$(gf_json_get .source)
[ -n "$SOURCE" ] || SOURCE=startup
SID=$(gf_json_get .session_id)
SKEY=$(gf_safe_key "$SID")

# --- Phase heuristic (overridable via .gameforge/project.json "phase") -----------
has_dir() { for _d in "$@"; do [ -d "$_d" ] && return 0; done; return 1; }
HAS_DESIGN=no; HAS_SRC=no; HAS_TESTS=no
E=$GF_ENGINE_DIR
has_dir design docs/design Documentation production/gdd && HAS_DESIGN=yes
has_dir src scripts Scripts Source Assets/Scripts lib game "$E/src" "$E/scripts" "$E/Scripts" "$E/Source" "$E/Assets/Scripts" && HAS_SRC=yes
has_dir tests test Tests Assets/Tests "$E/tests" "$E/test" "$E/Tests" "$E/Assets/Tests" && HAS_TESTS=yes
case "$GF_ENGINE" in godot|unity|unreal|bevy|gamemaker|defold|love) HAS_SRC=yes ;; esac
{ [ -f package.json ] || [ -f "$E/package.json" ]; } && HAS_SRC=yes
case "$GF_ENGINE_LABEL" in *"no engine files found"*) HAS_SRC=no ;; esac

PHASE=$(gf_config phase)
if [ -z "$PHASE" ]; then
  if [ "$HAS_SRC" = no ] && [ "$HAS_DESIGN" = no ]; then PHASE="concept (empty project)"
  elif [ "$HAS_SRC" = no ]; then PHASE="pre-production (design only)"
  elif [ "$HAS_DESIGN" = no ]; then PHASE="prototype (code, no design docs)"
  else PHASE="production"
  fi
fi

# --- Specialist routing -----------------------------------------------------------
case "$GF_ENGINE" in
  godot) SPECIALIST=game-godot-specialist ;;
  unity) SPECIALIST=game-unity-specialist ;;
  unreal) SPECIALIST=game-unreal-specialist ;;
  threejs|r3f|babylon|playcanvas) SPECIALIST=game-threejs-specialist ;;
  phaser|pixi|kaplay|excalibur|littlejs) SPECIALIST=game-web2d-specialist ;;
  *) SPECIALIST="" ;;
esac

# --- Briefing ---------------------------------------------------------------------
if [ "$SOURCE" = compact ]; then
  echo "[GameForge] Context restored after compaction."
else
  echo "[GameForge] Project briefing ($SOURCE)."
fi
WHERE=""
[ "$GF_ENGINE_DIR" != . ] && WHERE=" in $GF_ENGINE_DIR/"
[ -n "$GF_ENGINE_LABEL" ] && echo "- Engine: $GF_ENGINE_LABEL$WHERE${SPECIALIST:+ -> route engine questions to /gameforge:$SPECIALIST}"
echo "- Phase: $PHASE"

if gf_in_git; then
  BRANCH=$(gf_git rev-parse --abbrev-ref HEAD)
  LAST=$(gf_git log -1 --pretty='%h %s (%cr)')
  DIRTY=$(gf_git status --porcelain | wc -l | tr -d ' ')
  echo "- Git: ${BRANCH:-detached} | last: ${LAST:-no commits} | uncommitted files: $DIRTY"
fi

STATE=production/session-state
ACTIVE=$(gf_read_state "$STATE/active.md")
if [ -n "$ACTIVE" ]; then
  echo "- Saved session state ($STATE/active.md):"
  printf '%s\n' "$ACTIVE" | head -n 12 | sed 's/^/    /'
fi

if [ "$SOURCE" = compact ]; then
  SNAP=$(gf_read_state "$STATE/compact-snapshot.md")
  if [ -n "$SNAP" ]; then
    echo "- Pre-compaction snapshot ($STATE/compact-snapshot.md):"
    printf '%s\n' "$SNAP" | head -n 25 | sed 's/^/    /'
  fi
fi

# --- Recovery notes (written by stop-failure.sh, one file per session) -----------------
# This session's own note is shown and archived. Notes from other sessions are listed but kept,
# so starting an unrelated session never swallows them; notes older than 7 days are archived.
recovery_line() {   # recovery_line <json>
  _err=$(gf_json_get .error "$1"); _when=$(gf_json_get .timestamp "$1")
  printf '%s at %s' "${_err:-unknown error}" "${_when:-unknown time}"
}
archive_note() {    # archive_note <path> <name>
  gf_mkdir_state production/session-logs/recovery && gf_path_safe "production/session-logs/recovery/$2" \
    && mv -f "$1" "production/session-logs/recovery/$2" 2>/dev/null
}
RDIR=$STATE/recovery
if gf_path_safe "$RDIR" && [ -d "$RDIR" ]; then
  find "$RDIR" -type f -name '*.json' -mtime +7 2>/dev/null | while IFS= read -r old; do
    archive_note "$old" "$(basename "$old")"
  done
  if [ -n "$SKEY" ] && [ -f "$RDIR/$SKEY.json" ]; then
    NOTE=$(gf_read_state "$RDIR/$SKEY.json")
    if [ -n "$NOTE" ]; then
      echo "- This session previously stopped on an API error ($(recovery_line "$NOTE")). Offer to pick up from $STATE/ before starting new work."
      archive_note "$RDIR/$SKEY.json" "$SKEY.json"
    fi
  fi
  OTHERS=$(ls -t "$RDIR" 2>/dev/null | grep '\.json$' | grep -vxF "$SKEY.json" | head -n 3)
  if [ -n "$OTHERS" ]; then
    echo "- Other sessions in this project ended on an API error and were not resumed:"
    printf '%s\n' "$OTHERS" | while IFS= read -r f; do
      NOTE=$(gf_read_state "$RDIR/$f") || continue
      OSID=$(gf_json_get .session_id "$NOTE")
      echo "    - ${OSID:-unknown session}: $(recovery_line "$NOTE")${OSID:+ (claude --resume $OSID)}"
    done
  fi
fi
# Notes written by GameForge 3.0.0 (one shared file).
LEGACY=$(gf_read_state "$STATE/recovery.json")
if [ -n "$LEGACY" ]; then
  echo "- A previous session ended on an API error ($(recovery_line "$LEGACY")). Offer to resume from $STATE/ before starting new work."
  gf_path_safe "$STATE/recovery.last.json" && mv -f "$STATE/recovery.json" "$STATE/recovery.last.json" 2>/dev/null
fi

# --- Gaps -> the skill that closes them -------------------------------------------
GAPS=""
[ "$HAS_SRC" = no ] && [ "$HAS_DESIGN" = no ] && GAPS="$GAPS
    - Nothing here yet: /gameforge:game-start (or /gameforge:game-vibe-code for a fast playable)"
[ "$HAS_SRC" = yes ] && [ "$HAS_DESIGN" = no ] && GAPS="$GAPS
    - Code without design docs: /gameforge:game-reverse-document"
[ "$HAS_SRC" = yes ] && [ "$HAS_TESTS" = no ] && GAPS="$GAPS
    - No test directory: /gameforge:game-qa-lead can set up a test harness"
if [ -n "$GAPS" ]; then
  echo "- Gaps:$GAPS"
fi

exit 0
