# Security Policy

## Understanding Skill Security

GameForge skills are **markdown instruction files** that guide Claude's behavior during game development sessions. They do not execute code directly. However, skills can instruct Claude to:

- **Read and write files** in your project directory
- **Execute shell commands** via the Bash tool (builds, tests, git operations)
- **Create and modify source code** based on your requests

This means a maliciously crafted skill could potentially instruct Claude to perform unwanted file operations or execute harmful commands within your project.

## Before Installing

1. **Review skill content** — Every skill is a readable `.md` file. Check the `SKILL.md` content before use.
2. **Check `allowed-tools`** — This frontmatter field lists tools a skill may use *without asking you* while it runs. GameForge never pre-approves unscoped `Bash` or `Bash(*)`; shell access is limited to patterns such as `Bash(git diff *)` or `Bash(godot --headless *)`, and the validator enforces this. A pattern can still run code: see [Skills that run code without asking](#skills-that-run-code-without-asking).
3. **Trust the source** — Skills from this repository are reviewed by AlterLab maintainers. Third-party skills should be inspected carefully.
4. **Use Claude Code permissions** — Configure `settings.json` to deny destructive operations. See `starters/claude-config/settings.json` for a recommended permission set.

## Skills that run code without asking

A scoped pattern is not the same as no code execution. When a skill may both edit files and run a
project tool without asking, it can write a script, test, build config or engine script and then
run it. That is how the build-and-test loops work, so these skills keep their pre-approvals, and
the list below is complete: `scripts/validate.py` fails if a skill gains such a combination without
a row here, or keeps a row it no longer needs.

Run these skills only in projects you trust, the same way you would run `npm test` there yourself.
Publishing (`butler push`, deploys) and git hooks are never pre-approved.

| Skill | Runs without asking | Why it amounts to running code |
|---|---|---|
| `game-accessibility-specialist` | `npx playwright` | Playwright runs the project's test files |
| `game-ai-assets` | `ffmpeg`, `magick`, `ktx`, `npx gltf-transform` | Write output files at any path they are given |
| `game-analytics-setup` | `npm run`, `npx playwright` | npm scripts and test files are project code |
| `game-audio-director` | `ffmpeg -hide_banner -i` | Writes output files at any path it is given |
| `game-balance-check` | `npm run balance*`, `npx vitest`, `node` / `python3 tools/balance/*`, `godot --headless` | Balance scripts, tests and GDScript are project code |
| `game-ci-pipeline` | `npm run`, `npx playwright`, `godot --headless` | Scripts, tests and GDScript are project code |
| `game-economy-designer` | `node tools/*`, `python3 tools/*` | Simulation scripts are project code |
| `game-godot-specialist` | `godot --headless`, `dotnet build` | GDScript and MSBuild targets are project code |
| `game-jam-mode` | `npm run`, `npx playwright`, `godot --headless` | Scripts, tests and GDScript are project code |
| `game-localization-manager` | `npm run`, `godot --headless`, `python3 tools/*.py`, `msgfmt`, `msgmerge` | Scripts and GDScript are project code; the gettext tools write output files |
| `game-prototype` | `npm create`, `npm install`, `npm run`, `npx playwright`, `godot --headless` | Scaffolders, install scripts, npm scripts, tests and GDScript are code |
| `game-qa-lead` | `npm test`, `npm run test*`, `npx vitest`, `npx playwright`, `godot --headless`, `dotnet test` | Tests are project code |
| `game-threejs-specialist` | `npm run`, `npx vite`, `npx playwright`, `npx gltf-transform` | Scripts, `vite.config.*` and tests are project code |
| `game-unity-specialist` | `unity`, `dotnet build`, `dotnet format` | Editor batch mode runs project C#; MSBuild targets and analyzers are code |
| `game-unreal-specialist` | `RunUAT`, `UnrealEditor-Cmd` | Build automation and commandlets run project code |
| `game-ux-designer` | `npm run`, `npx playwright` | npm scripts and test files are project code |
| `game-vibe-code` | `npm install`, `npm run`, `npx playwright`, `godot --headless` | Install scripts, npm scripts, tests and GDScript are code |
| `game-web-publish` | `npm run`, `npx vite` | npm scripts and `vite.config.*` are project code |
| `game-web2d-specialist` | `npm run`, `npx vite`, `npx playwright` | Scripts, `vite.config.*` and tests are project code |

## What the Hooks Do

GameForge ships seven hooks (`hooks/hooks.json`) that run automatically when the plugin is enabled.
They are POSIX shell scripts you can read in full, they make no network requests, they do nothing
outside game projects, and they write files only under `production/session-state/` and
`production/session-logs/` after a project opts in, never through a symlink. Two of them can block a
tool call: one stops commits that would put large binaries into history as raw blobs instead of Git
LFS pointers (and, once you opt in, commit messages that do not match the convention, and it asks
before `--no-verify`), the other stops edits to engine-generated files. `/gameforge:game-start` also
installs the large-file check as a git `pre-commit` hook (`.gameforge/hooks/large-files.sh`). Details
and opt-outs: [docs/hooks.md](docs/hooks.md). `GAMEFORGE_HOOKS=off` disables all of them.

## MCP Servers and Engine Integrations

Skills recommend engine MCP servers (Unity, Unreal, Godot, Blender) but never install them. Several of
these servers execute arbitrary code in your editor and some have no authentication: keep them bound to
localhost, enable only the tools you need, and review what they change. See
[docs/mcp-integrations.md](docs/mcp-integrations.md).

## Reporting a Vulnerability

If you discover a security concern in any GameForge skill (e.g., a skill that could be exploited to exfiltrate data, execute harmful commands, or bypass permission boundaries):

1. **Do NOT open a public issue**
2. **Email:** cem.ipek@ieu.edu.tr
3. **Include:** Skill name, description of the concern, potential impact, steps to reproduce

We will acknowledge receipt within 48 hours and provide a fix or mitigation within 7 days for confirmed issues.

## Supported Versions

| Version | Supported          |
|---------|--------------------|
| 3.0.x   | Yes                |
| 2.0.x   | Security fixes only |
| < 2.0   | No                 |

## Scope

This policy covers the skill content, hooks, templates, and documentation in this repository. It does **not** cover:

- **Claude Code itself** — Report to [Anthropic](https://www.anthropic.com)
- **Third-party MCP servers** referenced in `docs/mcp-integrations.md` — Report to their respective maintainers
- **User-modified skill content** — You are responsible for changes you make to skills

## Best Practices

- Keep Claude Code updated to the latest version
- Use the principle of least privilege in your `settings.json` permissions
- Review hook scripts (`hooks/`) before enabling the plugin in a sensitive project
- Never commit `.env` files or credentials to your game project

---

*AlterLab GameForge — Built by [AlterLab Creative Technologies Laboratory](https://github.com/AlterLab-IEU)*
