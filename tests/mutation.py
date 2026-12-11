#!/usr/bin/env python3
"""Mutation check for GameForge's own test suite.

Each mutation breaks one property that `scripts/validate.py` or `tests/hooks.test.sh` claims to
guard, in a throwaway copy of the repository. The suite passes only if every mutation makes the
relevant check fail. A mutation whose edit no longer applies is an error too, so the list cannot
rot silently when the code it targets changes.

Usage: python3 tests/mutation.py [-v] [mutation-id ...]
"""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
VERBOSE = "-v" in sys.argv
ONLY = [a for a in sys.argv[1:] if not a.startswith("-")]

ORCH = "skills/workflows/game-team-orchestrator"


def replace(path: str, old: str, new: str, count: int = 1):
    def apply(root: Path) -> None:
        p = root / path
        text = p.read_text(encoding="utf-8")
        if old not in text:
            raise LookupError(f"{path}: text to mutate not found: {old[:60]!r}")
        p.write_text(text.replace(old, new, count), encoding="utf-8", newline="\n")
    return apply


def delete(path: str):
    def apply(root: Path) -> None:
        (root / path).unlink()
    return apply


def frontmatter_line(path: str, key: str, value: str):
    def apply(root: Path) -> None:
        p = root / path
        lines = p.read_text(encoding="utf-8").split("\n")
        hits = [i for i, l in enumerate(lines) if l.startswith(f"{key}:")]
        if not hits:
            raise LookupError(f"{path}: no {key}: line")
        lines[hits[0]] = f"{key}: {value}"
        p.write_text("\n".join(lines), encoding="utf-8", newline="\n")
    return apply


# (id, check, what the suite must catch, edit). check is "validate" or "hooks".
MUTATIONS = [
    # The five regressions from the December 2026 audit, plus Bash(*).
    ("delete-qa-subagent", "validate", "a deleted plugin subagent",
     delete("agents/game-qa-lead.md")),
    ("bash-flow-list", "validate", "unscoped Bash hidden in a YAML flow list",
     frontmatter_line("skills/agents/game-producer/SKILL.md", "allowed-tools",
                      "[Read, Glob, Grep, Write, Edit, AskUserQuestion, Bash]")),
    ("bash-star", "validate", "Bash(*) pre-approval",
     frontmatter_line("skills/workflows/game-retrospective/SKILL.md", "allowed-tools",
                      "Read, Glob, Grep, Write, Bash(*)")),
    ("drop-boundary", "validate", "a description without its 'Not for' boundary",
     replace(f"{ORCH}/SKILL.md", " Not for single-domain questions (use", " (use")),
    ("unknown-skill-in-pipeline", "validate", "a pipeline step naming a skill that does not exist",
     replace(f"{ORCH}/references/pipelines.md", "| 2 | playtest | skill | `game-playtest`",
             "| 2 | playtest | skill | `game-playtest-pro`")),
    ("no-subagent-cleanup", "hooks", "SubagentStop no longer freeing its slot",
     replace("hooks/subagent-track.sh", 'gf_path_safe "$LIVE_DIR/$KEY" && rm -f "$LIVE_DIR/$KEY"; TAG=STOP', "TAG=STOP")),
    # Guards added by the audit fixes.
    ("guard-reads-worktree", "hooks", "the large-file guard reading the working tree instead of the index",
     replace("hooks/git/large-files.sh", "diff --cached --raw", "diff --raw")),
    ("intent-ignores-add", "hooks", "`git add -A && git commit` no longer checked",
     replace("hooks/lib/git-intent.awk", '  if (pff) print "ADD :/"\n  else if (!npaths && all) print "ADD :/"',
             '  if (pff) print "ADD :/"\n  else if (0) print "ADD :/"')),
    ("no-verify-allowed", "hooks", "--no-verify passing without a prompt",
     replace("hooks/validate-commit.sh", "grep -qx NOVERIFY", "grep -qx NEVER")),
    ("follow-symlinks", "hooks", "state helpers following symlinks out of the project",
     replace("hooks/lib/common.sh", '    [ -L "$_gf_acc" ] && return 1\n', "")),
    ("shared-recovery-note", "hooks", "all sessions sharing one recovery note",
     replace("hooks/stop-failure.sh", '[ -n "$KEY" ] || KEY="unknown-$$"', 'KEY=shared')),
    ("ignore-engine-path", "hooks", "engine_path ignored for nested projects",
     replace("hooks/lib/common.sh", '    _gf_detect_in "$_gf_ep" && return 0\n', "    :\n")),
    ("unlisted-code-runner", "validate", "a skill that runs code without asking but is not in SECURITY.md",
     replace("SECURITY.md", "| `game-ux-designer` | `npm run`, `npx playwright` | npm scripts and test files are project code |\n", "")),
    ("starter-allows-switch", "validate", "the team starter pre-approving git switch",
     replace("starters/claude-config/settings.json", '"Bash(git add *)",', '"Bash(git add *)",\n      "Bash(git switch *)",')),
    ("case-in-substitution", "validate", "a hook with a `case` inside $( ... ), which macOS /bin/sh cannot parse",
     replace("hooks/validate-commit.sh", "  [ -n \"$_top\" ] && PENDING=$(pending_large)\n",
             "  [ -n \"$_top\" ] && PENDING=$(pending_paths | while IFS= read -r f; do\n"
             "    case \"$f\" in *.tmp) continue ;; esac\n    printf '%s\\n' \"$f\"\n  done)\n")),
]


def copy_repo(dest: Path) -> None:
    ignore = shutil.ignore_patterns(".git", "node_modules", "__pycache__")
    shutil.copytree(REPO, dest, ignore=ignore, symlinks=True)


def run_check(root: Path, check: str) -> subprocess.CompletedProcess:
    if check == "validate":
        cmd = [sys.executable, "scripts/validate.py"]
    else:
        cmd = ["bash", "tests/hooks.test.sh"]
    env = dict(os.environ, GF_TEST_PARSERS=os.environ.get("GF_TEST_PARSERS", "full"))
    return subprocess.run(cmd, cwd=root, env=env, capture_output=True, text=True, encoding="utf-8", errors="replace")


def main() -> int:
    chosen = [m for m in MUTATIONS if not ONLY or m[0] in ONLY]
    killed, survived, broken = [], [], []
    with tempfile.TemporaryDirectory(prefix="gameforge-mutation-") as tmp:
        base = Path(tmp) / "base"
        copy_repo(base)
        for check in sorted({m[1] for m in chosen}):
            r = run_check(base, check)
            if r.returncode != 0:
                print(f"baseline {check} fails before any mutation; fix that first:\n{r.stdout[-2000:]}{r.stderr[-1000:]}")
                return 2
        for mid, check, what, edit in chosen:
            root = Path(tmp) / mid
            shutil.copytree(base, root, symlinks=True)
            try:
                edit(root)
            except (LookupError, FileNotFoundError) as e:
                broken.append(mid)
                print(f"  BROKEN   {mid}: {e}")
                continue
            r = run_check(root, check)
            if r.returncode != 0:
                killed.append(mid)
                print(f"  caught   {mid}: {what}")
                if VERBOSE:
                    fails = [l for l in r.stdout.splitlines() if "FAIL" in l][:3]
                    for l in fails:
                        print(f"             {l.strip()}")
            else:
                survived.append(mid)
                print(f"  SURVIVED {mid}: {what} ({check} still passes)")
    print(f"\nmutations: {len(killed)} caught, {len(survived)} survived, {len(broken)} no longer apply")
    return 0 if not survived and not broken else 1


if __name__ == "__main__":
    sys.exit(main())
