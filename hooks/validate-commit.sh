#!/bin/sh
# GameForge -- PreToolUse (matcher: Bash)
#
# Acts only on Bash commands that run `git commit`; every other Bash call exits immediately.
#
# 1. Large-binary guard (any game project): denies a commit that would put a file at or above the
#    LFS threshold (default 20 MB, `.gameforge/project.json` "lfs_threshold_mb") into history as a
#    raw blob. It checks two things, because this hook runs before the command does:
#      - the index as it is now (hooks/git/large-files.sh): a staged blob that size is never a
#        Git LFS pointer, whatever .gitattributes says;
#      - working-tree files the same command will stage first (`git add -A && git commit`,
#        `git commit -a`, `git commit <path>`; parsed by hooks/lib/git-intent.awk), unless Git LFS
#        will clean them on the way in (filter=lfs and git-lfs installed).
#    Override for one command with GAMEFORGE_ALLOW_LARGE_FILES=1.
# 2. Commit-message convention (opted-in projects only): checks the subject line.
#    Convention comes from GAMEFORGE_COMMIT_CONVENTION or `.gameforge/project.json`
#    "commit_convention": conventional (default) | gameforge | off.
# 3. `--no-verify` / `-n` skips the repository's git hooks, including GameForge's git pre-commit
#    guard: the user is asked first.
#
# Blocking uses the documented PreToolUse JSON decision with a reason Claude can act on.

. "${CLAUDE_PLUGIN_ROOT:-$(dirname "$0")/..}/hooks/lib/common.sh"
gf_read_input

CMD=$(gf_json_get .tool_input.command)
printf '%s' "$CMD" | grep -Eq '(^|[^[:alnum:]_-])git([[:space:]]+-c[[:space:]]+[^[:space:]]+)*[[:space:]]+commit([[:space:]]|$)' || exit 0

gf_require_game_project
gf_in_git || exit 0

INTENT=$(printf '%s' "$CMD" | awk -f "$GF_PLUGIN/hooks/lib/git-intent.awk" 2>/dev/null)

# --- 1. Large binaries that would enter history raw --------------------------------------
LIMIT_MB=$(gf_config lfs_threshold_mb)
case "$LIMIT_MB" in ''|*[!0-9]*) LIMIT_MB=20 ;; esac
LIMIT=$((LIMIT_MB * 1024 * 1024))

# Working-tree files that this command stages before committing, as repo-relative paths.
pending_paths() {
  _specs=$(printf '%s\n' "$INTENT" | awk '$1 == "ADD" || $1 == "UPD"')
  [ -n "$_specs" ] || return 0
  _top=$(gf_git rev-parse --show-toplevel) || return 0
  _prefix=$(gf_git rev-parse --show-prefix)
  {
    printf '%s\n' "$_specs" | sed 's/^/S /'
    git -C "$_top" -c core.quotePath=false diff --name-only 2>/dev/null | sed 's/^/T /'
    git -C "$_top" -c core.quotePath=false ls-files --others --exclude-standard 2>/dev/null | sed 's/^/N /'
  } | awk -v prefix="$_prefix" '
    function norm(p,    parts, n, i, out, k, seg) {
      n = split(p, parts, "/"); k = 0
      for (i = 1; i <= n; i++) {
        seg = parts[i]
        if (seg == "" || seg == ".") continue
        if (seg == "..") { if (k > 0) k--; continue }
        out[++k] = seg
      }
      p = ""
      for (i = 1; i <= k; i++) p = p (i > 1 ? "/" : "") out[i]
      return p
    }
    $1 == "S" {
      kind = $2; p = substr($0, length("S " kind " ") + 1)
      if (p ~ /^:\//) p = substr(p, 3)
      else if (p ~ /^:[!^]/) next                # exclusion magic: never widens what is staged
      else if (p ~ /^:/) p = ""                  # other pathspec magic: assume the whole repo
      else p = prefix p
      g = match(p, /[*?[]/)
      if (g) { p = substr(p, 1, g - 1); sub(/[^\/]*$/, "", p) }
      specs[++ns] = norm(p); kinds[ns] = kind
      next
    }
    {
      path = substr($0, 3)
      if (seen[path]++) next
      for (i = 1; i <= ns; i++) {
        if ($1 == "N" && kinds[i] != "ADD") continue
        if (specs[i] == "" || path == specs[i] || index(path, specs[i] "/") == 1) { print path; break }
      }
    }'
}

# Git LFS cleans files on `git add` only when its filter is configured (git lfs install).
lfs_ready() {
  [ -n "$(gf_git config --get filter.lfs.process)" ] || [ -n "$(gf_git config --get filter.lfs.clean)" ]
}

# Large files this command would stage, other than those already reported from the index.
# Kept in a function: bash 3.2 (macOS /bin/sh) cannot parse a `case` inside $( ... ).
pending_large() {
  pending_paths | while IFS= read -r f; do
    [ -f "$_top/$f" ] && [ ! -L "$_top/$f" ] || continue
    size=$(wc -c < "$_top/$f" 2>/dev/null | tr -d ' ')
    [ -n "$size" ] && [ "$size" -ge "$LIMIT" ] || continue
    case "
$STAGED" in *"
$f ("*) continue ;; esac
    if git -C "$_top" check-attr filter -- "$f" 2>/dev/null | grep -q 'filter: lfs$' && lfs_ready; then continue; fi
    printf '%s (%s MB, staged by this command)\n' "$f" "$((size / 1024 / 1024))"
  done
}

if [ "${GAMEFORGE_ALLOW_LARGE_FILES:-0}" != 1 ]; then
  STAGED=$(GF_LARGE_LIST=1 GAMEFORGE_LFS_THRESHOLD_MB=$LIMIT_MB sh "$GF_PLUGIN/hooks/git/large-files.sh" 2>/dev/null)
  PENDING=""
  _top=$(gf_git rev-parse --show-toplevel)
  [ -n "$_top" ] && PENDING=$(pending_large)
  BIG=$(printf '%s\n%s\n' "$STAGED" "$PENDING" | sed '/^$/d')
  if [ -n "$BIG" ]; then
    gf_pretool_decision deny "GameForge: this commit would put files of ${LIMIT_MB} MB or more into history as raw blobs, not Git LFS pointers:
$BIG
Track the type with Git LFS (git lfs track \"*.ext\" && git add .gitattributes). A file that is already staged must be staged again so the index holds a pointer: git add --renormalize <file>. Or leave it out of this commit, or re-run with GAMEFORGE_ALLOW_LARGE_FILES=1 if the user explicitly wants it in plain git."
  fi
fi

# --- 2. Commit message convention -------------------------------------------------------
check_message() {
  gf_opted_in || return 0
  CONVENTION=${GAMEFORGE_COMMIT_CONVENTION:-$(gf_config commit_convention)}
  [ -n "$CONVENTION" ] || CONVENTION=conventional
  [ "$CONVENTION" = off ] && return 0

  # Only look at what follows `commit`, so global options such as `git -C dir` or
  # `git -c key=value` are not mistaken for commit flags.
  ARGS=$(printf '%s\n' "$CMD" | awk '
    found { print; next }
    { i = index($0, " commit"); if (i) { found = 1; print substr($0, i + 7) } }
  ')
  FIRST_LINE=$(printf '%s\n' "$ARGS" | head -n 1)

  # Messages we cannot or should not judge.
  printf '%s' "$FIRST_LINE" | grep -Eq -- '--no-edit|(^|[[:space:]])(-F|--file|-C|-c|--reuse-message|--reedit-message|--fixup|--squash)([[:space:]=]|$)' && return 0

  # Subject: first line of a heredoc body, else the first -m/--message argument.
  SUBJECT=$(printf '%s\n' "$ARGS" | awk '
    heredoc && NF { sub(/^[ \t]+/, ""); print; exit }
    /<</ { heredoc = 1; next }
  ')
  if [ -z "$SUBJECT" ]; then
    SUBJECT=$(printf '%s\n' "$FIRST_LINE" | awk '
      {
        if (!match($0, /(^|[ \t])(-[a-zA-Z]*m|--message)([ \t=]|$)/)) next
        s = substr($0, RSTART + RLENGTH)
        sub(/^[ \t=]+/, "", s)
        q = substr(s, 1, 1)
        if (q == "\"" || q == "'\''") {
          s = substr(s, 2); out = ""
          for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1)
            if (c == "\\" && q == "\"") { i++; out = out substr(s, i, 1); continue }
            if (c == q) break
            out = out c
          }
          print out
        } else {
          split(s, parts, /[ \t]/); print parts[1]
        }
        exit
      }' | head -n 1)
  fi
  [ -n "$SUBJECT" ] || return 0

  case "$SUBJECT" in Merge\ *|Revert\ *|fixup!*|squash!*) return 0 ;; esac

  if [ "$CONVENTION" = gameforge ]; then
    PATTERN='^(feat|improve|fix|docs|chore): [^[:space:]]'
    TYPES="feat, improve, fix, docs, chore"
    EXAMPLE="improve: tighten dash cooldown curve"
  else
    PATTERN='^(feat|fix|docs|style|refactor|perf|test|build|ci|chore|revert|art|audio|design|level|balance|narrative|loc|ui)(\([[:alnum:]._/-]+\))?!?: [^[:space:]]'
    TYPES="feat, fix, refactor, perf, test, build, ci, docs, chore, revert, and game types art, audio, design, level, balance, narrative, loc, ui"
    EXAMPLE="balance(combat): lower parry window from 12 to 9 frames"
  fi

  if ! printf '%s' "$SUBJECT" | grep -Eq "$PATTERN"; then
    gf_pretool_decision deny "GameForge: commit subject \"$SUBJECT\" does not follow the project's $CONVENTION commit convention. Use <type>(<optional scope>): <summary> with type one of: $TYPES. Example: $EXAMPLE. (Set commit_convention to \"off\" in .gameforge/project.json to disable this check.)"
  fi

  LEN=$(printf '%s' "$SUBJECT" | wc -c | tr -d ' ')
  if [ "$LEN" -gt 100 ]; then
    gf_pretool_decision deny "GameForge: commit subject is $LEN characters; keep it under 72 (hard limit 100) and move detail into the body."
  fi
}
check_message

# --- 3. Skipping git hooks --------------------------------------------------------------
if printf '%s\n' "$INTENT" | grep -qx NOVERIFY; then
  gf_pretool_decision ask "GameForge: --no-verify skips this repository's git hooks, including GameForge's large-file pre-commit check. Confirm with the user that skipping them is intended."
fi

exit 0
