# GameForge Hooks Reference

GameForge ships seven lifecycle hooks, wired in [`hooks/hooks.json`](../hooks/hooks.json) and loaded
automatically when the plugin is enabled. They are written for POSIX `sh` (no bash, no required `jq`)
and covered by [`tests/hooks.test.sh`](../tests/hooks.test.sh).

## Design rules

1. **Silent outside game projects.** Every hook first detects an engine (Godot, Unity, Unreal,
   Three.js / R3F, Babylon.js, PlayCanvas, Phaser, PixiJS, Kaplay (and legacy Kaboom), Excalibur, LittleJS, Bevy, GameMaker,
   Defold, LOVE) or a GameForge marker. In any other repository they exit immediately with no output.
2. **No files without opt-in.** Hooks that write state (`pre-compact`, `session-end`,
   `subagent-track`, `stop-failure`) only run once `production/session-state/` or `.gameforge/` exists,
   which `/gameforge:game-start` creates. GameForge never scatters folders into a repo uninvited.
3. **Never outside the project.** State files are read and written only through the helpers in
   `hooks/lib/common.sh`, which refuse any path with a symlinked folder in it, write through a temp
   file and rename (so a symlink planted at a state file is replaced, not followed), and never append
   to a symlinked log. A symlinked `.gameforge/` or `production/session-state/` does not opt a project
   in. A cloned repository therefore cannot point a hook at a file outside the project.
4. **Documented I/O only.** Hooks read the JSON event from stdin, put context in front of Claude only
   through `SessionStart` stdout, and block tools only through the documented `PreToolUse`
   `permissionDecision` JSON, always with a reason Claude can act on.
5. **Cheap.** The Bash hook returns immediately for anything that is not `git commit`.

## The hooks

| Script | Event (matcher) | Runs in | What it does |
|---|---|---|---|
| `session-start.sh` | `SessionStart` (startup, resume, clear, compact, fork) | game projects | Prints a briefing that Claude receives as context: engine and version (and its folder when the engine project is nested), routed specialist skill, phase, git branch / last commit / dirty files, the head of `production/session-state/active.md`, recovery notes after API failures, and gaps with the skill that closes each. On `compact` it also restores the pre-compaction snapshot. |
| `pre-compact.sh` | `PreCompact` (manual, auto) | opted-in | Writes `production/session-state/compact-snapshot.md`: branch, last five commits, uncommitted files, active pipelines. |
| `validate-commit.sh` | `PreToolUse` (`Bash`) | game projects | On commands that run `git commit`. **Large-binary guard:** denies a commit that would put a file at or above the LFS threshold (default 20 MB) into history as a raw blob (details below). **Message convention** (opted-in projects): denies subjects that do not match the configured convention, explaining the expected format. **`--no-verify` / `-n`:** asks the user first, because it skips the repository's git hooks. |
| `protect-generated.sh` | `PreToolUse` (`Write\|Edit\|MultiEdit\|NotebookEdit`) | game projects | Denies edits to engine-generated or binary files; asks before editing files that are engine-managed but occasionally edited on purpose (table below). |
| `subagent-track.sh` | `SubagentStart`, `SubagentStop` | opted-in | Logs delegation to `production/session-logs/agents.log` with a per-session live count; shows the user a warning when more than six subagents run at once. |
| `stop-failure.sh` | `StopFailure` | opted-in | Writes `production/session-state/recovery/<session_id>.json` (valid, escaped JSON). When that session resumes, its briefing offers to pick up where it stopped and archives the note; other sessions list it without consuming it. Notes older than seven days move to `production/session-logs/recovery/`. |
| `session-end.sh` | `SessionEnd` | opted-in | Appends one line per session to `production/session-logs/sessions.log` (stays inside the 1.5 s SessionEnd budget). |

## Large-binary guard

A Claude Code hook runs before the command, so for `git add -A && git commit` the files are not
staged yet when it looks. The guard checks both sides:

- **The index.** Every staged blob at or above the threshold is reported. A blob that size cannot be
  a Git LFS pointer (pointers are about 130 bytes), so `.gitattributes` patterns added after staging
  do not help: the file has to be staged again (`git add --renormalize <file>`; `git rm --cached
  <file>` refuses a new file whose staged copy no longer matches it).
- **What the command stages first.** `hooks/lib/git-intent.awk` reads the command (quotes, `$(...)`
  and heredoc messages included) and reports `git add` / `git stage` pathspecs, `-A`, `-u`,
  `git commit -a` and pathspec commits. Matching working-tree files at or above the threshold are
  reported unless Git LFS will clean them on the way in (a `filter=lfs` attribute and the LFS filter
  configured by `git lfs install`). Ignored files and paths outside the pathspecs are left alone.

`/gameforge:game-start` also installs the same check as a git `pre-commit` hook
([`hooks/git/large-files.sh`](../hooks/git/large-files.sh), copied to
`.gameforge/hooks/large-files.sh`), so commits made outside Claude Code are covered too. Claude
Code asks the user before any `git commit --no-verify`.

## Commit conventions

Configured by `commit_convention` in `.gameforge/project.json` or the `GAMEFORGE_COMMIT_CONVENTION`
environment variable.

| Value | Accepted subject |
|---|---|
| `conventional` (default) | `<type>(<optional scope>)!: <summary>` with type one of `feat`, `fix`, `refactor`, `perf`, `test`, `build`, `ci`, `docs`, `style`, `chore`, `revert`, plus game types `art`, `audio`, `design`, `level`, `balance`, `narrative`, `loc`, `ui` |
| `gameforge` | `feat:`, `improve:`, `fix:`, `docs:`, `chore:` (the convention this repository uses) |
| `off` | anything |

Subjects longer than 100 characters are rejected. `Merge ...`, `Revert ...`, `fixup!` and `squash!`
subjects, `--amend --no-edit`, and messages taken from a file (`-F`) are never blocked.

Examples that pass: `feat(player): add air dash`, `balance(combat): lower parry window from 12 to 9
frames`, `art: forest tileset pass 2`.

## Protected paths

Paths are relative to the engine project: with `"engine_path": "godot"`, `godot/.godot/` is denied
and a root-level `Library/` is not treated as Unity's.

| Engine | Denied | Ask first |
|---|---|---|
| Godot | `.godot/**`, `*.uid` | `*.import` |
| Unity | `Library/`, `Temp/`, `Obj/`, `Logs/`, `UserSettings/`, `Build(s)/`, `*.csproj`, `*.sln` | `*.meta` |
| Unreal | `Binaries/`, `Intermediate/`, `Saved/`, `DerivedDataCache/`, `.vs/`, `*.uasset`, `*.umap` | |
| Web engines | `node_modules/`, `dist/`, `build/`, `.vite/`, `.next/`, `.parcel-cache/` | |

## Configuration and opt-outs

| Setting | Effect |
|---|---|
| `GAMEFORGE_HOOKS=off` | Disables every GameForge hook |
| `GAMEFORGE_PROTECT=off` | Disables the generated-file guard |
| `GAMEFORGE_COMMIT_CONVENTION=off` or `"commit_convention": "off"` | Disables the commit-message check |
| `GAMEFORGE_ALLOW_LARGE_FILES=1` | Allows one commit with large non-LFS files |
| `"lfs_threshold_mb": 50` in `.gameforge/project.json` | Changes the large-file threshold |
| `GAMEFORGE_MAX_PARALLEL_AGENTS=8` | Changes the parallel-subagent warning threshold |
| `"phase": "production"` in `.gameforge/project.json` | Overrides the phase heuristic in the session briefing |
| `"engine_path": "godot"` in `.gameforge/project.json` | The engine project lives in that folder: detection, specialist routing and protected paths use it |

Environment variables can be set in your shell or in the `env` block of `.claude/settings.json`.

## Files the hooks read and write

```
.gameforge/project.json                          read   (engine, engine_path, phase, conventions)
.gameforge/hooks/large-files.sh                  git pre-commit guard installed by game-start
production/session-state/active.md               read   (your current focus; skills update it)
production/session-state/compact-snapshot.md     write  (pre-compact) / read (session-start)
production/session-state/recovery/<session>.json write  (stop-failure) / read + archive (session-start)
production/session-state/agents/<session>/       write  (subagent-track live markers)
production/session-logs/recovery/                archived recovery notes
production/session-logs/sessions.log             append (session-end, stop-failure)
production/session-logs/agents.log               append (subagent-track)
```

Add `production/session-state/` and `production/session-logs/` to your game's `.gitignore`;
`/gameforge:game-start` does this for you.

## Testing

```bash
bash tests/hooks.test.sh -v
```

The suite builds fixture projects for each engine and runs every hook three times, once per JSON
parser: `jq`, `python3` without `jq`, and the POSIX `sed` fallback with neither, to prove the plugin
works on minimal machines. CI runs it on Linux, macOS and Windows (Git Bash).

On Windows, the repository's `.gitattributes` keeps `*.sh` files LF even with `core.autocrlf=true`.
A clone made before that file existed still has CRLF hooks; refresh it once with
`git rm -r --cached -q . && git reset --hard` (this discards uncommitted changes).
