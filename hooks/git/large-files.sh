#!/bin/sh
# GameForge large-file guard -- POSIX sh, no dependency beyond git.
#
# Blocks a commit whose staged content includes a blob at or above the LFS threshold. It reads the
# index, not the working tree: a blob that size is never a Git LFS pointer (pointers are about
# 130 bytes), so it would enter history as raw bytes no matter what .gitattributes says now.
#
# Two uses:
#   git pre-commit hook  /gameforge:game-start copies this file to .gameforge/hooks/large-files.sh and
#                        points .git/hooks/pre-commit at it. Exit 1 with a message blocks the commit.
#   library              GF_LARGE_LIST=1 prints one "path (N MB)" line per offending staged file and
#                        always exits 0. The Claude Code PreToolUse hook uses this mode.
#
# Threshold: GAMEFORGE_LFS_THRESHOLD_MB, else "lfs_threshold_mb" in .gameforge/project.json, else 20.
# Skip once: GAMEFORGE_ALLOW_LARGE_FILES=1 git commit ...

[ "${GAMEFORGE_ALLOW_LARGE_FILES:-0}" = 1 ] && exit 0
top=$(git rev-parse --show-toplevel 2>/dev/null) || exit 0

mb=${GAMEFORGE_LFS_THRESHOLD_MB:-}
if [ -z "$mb" ]; then
  for _cfg in "$top/.gameforge/project.json" "./.gameforge/project.json"; do
    [ -f "$_cfg" ] && [ ! -L "$_cfg" ] || continue
    mb=$(sed -n 's/.*"lfs_threshold_mb"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$_cfg" | head -n 1)
    [ -n "$mb" ] && break
  done
fi
case "$mb" in ''|*[!0-9]*) mb=20 ;; esac
limit=$((mb * 1024 * 1024))

# Staged additions and modifications as "<blob> <path>", sizes from one cat-file batch.
# Submodule entries (mode 160000) point at commits, not blobs, and are skipped.
big=$(git -C "$top" -c core.quotePath=false diff --cached --raw --no-abbrev --no-renames --diff-filter=ACM 2>/dev/null \
  | awk -F '\t' '{ split($1, m, " "); if (m[2] != "160000") print m[4] " " $2 }' \
  | git -C "$top" cat-file --batch-check='%(objectsize) %(rest)' 2>/dev/null \
  | awk -v lim="$limit" '$1 ~ /^[0-9]+$/ && $1 + 0 >= lim + 0 {
      size = $1; sub(/^[0-9]+ /, "")
      printf "%s (%d MB)\n", $0, size / 1048576
    }')

if [ "${GF_LARGE_LIST:-0}" = 1 ]; then
  [ -n "$big" ] && printf '%s\n' "$big"
  exit 0
fi

[ -n "$big" ] || exit 0
{
  echo "GameForge: this commit stages files of $mb MB or more as raw blobs, not Git LFS pointers:"
  printf '%s\n' "$big" | sed 's/^/  /'
  echo "Track the type with Git LFS and stage the file again so the index holds a pointer:"
  echo "  git lfs track \"*.ext\" && git add .gitattributes && git rm --cached <file> && git add <file>"
  echo "Skip this check once with GAMEFORGE_ALLOW_LARGE_FILES=1 if the file really belongs in plain git."
} >&2
exit 1
