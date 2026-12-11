#!/bin/sh
# GameForge -- StopFailure
#
# When a turn ends on an API error (rate_limit, overloaded, billing_error, ...), record a
# recovery note so the next SessionStart can offer to resume. One file per session
# (production/session-state/recovery/<session_id>.json), so two sessions failing in the same
# checkout keep both notes, and only the matching session consumes its own. Writes valid JSON
# with escaped fields, through gf_write_state (no symlink following). Only runs in opted-in
# projects.

. "${CLAUDE_PLUGIN_ROOT:-$(dirname "$0")/..}/hooks/lib/common.sh"
gf_read_input
gf_require_opt_in

ERR=$(gf_json_get .error_type)
[ -n "$ERR" ] || ERR=$(gf_json_get .error)
[ -n "$ERR" ] || ERR=$(gf_json_get .reason)
[ -n "$ERR" ] || ERR=unknown

BRANCH=""; LAST=""
if gf_in_git; then
  BRANCH=$(gf_git rev-parse --abbrev-ref HEAD)
  LAST=$(gf_git log -1 --pretty='%h %s')
fi

SID=$(gf_json_get .session_id)
KEY=$(gf_safe_key "$SID")
[ -n "$KEY" ] || KEY="unknown-$$"

gf_mkdir_state production/session-state/recovery production/session-logs || exit 0
gf_write_state "production/session-state/recovery/$KEY.json" <<EOF || exit 0
{
  "timestamp": "$(gf_now)",
  "error": "$(gf_json_escape "$ERR")",
  "session_id": "$(gf_json_escape "$SID")",
  "engine": "$(gf_json_escape "$GF_ENGINE_LABEL")",
  "branch": "$(gf_json_escape "$BRANCH")",
  "last_commit": "$(gf_json_escape "$LAST")"
}
EOF
gf_append_state production/session-logs/sessions.log "$(gf_now) StopFailure session=${SID:-unknown} error=$ERR"

exit 0
