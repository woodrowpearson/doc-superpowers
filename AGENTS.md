# doc-superpowers

Documentation orchestrator skill for AI coding agents. Generates, audits, and maintains project documentation.

## Skill Location

The main skill definition is `skills/doc-superpowers/SKILL.md`. Activate it when the user asks to set doc-superpowers up in a repository, or about documentation quality, auditing, freshness, diagrams, specs, ADRs, release notes, a work ledger (keyed issue files, ledger views, related or in-flight work), or doc-search (one MCP server over the docs and the code).

## Key Commands

| Command | Purpose |
|---------|---------|
| `init` | Generate docs from scratch |
| `audit` | Full documentation health check |
| `review-pr` | PR-scoped doc review |
| `update` | Execute doc updates from audit |
| `diagram` | Regenerate diagrams, rendered on this machine with `doc-tools.sh diagram render` |
| `sync` | Sync doc index with filesystem |
| `archive` | List the docs ready for `docs/archive/` (`doc-tools.sh archive`) and move the ones the user names (`archive --apply <doc>…`); in CI it only lists |
| `amend` | Correct approved spec or ADR text with one dated `AMENDED` block citing its record (`doc-tools.sh amend`, `--dry-run` first, on the user's yes); in CI it only proposes |
| `setup` | Set this repository up in one pass: fixed safe defaults, every write shown first |
| `help` | One-screen help: every feature and command, or one topic |
| `hooks install` | Install workflow hooks |
| `hooks status` | Show installed hooks |
| `hooks status --check` | The drift check: each committed CI copy and the `--search` launcher against what `install` writes now (exit 1 on drift; `references/hooks.md`) |
| `hooks upgrade` | `scripts/hooks/install.sh upgrade [--to vX.Y.Z] [--check]`: move a checkout install to a release tag (a plugin install updates with `claude plugin update doc-superpowers`; README → *Installing without a plugin marketplace*) |
| `hooks uninstall` | Remove installed hooks |
| `hooks install --search` | Register doc-search, the opt-in MCP server over docs and code (`docs/search/config.json`, `references/search.md`; the server is the `search/` uv package) |
| `hooks install --search-gate` | Register doc-search's readiness gate as Claude Code and Codex hooks (`.claude/settings.json`, `.codex/hooks.json`; needs the `--search` launcher, the plugin's own copy; `references/hooks.md`) |
| `release` | Draft release notes |
| `spec-generate` | Generate formal specs from design doc |
| `spec-inject` | Inject spec tasks or track drift |
| `spec-verify` | Verify spec compliance |
| `ledger` | Work ledger (opt-in, `docs/ledger/config.json`): `doc-tools.sh ledger <verb>` |
| `writing` | The writing rule's lint (opt-in, on demand; python3 3.9 or later): `doc-tools.sh writing check\|range\|ceilings\|counts\|anchors`. The rule is the marked block in `references/writing-rule.md`, copied into `AGENTS.md` or `CLAUDE.md`; the reference is `references/writing.md`. No skill action yet |

## Platform Setup

| Platform | Setup |
|----------|-------|
| Claude Code | `/plugin marketplace add woodrowpearson/doc-superpowers`, then `/plugin install doc-superpowers@doc-superpowers` (manifest: `.claude-plugin/plugin.json`) — see `README.md` |
| Cursor | `.cursor-plugin/INSTALL.md` |
| Codex | `.codex/INSTALL.md` |
| OpenCode | `.opencode/INSTALL.md` |
| Gemini CLI | `gemini extensions install https://github.com/woodrowpearson/doc-superpowers` (`gemini-extension.json` loads `GEMINI.md`) |

After installing, the entry point in each repository is `setup` (`/doc-superpowers setup`, or `scripts/doc-superpowers setup` from the plugin's root in a terminal): fixed safe defaults, every write shown first, the team's choice recorded; `references/setup.md`. `help` prints the one-screen map of every feature and command.

## Tool Mapping and Capabilities

This skill is written with Claude Code's tool names. `references/tool-mappings.md` is the one capability matrix: each client's tool for every Claude Code tool the skill names, and which hook tiers, subagent and diagram features each client supports. Read it when your client is not Claude Code; it is not repeated here.

## Directory Structure

See `CLAUDE.md` for the full directory map, key files table, and conventions.
