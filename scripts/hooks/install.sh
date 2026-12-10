#!/usr/bin/env bash
set -euo pipefail

# doc-superpowers hooks installer. `install.sh help` lists the commands.
#
# WHERE it writes — git plumbing, never guesses from the cwd. Every command
# first cds to `git rev-parse --show-toplevel` (a linked worktree or a
# submodule is its own top). Git hooks go to `git rev-parse --git-path hooks`,
# where git runs them: core.hooksPath, a worktree's common dir, a submodule's
# .git/modules/<name>/hooks. A core.hooksPath from any config but this
# repository's own (global, system) is refused: it is every repository's.
#
# HOW it writes — never through a symbolic link (safe_dest: a link at the
# target or at any directory between the repository top, or git's common dir,
# and the target is refused), and every file through a temp file beside it,
# then mv. Every check runs before the first write (the preflight_* steps), so
# a refused run writes nothing.
#
# WHAT it owns — exactly, never by a substring:
#   - a git hook whose first lines carry "doc-superpowers hook v<N>"; in a
#     hook of yours, the "# doc-superpowers:begin" … "# doc-superpowers:end"
#     block and the local copy .doc-superpowers-<hook> beside it;
#   - the same marked block in .gitattributes and in git's info/exclude;
#   - the merge.doc-index.* git config keys;
#   - in .claude/settings.local.json, each hook ENTRY whose command runs one of
#     .claude/hooks/doc-superpowers/{pre-commit-gate,post-commit-sync,session-summary}.sh
#     (a group is removed only when it held nothing else), and those scripts'
#     shared library, hook-lib.sh, beside them;
#   - a workflow whose first lines carry "doc-superpowers workflow v<N>" —
#     a RETIRED one too (doc-index-update.yml): any install --ci removes it;
#   - vendored files: `doc-tools.sh tools install|uninstall` decide (uninstall
#     removes only files identical to the plugin's copies, and says what it kept).
#   - the work ledger's two opt-in sets (never part of --all): --ledger, in a
#     git hook, the "# ledger-superpowers:begin" … "# ledger-superpowers:end"
#     block (a hook it created holds only "#!/bin/sh" and that block);
#     --ledger-claude, the same block in git's info/exclude and, in
#     .claude/settings.local.json, each hook ENTRY whose command runs
#     .claude/hooks/doc-superpowers/{ledger-session-notices,ledger-state-watch}.sh,
#     and those scripts (hook-lib.sh stays while any script that sources it
#     does). Its markers and the git tier's never match each other: each
#     uninstall takes its own.
#   - doc-search's opt-in set (--search, never part of --all): the launcher
#     .claude/doc-superpowers/search-mcp.sh and the "doc-search" key of
#     .mcpServers in .mcp.json (the rest of that file is the project's);
#   - doc-search's gate set (--search-gate, never part of --all or --search):
#     in .claude/settings.json and .codex/hooks.json, each hook HANDLER whose
#     command is exactly one of the launcher's three gate commands (session-start
#     with or without either --client), under its own event (SessionStart,
#     UserPromptSubmit, PreToolUse).
#
# STATE — the CI tier's choices (workflow set, base branch, cron, strict) are
# recorded in .claude/doc-superpowers/installed.json (state.sh), so a plain
# re-install reproduces them.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
DOC_TOOLS="$SKILL_DIR/scripts/doc-tools.sh"
# The plugin-cache parent (holding every version dir), for a plugin-cache install.
DOC_TOOLS_PARENT="$(dirname "$SKILL_DIR")"
DATE=$(date +%Y-%m-%d)

GIT_HOOKS="pre-commit post-merge post-checkout prepare-commit-msg pre-push"
CLAUDE_HOOKS="pre-commit-gate post-commit-sync session-summary"
# Sourced by every Claude hook, installed beside them (never registered).
CLAUDE_LIB="hook-lib"
CLAUDE_HOOKS_DIR=".claude/hooks/doc-superpowers"
SETTINGS_FILE=".claude/settings.local.json"
SHELL_WORKFLOWS="doc-freshness-pr doc-freshness-schedule"
CI_DEFAULT_WORKFLOWS="$SHELL_WORKFLOWS"
# Shell workflows outside the default set, installed by name (or by
# --workflows=all): no AI, no secret (final review OPS-I4).
SHELL_OPTIN_WORKFLOWS="doc-index-resolve doc-ledger-publish doc-security-schedule"
# Installed by name only, never by --workflows=all: doc-index-resolve pushes to
# other people's pull request branches.
BY_NAME_ONLY_WORKFLOWS="doc-index-resolve"
# Workflows an earlier version installed and this one no longer ships. A
# managed copy (the workflow marker) is removed by any install --ci and by a
# full uninstall, and its state entry dropped; a file without the marker is
# kept and reported. doc-index-update (retired in v3.0.0) recorded every doc
# edited on the base branch as verified, unread, and failed every run.
RETIRED_WORKFLOWS="doc-index-update"
VENDOR_DEST=".github/scripts"
BLOCK_BEGIN="# doc-superpowers:begin"
BLOCK_END="# doc-superpowers:end"
# The work ledger's set (--ledger): its own markers — not prefixed by
# BLOCK_BEGIN, which blocks_balanced / strip_blocks / has_block match.
LG_BEGIN="# ledger-superpowers:begin"
LG_END="# ledger-superpowers:end"
LEDGER_CONFIG="docs/ledger/config.json"
LEDGER_GIT_HOOKS="pre-commit pre-push post-commit"
LEDGER_CLAUDE_HOOKS="ledger-session-notices ledger-state-watch"
# doc-search's set (--search): a committed launcher, and its MCP server entry.
SEARCH_CONFIG="docs/search/config.json"
SEARCH_LAUNCHER_DEST=".claude/doc-superpowers/search-mcp.sh"
SEARCH_LAUNCHER_SRC="$SKILL_DIR/scripts/search/launch.sh"
MCP_FILE=".mcp.json"
SEARCH_SERVER="doc-search"
SEARCH_ENTRY='{"command":"sh","args":[".claude/doc-superpowers/search-mcp.sh","serve"]}'
# doc-search's gate set (--search-gate): the launcher's gate, registered as
# hooks for Claude Code and Codex, and the search rule's drift check.
GATE_CLAUDE_FILE=".claude/settings.json"
GATE_CODEX_FILE=".codex/hooks.json"
# shellcheck disable=SC2016  # expanded by the shell the client runs the hook in
GATE_CMD='sh "$(git rev-parse --show-toplevel)/.claude/doc-superpowers/search-mcp.sh" gate'
SEARCH_RULE_SRC="$SKILL_DIR/references/search-rule.md"
SEARCH_RULE_FILES="AGENTS.md CLAUDE.md"

# The workflow templates, once (a membership test is a string match).
KNOWN_WORKFLOWS=""
for _f in "$SCRIPT_DIR"/ci/*.yml; do
  [ -f "$_f" ] || continue
  _f="${_f##*/}"
  KNOWN_WORKFLOWS="$KNOWN_WORKFLOWS ${_f%.yml}"
done
KNOWN_WORKFLOWS="${KNOWN_WORKFLOWS# }"

# The plugin's version, parsed by doc-tools.sh (the first release heading of
# RELEASE-NOTES.md, line-anchored and outside code fences — the one parser
# check-version uses too), run under this installer's own bash. The AI
# templates carry it as DOC_SUPERPOWERS_VERSION, and their plugin step
# (doc-superpowers-steps/prepare-agent.sh) installs the plugin from the tag
# v<version>. Only rendering a template that holds __VERSION__ uses it, so it
# is looked up there, once, never on status / uninstall / help. A missing or
# malformed RELEASE-NOTES.md does not abort the install: the version is
# "unknown", with one WARN — and that workflow's plugin step then fails with
# an ::error:: until it is re-installed from a released plugin.
VERSION=""
ci_version() {
  [[ -z "$VERSION" ]] || return 0
  if ! VERSION=$("$BASH" "$DOC_TOOLS" tools version 2>/dev/null) || [[ -z "$VERSION" ]]; then
    VERSION="unknown"
    echo "  WARN: cannot read the plugin version from $SKILL_DIR/RELEASE-NOTES.md (doc-tools.sh tools version); workflows get DOC_SUPERPOWERS_VERSION \"vunknown\", and their plugin step fails until you re-install from a released plugin" >&2
  fi
}

# The pin an installed workflow already holds for this version from this URL, if
# any: another URL is another source, so its tag cannot be one that moved.
installed_plugin_commit() {
  local f c
  for f in .github/workflows/*.yml; do
    [ -f "$f" ] || continue
    c=$(WANT_URL="DOC_SUPERPOWERS_MARKETPLACE_URL: \"$1\"" awk -v want="DOC_SUPERPOWERS_VERSION: \"v$VERSION\"" '
      index($0, want) { same = 1 }
      index($0, ENVIRON["WANT_URL"]) { from = 1 }
      /DOC_SUPERPOWERS_COMMIT: "[0-9a-f]+"/ { pin = $2; gsub(/"/, "", pin) }
      END { if (same && from) print pin }' "$f")
    if [ -n "$c" ]; then
      printf '%s' "$c"
      return 0
    fi
  done
}

# A workflow about to be rendered that fetches the plugin and does not hold an
# empty pin (that one already fails), on stdout.
working_plugin_workflow() {
  local w f
  for w in $CI_RENDER; do
    f=".github/workflows/$w.yml"
    [ -f "$f" ] || continue
    grep -q 'DOC_SUPERPOWERS_MARKETPLACE_URL: "[^"]' "$f" || continue
    grep -q 'DOC_SUPERPOWERS_COMMIT: ""' "$f" && continue
    printf '%s' "$f"
    return 0
  done
  return 1
}

# The commit the plugin's release tag names at the marketplace URL, into
# R_COMMIT: the AI templates carry it as DOC_SUPERPOWERS_COMMIT, and their
# plugin step refuses a tag that holds another. This read of the URL (git
# ls-remote, only when a template holds __PLUGIN_COMMIT__) is the only network
# access of an install. DOC_SUPERPOWERS_PLUGIN_COMMIT replaces it, where the URL
# cannot be reached or to accept a tag that moved: a tag at another commit than
# this version's installed pin is refused, or a routine refresh would re-pin
# exactly what the pin is there to catch. A failed read keeps an installed pin,
# refuses to clear a pin (or an unpinned workflow) that works, and otherwise
# warns. With no version or URL to ask for, the WARN already given says what to do.
ci_plugin_commit() {
  local market="$1" c="${DOC_SUPERPOWERS_PLUGIN_COMMIT:-}" why have working
  if [ -n "$c" ]; then
    if ! [[ "$c" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
      {
        echo "ERROR: DOC_SUPERPOWERS_PLUGIN_COMMIT is '$c', not a commit id."
        echo "Nothing was installed."
      } >&2
      exit 1
    fi
    have=""
  else
    [ -n "$market" ] && valid_marketplace_url "$market" && [ -n "$VERSION" ] && [ "$VERSION" != unknown ] || return 0
    why="cannot read tag v$VERSION at $market"
    have=$(installed_plugin_commit "$market")
    c=$(GIT_TERMINAL_PROMPT=0 git ls-remote --tags -- "$market" "refs/tags/v$VERSION" "refs/tags/v$VERSION^{}" 2>/dev/null </dev/null \
      | awk '{ last = $1; if ($2 ~ /\^\{\}$/) peeled = $1 } END { print (peeled != "" ? peeled : last) }') || c=""
  fi
  if [[ "$c" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
    if [ -n "$have" ] && [ "$c" != "$have" ]; then
      {
        echo "ERROR: $market has tag v$VERSION at commit $c, but this version is installed at $have."
        echo "  A release tag that moved may mean a compromised release: find out why first."
        echo "  To accept it: DOC_SUPERPOWERS_PLUGIN_COMMIT=$c, then install again."
        echo "Nothing was installed."
      } >&2
      exit 1
    fi
    R_COMMIT="$c"
  elif [ -n "$have" ]; then
    echo "  $why; keeping the installed DOC_SUPERPOWERS_COMMIT $have" >&2
    R_COMMIT="$have"
  elif working=$(working_plugin_workflow); then
    {
      echo "ERROR: $why, and this install would leave $working unable to fetch the plugin."
      echo "  Install again once the tag can be read, or give its commit: DOC_SUPERPOWERS_PLUGIN_COMMIT=<the tag's commit>."
      echo "Nothing was installed."
    } >&2
    exit 1
  else
    echo "  WARN: $why; the Claude-powered workflows get DOC_SUPERPOWERS_COMMIT \"\", and their plugin step fails until you re-install where it can be read (or with DOC_SUPERPOWERS_PLUGIN_COMMIT=<the tag's commit>)" >&2
  fi
}

# shellcheck source=scripts/hooks/state.sh
source "$SCRIPT_DIR/state.sh"

# --- Help ----------------------------------------------------------------------

workflow_desc() {
  case "$1" in
    doc-freshness-pr) echo "PR opened/updated: one comment with the docs the diff leaves stale or missing; STRICT fails the check (contents: read, pull-requests: write)" ;;
    doc-freshness-schedule) echo "weekly cron: opens/updates/closes an audit issue; with docs/spec-claims/, its claims step re-runs and re-proves the spec claims (with docs/ledger/config.json, ships the ledger helper set: claims V5 reads ledger trackers) (contents: read, issues: write)" ;;
    doc-audit-update) echo "push to a non-base branch leaving docs stale: AI audit + update, a checked step commits docs to that branch (contents: write)" ;;
    doc-review-pr) echo "PR opened/updated touching indexed docs: AI review comment; @claude PR comments: tag mode (contents: read, pull-requests + issues: write)" ;;
    doc-release) echo "push to release/**: AI release-notes draft, a checked step commits it to a new branch and opens a PR (contents + pull-requests: write)" ;;
    doc-spec-verify) echo "PR opened/updated touching indexed specs: AI spec-compliance comment; with docs/spec-claims/, a non-AI claims job on every same-repository PR (claims validate, run, attest; findings fail it; with docs/ledger/config.json, ships the ledger helper set: claims V5 reads ledger trackers) (contents: read, pull-requests: write)" ;;
    doc-pr-full-cycle) echo "PR opened touching indexed docs: AI review + update + diagram + sync, a checked step commits docs to the PR branch (contents + pull-requests: write)" ;;
    doc-pr-release) echo "PR pushes: AI release-notes fragment, a checked step commits it to the PR branch; PR body edited (contents + pull-requests: write)" ;;
    doc-index-resolve) echo "push to the base, and by hand: merges the base into each open same-repository PR whose only conflict is docs/.doc-index.json, with the vendored index merge driver; pushes with a lease, dispatches --resolve-test-workflow, one PR comment (contents + pull-requests + actions: write; by name only)" ;;
    doc-ledger-publish) echo "every 30 minutes and by hand: with docs/ledger/config.json, doc-tools.sh ledger publish renders the work-ledger views from the base and pushes them to views.branch; with the config, ships the ledger helper set (contents: write; pull-requests + issues: read, for the adapters)" ;;
    doc-security-schedule) echo "weekly cron, and by hand: reads the newest release's notes (one shallow tag fetch from the marketplace URL; nothing fetched runs) and fails when the requires of docs/search/config.json is below the newest security release; no config or no requires: a warning (contents: read)" ;;
    *) echo "(no description)" ;;
  esac
}

usage() {
  local w
  cat <<EOF
doc-superpowers hooks installer

Usage:
  install.sh install   [--git [--merge-driver-only]] [--claude] [--ci] [--all] [--ledger] [--ledger-claude] [--search] [--search-gate] [CI options]
  install.sh uninstall [--git [--merge-driver-only]] [--claude] [--ci] [--all] [--ledger] [--ledger-claude] [--search] [--search-gate] [--workflows=<csv|all|none>] [--transient]
  install.sh status    [--git [--merge-driver-only]] [--claude] [--ci] [--all] [--ledger] [--ledger-claude] [--search] [--search-gate] [--json] [--check]
  install.sh upgrade   [--to vX.Y.Z] [--check] [--force] [--json]
  install.sh print-merge-driver
  install.sh help

Every command but upgrade acts on the repository holding the current
directory, at its top level (a linked worktree or a submodule is its own top
level). Nothing is ever written through a symbolic link.

Tiers:
  --git     Git hooks, where git runs them (git rev-parse --git-path hooks):
              pre-commit          reports the docs a commit leaves stale (STRICT: blocks it);
                                  with docs/spec-claims/, claims validate --staged
                                  first: a finding blocks the commit, STRICT or not
                                  also names staged new docs the index lacks (report only,
                                  never blocks)
              post-merge          reports the docs a merge left stale or missing
              post-checkout       reports the docs stale on the branch checked out
              prepare-commit-msg  lists stale docs as comment lines (editor commits)
              pre-push            reminds about unreleased commits on the pushed refs;
                                  with docs/spec-claims/, claims run over the pushed
                                  commits (advisory: never blocks)
            plus the docs/.doc-index.json merge driver (git config + .gitattributes).
            A hook of yours is kept: when it is a shell script, a marked block
            that runs ours (with git's arguments) goes right after its #! line.
            A core.hooksPath from your global or system git config is refused.
            The freshness checks get DOC_SUPERPOWERS_HOOK_BUDGET seconds (default
            20; 0: no budget), else the hook_budget key of
            .claude/doc-superpowers/hooks.conf; past it they say "check skipped
            (budget)" (STRICT: the pre-commit blocks).
  --merge-driver-only
            With --git: only the merge driver (merge.doc-index.* git config and
            the .gitattributes block), never a hook — install, uninstall and
            status alike (hooks already there are left as they are). Install
            exits 1 when merge-doc-index.sh is not beside the installer's skill.
  --claude  Claude Code hooks, per-user: registered in .claude/settings.local.json,
            both it and .claude/hooks/doc-superpowers/ excluded from git through
            git's info/exclude; commands run "\$CLAUDE_PROJECT_DIR"/.claude/hooks/…:
              pre-commit-gate   PreToolUse   checks the staged tree of a git commit
              post-commit-sync  PostToolUse  reports the docs a commit left stale
              session-summary   Stop         reports docs citing changed working-tree code
  --ci      GitHub Actions workflows, plus doc-tools.sh (and the helpers the
            installed workflows run: each step script one of them runs, no
            other) vendored into .github/scripts/ via doc-tools.sh tools
            install. Default: the shell workflows; the Claude-powered ones are
            opt-in by name (--workflows=).
  --all     All three tiers.
  --ledger  The work ledger's hooks: an opt-in set, never part of --all, that
            needs docs/ledger/config.json. Marked blocks
            ("# ledger-superpowers:begin" … ":end") where git runs hooks; in a
            hook of yours the block goes after its #! line and leading comment
            lines, before your code:
              pre-commit   doc-tools.sh ledger validate --staged (any non-zero blocks)
              pre-push     refuses provisional keys a push adds (keys.mode cas)
              post-commit  doc-tools.sh ledger inflight --push, in the background
                           (output: <git common dir>/doc-superpowers/ledger/push.log)
  --ledger-claude
            The work ledger's two Claude Code events, an opt-in set of their
            own (per-user like --claude, which it never installs; never part of
            --all; needs docs/ledger/config.json):
              ledger-session-notices  SessionStart  unacked in-flight notices (≤ 15 lines)
              ledger-state-watch      PostToolUse   (Write|Edit|MultiEdit) suggests
                                                    ledger note when state lands
                                                    under state_watch.paths
            Each uninstall (--ledger, --ledger-claude) removes its own set;
            status reports each on its own (status --claude also reports
            --ledger-claude once any of it is installed: an older install,
            say a state-watch entry without MultiEdit, reads outdated until
            install --ledger-claude is re-run). DOC_SUPERPOWERS_LEDGER_SKIP=1
            skips every leg of both, and DOC_SUPERPOWERS_SKIP=1 (every
            hook) does too.
  --search  doc-search's MCP server, an opt-in set of its own, never part of
            --all, that needs docs/search/config.json (doc-search init):
              .claude/doc-superpowers/search-mcp.sh   the launcher, a copy of the
                                  plugin's scripts/search/launch.sh (commit it)
              .mcp.json           the "doc-search" server, merged into the
                                  project's mcpServers (the rest is kept; a file
                                  that is not one JSON object is refused)
            uninstall --search removes that key and the launcher, and .mcp.json
            itself when it is left as {"mcpServers":{}}; while the
            --search-gate hooks are registered it is refused (they run the
            launcher): name --search-gate too. Nothing of it is
            recorded in installed.json. status --json reports it, under
            .tiers.search, only when --search is named.
  --search-gate
            doc-search's readiness gate, an opt-in set of its own (never part
            of --all or --search) that needs docs/search/config.json and the
            --search launcher, the plugin's own copy (install --search
            refreshes it, in the same run too). Three hook entries, each running
            sh "\$(git rev-parse --show-toplevel)/.claude/doc-superpowers/search-mcp.sh" gate <event>,
            merged into two files to commit:
              .claude/settings.json  Claude Code: SessionStart (startup|resume|
                                     clear|compact, 45 s) gate session-start
                                     --client claude,
                                     UserPromptSubmit (45 s) gate prompt,
                                     PreToolUse (*, 10 s) gate tool
              .codex/hooks.json      Codex: the same, --client codex,
                                     PreToolUse with no matcher; Codex runs
                                     them in a trusted project once each is
                                     approved in /hooks
            They gate only where the config sets "required": true. Others'
            entries are kept, and a file already holding ours is not
            rewritten. uninstall --search-gate removes our entries, and a file
            left {} or {"hooks":{}}. status reports each file (installed,
            partial, absent) and the marked doc-superpowers:search-rule block
            in AGENTS.md or CLAUDE.md, its body against the plugin's
            references/search-rule.md (current, outdated, absent; each
            copy's marker version shown, not judged); status --json reports
            it under .tiers.search_gate, only when --search-gate is named.

Machine-readable:
  status --json       the git, Claude and CI tiers (all, or those named) as one
                      JSON object (schema doc-superpowers-hooks-status/1;
                      references/hooks.md lists every state); exit 0.
                      --search adds the doc-search set and --search-gate the
                      gate set (alone, when they are the only ones named)
  status --check      the drift check: each committed copy (the installed
                      workflows, the vendored doc-tools.sh and helpers, the
                      --search launcher) against what install writes now;
                      the CI tier and --search, or those named (naming
                      neither, only other tiers: exit 2). Exit 1 when
                      a copy drifted, a workflow is recorded-missing, or
                      installed.json cannot be read; with no installed.json
                      the CI copies are untracked (exit 0). With --json, the
                      object gains .drift and .tiers.ci.drift_check
  print-merge-driver  the merge.doc-index.driver value install --git registers

Upgrade (the doc-superpowers install this installer runs from; it needs no
repository):
  upgrade   fetch the release tags (vX.Y.Z) from the install's origin and move
            it to the newest one (or --to's). The Codex install
            (~/.codex/doc-superpowers) is checked out in place at the tag (a
            clean branch checkout is fine there). Any other git checkout gets a
            new detached worktree, <parent>/doc-superpowers-v<version>, and is
            itself left as it is; DOC_SUPERPOWERS_ROOT in the env hook
            (~/.config/doc-search/env.sh, or \$DOC_SEARCH_ENV_FILE) is pointed
            at the new one, a .bak first, and ~/.claude/skills/doc-superpowers
            is relinked when it is a link into the old root. Refused (exit 3):
            a Claude Code plugin install (claude plugin update
            doc-superpowers updates it), uncommitted changes, a checkout on a
            branch (the Codex install aside), an env hook that is a link or
            assigns DOC_SUPERPOWERS_ROOT more than once, a target directory
            that exists, an older --to without --force.
  --check   whether the install is behind (exit 1) or current (exit 0), and
            the newest security release. It moves nothing: it writes the
            cache and, from a git checkout (the Codex one too), fetches the
            release tags into that checkout's .git
  --to vX.Y.Z  that release instead of the newest; an older one needs --force
  --json    one JSON object (schema doc-superpowers-upgrade/1)
  Each run caches the newest tag's release notes and a sidecar (tag,
  fetched, source) in ~/.cache/doc-superpowers/ (\$XDG_CACHE_HOME), which
  doc-search check reads. A new cache directory is made 0700; one that is
  a link, not your own, or writable by its group or others is refused.
  Exit: 0 current or done, 1 behind (--check; without --check, a failure
  part-way), 2 usage, 3 refused, 4 the fetch failed or --check could not
  finish.

Hook output: DOC_SUPERPOWERS_ADVICE (else the advice key of
.claude/doc-superpowers/hooks.conf) replaces the '/doc-superpowers <action>'
the git and Claude hooks advise: off drops it, any other text is used with
{action} replaced (update, audit, release, hooks install --git).

CI options (install --ci / --all):
  --workflows=<csv|all|none>
            A CSV of names: install those (an explicit name overrides an earlier
            "removed on purpose"). all: every template, except those removed on
            purpose, and except doc-ledger-publish on a host without
            docs/ledger/config.json (a note says so; name it to install it);
            never doc-index-resolve, which pushes to pull request branches
            (name it; once installed, all refreshes it).
            none: no workflow, only the vendored doc-tools.sh.
            Without it: the recorded set (a first install: the shell workflows).
  --base-branch NAME        target branch (default: main)
  --cron EXPR               schedule, 5 fields (default: 0 9 * * 1)
  --ci-strict[=true|false]  the PR checks fail on what is otherwise a warning
                            (default: false): doc-freshness-pr on stale docs or
                            a freshness check that cannot run, doc-spec-verify's
                            claims job on a claims check that cannot run (its
                            findings fail it either way)
  --coverage-strict[=true|false]
                            doc-freshness-pr fails on coverage findings: code
                            the PR changes that no living doc lists, a doc the
                            index lacks, or a coverage check that cannot run
                            (default: false, report only; separate from
                            --ci-strict; recorded only when on)
  --marketplace-url URL     the git URL the Claude-powered workflows fetch the
                            plugin from, at its release tag, and
                            doc-security-schedule reads the release tags and
                            notes from, failing each week when it is empty
                            (default: the plugin's own repository,
                            plugin.json's "repository"; recorded only when
                            given, and --marketplace-url= clears the
                            record). Use a mirror
                            your organization controls to keep the plugin's
                            home out of the project's files
  --resolve-test-workflow=<file>
                            the workflow file doc-index-resolve dispatches on a
                            branch it merged (a push with the job token starts
                            no workflow), e.g. tests.yml; a name of letters,
                            digits and . _ - ending .yml or .yaml, with a
                            workflow_dispatch trigger. It starts that workflow
                            only: the other checks wait for the author's next
                            push, which the comment asks for when none is named
                            (default: none; recorded only when given, and
                            --resolve-test-workflow= clears the record)
  --resolve-test-pr-input=<name>
                            the test workflow's workflow_dispatch input that
                            takes the pull request's number: the dispatch then
                            sends inputs[<name>]=<number>, and nothing else of
                            the pull request. Opt-in, because GitHub refuses an
                            input the workflow does not declare. A letter or _,
                            then letters, digits, _ and - (default: none, and
                            the dispatch sends no inputs; without
                            --resolve-test-workflow it has no effect; recorded
                            only when given, and --resolve-test-pr-input=
                            clears the record)
  --resolve-pr-runs=approved
                            a later step of yours approves the pull request's
                            own runs, which GitHub holds for approval after a
                            push with the job token: the comment then says the
                            merge's checks start once they are approved, and
                            asks for no push (default: empty, and the comment
                            asks for a push; approved or empty only; recorded
                            only when given, and --resolve-pr-runs= clears the
                            record)
  --helpers=<true|false>    deprecated, and inert: the helpers ship exactly
                            while an installed workflow runs them.
                            --helpers=false only refuses doc-pr-release
                            (selected, or already installed)
  --force                   also re-install workflows removed on purpose
  The choices are recorded (.claude/doc-superpowers/installed.json, commit it):
  a plain 'install --ci' reproduces the recorded set, branch, cron, strict,
  marketplace URL, test workflow and pr runs choice.

Uninstall options (uninstall --ci):
  --workflows=<csv|all|none>  which workflows (default: all of them, and the
                              vendored files)
  --transient                 record the removal as temporary: the next plain
                              install --ci puts them back

Workflows (--workflows= names):
EOF
  echo "  shell (the default set):"
  for w in $KNOWN_WORKFLOWS; do
    in_list "$w" "$SHELL_WORKFLOWS" || continue
    printf '    %-24s %s\n' "$w" "$(workflow_desc "$w")"
  done
  echo "  shell, opt-in by name (not part of the default set; no AI, no secret):"
  for w in $KNOWN_WORKFLOWS; do
    in_list "$w" "$SHELL_OPTIN_WORKFLOWS" || continue
    printf '    %-24s %s\n' "$w" "$(workflow_desc "$w")"
  done
  echo "  Claude-powered (opt-in; need the CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY secret):"
  for w in $KNOWN_WORKFLOWS; do
    in_list "$w" "$SHELL_WORKFLOWS" && continue
    in_list "$w" "$SHELL_OPTIN_WORKFLOWS" && continue
    printf '    %-24s %s\n' "$w" "$(workflow_desc "$w")"
  done
}

# --- Small helpers -------------------------------------------------------------

die() {
  echo "ERROR: $*" >&2
  exit 1
}

usage_error() {
  echo "ERROR: $*" >&2
  echo "       See: install.sh help" >&2
  exit 2
}

in_list() {
  case " $2 " in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

# The first lines of <file> carry <marker> (pure bash: no process per file).
has_marker() {
  local line n=0
  [ -f "$1" ] || return 1
  while [ "$n" -lt 5 ] && IFS= read -r line; do
    case "$line" in
      *"$2"[0-9]*) return 0 ;;
    esac
    n=$((n + 1))
  done < "$1"
  return 1
}
is_our_hook() { has_marker "$1" "doc-superpowers hook v"; }
is_managed_workflow() { has_marker "$1" "doc-superpowers workflow v"; }

file_mode() {
  local m=""
  m=$(stat -c '%a' "$1" 2>/dev/null) || m=$(stat -f '%Lp' "$1" 2>/dev/null) || m=""
  case "$m" in
    [0-7][0-7][0-7] | [0-7][0-7][0-7][0-7]) printf '%s' "$m" ;;
    *) return 1 ;;
  esac
}

# A value for the replacement side of sed's s|…|…|: \ & and the | delimiter escaped.
sed_repl() {
  printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'
}

# <text> single-quoted for sh.
sh_squote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

# --- Safe writes ---------------------------------------------------------------

WRITING=0   # 1 once the first write happened (preflight is over)
_TMPS=()
# Scratch directories (upgrade's), removed with everything in them.
_TMPDIRS=()
_cleanup() {
  local t
  for t in ${_TMPS[@]+"${_TMPS[@]}"}; do
    rm -f "$t"
  done
  for t in ${_TMPDIRS[@]+"${_TMPDIRS[@]}"}; do
    rm -rf "$t"
  done
  return 0
}
trap _cleanup EXIT
trap '_cleanup; exit 130' INT
trap '_cleanup; exit 143' TERM

# safe_dest <path>: exit 1 when <path>, or a directory between the repository
# top (or git's common dir) and it, is a symbolic link. A committed link would
# point the write anywhere: .claude → ~/.claude, .githooks/pre-commit →
# ~/.bashrc. A path outside both is checked with its own directory only
# (system links such as /var → /private/var are not the repository's).
safe_dest() {
  local p="$1" stop=""
  case "$p" in
    /*)
      case "$p" in
        "$TOP_ABS"/*) p="${p#"$TOP_ABS"/}" ;;
        "$GIT_COMMON_ABS"/*) stop="$GIT_COMMON_ABS" ;;
        *)
          stop="${p%/*}"
          stop="${stop%/*}"
          ;;
      esac
      ;;
  esac
  while [ -n "$p" ] && [ "$p" != "$stop" ] && [ "$p" != "/" ] && [ "$p" != "." ]; do
    if [ -L "$p" ]; then
      echo "ERROR: $p is a symbolic link$([ "$p" = "$1" ] || printf ' (on the way to %s)' "$1"): the installer never writes through a link, which could point anywhere (a committed one at ~/.bashrc). Replace it with a real file or directory, or leave this tier out.$([ "$WRITING" = 1 ] || printf ' Nothing was changed.')" >&2
      exit 1
    fi
    case "$p" in
      */*) p="${p%/*}" ;;
      *) p="" ;;
    esac
  done
}

ensure_dir() {
  safe_dest "$1"
  [ -d "$1" ] || mkdir -p "$1" || die "cannot create $1"
}

# tmp_beside <dest>: an empty temp file in <dest>'s directory → _TMP. Call it
# in the main shell (the temp file is registered for removal on exit).
tmp_beside() {
  local dir
  WRITING=1
  safe_dest "$1"
  dir=$(dirname "$1")
  ensure_dir "$dir"
  _TMP=$(mktemp "$dir/.${1##*/}.XXXXXX") || die "cannot create a temp file beside $1"
  _TMPS+=("$_TMP")
}

# commit_tmp <dest> <mode for a new file> [exec]: _TMP becomes <dest>. An
# existing <dest> keeps its mode; [exec] = 1 also makes it executable. When
# the content is unchanged, <dest> is left alone (its mtime too).
commit_tmp() {
  local dest="$1" mode="$2" m
  if [ -f "$dest" ] && cmp -s "$_TMP" "$dest"; then
    rm -f "$_TMP"
    if [ "${3:-0}" = 1 ] && [ ! -x "$dest" ]; then
      chmod a+x "$dest" || die "cannot chmod a+x $dest"
    fi
    return 0
  fi
  if [ -f "$dest" ] && m=$(file_mode "$dest"); then
    mode="$m"
  fi
  chmod "$mode" "$_TMP" || die "cannot chmod $mode $_TMP"
  if [ "${3:-0}" = 1 ]; then
    chmod a+x "$_TMP" || die "cannot chmod a+x $_TMP"
  fi
  mv -f "$_TMP" "$dest" || die "cannot replace $dest"
}

remove_file() {
  WRITING=1
  safe_dest "$1"
  rm -f "$1" || die "cannot remove $1"
}

remove_dir_if_empty() {
  if [ -d "$1" ] && [ ! -L "$1" ]; then
    rmdir "$1" 2>/dev/null || true
  fi
  return 0
}

# --- Marked blocks ---------------------------------------------------------------

# The "# doc-superpowers:begin" / ":end" lines of <file> pair up (an unpaired
# begin would make a removal run to the end of the file). [begin] [end]: other
# markers (the ledger set's).
blocks_balanced() {
  [ -f "$1" ] || return 0
  awk -v b="${2:-$BLOCK_BEGIN}" -v e="${3:-$BLOCK_END}" '
    index($0, b) == 1 { if (open) bad = 1; open = 1 }
    index($0, e) == 1 { if (!open) bad = 1; open = 0 }
    END { exit (bad || open) ? 1 : 0 }' "$1"
}

check_blocks() {
  blocks_balanced "$1" \
    || die "$1 has a '$BLOCK_BEGIN' line without its '$BLOCK_END' (or the reverse): fix or remove the doc-superpowers lines by hand, then re-run. Nothing was changed."
}

# strip_blocks <file>: <file> without its marked blocks, on stdout. Also
# removes what the pre-3.0 installer wrote:
#   - in a hook, its block (the body ran the hook with "2>/dev/null || true")
#     and the blank line it added: after the block when an "exit 0" follows,
#     before it when the block ends the file;
#   - in .gitattributes, its two lines (the "auto-resolve" comment and the
#     docs/.doc-index.json line after it) and the blank line before them.
strip_blocks() {
  awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" '
    { line[NR] = $0 }
    END {
      o = 0; i = 1
      legacy_attr = "# doc-superpowers: auto-resolve doc-index.json merge conflicts"
      while (i <= NR) {
        if (index(line[i], b) == 1) {
          old = 0; j = i
          while (j <= NR && index(line[j], e) != 1) { if (index(line[j], "2>/dev/null || true")) old = 1; j++ }
          if (old) {
            if (j + 2 <= NR && line[j + 1] == "" && index(line[j + 2], "exit 0") == 1) j++
            else if (j >= NR && o > 0 && out[o] == "") o--
          }
          i = j + 1
          continue
        }
        if (line[i] == legacy_attr && i < NR && line[i + 1] == "docs/.doc-index.json merge=doc-index") {
          if (o > 0 && out[o] == "") o--
          i += 2
          continue
        }
        out[++o] = line[i]; i++
      }
      for (k = 1; k <= o; k++) print out[k]
    }' "$1"
}

# has_block <file>: the file holds a marked block or the pre-3.0 attribute lines.
has_block() {
  [ -f "$1" ] || return 1
  grep -qF -e "$BLOCK_BEGIN" -e "# doc-superpowers: auto-resolve doc-index.json merge conflicts" "$1"
}

# upsert_block <file> <block text> <mode>: <file> without our old block(s),
# then the block appended (no blank line before it, so removal is exact).
upsert_block() {
  local f="$1"
  tmp_beside "$f"
  {
    if [ -f "$f" ]; then
      strip_blocks "$f"
    fi
    printf '%s\n' "$2"
  } > "$_TMP"
  commit_tmp "$f" "$3"
}

# remove_block <file>: drop our block(s); a file left with only blank lines
# (the installer created it) is removed.
remove_block() {
  local f="$1"
  has_block "$f" || return 0
  tmp_beside "$f"
  strip_blocks "$f" > "$_TMP"
  if ! grep -q '[^[:space:]]' "$_TMP"; then
    rm -f "$_TMP"
    remove_file "$f"
    return 0
  fi
  commit_tmp "$f" 644
}

# --- The ledger set's blocks (--ledger) ----------------------------------------
#
# Every edit keeps the rest of the file byte for byte — a missing final
# newline too — so an uninstall is the exact inverse of an install.

# lg_has_block <file>: <file> holds a ledger block.
lg_has_block() {
  [ -f "$1" ] && grep -q "^$LG_BEGIN" "$1"
}

lg_check_blocks() {
  blocks_balanced "$1" "$LG_BEGIN" "$LG_END" \
    || die "$1 has a '$LG_BEGIN' line without its '$LG_END' (or the reverse): fix or remove the ledger lines by hand, then re-run. Nothing was changed."
}

# _lg_edit <strip|insert> <file> [<block file>, - for stdin]: <file> without
# its ledger blocks, on stdout; insert also puts the block at the set's place:
# after the #! line, after a git tier block right there, and after the
# comment lines that follow — before anything the hook runs, so no exit of
# the hook's own (a trailing "exit 0") can skip it. The same place whatever
# else is in the file, so install order never changes the result.
_lg_edit() {
  local nonl=0
  if [ -s "$2" ] && [ -n "$(tail -c 1 "$2")" ]; then
    nonl=1
  fi
  awk -v mode="$1" -v b="$LG_BEGIN" -v e="$LG_END" -v db="$BLOCK_BEGIN" -v de="$BLOCK_END" -v nonl="$nonl" '
    phase == 1 { B[++nb] = $0; next }
    { last = FNR }
    inb { if (index($0, e) == 1) inb = 0; next }
    index($0, b) == 1 { inb = 1; next }
    { L[++n] = $0; src[n] = FNR }
    END {
      k = n
      if (mode == "insert") {
        k = 0
        if (n >= 1 && substr(L[1], 1, 2) == "#!") k = 1
        if (k < n && index(L[k + 1], db) == 1) {
          j = k + 1
          while (j <= n && index(L[j], de) != 1) j++
          if (j <= n) k = j
        }
        while (k < n && substr(L[k + 1], 1, 1) == "#" && index(L[k + 1], db) != 1) k++
      }
      m = 0
      for (i = 1; i <= k; i++) O[++m] = L[i]
      if (mode == "insert") for (i = 1; i <= nb; i++) O[++m] = B[i]
      for (i = k + 1; i <= n; i++) O[++m] = L[i]
      # The file ended without a newline: so does its last line, still last.
      cut = nonl && n > 0 && src[n] == last && (mode != "insert" || k < n)
      for (i = 1; i <= m; i++) printf "%s%s", O[i], ((i == m && cut) ? "" : "\n")
    }' phase=1 "${3:-/dev/null}" phase=2 "$2"
}

# lg_extract <file>: the ledger block lines of <file>.
lg_extract() {
  awk -v b="$LG_BEGIN" -v e="$LG_END" '
    index($0, b) == 1 { inb = 1 }
    inb { print }
    inb && index($0, e) == 1 { inb = 0 }' "$1"
}

# lg_block <hook>: the block this install writes into <hook> (the template
# scripts/hooks/git/ledger-<hook>, rendered, between the markers).
lg_block() {
  printf '%s — the work ledger'"'"'s %s leg (doc-superpowers install.sh --ledger; uninstall --ledger removes it)\n' "$LG_BEGIN" "$1"
  render_hook "$SCRIPT_DIR/git/ledger-$1"
  printf '%s\n' "$LG_END"
}

# _lg_left_empty <file>: nothing in <file> but blank lines and "#!/bin/sh".
_lg_left_empty() {
  ! grep -qv -e '^#!/bin/sh$' -e '^[[:space:]]*$' "$1"
}

# lg_only <file>: a hook the ledger set made — "#!/bin/sh" and its block.
lg_only() {
  local rest
  lg_has_block "$1" || return 1
  rest=$(_lg_edit strip "$1")
  ! grep -qv -e '^#!/bin/sh$' -e '^[[:space:]]*$' <<<"$rest"
}

# lg_upsert_block <file> <block>: <file> without its ledger block, the block
# appended. lg_remove_block <file>: drop it; a file left blank is removed.
lg_upsert_block() {
  local f="$1"
  tmp_beside "$f"
  {
    if [ -f "$f" ]; then
      _lg_edit strip "$f" | awk '{ print }'
    fi
    printf '%s\n' "$2"
  } > "$_TMP"
  commit_tmp "$f" 644
}
lg_remove_block() {
  local f="$1"
  lg_has_block "$f" || return 0
  tmp_beside "$f"
  _lg_edit strip "$f" > "$_TMP"
  if ! grep -q '[^[:space:]]' "$_TMP"; then
    rm -f "$_TMP"
    remove_file "$f"
    return 0
  fi
  commit_tmp "$f" 644
}

# --- Rendering -------------------------------------------------------------------

# --- Merge driver registration (merge.doc-index.driver) ---
#
# Git runs the registered value with sh, after replacing %O %A %B with its
# temp file names (and %% with %). The value resolves the driver when the
# merge RUNS, not at install time, so a plugin update reaches existing
# installs without re-registration and a pruned version dir is not fatal:
#   - plugin-cache install (basename of SKILL_DIR is a version, e.g.
#     …/doc-superpowers/3.0.0): the newest version-named sibling that has
#     scripts/merge-doc-index.sh, in numeric order (10.0.0 > 9.0.0); any other
#     sibling is never run;
#   - any other install (a git checkout): SKILL_DIR's own driver, pinned (a
#     `git pull` updates it in place).
# No driver found → conflict markers via git merge-file, exit 1 — never a
# silent ours-only result. (Against an EMPTY base: against the real one a
# line merge of two JSON edits can come out clean, i.e. unchecked and without
# markers.) The path is single-quoted for sh and its % doubled
# for git. POSIX sh and tools only (no sort -V: GNU-only).
# The hooks resolve doc-tools.sh by the same rule (_DT_RESOLVE).
# shellcheck disable=SC2016  # sh programs for git to run, not bash expansions
_MD_RESOLVE='if [ -d "$t" ]; then v=$(for d in "$t"/*/; do d=$(basename "$d"); [ -f "$t/$d/scripts/merge-doc-index.sh" ] && echo "$d"; done | grep -Ex "[0-9]+[.][0-9]+[.][0-9]+" | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1); if [ -n "$v" ]; then t=$t/$v/scripts/merge-doc-index.sh; fi; fi'
# shellcheck disable=SC2016
_MD_RUN='if [ -f "$t" ]; then exec bash "$t" "$@"; fi; echo "doc-superpowers: merge driver not found ($t); leaving conflict markers" >&2; git merge-file -L ours -L base -L theirs "$2" /dev/null "$3"; exit 1'
_DT_RESOLVE="${_MD_RESOLVE//merge-doc-index.sh/doc-tools.sh}"

# What a registration or a hook names for scripts/<name>: the version-dir
# parent (plugin cache), or the script itself (a checkout).
_resolve_target() {
  local re='^[0-9]+\.[0-9]+\.[0-9]+$' base
  base=$(basename "$SKILL_DIR")
  if [[ "$base" =~ $re ]]; then
    printf '%s' "$DOC_TOOLS_PARENT"
  else
    printf '%s' "$SKILL_DIR/scripts/$1"
  fi
}
merge_driver_target() { _resolve_target merge-doc-index.sh; }

# The exact merge.doc-index.driver value this install registers.
merge_driver_cmd() {
  local q
  q=$(merge_driver_target | sed -e "s/'/'\\\\''/g" -e 's/%/%%/g')
  printf "t='%s'; set -- %%O %%A %%B; %s; %s" "$q" "$_MD_RESOLVE" "$_MD_RUN"
}

# The driver a merge would run now for this install ("" if none).
merge_driver_resolved() {
  # shellcheck disable=SC2016  # sh program, not bash expansion
  sh -c 't=$1; '"$_MD_RESOLVE"'; if [ -f "$t" ]; then echo "$t"; fi' doc-index-merge "$(merge_driver_target)" 2>/dev/null || true
}

# The program a hook runs to find doc-tools.sh (when $DOC_TOOLS is unset),
# substituted for __DOC_TOOLS_RESOLVE__ — sed-escaped once, here.
RESOLVE_REPL=$(sed_repl "t=$(sh_squote "$(_resolve_target doc-tools.sh)"); $_DT_RESOLVE; printf '%s' \"\$t\"")

render_hook() {
  sed -e "s|__INSTALL_DATE__|$DATE|g" -e "s|__DOC_TOOLS_RESOLVE__|$RESOLVE_REPL|g" "$1"
}

# CI choices, sed-escaped when the plan is made (render_workflow runs in $(…)).
render_workflow() {
  sed \
    -e "s|__BASE_BRANCH__|$R_BASE|g" \
    -e "s|__VERSION__|v$R_VERSION|g" \
    -e "s|__CRON_SCHEDULE__|$R_CRON|g" \
    -e "s|__CI_STRICT__|$R_STRICT|g" \
    -e "s|__COVERAGE_STRICT__|$R_COVSTRICT|g" \
    -e "s|__MARKETPLACE_URL__|$R_MARKET|g" \
    -e "s|__PLUGIN_COMMIT__|$R_COMMIT|g" \
    -e "s|__RESOLVE_TEST_WORKFLOW__|$R_RTW|g" \
    -e "s|__RESOLVE_TEST_PR_INPUT__|$R_RPI|g" \
    -e "s|__RESOLVE_PR_RUNS__|$R_RPR|g" \
    "$1"
}

# --- Placement -------------------------------------------------------------------

enter_repo() {
  local top
  if ! top=$(git rev-parse --show-toplevel 2>/dev/null) || [ -z "$top" ]; then
    echo "ERROR: not a git repo (or not inside its work tree): run the installer from the repository to install into." >&2
    exit 1
  fi
  cd "$top" || die "cannot enter $top"
  TOP_ABS=$(pwd -P)
  GIT_COMMON_ABS=$(cd "$(git rev-parse --git-common-dir)" && pwd -P) || die "cannot find git's directory"
  HOOKS_DIR=$(git rev-parse --git-path hooks) || die "git rev-parse --git-path hooks failed"
  EXCLUDE_FILE=$(git rev-parse --git-path info/exclude) || die "git rev-parse --git-path info/exclude failed"
}

# The config scope core.hooksPath comes from ("" when unset).
hooks_path_scope() {
  local line rc=0 eff loc
  line=$(git config --show-scope --get core.hooksPath 2>/dev/null) || rc=$?
  case "$rc" in
    0) printf '%s' "${line%%$'\t'*}" ;;
    1) printf '' ;;
    *) # git < 2.26: no --show-scope. Local iff the value is the local one.
      eff=$(git config --get core.hooksPath 2>/dev/null || true)
      loc=$(git config --local --get core.hooksPath 2>/dev/null || true)
      if [ -z "$eff" ]; then
        printf ''
      elif [ "$eff" = "$loc" ]; then
        printf 'local'
      else
        printf 'global'
      fi
      ;;
  esac
}

# A core.hooksPath of this repository — its own config, or (extensions.
# worktreeConfig) this worktree's — is where install and uninstall act. One
# from any other scope (global, system, a command-line -c) serves every
# repository: install would add our hooks to all of them, uninstall remove
# hooks they all use. Both refuse, each saying what it would have done.
# [tier]: the flag named (default --git).
check_hooks_path_scope() {
  local scope what tier="${1:---git}"
  scope=$(hooks_path_scope)
  case "$scope" in
    "" | local | worktree) ;;
    *)
      if [ "$COMMAND" = uninstall ]; then
        what="uninstall $tier does not touch it: those hooks serve every repository. If an older doc-superpowers installer put hooks there (a hook whose first lines say 'doc-superpowers hook v1'), remove them by hand"
      else
        what="installing into it would add doc-superpowers hooks to all of them. Set a repository-local one (git config --local core.hooksPath <dir>) or unset the $scope one, then re-run"
      fi
      echo "ERROR: core.hooksPath is set in your $scope git config ($(git config --get core.hooksPath)). Git runs every repository's hooks from there, so $what. Nothing was changed." >&2
      exit 1
      ;;
  esac
}

# --- Git tier ----------------------------------------------------------------------

# The block that runs our copy from a hook of yours. POSIX sh; it goes right
# after the #! line, so it runs before anything of yours can exit or exec.
# pre-commit passes our exit code on (DOC_SUPERPOWERS_STRICT blocks the
# commit); the others never stop your hook. pre-push reads the ref lines on
# stdin, so the block hands ours a copy and your hook the same lines: the
# copy becomes your hook's stdin again, unread. A copy that fails (a full
# disk) refuses the push — git's lines are gone from stdin by then, and your
# hook (a token guard) would read nothing and pass.
integration_block() {
  local hook="$1"
  printf '%s (managed by doc-superpowers install.sh --git; uninstall --git removes it)\n' "$BLOCK_BEGIN"
  # shellcheck disable=SC2016  # hook code, expanded when the hook runs
  printf 'DOC_SP_HOOK="$(dirname "$0")/.doc-superpowers-%s"\n' "$hook"
  case "$hook" in
    pre-commit)
      # shellcheck disable=SC2016
      echo 'if [ -f "$DOC_SP_HOOK" ]; then bash "$DOC_SP_HOOK" "$@" || exit $?; fi'
      ;;
    pre-push)
      # shellcheck disable=SC2016
      echo 'if [ -f "$DOC_SP_HOOK" ] && DOC_SP_IN=$(mktemp "${TMPDIR:-/tmp}/doc-sp-push.XXXXXX"); then'
      # shellcheck disable=SC2016
      echo '  if ! cat > "$DOC_SP_IN" || ! exec < "$DOC_SP_IN"; then rm -f "$DOC_SP_IN"; echo "doc-superpowers: push refused: git'"'"'s ref lines could not be copied to $DOC_SP_IN (a full disk?), so the rest of this hook would read nothing" >&2; exit 1; fi'
      # shellcheck disable=SC2016
      echo '  bash "$DOC_SP_HOOK" "$@" < "$DOC_SP_IN" || true; rm -f "$DOC_SP_IN"'
      echo 'fi'
      ;;
    *)
      # shellcheck disable=SC2016
      echo 'if [ -f "$DOC_SP_HOOK" ]; then bash "$DOC_SP_HOOK" "$@" || true; fi'
      ;;
  esac
  printf '%s\n' "$BLOCK_END"
}

# A hook git (or sh, for a hook without #!) runs as a shell script: our POSIX
# block can go into it. Another interpreter (python, node, …) cannot take it.
host_is_shell() {
  local first w1 w2 w3
  first=""
  IFS= read -r first < "$1" || true
  case "$first" in
    '#!'*) ;;
    *) return 0 ;;
  esac
  read -r w1 w2 w3 _ <<<"${first#\#!}"
  w1="${w1##*/}"
  if [ "$w1" = env ]; then
    w1="$w2"
    case "$w1" in
      -*) w1="$w3" ;;
    esac
  fi
  case "${w1##*/}" in
    sh | bash | dash | zsh | ksh | mksh | ash | yash | posh) return 0 ;;
  esac
  return 1
}

# <host> without our block(s), our block inserted after its #! line, on stdout.
integrate_hook() {
  local blk line
  blk=$(integration_block "$2")
  strip_blocks "$1" | {
    if IFS= read -r line || [ -n "$line" ]; then
      case "$line" in
        '#!'*) printf '%s\n%s\n' "$line" "$blk" ;;
        *) printf '%s\n%s\n' "$blk" "$line" ;;
      esac
      cat
    else
      printf '%s\n' "$blk"
    fi
  }
}

# Whether <file> is what this install renders from <template>, line 2 (the
# install date) aside. A hook of another doc-superpowers version carries the
# same marker, so presence alone cannot tell a v2 hook (whose gate read
# $TOOL_INPUT, which nothing sets: it never gated) from a current one. A
# ledger block in it (the --ledger set's own) is not this tier's and is left
# out of the comparison.
render_matches() {
  local rendered
  [ -f "$1" ] || return 1
  rendered=$(render_hook "$2" | sed 2d) || return 1
  [ "$(_lg_edit strip "$1" | sed 2d)" = "$rendered" ]
}

# The integration state of <hook> in HOOKS_DIR: ours | current | outdated | none.
hook_state() {
  local dest="$HOOKS_DIR/$1"
  if is_our_hook "$dest"; then
    echo ours
  elif [ -f "$dest" ] && grep -qF "$BLOCK_BEGIN" "$dest"; then
    # The whole block, as this install writes it (an earlier pre-push block
    # differs only below its third line: it copied the ref lines unchecked).
    if [ "$(awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" 'index($0, b) == 1 { inb = 1 } inb { print } inb && index($0, e) == 1 { exit }' "$dest")" = "$(integration_block "$1")" ] \
      && [ -f "$HOOKS_DIR/.doc-superpowers-$1" ]; then
      echo current
    else
      echo outdated
    fi
  else
    echo none
  fi
}

ATTR_BLOCK="$BLOCK_BEGIN — the doc-index merge driver (install.sh --git; uninstall --git removes this block)
docs/.doc-index.json merge=doc-index
$BLOCK_END"

preflight_git() {
  local hook dest
  # --merge-driver-only writes no hook: only .gitattributes is checked (the
  # merge.doc-index.* keys are git config's to write).
  if $DRIVER_ONLY; then
    safe_dest .gitattributes
    check_blocks .gitattributes
    return 0
  fi
  check_hooks_path_scope
  safe_dest "$HOOKS_DIR"
  for hook in $GIT_HOOKS; do
    dest="$HOOKS_DIR/$hook"
    safe_dest "$dest"
    safe_dest "$HOOKS_DIR/.doc-superpowers-$hook"
    if [ -f "$dest" ] && ! is_our_hook "$dest"; then
      check_blocks "$dest"
    fi
    # A ledger block this tier re-inserts (install) or keeps (uninstall).
    lg_check_blocks "$dest"
  done
  safe_dest .gitattributes
  check_blocks .gitattributes
}

install_git() {
  local hook src dest copy rendered installed=0 integrated=0 skipped=0
  if $DRIVER_ONLY; then
    install_merge_driver
    echo "Git hooks: none touched (--merge-driver-only)"
    return 0
  fi
  ensure_dir "$HOOKS_DIR"
  echo "  Hooks directory: $HOOKS_DIR"
  for hook in $GIT_HOOKS; do
    src="$SCRIPT_DIR/git/$hook"
    [ -f "$src" ] || continue
    dest="$HOOKS_DIR/$hook"
    copy="$HOOKS_DIR/.doc-superpowers-$hook"
    # Ours, absent, or one the ledger set made: written whole, the ledger
    # block it held put back at its place (install order never matters).
    if [ ! -e "$dest" ] || is_our_hook "$dest" || lg_only "$dest"; then
      tmp_beside "$dest"
      render_hook "$src" > "$_TMP"
      if lg_has_block "$dest"; then
        rendered="$_TMP"
        tmp_beside "$dest"
        lg_extract "$dest" | _lg_edit insert "$rendered" - > "$_TMP"
        rm -f "$rendered"
      fi
      commit_tmp "$dest" 755 1
      if [ -f "$copy" ]; then
        remove_file "$copy"
      fi
      installed=$((installed + 1))
    elif host_is_shell "$dest"; then
      tmp_beside "$copy"
      render_hook "$src" > "$_TMP"
      commit_tmp "$copy" 755 1
      tmp_beside "$dest"
      integrate_hook "$dest" "$hook" > "$_TMP"
      commit_tmp "$dest" 755
      echo "  Integrated $hook into your existing hook (a marked block after its #! line runs ours)"
      integrated=$((integrated + 1))
    else
      echo "  Skipped $hook: your existing hook is not a shell script, so no block can go into it (remove it, or run the doc-superpowers hook from it yourself)"
      skipped=$((skipped + 1))
    fi
  done

  install_merge_driver
  echo "Git hooks: $installed installed, $integrated integrated, $skipped skipped"
}

# The three-way merge driver for docs/.doc-index.json (merge_driver_cmd:
# resolved at merge time, path quoted): the merge.doc-index.* git config and
# the marked .gitattributes block — all that --merge-driver-only installs.
# Re-running install replaces an older, pinned registration.
install_merge_driver() {
  if [[ -f "$SKILL_DIR/scripts/merge-doc-index.sh" ]]; then
    git config --local merge.doc-index.name "doc-superpowers index merger"
    git config --local merge.doc-index.driver "$(merge_driver_cmd)"
    if ! has_block .gitattributes || grep -qF "auto-resolve doc-index.json" .gitattributes; then
      echo "  Added merge driver to .gitattributes"
    fi
    upsert_block .gitattributes "$ATTR_BLOCK" 644
    echo "  Registered merge driver: doc-index (a merge runs: $(merge_driver_resolved))"
  fi
}

uninstall_git() {
  local hook dest copy removed=0
  if $DRIVER_ONLY; then
    uninstall_merge_driver
    echo "Git hooks: none touched (--merge-driver-only)"
    return 0
  fi
  for hook in $GIT_HOOKS; do
    dest="$HOOKS_DIR/$hook"
    copy="$HOOKS_DIR/.doc-superpowers-$hook"
    if is_our_hook "$dest" && lg_has_block "$dest"; then
      # The ledger set's block stays, in the hook it would have made itself.
      tmp_beside "$dest"
      { printf '#!/bin/sh\n'; lg_extract "$dest"; } > "$_TMP"
      commit_tmp "$dest" 755
      removed=$((removed + 1))
    elif is_our_hook "$dest"; then
      remove_file "$dest"
      removed=$((removed + 1))
    elif [ -f "$dest" ] && grep -qF "$BLOCK_BEGIN" "$dest"; then
      tmp_beside "$dest"
      strip_blocks "$dest" > "$_TMP"
      commit_tmp "$dest" 755
      removed=$((removed + 1))
    fi
    if [ -f "$copy" ]; then
      remove_file "$copy"
    fi
  done
  uninstall_merge_driver
  echo "Git hooks: $removed removed (from $HOOKS_DIR)"
}

# The merge driver's git config and .gitattributes block, removed — all that
# uninstall --merge-driver-only removes.
uninstall_merge_driver() {
  if git config --local --get merge.doc-index.driver >/dev/null 2>&1 \
    || git config --local --get merge.doc-index.name >/dev/null 2>&1; then
    git config --local --unset merge.doc-index.name 2>/dev/null || true
    git config --local --unset merge.doc-index.driver 2>/dev/null || true
    if ! git config --local --get-regexp '^merge\.doc-index\.' >/dev/null 2>&1; then
      git config --local --remove-section merge.doc-index 2>/dev/null || true
    fi
    echo "  Unregistered merge driver: doc-index"
  fi
  if has_block .gitattributes; then
    remove_block .gitattributes
    echo "  Removed merge driver from .gitattributes"
  fi
}

# --- Status: one classification, two renderings ---------------------------------------
#
# Each status_* classifies every component once, then either prints its human
# line (the default: the text earlier versions printed) or, under status
# --json, adds a record to ST_REC — "<kind> US <field>…" lines that
# status_json turns into one JSON object (references/hooks.md → *Machine-
# readable status*).
ST_REC=""
st_rec() {
  local IFS="$_SEP"
  ST_REC="$ST_REC$*"$'\n'
}

# git_hook_status <hook>: GS_STATE — installed | not-executable | outdated |
# integrated | integrated-copy-outdated | integrated-block-outdated |
# ledger-only (a hook holding only the --ledger set's block) | foreign (a hook
# of yours, without our block) | absent — and GS_DATE, a hook of ours'
# install date ("" otherwise).
git_hook_status() {
  local dest="$HOOKS_DIR/$1"
  GS_DATE=""
  case "$(hook_state "$1")" in
    ours)
      GS_DATE=$(head -3 "$dest" | sed -n 's/.*installed \([0-9-]*\).*/\1/p')
      if [ ! -x "$dest" ]; then
        GS_STATE=not-executable
      elif ! render_matches "$dest" "$SCRIPT_DIR/git/$1"; then
        GS_STATE=outdated
      else
        GS_STATE=installed
      fi
      ;;
    current)
      if render_matches "$HOOKS_DIR/.doc-superpowers-$1" "$SCRIPT_DIR/git/$1"; then
        GS_STATE=integrated
      else
        GS_STATE="integrated-copy-outdated"
      fi
      ;;
    outdated) GS_STATE="integrated-block-outdated" ;;
    *)
      if [ ! -e "$dest" ]; then
        GS_STATE=absent
      elif lg_only "$dest"; then
        GS_STATE=ledger-only
      else
        GS_STATE=foreign
      fi
      ;;
  esac
}

# merge_driver_status: MD_STATE — registered | script-missing | pinned |
# other (registered by another install) | absent — and MD_PATH: the script a
# merge runs (registered), the pinned path (pinned), the path that is gone
# (script-missing), else "". The registration is compared with the one this
# install would write rather than parsed: the path is quoted and resolved at
# merge time. A pre-3.0 registration is "<unquoted path> %O %A %B"; its path
# is everything before that suffix (it may contain spaces).
merge_driver_status() {
  local registered
  MD_STATE=absent MD_PATH=""
  registered=$(git config --local --get merge.doc-index.driver 2>/dev/null) || return 0
  if [[ "$registered" == "$(merge_driver_cmd)" ]]; then
    MD_PATH=$(merge_driver_resolved)
    if [[ -n "$MD_PATH" ]]; then
      MD_STATE=registered
    else
      MD_STATE=script-missing MD_PATH=$(merge_driver_target)
    fi
  elif [[ "$registered" == *" %O %A %B" && "$registered" != "t='"* ]]; then
    MD_PATH="${registered% %O %A %B}"
    if [[ -f "$MD_PATH" ]]; then
      MD_STATE=pinned
    else
      MD_STATE=script-missing
    fi
  else
    MD_STATE=other
  fi
}

# The merge attribute docs/.doc-index.json gets: configured (doc-index) |
# absent (unset) | other (another driver, or merge unset with -merge).
attr_status() {
  local v
  v=$(git check-attr merge -- docs/.doc-index.json 2>/dev/null)
  case "$v" in
    "docs/.doc-index.json: merge: doc-index") printf configured ;;
    "docs/.doc-index.json: merge: unspecified" | "") printf absent ;;
    *) printf other ;;
  esac
}

status_git() {
  local hook dest scope foreign=false st_attr
  scope=$(hooks_path_scope)
  if [ -n "$scope" ] && [ "$scope" != local ] && [ "$scope" != worktree ]; then
    foreign=true
  fi
  if $JSON; then
    st_rec git.dir "$HOOKS_DIR" "$scope" "$foreign" "$DRIVER_ONLY"
  elif $foreign; then
    echo "Git Hooks (dir: $HOOKS_DIR — from your $scope core.hooksPath: not this repository's; install --git refuses it):"
  else
    echo "Git Hooks (dir: $HOOKS_DIR):"
  fi
  for hook in $GIT_HOOKS; do
    $DRIVER_ONLY && break
    dest="$HOOKS_DIR/$hook"
    git_hook_status "$hook"
    if $JSON; then
      st_rec git.hook "$hook" "$GS_STATE" "$GS_DATE"
      continue
    fi
    case "$GS_STATE" in
      not-executable) printf "  ⚠ %-22s installed but not executable (git skips it): chmod +x %s\n" "$hook" "$dest" ;;
      outdated) printf "  ⚠ %-22s outdated (installed %s by another doc-superpowers version or install): re-run install --git\n" "$hook" "${GS_DATE:-unknown}" ;;
      installed) printf "  ✓ %-22s installed %s\n" "$hook" "${GS_DATE:-unknown}" ;;
      integrated) printf "  ✓ %-22s integrated (a block in your hook runs ours)\n" "$hook" ;;
      integrated-copy-outdated) printf "  ⚠ %-22s integrated, but the copy it runs (.doc-superpowers-%s) is outdated: re-run install --git\n" "$hook" "$hook" ;;
      integrated-block-outdated) printf "  ⚠ %-22s integrated with an outdated block (or its copy is missing): re-run install --git\n" "$hook" ;;
      *) printf "  ✗ %-22s not installed\n" "$hook" ;;
    esac
  done

  merge_driver_status
  st_attr=$(attr_status)
  if $JSON; then
    st_rec git.driver "$MD_STATE" "$MD_PATH"
    st_rec git.attr "$st_attr"
    return 0
  fi
  case "$MD_STATE" in
    registered) printf "  ✓ %-22s registered (a merge runs %s)\n" "merge-driver" "$MD_PATH" ;;
    script-missing) printf "  ⚠ %-22s registered but script missing: %s\n" "merge-driver" "$MD_PATH" ;;
    pinned) printf "  ⚠ %-22s registered at a pinned path (%s); re-run install --git\n" "merge-driver" "$MD_PATH" ;;
    other) printf "  ⚠ %-22s registered by another install; re-run install --git\n" "merge-driver" ;;
    *) printf "  ✗ %-22s not registered\n" "merge-driver" ;;
  esac
  if [ "$st_attr" = configured ]; then
    printf "  ✓ %-22s configured\n" ".gitattributes"
  else
    printf "  ✗ %-22s not configured\n" ".gitattributes"
  fi
}

# --- Claude tier ---------------------------------------------------------------------

# An entry is the installer's when its command runs one of its scripts.
# shellcheck disable=SC2016  # jq programs
_CLAUDE_JQ_DEFS='
  def ours: type == "object" and .type == "command" and ((.command | type) == "string")
            and (.command | test("\\.claude/hooks/doc-superpowers/(pre-commit-gate|post-commit-sync|session-summary)\\.sh"));
  def holds_ours: type == "object" and ((.hooks | type) == "array") and any(.hooks[]; ours);
  def strip: map(if holds_ours then (.hooks |= map(select(ours | not))) | select(.hooks | length > 0) else . end);
  # The ledger set'"'"'s entries (--ledger-claude): a second, disjoint owner.
  def lg_ours: type == "object" and .type == "command" and ((.command | type) == "string")
            and (.command | test("\\.claude/hooks/doc-superpowers/(ledger-session-notices|ledger-state-watch)\\.sh"));
  def lg_holds: type == "object" and ((.hooks | type) == "array") and any(.hooks[]; lg_ours);
  def lg_strip: map(if lg_holds then (.hooks |= map(select(lg_ours | not))) | select(.hooks | length > 0) else . end);
  def shape:
    if type != "object" then error("it is not a JSON object")
    elif has("hooks") and (.hooks | type) != "object" then error(".hooks is not an object")
    elif ((.hooks // {}) | to_entries | any(.value | type != "array")) then error("a .hooks event is not an array")
    else . end;'

claude_cmd() {
  # shellcheck disable=SC2016  # expanded by the shell Claude Code runs it in
  printf 'bash "$CLAUDE_PROJECT_DIR"/%s/%s.sh' "$CLAUDE_HOOKS_DIR" "$1"
}

# The settings file as one compact JSON object ({} when absent or empty).
settings_read() {
  if [ ! -e "$SETTINGS_FILE" ]; then
    echo '{}'
    return 0
  fi
  jq -cs 'if length == 0 then {} elif length == 1 then .[0] else error("it holds more than one JSON value") end' "$SETTINGS_FILE" 2>&1
}

settings_refuse() {
  echo "ERROR: $SETTINGS_FILE cannot be read as Claude Code settings (${1#jq: error*: }). Fix it, then re-run. Nothing was changed." >&2
  exit 1
}

EXCLUDE_BLOCK="$BLOCK_BEGIN — the per-user Claude Code hook tier (install.sh --claude; uninstall --claude removes this block)
$SETTINGS_FILE
$CLAUDE_HOOKS_DIR/
$BLOCK_END"

SETTINGS_NEW=""
preflight_claude() {
  local cur h
  ensure_safe_claude_paths
  cur=$(settings_read) || settings_refuse "$cur"
  SETTINGS_NEW=$(jq \
    --argjson pte "$(jq -cn --arg c "$(claude_cmd pre-commit-gate)" '{matcher: "Bash", hooks: [{type: "command", command: $c, timeout: 10}]}')" \
    --argjson pote "$(jq -cn --arg c "$(claude_cmd post-commit-sync)" '{matcher: "Bash", hooks: [{type: "command", command: $c, timeout: 10}]}')" \
    --argjson se "$(jq -cn --arg c "$(claude_cmd session-summary)" '{matcher: "", hooks: [{type: "command", command: $c, timeout: 10}]}')" \
    "$_CLAUDE_JQ_DEFS"'
    shape
    | .hooks = (.hooks // {})
    | .hooks.PreToolUse = ((.hooks.PreToolUse // []) | strip) + [$pte]
    | .hooks.PostToolUse = ((.hooks.PostToolUse // []) | strip) + [$pote]
    | .hooks.Stop = ((.hooks.Stop // []) | strip) + [$se]' <<<"$cur" 2>&1) || settings_refuse "$SETTINGS_NEW"
  for h in $CLAUDE_HOOKS $CLAUDE_LIB; do
    [ -f "$SCRIPT_DIR/claude/$h.sh" ] || die "the plugin's $SCRIPT_DIR/claude/$h.sh is missing. Nothing was changed."
  done
}

SETTINGS_STRIPPED="" SETTINGS_CUR=""
preflight_uninstall_claude() {
  local cur
  ensure_safe_claude_paths
  [ -e "$SETTINGS_FILE" ] || return 0
  cur=$(settings_read) || settings_refuse "$cur"
  SETTINGS_CUR="$cur"
  SETTINGS_STRIPPED=$(jq "$_CLAUDE_JQ_DEFS"'
    shape
    | if has("hooks") then
        . as $orig
        | reduce (.hooks | keys_unsorted[]) as $e (.;
            if any(.hooks[$e][]; holds_ours)
            then .hooks[$e] |= strip | (if (.hooks[$e] | length) == 0 then del(.hooks[$e]) else . end)
            else . end)
        | if (.hooks | length) == 0 and ($orig.hooks | length) > 0 then del(.hooks) else . end
      else . end' <<<"$cur" 2>&1) || settings_refuse "$SETTINGS_STRIPPED"
}

ensure_safe_claude_paths() {
  local h
  safe_dest "$SETTINGS_FILE"
  for h in $CLAUDE_HOOKS $CLAUDE_LIB; do
    safe_dest "$CLAUDE_HOOKS_DIR/$h.sh"
  done
  safe_dest "$EXCLUDE_FILE"
  check_blocks "$EXCLUDE_FILE"
}

install_claude() {
  local h
  ensure_dir "$CLAUDE_HOOKS_DIR"
  # The library first: a hook never runs without the copy it sources.
  tmp_beside "$CLAUDE_HOOKS_DIR/$CLAUDE_LIB.sh"
  render_hook "$SCRIPT_DIR/claude/$CLAUDE_LIB.sh" > "$_TMP"
  commit_tmp "$CLAUDE_HOOKS_DIR/$CLAUDE_LIB.sh" 644
  for h in $CLAUDE_HOOKS; do
    tmp_beside "$CLAUDE_HOOKS_DIR/$h.sh"
    render_hook "$SCRIPT_DIR/claude/$h.sh" > "$_TMP"
    commit_tmp "$CLAUDE_HOOKS_DIR/$h.sh" 755 1
  done
  tmp_beside "$SETTINGS_FILE"
  printf '%s\n' "$SETTINGS_NEW" | jq . > "$_TMP"
  commit_tmp "$SETTINGS_FILE" 644
  upsert_block "$EXCLUDE_FILE" "$EXCLUDE_BLOCK" 644
  echo "Claude Code hooks: 3 installed (pre-commit-gate, post-commit-sync, session-summary; their shared $CLAUDE_LIB.sh beside them)"
  echo "  Scripts in $CLAUDE_HOOKS_DIR/, registered in $SETTINGS_FILE — per-user: both are excluded from git ($EXCLUDE_FILE)"
  claude_tracked_note --claude
}

# An exclude entry cannot hide a file git already tracks — the settings or
# the rendered scripts (both hold this machine's paths). <flag>: the tier or
# set just installed, the one teammates re-run (--claude or --ledger-claude).
claude_tracked_note() {
  local tracked flag="${1:---claude}"
  tracked=$(git ls-files -- "$SETTINGS_FILE" "$CLAUDE_HOOKS_DIR" 2>/dev/null) || tracked=""
  if [ -n "$tracked" ]; then
    echo "  NOTE: these per-user files are tracked by git, so this machine's hook wiring would be committed for everyone:"
    printf '%s\n' "$tracked" | sed 's/^/          /'
    echo "        Untrack them to keep the tier per-user (your copies stay on disk):"
    echo "          git rm -r --cached --ignore-unmatch -- $SETTINGS_FILE $CLAUDE_HOOKS_DIR"
    echo "        Pulling that commit DELETES these files from every other clone: tell each teammate to re-run"
    echo "        'install.sh install $flag' after pulling (a permission allowlist they kept in $SETTINGS_FILE"
    echo "        comes back with: git show ORIG_HEAD:$SETTINGS_FILE)."
  fi
}

uninstall_claude() {
  local h any=0
  if [ -e "$SETTINGS_FILE" ] && [ "$(jq -c . <<<"$SETTINGS_STRIPPED")" != "$SETTINGS_CUR" ]; then
    if [ "$(jq -c . <<<"$SETTINGS_STRIPPED")" = "{}" ]; then
      remove_file "$SETTINGS_FILE"
    else
      tmp_beside "$SETTINGS_FILE"
      printf '%s\n' "$SETTINGS_STRIPPED" | jq . > "$_TMP"
      commit_tmp "$SETTINGS_FILE" 644
    fi
    any=1
  fi
  for h in $CLAUDE_HOOKS $CLAUDE_LIB; do
    # hook-lib.sh stays while the ledger set's scripts do (its SessionStart
    # script sources it).
    if [ "$h" = "$CLAUDE_LIB" ] && scripts_present "$LEDGER_CLAUDE_HOOKS"; then
      continue
    fi
    if [ -f "$CLAUDE_HOOKS_DIR/$h.sh" ]; then
      remove_file "$CLAUDE_HOOKS_DIR/$h.sh"
      any=1
    fi
  done
  remove_dir_if_empty "$CLAUDE_HOOKS_DIR"
  remove_dir_if_empty .claude/hooks
  remove_dir_if_empty .claude
  if has_block "$EXCLUDE_FILE"; then
    remove_block "$EXCLUDE_FILE"
    any=1
  fi
  if [ "$any" = 1 ]; then
    echo "Claude Code hooks: removed"
  else
    echo "Claude Code hooks: nothing to uninstall"
  fi
}

status_claude() {
  local h reg="" ev st readable=true
  $JSON || echo "Claude Code Hooks (per-user: $SETTINGS_FILE):"
  # Each registered entry of ours: "<event> <hook> <cmd>", cmd "ok" when its
  # command is the one this install writes (an older one — v2 ran the script
  # by a relative path — is outdated).
  if [ -e "$SETTINGS_FILE" ]; then
    reg=$(jq -r --arg g "$(claude_cmd pre-commit-gate)" --arg p "$(claude_cmd post-commit-sync)" \
      --arg s "$(claude_cmd session-summary)" "$_CLAUDE_JQ_DEFS"'
      {"pre-commit-gate": $g, "post-commit-sync": $p, "session-summary": $s} as $want
      | [(.hooks // {}) | to_entries[] | select(.value | type == "array") | .key as $e
       | .value[] | select(type == "object" and ((.hooks | type) == "array")) | .hooks[] | select(ours)
       | (.command | capture("doc-superpowers/(?<n>[a-z-]+)\\.sh").n) as $n
       | "\($e) \($n) \(if .command == $want[$n] then "ok" else "old" end)"] | .[]' "$SETTINGS_FILE" 2>/dev/null) \
      || { readable=false; $JSON || echo "  ⚠ $SETTINGS_FILE cannot be read as JSON"; }
  fi
  $JSON && st_rec claude.settings "$SETTINGS_FILE" "$([ -e "$SETTINGS_FILE" ] && echo true || echo false)" "$readable"
  for h in $CLAUDE_HOOKS; do
    case "$h" in
      pre-commit-gate) ev=PreToolUse ;;
      post-commit-sync) ev=PostToolUse ;;
      *) ev=Stop ;;
    esac
    # active | script-missing | outdated-command | outdated-script |
    # lib-missing | lib-outdated | absent
    if ! grep -q "^$ev $h " <<<"$reg"; then
      st=absent
    elif [ ! -f "$CLAUDE_HOOKS_DIR/$h.sh" ]; then
      st=script-missing
    elif ! grep -qxF "$ev $h ok" <<<"$reg"; then
      st=outdated-command
    elif ! render_matches "$CLAUDE_HOOKS_DIR/$h.sh" "$SCRIPT_DIR/claude/$h.sh"; then
      st=outdated-script
    elif [ ! -f "$CLAUDE_HOOKS_DIR/$CLAUDE_LIB.sh" ]; then
      st=lib-missing
    elif ! render_matches "$CLAUDE_HOOKS_DIR/$CLAUDE_LIB.sh" "$SCRIPT_DIR/claude/$CLAUDE_LIB.sh"; then
      st=lib-outdated
    else
      st=active
    fi
    if $JSON; then
      st_rec claude.hook "$h" "$st" "$ev"
      continue
    fi
    case "$st" in
      script-missing) printf "  ⚠ %-22s in settings but script missing from %s/\n" "$h" "$CLAUDE_HOOKS_DIR" ;;
      outdated-command) printf "  ⚠ %-22s outdated (registered with another version's command, not %s): re-run install --claude\n" "$h" "$(claude_cmd "$h")" ;;
      outdated-script) printf "  ⚠ %-22s outdated (its script is another doc-superpowers version's or install's): re-run install --claude\n" "$h" ;;
      lib-missing) printf "  ⚠ %-22s its shared library %s.sh is missing from %s/: re-run install --claude\n" "$h" "$CLAUDE_LIB" "$CLAUDE_HOOKS_DIR" ;;
      lib-outdated) printf "  ⚠ %-22s outdated (its shared library %s.sh is another version's or install's): re-run install --claude\n" "$h" "$CLAUDE_LIB" ;;
      active) printf "  ✓ %-22s active (%s: script + settings)\n" "$h" "$ev" ;;
      *) printf "  ✗ %-22s not installed\n" "$h" ;;
    esac
  done
}

# --- The work ledger's set (--ledger) ------------------------------------------------
#
# Two opt-in sets, neither part of --all, and like the git and Claude tiers
# per-clone / per-user (never in installed.json); each needs the config to
# install, and each uninstall takes only its own set:
#   --ledger         the git legs, as blocks (scripts/hooks/git/ledger-<hook>),
#                    never whole files: in a hook of the git tier, after its
#                    header comments (install --git puts it back after writing
#                    its hook whole, whatever the order); in a hook of yours,
#                    after its #! line and leading comments, so your own exit
#                    cannot skip it; where there is no hook, in a "#!/bin/sh"
#                    hook of its own;
#   --ledger-claude  the two Claude events, alone: it never installs the
#                    general Claude tier (--claude), whose gate a host may not
#                    want; hook-lib.sh, which ledger-session-notices.sh sources,
#                    comes with either.

LG_EXCLUDE_BLOCK="$LG_BEGIN — the per-user ledger Claude Code hooks (install.sh --ledger-claude; uninstall --ledger-claude removes this block)
$SETTINGS_FILE
$CLAUDE_HOOKS_DIR/
$LG_END"

# scripts_present <names>: one of those Claude scripts is installed.
scripts_present() {
  local h
  for h in $1; do
    [ ! -f "$CLAUDE_HOOKS_DIR/$h.sh" ] || return 0
  done
  return 1
}

lg_event() {
  case "$1" in
    ledger-session-notices) echo SessionStart ;;
    *) echo PostToolUse ;;
  esac
}

# lg_claude_present: a script of the --ledger-claude set is installed, or the
# settings file registers one of its entries.
lg_claude_present() {
  scripts_present "$LEDGER_CLAUDE_HOOKS" && return 0
  [ -e "$SETTINGS_FILE" ] || return 1
  jq -e "$_CLAUDE_JQ_DEFS"'any((.hooks // {}) | objects | .[] | arrays | .[]; lg_holds)' "$SETTINGS_FILE" >/dev/null 2>&1
}

# The matcher each event's entry is registered with. State-watch reads
# Write's content, Edit's new_string and MultiEdit's edits, so it names all
# three (3.3.1, final review OPS-m5: 3.3.0 wrote Write|Edit, which status
# now reads as outdated).
lg_matcher() {
  case "$1" in
    ledger-session-notices) echo "" ;;
    *) echo "Write|Edit|MultiEdit" ;;
  esac
}

# lg_sw_never_fires: config state_watch.paths names an entry while
# state_watch.patterns names none (absent, null, not a list, or only empty
# strings) — the state-watch hook then never fires (3.3.1, adopter finding:
# patterns defaults to []). False when the config cannot be read.
lg_sw_never_fires() {
  jq -e '(.state_watch // {}) | if type == "object" then . else {} end
    | ([.paths | arrays | .[] | strings | select(. != "")] | length) > 0
      and ([.patterns | arrays | .[] | strings | select(. != "")] | length) == 0' "$LEDGER_CONFIG" >/dev/null 2>&1
}

# Every check before the first write. Installing either set needs the config
# (one check for both flags, so the message names what was asked for).
preflight_ledger_config() {
  local asked=""
  [ "$COMMAND" = install ] || return 0
  [ ! -f "$LEDGER_CONFIG" ] || return 0
  if $DO_LEDGER; then asked="--ledger"; fi
  if $DO_LEDGER_CLAUDE; then asked="${asked:+$asked }--ledger-claude"; fi
  echo "ERROR: install $asked needs $LEDGER_CONFIG, which this repository does not have: the work ledger is not enabled here (doc-tools.sh ledger init sets it up). Nothing was changed." >&2
  exit 1
}

preflight_ledger() {
  local hook
  check_hooks_path_scope --ledger
  safe_dest "$HOOKS_DIR"
  for hook in $LEDGER_GIT_HOOKS; do
    safe_dest "$HOOKS_DIR/$hook"
    lg_check_blocks "$HOOKS_DIR/$hook"
    if [ "$COMMAND" = install ] && [ ! -f "$SCRIPT_DIR/git/ledger-$hook" ]; then
      die "the plugin's $SCRIPT_DIR/git/ledger-$hook is missing. Nothing was changed."
    fi
  done
}

preflight_ledger_claude() {
  local h cur
  safe_dest "$SETTINGS_FILE"
  for h in $LEDGER_CLAUDE_HOOKS $CLAUDE_LIB; do
    safe_dest "$CLAUDE_HOOKS_DIR/$h.sh"
    if [ "$COMMAND" = install ] && [ ! -f "$SCRIPT_DIR/claude/$h.sh" ]; then
      die "the plugin's $SCRIPT_DIR/claude/$h.sh is missing. Nothing was changed."
    fi
  done
  safe_dest "$EXCLUDE_FILE"
  lg_check_blocks "$EXCLUDE_FILE"
  if [ -e "$SETTINGS_FILE" ]; then
    cur=$(settings_read) || settings_refuse "$cur"
    cur=$(jq -c "$_CLAUDE_JQ_DEFS"'shape' <<<"$cur" 2>&1) || settings_refuse "$cur"
  fi
}

install_ledger() {
  local hook dest installed=0 skipped=0
  ensure_dir "$HOOKS_DIR"
  for hook in $LEDGER_GIT_HOOKS; do
    dest="$HOOKS_DIR/$hook"
    if [ ! -e "$dest" ]; then
      tmp_beside "$dest"
      { printf '#!/bin/sh\n'; lg_block "$hook"; } > "$_TMP"
      commit_tmp "$dest" 755 1
    elif host_is_shell "$dest"; then
      tmp_beside "$dest"
      lg_block "$hook" | _lg_edit insert "$dest" - > "$_TMP"
      commit_tmp "$dest" 755
      if [ ! -x "$dest" ]; then
        echo "  NOTE: $dest is not executable, so git skips it and the ledger block in it: chmod +x $dest"
      fi
    else
      echo "  Skipped ledger $hook: your existing hook is not a shell script, so no block can go into it (run the ledger leg from it yourself: see scripts/hooks/git/ledger-$hook)"
      skipped=$((skipped + 1))
      continue
    fi
    installed=$((installed + 1))
  done
  echo "Ledger git legs: $installed installed, $skipped skipped ($HOOKS_DIR: pre-commit validate --staged, pre-push provisional keys, post-commit in-flight push)"
}

# --ledger-claude: the two events alone (never the general --claude tier).
install_ledger_claude() {
  local h cur new
  ensure_dir "$CLAUDE_HOOKS_DIR"
  # The library first: a hook never runs without the copy it sources.
  tmp_beside "$CLAUDE_HOOKS_DIR/$CLAUDE_LIB.sh"
  render_hook "$SCRIPT_DIR/claude/$CLAUDE_LIB.sh" > "$_TMP"
  commit_tmp "$CLAUDE_HOOKS_DIR/$CLAUDE_LIB.sh" 644
  for h in $LEDGER_CLAUDE_HOOKS; do
    tmp_beside "$CLAUDE_HOOKS_DIR/$h.sh"
    render_hook "$SCRIPT_DIR/claude/$h.sh" > "$_TMP"
    commit_tmp "$CLAUDE_HOOKS_DIR/$h.sh" 755 1
  done
  # Read now: --claude, in the same run, may have just written it.
  cur=$(settings_read) || settings_refuse "$cur"
  new=$(jq \
    --argjson ss "$(jq -cn --arg c "$(claude_cmd ledger-session-notices)" '{matcher: "", hooks: [{type: "command", command: $c, timeout: 10}]}')" \
    --argjson sw "$(jq -cn --arg c "$(claude_cmd ledger-state-watch)" --arg m "$(lg_matcher ledger-state-watch)" '{matcher: $m, hooks: [{type: "command", command: $c, timeout: 10}]}')" \
    "$_CLAUDE_JQ_DEFS"'
    shape
    | .hooks = (.hooks // {})
    | .hooks.SessionStart = ((.hooks.SessionStart // []) | lg_strip) + [$ss]
    | .hooks.PostToolUse = ((.hooks.PostToolUse // []) | lg_strip) + [$sw]' <<<"$cur" 2>&1) || settings_refuse "$new"
  tmp_beside "$SETTINGS_FILE"
  printf '%s\n' "$new" | jq . > "$_TMP"
  commit_tmp "$SETTINGS_FILE" 644
  lg_upsert_block "$EXCLUDE_FILE" "$LG_EXCLUDE_BLOCK"
  echo "Ledger Claude Code hooks: 2 installed (ledger-session-notices: SessionStart; ledger-state-watch: PostToolUse Write|Edit|MultiEdit; their $CLAUDE_LIB.sh beside them)"
  echo "  Scripts in $CLAUDE_HOOKS_DIR/, registered in $SETTINGS_FILE — per-user: both are excluded from git ($EXCLUDE_FILE)"
  claude_tracked_note --ledger-claude
}

# --ledger: every ledger block (a hook it made goes whole).
uninstall_ledger() {
  local hook dest removed=0
  for hook in $LEDGER_GIT_HOOKS; do
    dest="$HOOKS_DIR/$hook"
    lg_has_block "$dest" || continue
    tmp_beside "$dest"
    _lg_edit strip "$dest" > "$_TMP"
    if _lg_left_empty "$_TMP"; then
      rm -f "$_TMP"
      remove_file "$dest"
    else
      commit_tmp "$dest" 755
    fi
    removed=$((removed + 1))
  done
  echo "Ledger git legs: $removed removed (from $HOOKS_DIR)"
}

# --ledger-claude: the two events and their scripts; hook-lib.sh only when no
# script of the general tier is left either.
uninstall_ledger_claude() {
  local h cur new any=0
  if [ -e "$SETTINGS_FILE" ]; then
    cur=$(settings_read) || settings_refuse "$cur"
    new=$(jq -c "$_CLAUDE_JQ_DEFS"'
      shape
      | if has("hooks") then
          . as $orig
          | reduce (.hooks | keys_unsorted[]) as $e (.;
              if any(.hooks[$e][]; lg_holds)
              then .hooks[$e] |= lg_strip | (if (.hooks[$e] | length) == 0 then del(.hooks[$e]) else . end)
              else . end)
          | if (.hooks | length) == 0 and ($orig.hooks | length) > 0 then del(.hooks) else . end
        else . end' <<<"$cur" 2>&1) || settings_refuse "$new"
    if [ "$new" != "$(jq -c . <<<"$cur")" ]; then
      if [ "$new" = "{}" ]; then
        remove_file "$SETTINGS_FILE"
      else
        tmp_beside "$SETTINGS_FILE"
        printf '%s\n' "$new" | jq . > "$_TMP"
        commit_tmp "$SETTINGS_FILE" 644
      fi
      any=1
    fi
  fi
  for h in $LEDGER_CLAUDE_HOOKS; do
    if [ -f "$CLAUDE_HOOKS_DIR/$h.sh" ]; then
      remove_file "$CLAUDE_HOOKS_DIR/$h.sh"
      any=1
    fi
  done
  if [ -f "$CLAUDE_HOOKS_DIR/$CLAUDE_LIB.sh" ] && ! scripts_present "$CLAUDE_HOOKS"; then
    remove_file "$CLAUDE_HOOKS_DIR/$CLAUDE_LIB.sh"
    any=1
  fi
  remove_dir_if_empty "$CLAUDE_HOOKS_DIR"
  remove_dir_if_empty .claude/hooks
  remove_dir_if_empty .claude
  if lg_has_block "$EXCLUDE_FILE"; then
    lg_remove_block "$EXCLUDE_FILE"
    any=1
  fi
  if [ "$any" = 1 ]; then
    echo "Ledger Claude Code hooks: removed"
  else
    echo "Ledger Claude Code hooks: nothing to uninstall"
  fi
}

# lg_config_note <any 0|1>: without docs/ledger/config.json, a ⚠ when a leg
# of the set is installed (it does nothing); with none installed, one plain
# line and rc 1 — the section ends there (final review DOCS-I4: a host that
# never opted in reads no warning).
lg_config_note() {
  [ ! -f "$LEDGER_CONFIG" ] || return 0
  if [ "$1" = 1 ]; then
    echo "  ⚠ $LEDGER_CONFIG is missing: the work ledger is not enabled here, so an installed leg does nothing"
    return 0
  fi
  echo "  not enabled (no $LEDGER_CONFIG); nothing of this set is installed"
  return 1
}

status_ledger() {
  local hook dest any=0
  echo "Ledger git hooks (the opt-in --ledger set; never part of --all):"
  for hook in $LEDGER_GIT_HOOKS; do
    if lg_has_block "$HOOKS_DIR/$hook"; then any=1; fi
  done
  lg_config_note "$any" || return 0
  for hook in $LEDGER_GIT_HOOKS; do
    dest="$HOOKS_DIR/$hook"
    if ! lg_has_block "$dest"; then
      printf "  ✗ %-22s not installed\n" "$hook"
    elif [ "$(lg_extract "$dest")" != "$(lg_block "$hook")" ]; then
      printf "  ⚠ %-22s outdated block (another version's, or edited): re-run install --ledger\n" "$hook"
    elif [ ! -x "$dest" ]; then
      printf "  ⚠ %-22s installed but not executable (git skips it): chmod +x %s\n" "$hook" "$dest"
    else
      printf "  ✓ %-22s installed (a block in %s)\n" "$hook" "$dest"
    fi
  done
}

status_ledger_claude() {
  local h ev reg="" any
  echo "Ledger Claude Code hooks (the opt-in --ledger-claude set, per-user; never installed by --all or --claude):"
  # Each registered entry of the set: "<event> <script> <ok|old> <command>",
  # ok when its group's matcher is the one install writes (lg_matcher).
  if [ -e "$SETTINGS_FILE" ]; then
    reg=$(jq -r --arg msw "$(lg_matcher ledger-state-watch)" --arg mss "$(lg_matcher ledger-session-notices)" "$_CLAUDE_JQ_DEFS"'
      {"ledger-state-watch": $msw, "ledger-session-notices": $mss} as $want
      | [(.hooks // {}) | to_entries[] | select(.value | type == "array") | .key as $e
       | .value[] | select(type == "object" and ((.hooks | type) == "array")) | (.matcher // "") as $m | .hooks[] | select(lg_ours)
       | (.command | capture("doc-superpowers/(?<n>[a-z-]+)\\.sh").n) as $n
       | "\($e) \($n) \(if $m == $want[$n] then "ok" else "old" end) \(.command)"] | .[]' "$SETTINGS_FILE" 2>/dev/null) \
      || reg="?"
  fi
  any=0
  [ -z "$reg" ] || any=1
  for h in $LEDGER_CLAUDE_HOOKS; do
    if [ -f "$CLAUDE_HOOKS_DIR/$h.sh" ]; then any=1; fi
  done
  lg_config_note "$any" || return 0
  if [ "$reg" = "?" ]; then
    echo "  ⚠ $SETTINGS_FILE cannot be read as JSON"
    reg=""
  fi
  for h in $LEDGER_CLAUDE_HOOKS; do
    ev=$(lg_event "$h")
    if ! grep -q "^$ev $h " <<<"$reg"; then
      printf "  ✗ %-22s not installed (install --ledger-claude)\n" "$h"
    elif [ ! -f "$CLAUDE_HOOKS_DIR/$h.sh" ]; then
      printf "  ⚠ %-22s in settings but script missing from %s/\n" "$h" "$CLAUDE_HOOKS_DIR"
    elif ! grep -qxF -e "$ev $h ok $(claude_cmd "$h")" -e "$ev $h old $(claude_cmd "$h")" <<<"$reg"; then
      printf "  ⚠ %-22s outdated (registered with another command than %s): re-run install --ledger-claude\n" "$h" "$(claude_cmd "$h")"
    elif ! grep -qxF "$ev $h ok $(claude_cmd "$h")" <<<"$reg"; then
      printf "  ⚠ %-22s outdated (registered for other tools than matcher \"%s\"): re-run install --ledger-claude\n" "$h" "$(lg_matcher "$h")"
    elif ! render_matches "$CLAUDE_HOOKS_DIR/$h.sh" "$SCRIPT_DIR/claude/$h.sh" \
      || ! render_matches "$CLAUDE_HOOKS_DIR/$CLAUDE_LIB.sh" "$SCRIPT_DIR/claude/$CLAUDE_LIB.sh"; then
      printf "  ⚠ %-22s outdated (its script or %s.sh is another version's or install's): re-run install --ledger-claude\n" "$h" "$CLAUDE_LIB"
    else
      printf "  ✓ %-22s active (%s: script + settings)\n" "$h" "$ev"
    fi
    if [ "$h" = ledger-state-watch ] && grep -q "^$ev $h " <<<"$reg" && lg_sw_never_fires; then
      echo "  ⚠ ledger-state-watch never fires: $LEDGER_CONFIG sets state_watch.paths but no state_watch.patterns (phrases such as \"next:\" or \"approved\"; a write must hold one)"
    fi
  done
}

# --- doc-search's set (--search) -----------------------------------------------------
#
# An opt-in set of its own, never part of --all and, like the ledger's, never
# recorded in installed.json. Two things, both meant to be committed:
#   - the launcher: a byte copy of the plugin's scripts/search/launch.sh at
#     .claude/doc-superpowers/search-mcp.sh. It holds no machine path: it finds
#     the plugin when it runs;
#   - the "doc-search" key of .mcp.json's mcpServers, merged per key, so every
#     other server and key of the file is kept. A file that is not one JSON
#     object (or whose mcpServers is not an object) is refused, never rewritten.
# Install needs docs/search/config.json. Uninstall removes that key and the
# launcher, and .mcp.json itself when that leaves it exactly {"mcpServers":{}}.

# preflight_search_config: installing the set needs the config.
preflight_search_config() {
  [ "$COMMAND" = install ] || return 0
  [ ! -f "$SEARCH_CONFIG" ] || return 0
  echo "ERROR: install --search needs $SEARCH_CONFIG, which this repository does not have: doc-search is not enabled here (doc-search init sets it up). Nothing was changed." >&2
  exit 1
}

# mcp_problem: why .mcp.json cannot be edited, on stdout; nothing when it is
# absent, or one JSON object whose mcpServers (if any) is an object.
mcp_problem() {
  [ -e "$MCP_FILE" ] || return 0
  if ! jq -s -e 'length == 1 and (.[0] | type) == "object"' "$MCP_FILE" >/dev/null 2>&1; then
    echo "is not one JSON object"
  elif ! jq -e '(.mcpServers // {}) | type == "object"' "$MCP_FILE" >/dev/null 2>&1; then
    echo "has an mcpServers that is not an object"
  fi
}

# Every check before the first write (install and uninstall alike).
preflight_search() {
  local why
  command -v jq >/dev/null 2>&1 \
    || die "the --search set edits $MCP_FILE with jq, which is not on PATH: install jq and re-run. Nothing was changed."
  safe_dest "$SEARCH_LAUNCHER_DEST"
  safe_dest "$MCP_FILE"
  if [ "$COMMAND" = install ] && [ ! -f "$SEARCH_LAUNCHER_SRC" ]; then
    die "the plugin's $SEARCH_LAUNCHER_SRC is missing. Nothing was changed."
  fi
  why=$(mcp_problem)
  [ -z "$why" ] || die "$MCP_FILE $why: fix it by hand, then re-run. Nothing was changed."
  if [ "$COMMAND" = uninstall ] && ! $DO_SEARCH_GATE; then
    preflight_search_uninstall_gated
  fi
}

# preflight_search_uninstall_gated: uninstall --search without --search-gate
# would leave the gate's hooks running a deleted launcher: refused while
# either hook file holds the gate's entries (a file that cannot be read is
# not judged).
preflight_search_uninstall_gated() {
  local f who held=""
  for f in "$GATE_CLAUDE_FILE" "$GATE_CODEX_FILE"; do
    who=claude
    [ "$f" = "$GATE_CLAUDE_FILE" ] || who=codex
    gate_state "$f" "$who"
    case "$GT_STATE" in
      installed | partial) held="${held:+$held and }$f" ;;
    esac
  done
  [ -z "$held" ] \
    || die "uninstall --search would remove the launcher $SEARCH_LAUNCHER_DEST, which the doc-search gate's hooks run ($held): uninstall --search-gate first, or both together (uninstall --search --search-gate). Nothing was changed."
}

# search_state: SR_LAUNCHER — installed (the plugin's copy, byte for byte) |
# outdated (anything else) | absent — and SR_ENTRY — registered (this
# install's entry) | different-command (a doc-search server with another
# definition) | absent. An .mcp.json that cannot be read has no entry.
search_state() {
  if [ ! -f "$SEARCH_LAUNCHER_DEST" ]; then
    SR_LAUNCHER=absent
  elif cmp -s "$SEARCH_LAUNCHER_DEST" "$SEARCH_LAUNCHER_SRC"; then
    SR_LAUNCHER=installed
  else
    SR_LAUNCHER=outdated
  fi
  SR_ENTRY=absent
  if [ -f "$MCP_FILE" ]; then
    SR_ENTRY=$(jq -r --arg k "$SEARCH_SERVER" --argjson e "$SEARCH_ENTRY" '
      (try .mcpServers[$k] catch null) as $x
      | if $x == null then "absent" elif $x == $e then "registered" else "different-command" end' "$MCP_FILE" 2>/dev/null) \
      || SR_ENTRY=absent
    case "$SR_ENTRY" in
      registered | different-command) ;;
      *) SR_ENTRY=absent ;;
    esac
  fi
}

install_search() {
  local new
  tmp_beside "$SEARCH_LAUNCHER_DEST"
  cat "$SEARCH_LAUNCHER_SRC" > "$_TMP"
  commit_tmp "$SEARCH_LAUNCHER_DEST" 755 1
  if [ ! -e "$MCP_FILE" ]; then
    new=$(jq -n --arg k "$SEARCH_SERVER" --argjson e "$SEARCH_ENTRY" '{mcpServers: {($k): $e}}') \
      || die "cannot build $MCP_FILE"
  elif jq -e --arg k "$SEARCH_SERVER" --argjson e "$SEARCH_ENTRY" '(.mcpServers // {})[$k] == $e' "$MCP_FILE" >/dev/null 2>&1; then
    # Already right: the file is the project's, leave its formatting alone.
    new=""
  else
    new=$(jq --arg k "$SEARCH_SERVER" --argjson e "$SEARCH_ENTRY" '.mcpServers = ((.mcpServers // {}) | .[$k] = $e)' "$MCP_FILE") \
      || die "cannot edit $MCP_FILE"
  fi
  if [ -n "$new" ]; then
    tmp_beside "$MCP_FILE"
    printf '%s\n' "$new" > "$_TMP"
    commit_tmp "$MCP_FILE" 644
  fi
  echo "doc-search MCP: launcher $SEARCH_LAUNCHER_DEST and the \"$SEARCH_SERVER\" server in $MCP_FILE installed"
  echo "  Commit both: a teammate with uv gets the server (the launcher finds doc-superpowers through DOC_SUPERPOWERS_ROOT, this checkout, the Codex install \${CODEX_HOME:-~/.codex}/doc-superpowers, or the plugin cache)"
}

uninstall_search() {
  local new any=0
  if [ -f "$MCP_FILE" ] && jq -e --arg k "$SEARCH_SERVER" '(.mcpServers // {}) | has($k)' "$MCP_FILE" >/dev/null 2>&1; then
    new=$(jq -c --arg k "$SEARCH_SERVER" 'del(.mcpServers[$k])' "$MCP_FILE") || die "cannot edit $MCP_FILE"
    if [ "$new" = '{"mcpServers":{}}' ]; then
      remove_file "$MCP_FILE"
    else
      tmp_beside "$MCP_FILE"
      jq --arg k "$SEARCH_SERVER" 'del(.mcpServers[$k])' "$MCP_FILE" > "$_TMP"
      commit_tmp "$MCP_FILE" 644
    fi
    any=1
  fi
  if [ -f "$SEARCH_LAUNCHER_DEST" ]; then
    remove_file "$SEARCH_LAUNCHER_DEST"
    any=1
  fi
  remove_dir_if_empty "${SEARCH_LAUNCHER_DEST%/*}"
  remove_dir_if_empty .claude
  if [ "$any" = 1 ]; then
    echo "doc-search MCP: removed (the \"$SEARCH_SERVER\" server from $MCP_FILE, the launcher $SEARCH_LAUNCHER_DEST)"
  else
    echo "doc-search MCP: nothing to uninstall"
  fi
}

# status_search: the human lines, or (--json) one search.state record.
status_search() {
  search_state
  if $JSON; then
    st_rec search.state "$SR_LAUNCHER" "$SR_ENTRY"
    if $CHECK && [ "$SR_LAUNCHER" = outdated ]; then ck_drift "$SEARCH_LAUNCHER_DEST" --search; fi
    return 0
  fi
  echo "doc-search MCP (the opt-in --search set):"
  if [ ! -f "$SEARCH_CONFIG" ]; then
    if [ "$SR_LAUNCHER" = absent ] && [ "$SR_ENTRY" = absent ]; then
      echo "  not enabled (no $SEARCH_CONFIG); nothing of this set is installed"
      return 0
    fi
    echo "  ⚠ $SEARCH_CONFIG is missing: doc-search is not enabled here, so the installed server answers \"not enabled\""
  fi
  case "$SR_LAUNCHER" in
    installed) echo "  ✓ launcher: installed ($SEARCH_LAUNCHER_DEST)" ;;
    outdated) echo "  ⚠ launcher: outdated: differs from the plugin's scripts/search/launch.sh (re-run install --search)" ;;
    *) echo "  ✗ launcher: not installed (install --search)" ;;
  esac
  case "$SR_ENTRY" in
    registered) echo "  ✓ entry: registered ($MCP_FILE: $SEARCH_SERVER)" ;;
    different-command) echo "  ⚠ entry: registered with a different command (re-run install --search)" ;;
    *) echo "  ✗ entry: not registered (install --search)" ;;
  esac
  if [ -n "$(mcp_problem)" ]; then
    echo "  ⚠ $MCP_FILE $(mcp_problem): no server can be read from it"
  fi
  # The launcher is a byte copy: its compare needs no install record.
  if $CHECK && [ "$SR_LAUNCHER" = outdated ]; then ck_drift "$SEARCH_LAUNCHER_DEST" --search; fi
}

# --- doc-search's gate set (--search-gate) ---------------------------------------
#
# An opt-in set of its own, never part of --all or of --search, never recorded
# in installed.json. Three hook entries, each running the committed launcher's
# gate (references/search.md → gate), merged into two committed files:
#   - .claude/settings.json (Claude Code): SessionStart (matcher
#     startup|resume|clear|compact, timeout 45; gate session-start --client
#     claude), UserPromptSubmit (45) and PreToolUse (matcher *, 10);
#   - .codex/hooks.json (Codex, the same shape): the same three, session-start
#     with --client codex, PreToolUse without a matcher (meant for all tools;
#     Codex's coverage is not verified). Codex runs it only in a trusted
#     project, once each hook is approved in /hooks.
# Per event, an entry is ours when a handler's command is exactly that event's
# gate command (for session-start, also without --client or with the other
# client's: replaced, not duplicated); every other key, event, group and
# handler is kept, and a file
# already holding the three is never rewritten. Install needs the config and
# the launcher (or --search beside it). Uninstall removes our handlers (a group
# left empty, then an event, then .hooks) and the file when that leaves {} or
# {"hooks":{}}.

# $want: {<event>: <our group>}; each group's one handler runs that event's
# command. A handler is ours when its command is that command without its
# --client, or with either client's: an entry from before --client (3.11.0
# added it to session-start), or the other client's, is replaced, not
# duplicated, and status reads it as changed.
# shellcheck disable=SC2016  # jq program
_GATE_JQ_DEFS='
  def gbase($e): $want[$e].hooks[0].command | rtrimstr(" --client claude") | rtrimstr(" --client codex");
  def gours($e): gbase($e) as $b
    | type == "object" and .type == "command"
      and (.command == $b or .command == ($b + " --client claude") or .command == ($b + " --client codex"));
  def gstrip($e): map(if type == "object" and ((.hooks | type) == "array") and any(.hooks[]; gours($e))
                      then (.hooks |= map(select(gours($e) | not))) | select(.hooks | length > 0) else . end);
  def gevent($e): ((.hooks // {})[$e] // []);
  def gcount($e): [gevent($e)[] | select(type == "object" and ((.hooks | type) == "array")) | .hooks[] | select(gours($e))] | length;
  def ghas($e): gcount($e) == 1 and any(gevent($e)[]; . == $want[$e]);'

# gate_want <claude|codex>: our groups for that client, compact. session-start
# names the client, whose MCP registration its line reports.
gate_want() {
  jq -cn --arg p "$GATE_CMD" --arg who "$1" '
    def h($e; $t): [{type: "command", command: "\($p) \($e)", timeout: $t}];
    {SessionStart: {matcher: "startup|resume|clear|compact", hooks: h("session-start --client \($who)"; 45)},
     UserPromptSubmit: {hooks: h("prompt"; 45)},
     PreToolUse: ((if $who == "claude" then {matcher: "*"} else {} end) + {hooks: h("tool"; 10)})}'
}

# gate_read <file>: the file as one compact JSON object, or why not (exit 1).
gate_read() {
  jq -cs "$_CLAUDE_JQ_DEFS"'
    if length != 1 then error("it is not one JSON object") else .[0] | shape end' "$1" 2>&1
}

# gate_why <jq output>: its first line, without jq's "jq: error (at …): ".
gate_why() {
  local w="${1%%$'\n'*}"
  printf '%s' "${w#jq: error*: }"
}

gate_refuse() {
  die "$1 cannot be read as hook settings ($(gate_why "$2")). Fix it, then re-run. Nothing was changed."
}

# preflight_search_gate_config: installing the set needs the config and the
# launcher its hooks run, the plugin's own copy (install --search writes it
# first in the same run).
preflight_search_gate_config() {
  [ "$COMMAND" = install ] || return 0
  if [ ! -f "$SEARCH_CONFIG" ]; then
    echo "ERROR: install --search-gate needs $SEARCH_CONFIG, which this repository does not have: doc-search is not enabled here (doc-search init sets it up). Nothing was changed." >&2
    exit 1
  fi
  $DO_SEARCH && return 0
  [ -f "$SEARCH_LAUNCHER_DEST" ] \
    || die "install --search-gate needs the doc-search launcher $SEARCH_LAUNCHER_DEST, which the hooks run: install --search first (or with it). Nothing was changed."
  cmp -s "$SEARCH_LAUNCHER_DEST" "$SEARCH_LAUNCHER_SRC" \
    || die "install --search-gate needs the doc-search launcher $SEARCH_LAUNCHER_DEST to be the plugin's (it differs, and a copy from before the readiness gate cannot answer the hooks): re-run install --search first (or with it). Nothing was changed."
}

# Every check before the first write; the new content of each file, computed
# here: GATE_NEW_<client> is "" when the file is to stay as it is.
GATE_NEW_CLAUDE="" GATE_NEW_CODEX=""
preflight_search_gate() {
  command -v jq >/dev/null 2>&1 \
    || die "the --search-gate set edits $GATE_CLAUDE_FILE and $GATE_CODEX_FILE with jq, which is not on PATH: install jq and re-run. Nothing was changed."
  safe_dest "$GATE_CLAUDE_FILE"
  safe_dest "$GATE_CODEX_FILE"
  GATE_NEW_CLAUDE=$(gate_plan "$GATE_CLAUDE_FILE" claude) || gate_refuse "$GATE_CLAUDE_FILE" "$GATE_NEW_CLAUDE"
  GATE_NEW_CODEX=$(gate_plan "$GATE_CODEX_FILE" codex) || gate_refuse "$GATE_CODEX_FILE" "$GATE_NEW_CODEX"
}

# gate_plan <file> <claude|codex>: on stdout, the file's new compact content
# ("" when unchanged), or (exit 1) why it cannot be read. Install merges our
# entries; uninstall strips them.
gate_plan() {
  local cur="{}" new want
  if [ -e "$1" ]; then
    cur=$(gate_read "$1") || { printf '%s' "$cur"; return 1; }
  elif [ "$COMMAND" = uninstall ]; then
    return 0
  fi
  want=$(gate_want "$2")
  if [ "$COMMAND" = install ]; then
    new=$(jq -c --argjson want "$want" "$_GATE_JQ_DEFS"'
      reduce ($want | keys_unsorted[]) as $e (.;
        if ghas($e) then .
        else .hooks = (.hooks // {}) | .hooks[$e] = ((gevent($e) | gstrip($e)) + [$want[$e]]) end)' <<<"$cur" 2>&1) \
      || { printf '%s' "$new"; return 1; }
    [ -e "$1" ] && [ "$new" = "$cur" ] && return 0
  else
    new=$(jq -c --argjson want "$want" "$_GATE_JQ_DEFS"'
      . as $orig
      | reduce ($want | keys_unsorted[]) as $e (.;
          if gcount($e) > 0
          then .hooks[$e] |= gstrip($e) | (if (.hooks[$e] | length) == 0 then del(.hooks[$e]) else . end)
          else . end)
      | if (.hooks | length) == 0 and ($orig.hooks | length) > 0 then del(.hooks) else . end' <<<"$cur" 2>&1) \
      || { printf '%s' "$new"; return 1; }
    [ "$new" = "$cur" ] && return 0
  fi
  printf '%s' "$new"
}

# gate_required: the config sets "required": true (without it the gate allows everything).
gate_required() {
  jq -e '.required == true' "$SEARCH_CONFIG" >/dev/null 2>&1
}

install_search_gate() {
  local f new
  for f in "$GATE_CLAUDE_FILE" "$GATE_CODEX_FILE"; do
    new="$GATE_NEW_CLAUDE"
    [ "$f" = "$GATE_CLAUDE_FILE" ] || new="$GATE_NEW_CODEX"
    [ -n "$new" ] || continue
    tmp_beside "$f"
    printf '%s\n' "$new" | jq . > "$_TMP"
    commit_tmp "$f" 644
  done
  echo "doc-search gate: SessionStart, UserPromptSubmit and PreToolUse registered in $GATE_CLAUDE_FILE (Claude Code) and $GATE_CODEX_FILE (Codex)"
  echo "  Commit both. Codex runs $GATE_CODEX_FILE only in a trusted project, once each hook is approved in /hooks."
  echo "  The hooks allow everything for a developer without doc-superpowers installed, or with DOC_SEARCH_GATE=0."
  gate_required || echo "  NOTE: $SEARCH_CONFIG does not set \"required\": true, so the hooks allow everything until it does."
}

uninstall_search_gate() {
  local f new any=0
  for f in "$GATE_CLAUDE_FILE" "$GATE_CODEX_FILE"; do
    new="$GATE_NEW_CLAUDE"
    [ "$f" = "$GATE_CLAUDE_FILE" ] || new="$GATE_NEW_CODEX"
    [ -n "$new" ] || continue
    any=1
    if [ "$new" = '{}' ] || [ "$new" = '{"hooks":{}}' ]; then
      remove_file "$f"
    else
      tmp_beside "$f"
      printf '%s\n' "$new" | jq . > "$_TMP"
      commit_tmp "$f" 644
    fi
  done
  remove_dir_if_empty "${GATE_CODEX_FILE%/*}"
  remove_dir_if_empty .claude
  if [ "$any" = 1 ]; then
    echo "doc-search gate: removed (its entries in $GATE_CLAUDE_FILE and $GATE_CODEX_FILE)"
  else
    echo "doc-search gate: nothing to uninstall"
  fi
}

# gate_state <file> <claude|codex>: GT_STATE — installed (the three entries,
# exactly) | partial (some of ours, not all right; GT_WRONG names those events)
# | absent | unreadable (GT_WHY says why).
gate_state() {
  local cur want n
  GT_WRONG="" GT_WHY=""
  if [ ! -e "$1" ]; then
    GT_STATE=absent
    return 0
  fi
  if ! cur=$(gate_read "$1"); then
    GT_STATE=unreadable GT_WHY=$(gate_why "$cur")
    return 0
  fi
  want=$(gate_want "$2")
  GT_WRONG=$(jq -r --argjson want "$want" "$_GATE_JQ_DEFS"'
    [($want | keys_unsorted[]) as $e | select(ghas($e) | not) | $e] | join(", ")' <<<"$cur")
  n=$(jq -r --argjson want "$want" "$_GATE_JQ_DEFS"'
    [($want | keys_unsorted[]) as $e | gcount($e)] | add' <<<"$cur")
  if [ -z "$GT_WRONG" ]; then
    GT_STATE=installed
  elif [ "$n" = 0 ]; then
    GT_STATE=absent
  else
    GT_STATE=partial
  fi
}

# rule_block <file>: the first marked search-rule block. Line 1 is its
# opening marker's version; then its body, the lines strictly between the
# markers; then a "." line, so a trailing blank line in the body survives the
# command substitution that reads it. A CR ending a line is dropped first: a
# CRLF copy is the same text. Exit 1: no opening marker; 2: no closing marker
# after it (the body runs to the end of the file). Callers check that <file>
# is readable first (awk would exit 2 for that too).
rule_block() {
  awk '
    { sub(/\r$/, "") }
    !s && /^<!-- doc-superpowers:search-rule v[0-9]+\.[0-9]+\.[0-9]+ -->$/ {
      s = 1
      v = $0
      sub(/^<!-- doc-superpowers:search-rule v/, "", v)
      sub(/ -->$/, "", v)
      print v
      next
    }
    s && $0 == "<!-- /doc-superpowers:search-rule -->" { e = 1; exit }
    s { print }
    END {
      if (s) print "."
      exit s ? (e ? 0 : 2) : 1
    }' "$1"
}

# search_rule_state: SRULE — current (the body of every marked block in
# AGENTS.md and CLAUDE.md is the template's; the marker versions are not
# compared) | outdated (one body differs, or a block has no closing marker) |
# absent (no opening marker in either file, or the plugin has no template
# with a block) — SRULE_IN, the files that decide with their marker versions
# ("AGENTS.md: v3.10.0"), and SRULE_COPIES, one "<file> <state> <version>"
# line per file with a block. A file that cannot be read is not judged: its
# line is "<file> unreadable" (no version), and the readable files decide.
search_rule_state() {
  local f tpl blk rc ver cur_in="" out_in=""
  SRULE=absent SRULE_IN="" SRULE_COPIES=""
  [ -f "$SEARCH_RULE_SRC" ] && [ -r "$SEARCH_RULE_SRC" ] || return 0
  tpl=$(rule_block "$SEARCH_RULE_SRC") || return 0
  tpl="${tpl#*$'\n'}"
  for f in $SEARCH_RULE_FILES; do
    [ -f "$f" ] || continue
    if [ ! -r "$f" ]; then
      SRULE_COPIES="$SRULE_COPIES$f unreadable"$'\n'
      continue
    fi
    rc=0
    blk=$(rule_block "$f") || rc=$?
    [ "$rc" != 1 ] || continue
    ver="${blk%%$'\n'*}"
    if [ "$rc" = 0 ] && [ "${blk#*$'\n'}" = "$tpl" ]; then
      cur_in="$cur_in; $f: v$ver"
      SRULE_COPIES="$SRULE_COPIES$f current $ver"$'\n'
    else
      if [ "$rc" = 0 ]; then
        out_in="$out_in; $f: v$ver"
      else
        out_in="$out_in; $f: v$ver, no end marker"
      fi
      SRULE_COPIES="$SRULE_COPIES$f outdated $ver"$'\n'
    fi
  done
  if [ -n "$out_in" ]; then
    SRULE=outdated SRULE_IN="${out_in#; }"
  elif [ -n "$cur_in" ]; then
    SRULE=current SRULE_IN="${cur_in#; }"
  fi
}

# status_search_gate: the human lines, or (--json) one search_gate.state record
# and one search_gate.rule record per file holding a marked block.
status_search_gate() {
  local cl cx f who st ver
  gate_state "$GATE_CLAUDE_FILE" claude
  cl="$GT_STATE"
  gate_state "$GATE_CODEX_FILE" codex
  cx="$GT_STATE"
  search_rule_state
  if $JSON; then
    [ "$cl" != unreadable ] || cl=absent
    [ "$cx" != unreadable ] || cx=absent
    st_rec search_gate.state "$cl" "$cx" "$SRULE"
    while read -r f st ver; do
      if [ -n "$f" ]; then st_rec search_gate.rule "$f" "$st" "${ver:-}"; fi
    done <<<"$SRULE_COPIES"
    return 0
  fi
  echo "doc-search gate (the opt-in --search-gate set):"
  if [ ! -f "$SEARCH_CONFIG" ]; then
    if [ "$cl" = absent ] && [ "$cx" = absent ]; then
      echo "  not enabled (no $SEARCH_CONFIG); nothing of this set is installed"
      return 0
    fi
    echo "  ⚠ $SEARCH_CONFIG is missing: doc-search is not enabled here, so the hooks allow everything"
  elif ! gate_required; then
    echo "  $SEARCH_CONFIG does not set \"required\": true, so the hooks allow everything"
  fi
  for f in "$GATE_CLAUDE_FILE" "$GATE_CODEX_FILE"; do
    who=claude
    [ "$f" = "$GATE_CLAUDE_FILE" ] || who=codex
    gate_state "$f" "$who"
    case "$GT_STATE" in
      installed)
        if [ "$who" = claude ]; then
          echo "  ✓ $f: installed (SessionStart, UserPromptSubmit, PreToolUse)"
        else
          echo "  ✓ $f: installed (SessionStart, UserPromptSubmit, PreToolUse; Codex runs them once the project is trusted and they are approved in /hooks)"
        fi
        ;;
      partial) echo "  ⚠ $f: partial: missing or changed: $GT_WRONG (re-run install --search-gate)" ;;
      unreadable) echo "  ⚠ $f cannot be read as hook settings ($GT_WHY): fix it by hand, then re-run install --search-gate" ;;
      *) echo "  ✗ $f: not registered (install --search-gate)" ;;
    esac
  done
  for st in "$cl" "$cx"; do
    case "$st" in
      installed | partial)
        if [ ! -f "$SEARCH_LAUNCHER_DEST" ]; then
          echo "  ⚠ the hooks run $SEARCH_LAUNCHER_DEST, which is not installed (install --search)"
        elif ! cmp -s "$SEARCH_LAUNCHER_DEST" "$SEARCH_LAUNCHER_SRC"; then
          echo "  ⚠ the hooks run $SEARCH_LAUNCHER_DEST, which differs from the plugin's scripts/search/launch.sh: a copy from before the readiness gate cannot answer them (re-run install --search)"
        fi
        break
        ;;
    esac
  done
  case "$SRULE" in
    current) echo "  ✓ search rule: current ($SRULE_IN)" ;;
    outdated) echo "  ⚠ search rule: outdated ($SRULE_IN): differs from the plugin's references/search-rule.md (copy its marked block again)" ;;
    *)
      if [ -f "$SEARCH_RULE_SRC" ]; then
        echo "  ✗ search rule: absent (no marked doc-superpowers:search-rule block in AGENTS.md or CLAUDE.md)"
      else
        echo "  ✗ search rule: absent (this plugin has no references/search-rule.md to compare with)"
      fi
      ;;
  esac
  while read -r f st ver; do
    if [ "$st" = unreadable ]; then
      echo "  ⚠ $f cannot be read: its search rule is not checked (fix its permissions)"
    fi
  done <<<"$SRULE_COPIES"
}

# --- CI tier -------------------------------------------------------------------------

# Branch names: what git accepts AND what a workflow line takes as is (the
# value lands in YAML flow lists, quoted strings and a shell command).
valid_branch() {
  local re='^[A-Za-z0-9][A-Za-z0-9._/-]*$'
  [[ "$1" =~ $re ]] && git check-ref-format "refs/heads/$1" >/dev/null 2>&1
}
# Five cron fields of digits, names, * , - / (GitHub's syntax).
valid_cron() {
  local re='^[A-Za-z0-9*,/-]+([[:space:]]+[A-Za-z0-9*,/-]+){4}$'
  [[ "$1" =~ $re ]]
}
# A marketplace URL: what git clone takes and a double-quoted YAML value
# carries as is — no space, quote, backslash or $ (no expression), and not
# an option.
valid_marketplace_url() {
  local re='^[A-Za-z0-9._~:/@%+=,][A-Za-z0-9._~:/@%+=,-]*$'
  [[ "$1" =~ $re ]]
}

# A workflow file name, as .github/workflows/ holds it and a double-quoted YAML
# value and a REST path carry it as is: no slash, space, quote or $.
valid_workflow_file() {
  local re='^[A-Za-z0-9._-]+\.ya?ml$'
  [[ "$1" =~ $re ]]
}

# A workflow_dispatch input name, as GitHub takes one and a double-quoted YAML
# value and gh's -f inputs[<name>]=<value> carry it as is: a letter or _, then
# letters, digits, _ and -.
valid_input_name() {
  local re='^[A-Za-z_][A-Za-z0-9_-]*$'
  [[ "$1" =~ $re ]]
}

# --resolve-pr-runs' one value: a later step approves the pull request runs
# the resolver's push holds (index-resolve.sh RESOLVE_PR_RUNS).
valid_pr_runs() {
  [ "$1" = approved ]
}

# plugin_marketplace_url: the plugin's own repository (plugin.json's
# "repository", a URL or {url}) as a git URL ending in .git — where a
# Claude-powered workflow fetches the plugin unless --marketplace-url names
# another. Empty when plugin.json names none.
plugin_marketplace_url() {
  local u
  u=$(jq -r '.repository | if type == "object" then .url else . end // empty' \
    "$SKILL_DIR/.claude-plugin/plugin.json" 2>/dev/null) || u=""
  u="${u%/}"
  case "$u" in
    "") return 0 ;;
    *.git) ;;
    *) u="$u.git" ;;
  esac
  printf '%s' "$u"
}

# Parse a --workflows CSV into CSV_NAMES: trimmed, de-duplicated, validated.
parse_workflow_csv() {
  local raw="$1" n k IFS_save="$IFS"
  CSV_NAMES=""
  IFS=','
  set -f
  # shellcheck disable=SC2086  # split on commas (globbing off)
  set -- $raw
  set +f
  IFS="$IFS_save"
  for n in "$@"; do
    n="${n#"${n%%[![:space:]]*}"}"
    n="${n%"${n##*[![:space:]]}"}"
    [ -n "$n" ] || continue
    if in_list "$n" "$RETIRED_WORKFLOWS"; then
      # Uninstall takes the name (removes an owned copy); install never
      # installs it.
      [ "$COMMAND" = uninstall ] || die "$n was retired in v3.0.0 (it recorded docs as verified that nobody had read) and is no longer installed; install --ci removes an installed copy."
    elif ! in_list "$n" "$KNOWN_WORKFLOWS"; then
      {
        echo "ERROR: unknown workflow name: $n"
        echo "Valid names:"
        for k in $KNOWN_WORKFLOWS; do echo "  - $k"; done
      } >&2
      exit 1
    fi
    in_list "$n" "$CSV_NAMES" || CSV_NAMES="${CSV_NAMES:+$CSV_NAMES }$n"
  done
  [ -n "$CSV_NAMES" ] || die "--workflows='$raw' names no workflow (use --workflows=none for none)"
}

# The managed workflows on disk, in template order.
disk_workflows() {
  local w out=""
  for w in $KNOWN_WORKFLOWS; do
    if is_managed_workflow ".github/workflows/$w.yml"; then
      out="${out:+$out }$w"
    fi
  done
  printf '%s' "$out"
}

# A choice the state does not record (a pre-3.0 install) read back from the
# rendered workflows, so an upgrade does not silently change it. (A retired
# doc-index-update.yml still counts: it is read before the upgrade removes it.)
infer_choice() {
  local f line v
  case "$1" in
    strict)
      f=.github/workflows/doc-freshness-pr.yml
      is_managed_workflow "$f" || return 0
      if grep -q 'DOC_SUPERPOWERS_STRICT: "1"' "$f"; then echo true; else echo false; fi
      ;;
    coverage_strict)
      f=.github/workflows/doc-freshness-pr.yml
      is_managed_workflow "$f" || return 0
      if grep -q 'DOC_SUPERPOWERS_COVERAGE_STRICT: "1"' "$f"; then echo true; else echo false; fi
      ;;
    cron)
      f=.github/workflows/doc-freshness-schedule.yml
      is_managed_workflow "$f" || return 0
      line=$(grep -m1 -E "^[[:space:]]*- cron: '[^']*'" "$f" || true)
      v="${line#*\'}"
      v="${v%\'*}"
      if [ -n "$line" ] && valid_cron "$v"; then echo "$v"; fi
      ;;
    branch)
      for f in doc-freshness-pr doc-index-update doc-review-pr doc-spec-verify doc-pr-full-cycle doc-pr-release doc-audit-update; do
        f=".github/workflows/$f.yml"
        is_managed_workflow "$f" || continue
        line=$(grep -m1 -E '^[[:space:]]*branches(-ignore)?:[[:space:]]*\[[^],]+\][[:space:]]*$' "$f" || true)
        [ -n "$line" ] || continue
        v="${line#*[}"
        v="${v%]*}"
        v="${v#"${v%%[![:space:]]*}"}"
        v="${v%"${v##*[![:space:]]}"}"
        if valid_branch "$v"; then
          echo "$v"
          return 0
        fi
      done
      ;;
  esac
}

state_refuse() {
  echo "ERROR: $STATE_FILE cannot be read: $STATE_ERROR (an unresolved merge conflict?). It records which workflows were removed on purpose, so it is not overwritten. Resolve it (e.g. git checkout --ours/--theirs $STATE_FILE, or edit it), or move it aside (mv $STATE_FILE $STATE_CORRUPT): the next install then rebuilds it from the workflows on disk and installs nothing that is not already there. Nothing was changed." >&2
  exit 1
}

check_ci_paths() {
  local w d
  safe_dest .github/workflows
  for w in $KNOWN_WORKFLOWS $RETIRED_WORKFLOWS; do
    safe_dest ".github/workflows/$w.yml"
  done
  safe_dest "$VENDOR_DEST/doc-tools.sh"
  for d in doc-pr-release doc-superpowers-steps; do
    safe_dest "$VENDOR_DEST/$d/x"
  done
  safe_dest RELEASE-NOTES.next/README.md
  safe_dest "$STATE_FILE"
}

# The install plan: CI_RENDER (workflows to write, template order), the
# skipped lists, the choices; refusals before anything is written.
preflight_ci() {
  local w new="" refresh skip="" foreign="" final
  check_ci_paths
  state_load || state_refuse

  # Choices: flag > recorded > read from a pre-3.0 install's workflows > default.
  CI_BASE="${OPT_BASE:-${STATE_BASE:-$(infer_choice branch)}}"
  CI_BASE="${CI_BASE:-main}"
  CI_CRON="${OPT_CRON:-${STATE_CRON:-$(infer_choice cron)}}"
  CI_CRON="${CI_CRON:-0 9 * * 1}"
  CI_STRICT="${OPT_STRICT:-${STATE_STRICT:-$(infer_choice strict)}}"
  CI_STRICT="${CI_STRICT:-false}"
  # Coverage strict: the same order; a CI record without the key reads false.
  CI_COVSTRICT="${OPT_COVSTRICT:-${STATE_COVSTRICT:-$(infer_choice coverage_strict)}}"
  CI_COVSTRICT="${CI_COVSTRICT:-false}"
  valid_branch "$CI_BASE" || die "the recorded base branch '$CI_BASE' is not a valid branch name; pass --base-branch. Nothing was changed."
  valid_cron "$CI_CRON" || die "the recorded cron '$CI_CRON' is not 5 cron fields; pass --cron. Nothing was changed."
  # The marketplace URL: flag > recorded > (when a template needs one, below)
  # the plugin's own repository. Only a given one is recorded.
  CI_MARKET="$STATE_MARKET"
  [ "$OPT_MARKET_SET" != 1 ] || CI_MARKET="$OPT_MARKET"
  [ -z "$CI_MARKET" ] || valid_marketplace_url "$CI_MARKET" \
    || die "the recorded marketplace URL '$CI_MARKET' is not a git URL a workflow can carry; pass --marketplace-url. Nothing was changed."
  # The test workflow doc-index-resolve dispatches: flag > recorded > none.
  CI_RTW="$STATE_RTW"
  [ "$OPT_RTW_SET" != 1 ] || CI_RTW="$OPT_RTW"
  [ -z "$CI_RTW" ] || valid_workflow_file "$CI_RTW" \
    || die "the recorded test workflow '$CI_RTW' is not a workflow file name; pass --resolve-test-workflow. Nothing was changed."
  # Its workflow_dispatch input for the pull request's number: the same.
  CI_RPI="$STATE_RPI"
  [ "$OPT_RPI_SET" != 1 ] || CI_RPI="$OPT_RPI"
  [ -z "$CI_RPI" ] || valid_input_name "$CI_RPI" \
    || die "the recorded pull request input '$CI_RPI' is not an input name; pass --resolve-test-pr-input. Nothing was changed."
  # Whether a later step approves the push's own pull request runs: the same.
  CI_RPR="$STATE_RPR"
  [ "$OPT_RPR_SET" != 1 ] || CI_RPR="$OPT_RPR"
  [ -z "$CI_RPR" ] || valid_pr_runs "$CI_RPR" \
    || die "the recorded pull request runs choice '$CI_RPR' is not approved; pass --resolve-pr-runs. Nothing was changed."

  CI_DISK=$(disk_workflows)
  # Every install --ci retires every retired workflow.
  plan_retired "$RETIRED_WORKFLOWS"
  case "$WF_MODE" in
    csv) new="$CSV_NAMES" ;;
    none) ;;
    all | plain)
      if [ "$WF_MODE" = all ]; then
        for w in $KNOWN_WORKFLOWS; do
          state_wf_get "$w" || true
          if [ "$WF_STATE" = uninstalled ] && [ "$WF_INTENT" = true ] && [ "$FORCE" != true ] && ! in_list "$w" "$CI_DISK"; then
            skip="${skip:+$skip }$w"
          elif in_list "$w" "$BY_NAME_ONLY_WORKFLOWS"; then
            : # by name only (an installed copy is refreshed below)
          elif [ "$w" = doc-ledger-publish ] && [ ! -f "$LEDGER_CONFIG" ] && ! in_list "$w" "$CI_DISK" && [ "$WF_STATE" != installed ]; then
            # The 30-minute publish cron on a host without the ledger: billed
            # no-op runs (final review OPS-I2, ruled). Named, it installs.
            echo "  skipped doc-ledger-publish: no $LEDGER_CONFIG (name it in --workflows= to install it anyway)"
          else
            new="${new:+$new }$w"
          fi
        done
      elif [ "$STATE_HAS_CI" = 1 ]; then
        # The recorded set: installed, removed "for now" (--transient), and
        # with --force also removed on purpose.
        while IFS= read -r w; do
          [ -n "$w" ] && in_list "$w" "$KNOWN_WORKFLOWS" || continue
          state_wf_get "$w" || true
          if [ "$WF_STATE" = installed ] || { [ "$WF_STATE" = uninstalled ] && [ "$WF_INTENT" != true ]; } || [ "$FORCE" = true ]; then
            new="${new:+$new }$w"
          elif ! in_list "$w" "$CI_DISK"; then
            skip="${skip:+$skip }$w"
          fi
        done < <(state_wf_names)
      elif [ "$STATE_RECOVERY" = 1 ] || [ -n "$CI_DISK" ]; then
        : # only what is on disk (below)
      else
        new="$CI_DEFAULT_WORKFLOWS"
      fi
      ;;
  esac

  # Every managed workflow on disk is installed (whatever the state says) and
  # is refreshed with the tier's choices, as is every recorded one.
  refresh="$CI_DISK"
  if [ "$WF_MODE" != none ]; then
    while IFS= read -r w; do
      [ -n "$w" ] && in_list "$w" "$KNOWN_WORKFLOWS" || continue
      state_wf_get "$w" || true
      if [ "$WF_STATE" = installed ] && ! in_list "$w" "$refresh"; then
        refresh="$refresh $w"
      fi
    done < <(state_wf_names)
  else
    refresh=""
  fi

  CI_RENDER="" CI_FOREIGN=""
  for w in $KNOWN_WORKFLOWS; do
    in_list "$w" "$new" || in_list "$w" "$refresh" || continue
    if [ -e ".github/workflows/$w.yml" ] && ! is_managed_workflow ".github/workflows/$w.yml"; then
      foreign="${foreign:+$foreign }$w"
      continue
    fi
    CI_RENDER="${CI_RENDER:+$CI_RENDER }$w"
  done
  CI_SKIP="$skip" CI_FOREIGN="$foreign"

  # doc-pr-release.yml runs the producer helpers --helpers=false leaves out.
  final="$CI_DISK $CI_RENDER"
  if [ "$HELPERS" = false ] && in_list doc-pr-release "$final"; then
    {
      echo "ERROR: --helpers=false cannot be combined with the doc-pr-release workflow (selected, or already installed):"
      echo "  doc-pr-release.yml runs .github/scripts/doc-pr-release/{extract-context,update-pr-body,commit-and-push}.sh,"
      echo "  which --helpers=false skips, so the installed workflow would fail at runtime."
      echo "  Fix: drop --helpers=false or deselect doc-pr-release (e.g. --workflows=<list without doc-pr-release>);"
      echo "  if it is installed, remove it first (uninstall --ci --workflows=doc-pr-release)."
      echo "Nothing was installed."
    } >&2
    exit 1
  fi

  # sed-escaped once, in the main shell (the version lookup is cached here).
  R_BASE=$(sed_repl "$CI_BASE") R_CRON=$(sed_repl "$CI_CRON") R_STRICT=0 R_VERSION="" R_MARKET="" R_COMMIT=""
  R_RTW=$(sed_repl "$CI_RTW") R_RPI=$(sed_repl "$CI_RPI") R_RPR=$(sed_repl "$CI_RPR")
  if [ "$CI_STRICT" = true ]; then
    R_STRICT=1
  fi
  R_COVSTRICT=0
  [ "$CI_COVSTRICT" != true ] || R_COVSTRICT=1
  for w in $CI_RENDER; do
    if grep -q '__VERSION__' "$SCRIPT_DIR/ci/$w.yml"; then
      ci_version
      R_VERSION=$(sed_repl "$VERSION")
      break
    fi
  done
  # Like the version: a plugin.json naming no usable repository does not
  # abort the install. One WARN, an empty URL, and each workflow that reads
  # it (an AI workflow's plugin step, doc-security-schedule's fetch) fails
  # with an ::error:: until it is re-installed with one.
  local market="$CI_MARKET"
  for w in $CI_RENDER; do
    if grep -q '__MARKETPLACE_URL__' "$SCRIPT_DIR/ci/$w.yml"; then
      [ -n "$market" ] || market=$(plugin_marketplace_url)
      if [ -n "$market" ] && valid_marketplace_url "$market"; then
        R_MARKET=$(sed_repl "$market")
      else
        echo "  WARN: $SKILL_DIR/.claude-plugin/plugin.json names no repository a workflow can fetch the plugin from ('$market'); the workflows that read it get DOC_SUPERPOWERS_MARKETPLACE_URL \"\": the Claude-powered ones' plugin step fails, and doc-security-schedule fails each week, until you re-install with --marketplace-url <git URL>" >&2
      fi
      break
    fi
  done
  # Like both on a first install: a commit that cannot be read does not abort
  # it. Over a workflow that works, it does (ci_plugin_commit).
  for w in $CI_RENDER; do
    if grep -q '__PLUGIN_COMMIT__' "$SCRIPT_DIR/ci/$w.yml"; then
      ci_plugin_commit "$market"
      break
    fi
  done
  return 0
}

# Run a `doc-tools.sh tools …` verb (the one vendoring implementation), its
# output indented.
run_tools() {
  local out
  if ! out=$("$BASH" "$DOC_TOOLS" "$@" 2>&1); then
    printf '%s\n' "$out" >&2
    die "doc-tools.sh $1 $2 failed (above)"
  fi
  [ -z "$out" ] || printf '%s\n' "$out" | sed 's/^/  /'
}

# The helper sets the managed workflows on disk run — a workflow that names
# .github/scripts/<dir>/ runs it: every template runs step scripts
# (doc-superpowers-steps), doc-pr-release.yml also the producer helpers, and
# doc-ledger-publish.yml the ledger set (.github/scripts/ledger/, with the
# adapters beside it: doc-tools.sh tools install --helper ledger). A
# path the workflow guards with hashFiles('<path>') != '' it uses only when
# another workflow ships it (doc-spec-verify.yml's claims job runs
# update-pr-body.sh only beside doc-pr-release.yml): no reason to ship the
# dir. Any other path it names under the dir is. A workflow that runs the
# claims step (claims-check.sh: doc-freshness-schedule, doc-spec-verify)
# needs the ledger set too: with docs/ledger/config.json, claims V5 reads
# ledger trackers through scripts/ledger/ beside doc-tools.sh, and without it
# judges none (indeterminate, "ledger-unavailable"). The ledger set ships
# only on a ledger host — docs/ledger/config.json exists (final review
# OPS-I1, ruled): elsewhere none is vendored, a set vendored before goes
# (byte-identical files only), and `ledger init --accept`, which writes the
# config, says to re-run install --ci.
HELPER_SETS="doc-pr-release doc-superpowers-steps ledger"
needed_helpers() {
  local need="" d w
  for d in $HELPER_SETS; do
    if [ "$d" = ledger ] && [ ! -f "$LEDGER_CONFIG" ]; then continue; fi
    for w in $KNOWN_WORKFLOWS; do
      is_managed_workflow ".github/workflows/$w.yml" || continue
      if workflow_runs_helper_dir ".github/workflows/$w.yml" "$d" \
        || { [ "$d" = ledger ] && workflow_runs_claims ".github/workflows/$w.yml"; }; then
        need="${need:+$need }$d"
        break
      fi
    done
  done
  printf '%s' "$need"
}

# The step scripts (doc-superpowers-steps/<name>.sh) the managed workflows on
# disk run, derived from the files, not kept by hand: each one a workflow's
# line outside a comment names under .github/scripts/doc-superpowers-steps/
# (one a hashFiles('<path>') != '' guards counts only when another workflow
# runs it, as in workflow_runs_helper_dir), and, transitively, each sibling a
# step script runs as "$(dirname "$0")/<name>.sh" (prepare-agent.sh
# snapshots commit-changes.sh), read from the plugin's copy. Space-separated
# names, sorted.
STEPS_SRC="$SCRIPT_DIR/ci/doc-superpowers-steps"
# Scripts of scripts/ a step script runs from beside itself, vendored with the
# step scripts (doc-tools.sh's _TOOLS_STEP_COMPANIONS): the index merge driver.
STEP_COMPANIONS="merge-doc-index.sh"
needed_steps() {
  local w f refs ref n need="" queue=""
  for w in $KNOWN_WORKFLOWS; do
    f=".github/workflows/$w.yml"
    is_managed_workflow "$f" || continue
    refs=$(awk '!/^[ \t]*#/' "$f" | grep -oE '\.github/scripts/doc-superpowers-steps/[A-Za-z0-9_.-]+\.sh' | sort -u || true)
    while IFS= read -r ref; do
      [ -n "$ref" ] || continue
      grep -qF "hashFiles('$ref') != ''" "$f" && continue
      n="${ref##*/}"
      in_list "$n" "$need" || need="${need:+$need }$n"
    done <<<"$refs"
  done
  queue="$need"
  while [ -n "$queue" ]; do
    n="${queue%% *}"
    if [ "$n" = "$queue" ]; then queue=""; else queue="${queue#* }"; fi
    [ -f "$STEPS_SRC/$n" ] || continue
    refs=$(awk '!/^[ \t]*#/' "$STEPS_SRC/$n" | grep -oE '\$\(dirname "\$0"\)/[A-Za-z0-9_.-]+\.sh' || true)
    while IFS= read -r ref; do
      [ -n "$ref" ] || continue
      ref="${ref##*/}"
      in_list "$ref" "$need" && continue
      need="$need $ref"
      queue="${queue:+$queue }$ref"
    done <<<"$refs"
  done
  # shellcheck disable=SC2086  # names, one word each
  [ -z "$need" ] || printf '%s\n' $need | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//'
}

# unused_steps <needed>: the plugin's step scripts (and step companions)
# vendored in $VENDOR_DEST/doc-superpowers-steps/ that <needed> (needed_steps)
# does not name — an older install vendored every one, or install --ci kept an edited
# copy. Repository-relative paths, space-separated.
unused_steps() {
  local f n out="" names=""
  for f in "$STEPS_SRC"/*.sh; do
    [ -f "$f" ] || continue
    names="${names:+$names }${f##*/}"
  done
  for n in $STEP_COMPANIONS; do
    if [ -f "$SKILL_DIR/scripts/$n" ]; then names="${names:+$names }$n"; fi
  done
  for n in $names; do
    in_list "$n" "$1" && continue
    [ -e "$VENDOR_DEST/doc-superpowers-steps/$n" ] || continue
    out="${out:+$out }$VENDOR_DEST/doc-superpowers-steps/$n"
  done
  printf '%s' "$out"
}

# workflow_runs_claims <workflow file>: a line outside a comment names the
# claims step script, .github/scripts/doc-superpowers-steps/claims-check.sh.
workflow_runs_claims() {
  awk '!/^[ \t]*#/ && index($0, ".github/scripts/doc-superpowers-steps/claims-check.sh") { f = 1 } END { exit !f }' "$1"
}

# workflow_runs_helper_dir <workflow file> <dir>: the workflow names a path
# under .github/scripts/<dir>/ that no hashFiles('<path>') != '' guards.
workflow_runs_helper_dir() {
  local ref
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    grep -qF "hashFiles('$ref') != ''" "$1" || return 0
  done <<EOF
$(grep -oE "\.github/scripts/$2/[A-Za-z0-9_./-]+" "$1" | sort -u)
EOF
  return 1
}

# plan_retired <names>: the retired workflows this run retires (preflight;
# nothing is written). RETIRE_NAMES are dropped from the state; of their
# files, RETIRE_OWNED carry the workflow marker (the ownership rule of every
# managed workflow) and are removed, RETIRE_KEPT do not and are kept.
plan_retired() {
  local w
  RETIRE_NAMES="$1" RETIRE_OWNED="" RETIRE_KEPT=""
  for w in $RETIRE_NAMES; do
    if is_managed_workflow ".github/workflows/$w.yml"; then
      RETIRE_OWNED="${RETIRE_OWNED:+$RETIRE_OWNED }$w"
    elif [ -e ".github/workflows/$w.yml" ]; then
      RETIRE_KEPT="${RETIRE_KEPT:+$RETIRE_KEPT }$w"
    fi
  done
}

# retire_workflows: carry out plan_retired's plan — drop the state entries,
# remove the owned files, report the kept ones.
retire_workflows() {
  local w
  for w in $RETIRE_NAMES; do
    state_wf_drop "$w"
  done
  for w in $RETIRE_OWNED; do
    remove_file ".github/workflows/$w.yml"
    echo "  Removed .github/workflows/$w.yml: the $w workflow was retired (see RELEASE-NOTES v3.0.0)."
  done
  for w in $RETIRE_KEPT; do
    echo "  Kept .github/workflows/$w.yml: named like the retired doc-superpowers $w workflow but without its marker, so not provably the installer's. Remove it yourself if it is the old one."
  done
}

# Vendored files follow the installed workflows: needed helper dirs are
# installed (doc-tools.sh always, on install), the others removed —
# `tools uninstall` keeps an edited or foreign file and says so. The step
# scripts go one by one (needed_steps): a project receives only those its
# workflows run, so doc-ledger-publish alone ships no prepare-agent.sh.
vendor_sync() {
  local need steps="" d f args=() drop=()
  need=$(needed_helpers)
  if in_list doc-superpowers-steps "$need"; then
    steps=$(needed_steps)
  fi
  if [ "$1" = install ]; then
    args=(tools install --dest "$VENDOR_DEST")
    for d in $need; do
      [ "$d" != doc-superpowers-steps ] || continue
      args+=(--helper "$d")
    done
    for d in $steps; do
      args+=(--step "$d")
    done
    run_tools "${args[@]}"
  fi
  for d in $HELPER_SETS; do
    in_list "$d" "$need" && continue
    if [ -d "$VENDOR_DEST/$d" ] || { [ "$d" = ledger ] && vendored_ledger_adapter; }; then
      run_tools tools uninstall --dest "$VENDOR_DEST" --helper "$d"
    fi
  done
  # With the set kept, the step scripts no installed workflow runs go.
  [ -n "$steps" ] || return 0
  for f in $(unused_steps "$steps"); do
    drop+=(--step "${f##*/}")
  done
  [ "${#drop[@]}" -eq 0 ] || run_tools tools uninstall --dest "$VENDOR_DEST" "${drop[@]}"
}

# vendored_ledger_adapter: one of the plugin's ledger adapters is in
# $VENDOR_DEST/adapters/ (the ledger set's second directory; a directory of
# that name holding only your own adapters is not the set's).
vendored_ledger_adapter() {
  local f
  for f in "$SKILL_DIR"/scripts/adapters/*.sh; do
    [ -f "$f" ] || continue
    [ ! -e "$VENDOR_DEST/adapters/${f##*/}" ] || return 0
  done
  return 1
}

install_ci() {
  local w installed=0 refreshed=0 dest
  for w in $CI_RENDER; do
    dest=".github/workflows/$w.yml"
    if is_managed_workflow "$dest"; then
      refreshed=$((refreshed + 1))
    else
      installed=$((installed + 1))
    fi
    tmp_beside "$dest"
    render_workflow "$SCRIPT_DIR/ci/$w.yml" > "$_TMP"
    commit_tmp "$dest" 644
    state_mark_installed "$w"
  done
  for w in $CI_FOREIGN; do
    echo "  Existing $w.yml found (not doc-superpowers-managed), skipping."
  done
  retire_workflows
  state_set_choices "$CI_BASE" "$CI_CRON" "$CI_STRICT" "$CI_MARKET" "$CI_RTW" "$CI_RPI" "$CI_RPR" "$CI_COVSTRICT"
  vendor_sync install
  state_flush

  local nforeign nskip cov_note=""
  [ "$CI_COVSTRICT" != true ] || cov_note=", coverage strict true"
  nforeign=$(set -- $CI_FOREIGN; echo $#)
  nskip=$(set -- $CI_SKIP; echo $#)
  echo "CI/CD workflows: $installed installed, $refreshed refreshed, $nforeign skipped (existing non-managed), $nskip skipped (intentionally uninstalled)"
  echo "  Choices (recorded in $STATE_FILE): base branch $CI_BASE, cron '$CI_CRON', strict $CI_STRICT${cov_note}${CI_MARKET:+, marketplace $CI_MARKET}${CI_RTW:+, test workflow $CI_RTW}${CI_RPI:+, pr input $CI_RPI}${CI_RPR:+, pr runs $CI_RPR}"
  if [ -n "$CI_RPI" ] && [ -z "$CI_RTW" ]; then
    echo "  note: --resolve-test-pr-input $CI_RPI has no effect without --resolve-test-workflow (nothing is dispatched); it is recorded for when one is named"
  fi
  for w in $CI_SKIP; do
    echo "  skipping $w.yml (previously uninstalled; pass --workflows=$w to override, or --force)"
  done
  if [ $((installed + refreshed)) -gt 0 ]; then
    echo "  Remember to commit and push these workflows (and $STATE_FILE)."
    for w in $(disk_workflows); do
      if grep -qE 'CLAUDE_CODE_OAUTH_TOKEN|ANTHROPIC_API_KEY' ".github/workflows/$w.yml"; then
        echo ""
        echo "  NOTE: Claude-powered workflows require ONE of these GitHub Actions secrets:"
        echo "    - CLAUDE_CODE_OAUTH_TOKEN (preferred — Claude Code OAuth token)"
        echo "    - ANTHROPIC_API_KEY       (fallback — Anthropic API key)"
        echo "  If both are set, CLAUDE_CODE_OAUTH_TOKEN takes precedence."
        echo "  Set one at: Settings > Secrets and variables > Actions > New repository secret"
        break
      fi
    done
  fi
}

preflight_uninstall_ci() {
  local w
  check_ci_paths
  state_load || state_refuse
  CI_DISK=$(disk_workflows)
  case "$WF_MODE" in
    plain | all) CI_TARGETS="$KNOWN_WORKFLOWS" CI_FULL=1 ;;
    csv) CI_TARGETS="$CSV_NAMES" CI_FULL=0 ;;
    none) CI_TARGETS="" CI_FULL=0 ;;
  esac
  # Retired names (every one on a full uninstall, else the listed ones) are
  # retired, not marked.
  local t="" retired=""
  [ "$CI_FULL" = 0 ] || retired="$RETIRED_WORKFLOWS"
  for w in $CI_TARGETS; do
    if in_list "$w" "$RETIRED_WORKFLOWS"; then
      in_list "$w" "$retired" || retired="${retired:+$retired }$w"
    else
      t="${t:+$t }$w"
    fi
  done
  CI_TARGETS="$t"
  plan_retired "$retired"
  # Marked: a listed name always (an explicit choice); on a full uninstall,
  # what is installed (on disk or recorded) — earlier removals keep their mark.
  CI_MARK=""
  for w in $CI_TARGETS; do
    if [ "$CI_FULL" = 0 ] || in_list "$w" "$CI_DISK" || { state_wf_get "$w" && [ "$WF_STATE" = installed ]; }; then
      CI_MARK="${CI_MARK:+$CI_MARK }$w"
    fi
  done
}

uninstall_ci() {
  local w removed=0 intentional=true
  if [ "$TRANSIENT" = true ]; then
    intentional=false
  fi
  for w in $CI_MARK; do
    state_mark_uninstalled "$w" "$intentional"
  done
  # A retired file removed before the record is harmless: the next install
  # or uninstall retires whatever is left.
  retire_workflows
  for w in $RETIRE_OWNED; do
    removed=$((removed + 1))
  done
  # Recorded first: an interrupted run then cannot bring a workflow back.
  state_flush
  for w in $CI_TARGETS; do
    if is_managed_workflow ".github/workflows/$w.yml"; then
      remove_file ".github/workflows/$w.yml"
      removed=$((removed + 1))
    fi
  done
  if [ "$CI_FULL" = 1 ]; then
    run_tools tools uninstall --dest "$VENDOR_DEST"
  else
    vendor_sync uninstall
  fi
  # RELEASE-NOTES.next/README.md went with the doc-pr-release helpers if it
  # was the plugin's own and alone (tools uninstall); an edited one, or one
  # beside fragments, stays.
  remove_dir_if_empty .github/workflows
  remove_dir_if_empty .github
  echo "CI/CD workflows: $removed removed"
}

# --- Drift (status --check) ------------------------------------------------------
#
# status --check compares each committed copy with the bytes install would
# write now: CK_DRIFT holds the paths that differ, one a line, and CK_FAIL is
# 1 once anything fails the check (a drift, a workflow recorded installed but
# missing, an install record that cannot be read). The CI tier's workflows are
# rendered with the choices the install record holds, so without one they are
# not judged (untracked); the search launcher is a byte copy and needs none.
CK_DRIFT="" CK_FAIL=0 CK_READY=0

# ck_drift <path> <tier flag>: <path> drifted; install <tier flag> rewrites it.
ck_drift() {
  CK_DRIFT="$CK_DRIFT$1"$'\n'
  CK_FAIL=1
  if $JSON; then
    st_rec drift "$1"
  else
    printf "  ⚠ drifted: %s (differs from what install %s writes now: re-run install %s)\n" "$1" "$2" "$2"
  fi
}

# ck_choices: the R_* render values install --ci would use with no flag (the
# recorded choice, else one read back from the workflows, else the default),
# once. The version and the marketplace URL are looked up only when a template
# needs them; the plugin commit is never looked up (expected_copy reads it from
# the committed file).
ck_choices() {
  local b c s cs
  [ "$CK_READY" = 0 ] || return 0
  CK_READY=1
  b="${STATE_BASE:-$(infer_choice branch)}"
  c="${STATE_CRON:-$(infer_choice cron)}"
  s="${STATE_STRICT:-$(infer_choice strict)}"
  R_BASE=$(sed_repl "${b:-main}") R_CRON=$(sed_repl "${c:-0 9 * * 1}") R_STRICT=0
  [ "${s:-false}" != true ] || R_STRICT=1
  cs="${STATE_COVSTRICT:-$(infer_choice coverage_strict)}"
  R_COVSTRICT=0
  [ "${cs:-false}" != true ] || R_COVSTRICT=1
  R_RTW=$(sed_repl "$STATE_RTW") R_RPI=$(sed_repl "$STATE_RPI") R_RPR=$(sed_repl "$STATE_RPR")
  R_VERSION="" R_MARKET="" R_COMMIT=""
  CK_MARKET_DONE=0 CK_VERSION_DONE=0
}

# expected_copy <project-relative path> <out file>: the bytes install would
# write to <path> today, into <out file>; returns 1 (writing nothing) when no
# install writes <path>. A workflow (.github/workflows/<name>.yml) is its
# template rendered with the recorded choices (render_workflow) and the
# DOC_SUPERPOWERS_COMMIT the committed file holds, as
# scripts/check-self-install.sh reads it: the commit install --ci would pin is
# read from the marketplace (git ls-remote), which a check never does. A
# vendored file is the plugin's own copy: doc-tools.sh, a step script (or a
# step companion, a script of scripts/), a doc-pr-release helper, the ledger
# set and its adapters. The search launcher is scripts/search/launch.sh.
expected_copy() {
  local p="$1" out="$2" w d n src=""
  case "$p" in
    .github/workflows/*.yml)
      w="${p#.github/workflows/}"
      w="${w%.yml}"
      in_list "$w" "$KNOWN_WORKFLOWS" || return 1
      src="$SCRIPT_DIR/ci/$w.yml"
      ck_choices
      if [ "$CK_VERSION_DONE" = 0 ] && grep -q '__VERSION__' "$src"; then
        ci_version
        R_VERSION=$(sed_repl "$VERSION") CK_VERSION_DONE=1
      fi
      if [ "$CK_MARKET_DONE" = 0 ] && grep -q '__MARKETPLACE_URL__' "$src"; then
        n="$STATE_MARKET"
        [ -n "$n" ] || n=$(plugin_marketplace_url)
        if [ -n "$n" ] && valid_marketplace_url "$n"; then
          R_MARKET=$(sed_repl "$n")
        fi
        CK_MARKET_DONE=1
      fi
      R_COMMIT=""
      if [ -f "$p" ]; then
        R_COMMIT=$(sed -n 's/^ *DOC_SUPERPOWERS_COMMIT: "\([0-9a-f]*\)".*/\1/p' "$p" | head -n 1)
      fi
      render_workflow "$src" > "$out"
      return 0
      ;;
    "$VENDOR_DEST/doc-tools.sh") src="$DOC_TOOLS" ;;
    "$VENDOR_DEST"/*/*)
      d="${p#"$VENDOR_DEST"/}"
      n="${d#*/}"
      d="${d%%/*}"
      case "$n" in */*) return 1 ;; esac
      case "$d" in
        ledger | adapters) src="$SKILL_DIR/scripts/$d/$n" ;;
        doc-superpowers-steps)
          src="$STEPS_SRC/$n"
          if [ ! -f "$src" ] && in_list "$n" "$STEP_COMPANIONS"; then
            src="$SKILL_DIR/scripts/$n"
          fi
          ;;
        doc-pr-release) src="$SCRIPT_DIR/ci/$d/$n" ;;
        *) return 1 ;;
      esac
      ;;
    "$SEARCH_LAUNCHER_DEST") src="$SEARCH_LAUNCHER_SRC" ;;
    *) return 1 ;;
  esac
  [ -f "$src" ] || return 1
  cat "$src" > "$out"
}

# ck_compare <path>: <path> drifted when it is not what expected_copy writes.
# A path no install writes (your own adapter, say) is not judged.
ck_compare() {
  local want
  want=$(mktemp "${TMPDIR:-/tmp}/doc-sp-expected.XXXXXX") || die "cannot create a temp file"
  _TMPS+=("$want")
  if expected_copy "$1" "$want" && ! cmp -s "$1" "$want"; then
    ck_drift "$1" --ci
  fi
  /bin/rm -f "$want"
}

# ck_ci <workflows on disk> <record readable: 1|0>: the CI tier's drift check
# (CK_CI: checked | untracked | unreadable). Each managed workflow on disk,
# then each vendored file, in a fixed order.
ck_ci() {
  local w f d
  if [ "$2" != 1 ]; then
    CK_CI=unreadable CK_FAIL=1
  elif [ "$STATE_HAS_CI" != 1 ]; then
    CK_CI=untracked
  else
    CK_CI=checked
    for w in $1; do
      ck_compare ".github/workflows/$w.yml"
    done
    [ ! -f "$VENDOR_DEST/doc-tools.sh" ] || ck_compare "$VENDOR_DEST/doc-tools.sh"
    for d in doc-pr-release doc-superpowers-steps ledger adapters; do
      [ -d "$VENDOR_DEST/$d" ] || continue
      for f in "$VENDOR_DEST/$d"/*; do
        [ -f "$f" ] || continue
        ck_compare "$f"
      done
    done
  fi
  if $JSON; then
    st_rec ci.check "$CK_CI"
    return 0
  fi
  case "$CK_CI" in
    unreadable) echo "  ✗ drift check: $STATE_FILE cannot be read, so no copy can be checked against what install --ci writes" ;;
    untracked) echo "  ✓ drift check: untracked: no $STATE_FILE records what install --ci wrote, so its copies are not checked" ;;
  esac
}

status_ci() {
  local w line state_ok=1 on_disk st cov_note=""
  $JSON || echo "CI/CD Workflows:"
  if ! state_load; then
    state_ok=0
    $JSON || echo "  ⚠ $STATE_FILE cannot be read ($STATE_ERROR): resolve it, or move it aside to $STATE_CORRUPT"
  fi
  if $JSON; then
    st_rec ci.state "$STATE_FILE" "$([ "$state_ok" = 1 ] && echo true || echo false)" "$STATE_ERROR"
  fi
  on_disk=$(disk_workflows)
  for w in $KNOWN_WORKFLOWS; do
    # installed | uninstalled-intentional | uninstalled-transient |
    # recorded-missing | absent
    WF_STATE=""
    if in_list "$w" "$on_disk"; then
      st=installed
    else
      if [ "$state_ok" = 1 ]; then
        state_wf_get "$w" || true
      fi
      if [ "$WF_STATE" = uninstalled ] && [ "$WF_INTENT" = true ]; then
        st=uninstalled-intentional
      elif [ "$WF_STATE" = uninstalled ]; then
        st=uninstalled-transient
      elif [ "$WF_STATE" = installed ]; then
        st=recorded-missing
        ! $CHECK || CK_FAIL=1
      else
        st=absent
      fi
    fi
    if $JSON; then
      st_rec ci.wf "$w" "$st"
      continue
    fi
    case "$st" in
      installed) printf "  ✓ %-26s installed\n" "$w.yml" ;;
      uninstalled-intentional) printf "  ✗ %-26s uninstalled (intentional)\n" "$w.yml" ;;
      uninstalled-transient) printf "  ✗ %-26s uninstalled (transient)\n" "$w.yml" ;;
      recorded-missing) printf "  ⚠ %-26s recorded installed but missing: the next install --ci restores it\n" "$w.yml" ;;
      *) printf "  ✗ %-26s not installed\n" "$w.yml" ;;
    esac
  done
  for w in $RETIRED_WORKFLOWS; do
    if is_managed_workflow ".github/workflows/$w.yml"; then
      if $JSON; then
        st_rec ci.retired "$w"
      else
        printf "  ⚠ %-26s retired: the next install --ci (or uninstall --ci) removes it\n" "$w.yml"
      fi
    fi
  done
  if [ "$state_ok" = 1 ] && [ "$STATE_HAS_CI" = 1 ]; then
    if $JSON; then
      st_rec ci.choices "${STATE_BASE:-main}" "${STATE_CRON:-0 9 * * 1}" "${STATE_STRICT:-false}" "$STATE_MARKET" "$STATE_RTW" "$STATE_RPI" "$STATE_RPR" "${STATE_COVSTRICT:-false}"
    else
      [ "$STATE_COVSTRICT" != true ] || cov_note=", coverage strict true"
      echo "  choices: base branch ${STATE_BASE:-main}, cron '${STATE_CRON:-0 9 * * 1}', strict ${STATE_STRICT:-false}$cov_note${STATE_MARKET:+, marketplace $STATE_MARKET}${STATE_RTW:+, test workflow $STATE_RTW}${STATE_RPI:+, pr input $STATE_RPI}${STATE_RPR:+, pr runs $STATE_RPR} ($STATE_FILE)"
    fi
  fi
  # On a ledger host, a claims workflow without the ledger set beside
  # doc-tools.sh (installed before the config, or the set removed by hand):
  # its V5 judges no ledger tracker. The next install --ci ships the set.
  # Without the config there is no tracker to read: nothing to say.
  for w in $on_disk; do
    [ -f "$LEDGER_CONFIG" ] || break
    if workflow_runs_claims ".github/workflows/$w.yml" && [ ! -f "$VENDOR_DEST/ledger/lib.sh" ]; then
      if $JSON; then
        st_rec ci.ledger_gap "$w"
      else
        printf "  ⚠ %s runs claims-check.sh without the ledger helper set (%s/ledger/): claims V5 cannot read ledger trackers there; re-run install --ci\n" "$w.yml" "$VENDOR_DEST"
      fi
    fi
  done
  local d n f label
  for d in doc-pr-release doc-superpowers-steps ledger adapters; do
    [ -d "$VENDOR_DEST/$d" ] || continue
    if [ "$d" = adapters ] && [ ! -d "$VENDOR_DEST/ledger" ] && ! vendored_ledger_adapter; then
      continue
    fi
    n=0
    for f in "$VENDOR_DEST/$d"/*.sh "$VENDOR_DEST/$d"/*.awk "$VENDOR_DEST/$d"/*.jq; do
      if [ -f "$f" ]; then
        n=$((n + 1))
      fi
    done
    if $JSON; then
      st_rec ci.helpers "$d" "$n"
      continue
    fi
    label="$d helpers"
    [ "$d" != adapters ] || label="ledger adapters"
    echo "  $label: $n in $VENDOR_DEST/$d/"
  done
  # A vendored step script no installed workflow runs (an older install
  # vendored them all; install --ci keeps an edited one): removable.
  for f in $(unused_steps "$(needed_steps)"); do
    if $JSON; then
      st_rec ci.removable "$f"
    else
      printf "  ⚠ %s: no installed workflow runs it — removable (install --ci removes an unmodified copy; delete an edited one yourself)\n" "$f"
    fi
  done
  if [ -f "$VENDOR_DEST/doc-tools.sh" ]; then
    if $JSON; then
      st_rec ci.vendored "$VENDOR_DEST/doc-tools.sh"
    else
      echo "  doc-tools.sh: vendored at $VENDOR_DEST/doc-tools.sh"
    fi
  fi
  if $CHECK; then ck_ci "$on_disk" "$state_ok"; fi
  return 0
}

# status --json: ST_REC as one JSON object (references/hooks.md →
# *Machine-readable status*; schema "doc-superpowers-hooks-status/1"). A tier
# not asked for is absent from .tiers.
# shellcheck disable=SC2016  # jq program
_STATUS_JSON_JQ='
  def n: if . == "" then null else . end;
  reduce ($rec | split("\n")[] | select(. != "") | split("\u001f")) as $r (
    {schema: "doc-superpowers-hooks-status/1", repo: $repo, plugin: $plugin, tiers: {}};
    if $r[0] == "git.dir" then
      .tiers.git = {hooks_dir: $r[1], hooks_path_scope: ($r[2] // "" | n),
                    hooks_path_foreign: ($r[3] == "true"), merge_driver_only: ($r[4] == "true")}
      | if $r[4] == "true" then . else .tiers.git.hooks = {} end
    elif $r[0] == "git.hook" then .tiers.git.hooks[$r[1]] = {state: $r[2], installed: ($r[3] // "" | n)}
    elif $r[0] == "git.driver" then .tiers.git.merge_driver = {state: $r[1], path: ($r[2] // "" | n)}
    elif $r[0] == "git.attr" then .tiers.git.gitattributes = {state: $r[1]}
    elif $r[0] == "claude.settings" then
      .tiers.claude = {settings: $r[1], settings_present: ($r[2] == "true"), settings_readable: ($r[3] == "true"), hooks: {}}
    elif $r[0] == "claude.hook" then .tiers.claude.hooks[$r[1]] = {state: $r[2], event: $r[3]}
    elif $r[0] == "ci.state" then
      .tiers.ci = {state_file: $r[1], state_readable: ($r[2] == "true"), state_error: ($r[3] // "" | n),
                   workflows: {}, retired: [], choices: null, claims_without_ledger_helpers: [],
                   helpers: {}, removable_vendored: [], doc_tools_vendored: null}
    elif $r[0] == "ci.wf" then .tiers.ci.workflows[$r[1]] = {state: $r[2]}
    elif $r[0] == "ci.retired" then .tiers.ci.retired += [$r[1]]
    elif $r[0] == "ci.choices" then .tiers.ci.choices = {base_branch: $r[1], cron: $r[2], ci_strict: ($r[3] == "true"),
                                                      marketplace_url: ($r[4] // "" | n),
                                                      resolve_test_workflow: ($r[5] // "" | n),
                                                      resolve_test_pr_input: ($r[6] // "" | n),
                                                      resolve_pr_runs: ($r[7] // "" | n),
                                                      coverage_strict: ($r[8] == "true")}
    elif $r[0] == "ci.ledger_gap" then .tiers.ci.claims_without_ledger_helpers += [$r[1]]
    elif $r[0] == "ci.helpers" then .tiers.ci.helpers[$r[1]] = ($r[2] | tonumber)
    elif $r[0] == "ci.removable" then .tiers.ci.removable_vendored += [$r[1]]
    elif $r[0] == "ci.vendored" then .tiers.ci.doc_tools_vendored = $r[1]
    elif $r[0] == "ci.check" then .tiers.ci.drift_check = $r[1]
    elif $r[0] == "drift" then .drift += [$r[1]]
    elif $r[0] == "search.state" then .tiers.search = {launcher: $r[1], mcp_entry: $r[2]}
    elif $r[0] == "search_gate.state" then .tiers.search_gate = {claude_settings: $r[1], codex_hooks: $r[2], search_rule: $r[3],
                                                                 search_rule_copies: {}}
    elif $r[0] == "search_gate.rule" then .tiers.search_gate.search_rule_copies[$r[1]] = {state: $r[2], version: ($r[3] // "" | n)}
    else . end)
  | if $check then .drift = (.drift // []) else . end
  | .env = {DOC_SUPERPOWERS_STRICT: ($strict | n), DOC_SUPERPOWERS_SKIP: ($skip | n),
            DOC_SUPERPOWERS_QUIET: ($quiet | n), DOC_SUPERPOWERS_HOOK_BUDGET: ($budget | n),
            DOC_SUPERPOWERS_ADVICE: ($advice | n)}'
status_json() {
  jq -n --arg rec "$ST_REC" --arg repo "$TOP_ABS" --arg plugin "$SKILL_DIR" \
    --arg strict "${DOC_SUPERPOWERS_STRICT:-}" --arg skip "${DOC_SUPERPOWERS_SKIP:-}" \
    --arg quiet "${DOC_SUPERPOWERS_QUIET:-}" --arg budget "${DOC_SUPERPOWERS_HOOK_BUDGET:-}" \
    --arg advice "${DOC_SUPERPOWERS_ADVICE:-}" --argjson check "$CHECK" "$_STATUS_JSON_JQ"
}

# --- Upgrade -------------------------------------------------------------------
#
# install.sh upgrade [--to vX.Y.Z] [--check] [--force] [--json] moves the
# doc-superpowers install this installer runs from ($SKILL_DIR, never the
# current repository) to a release tag, or with --check says whether it is
# behind. It runs before enter_repo: it needs no repository. Three kinds:
#   plugin    a root under ~/.claude/plugins/ or $CLAUDE_PLUGIN_CACHE. Claude
#             Code owns it: upgrade refuses and names `claude plugin update
#             doc-superpowers`. --check lists the tags at the marketplace
#             clone's origin (~/.claude/plugins/marketplaces/<mkt>), else at
#             plugin.json's repository, and fetches the newest one's notes into
#             a scratch repository (a plugin copy has no .git).
#   codex     ${CODEX_HOME:-~/.codex}/doc-superpowers, when it is a checkout
#             whose top is itself (else none): checked out in place,
#             git checkout --detach <tag>; a clean branch checkout is fine.
#   checkout  any other git checkout whose top is the root, detached (a
#             branch checkout follows its branch: refused, git pull its fix):
#             a new detached worktree, <parent>/doc-superpowers-v<version>,
#             from the tag; the old root is left as it is. Only for the root
#             the env hook's DOC_SUPERPOWERS_ROOT names (the hook sourced as
#             the launcher sources it, compared by physical path), and never
#             with ~/.claude/skills as <parent>: else refused. The env hook's
#             DOC_SUPERPOWERS_ROOT line is rewritten, sh-quoted, after a .bak
#             copy (one line: the export X= or the X= form kept; one is
#             appended when the hook sets it no such way), and
#             ~/.claude/skills/doc-superpowers is relinked when it is a link
#             that resolves inside the old root.
# Tags are read by name only: vMAJOR.MINOR.PATCH, at most 9 digits a field,
# sorted per numeric field (launch.sh's order). A tag is a release only when
# its own RELEASE-NOTES.md opens with its version (check-version's tag rule).
# Fetched notes are data: doc-tools.sh tools security-floor (an awk program)
# reads their headings; nothing in them runs. Each run caches the newest tag's notes and a sidecar (tag,
# fetched, source) for doc-search check, which never fetches.
#
# Every refusal that needs no fetch comes first, so a refused run changes
# nothing; git hooks never run (core.hooksPath=/dev/null). Exit: 0 current or
# done · 1 behind (--check); without --check, a failure part-way (the message
# says what was done) · 2 usage · 3 refused · 4 the fetch failed, or --check
# failed part-way (upg_die), so a --check exit 1 always means behind.

# The most of a RELEASE-NOTES.md read (doc_search.releases.MAX_NOTES_BYTES).
UPG_MAX_NOTES=2000000
UPG_RELEASE_URL="https://github.com/woodrowpearson/doc-superpowers.git"
# An env hook line that assigns DOC_SUPERPOWERS_ROOT (the awk in upg_env_write
# spells the same regex).
UPG_ENV_RE='^[[:space:]]*(export[[:space:]]+)?DOC_SUPERPOWERS_ROOT='

upg_refuse() {
  echo "ERROR: $*" >&2
  echo "Nothing was changed." >&2
  exit 3
}

# upg_die <message>: a failure after preflight. Under --check it exits 4, so a
# check that could not finish never reads as "behind" (1); otherwise 1, and the
# message says what was done (UPG_DONE, once something outside the cache is).
UPG_DONE=""
upg_die() {
  echo "ERROR: $*" >&2
  [ -z "$UPG_DONE" ] || echo "$UPG_DONE" >&2
  if $UPG_CHECK; then exit 4; fi
  exit 1
}

upg_fetch_failed() {
  echo "ERROR: $*" >&2
  exit 4
}

# upg_safe <text>: <text> with control characters dropped and cut to 60
# characters, for a message (it may come from fetched notes).
upg_safe() {
  printf '%s' "$1" | LC_ALL=C tr -d '\000-\037\177' | cut -c 1-60
}

# upg_json_str <text>: <text> as a JSON string (control characters dropped).
upg_json_str() {
  printf '"%s"' "$(printf '%s' "$1" | LC_ALL=C tr -d '\000-\037\177' | sed 's/\\/\\\\/g; s/"/\\"/g')"
}

# upg_json_opt <text>: upg_json_str, or null for "".
upg_json_opt() {
  if [ -n "$1" ]; then upg_json_str "$1"; else printf 'null'; fi
}

upg_phys() {
  (cd "$1" 2>/dev/null && pwd -P)
}

# upg_under <path> <dir>: <path> is <dir> or inside it.
upg_under() {
  case "$1" in
    "$2" | "$2"/*) return 0 ;;
  esac
  return 1
}

upg_sort() {
  sort -t. -k1,1n -k2,2n -k3,3n
}

# upg_versions: tag names on stdin → the release versions, without the v, sorted.
upg_versions() {
  { grep -xE 'v[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}' || true; } | sed 's/^v//' | upg_sort
}

# upg_lt <a> <b>: version <a> is below <b>.
upg_lt() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | upg_sort | head -n 1)" = "$1" ]
}

# upg_kind: UPG_ROOT (the physical root), UPG_KIND (plugin, codex, checkout or
# none) and, for a plugin install, UPG_MKT (its marketplace's name).
upg_kind() {
  local plugins cache codex top rel
  UPG_ROOT=$(upg_phys "$SKILL_DIR") || upg_refuse "cannot enter $SKILL_DIR"
  UPG_MKT=""
  plugins=$(upg_phys "${HOME:-/nonexistent}/.claude/plugins") || plugins=""
  cache=$(upg_phys "${CLAUDE_PLUGIN_CACHE:-${HOME:-/nonexistent}/.claude/plugins/cache}") || cache=""
  codex=$(upg_phys "${CODEX_HOME:-${HOME:-/nonexistent}/.codex}/doc-superpowers") || codex=""
  if [ -n "$plugins" ] && upg_under "$UPG_ROOT" "$plugins"; then
    UPG_KIND=plugin
    case "$UPG_ROOT" in
      "$plugins"/marketplaces/* | "$plugins"/cache/*)
        rel=${UPG_ROOT#"$plugins"/*/}
        UPG_MKT=${rel%%/*}
        ;;
    esac
  elif [ -n "$cache" ] && upg_under "$UPG_ROOT" "$cache"; then
    UPG_KIND=plugin
    rel=${UPG_ROOT#"$cache"/}
    UPG_MKT=${rel%%/*}
  elif ! top=$(git -C "$UPG_ROOT" rev-parse --show-toplevel 2>/dev/null) || [ "$(upg_phys "$top")" != "$UPG_ROOT" ]; then
    # No checkout of its own (a copy inside another repository, say): the
    # Codex root too, so no git command ever acts on an enclosing repository.
    UPG_KIND=none
  elif [ -n "$codex" ] && [ "$codex" = "$UPG_ROOT" ]; then
    UPG_KIND=codex
  else
    UPG_KIND=checkout
  fi
}

# upg_fix: the command that upgrades this install (check.py's _plugin_fix and
# launch.sh's plugin_fix say the same): a checkout on a branch, which upgrade
# refuses, is pulled.
upg_fix() {
  local p="$UPG_ROOT/scripts/hooks/install.sh"
  if [ "$UPG_KIND" = plugin ]; then
    printf 'claude plugin update doc-superpowers'
  elif [ "$UPG_KIND" = checkout ] && git -C "$UPG_ROOT" symbolic-ref -q HEAD >/dev/null 2>&1; then
    if [[ "$UPG_ROOT" =~ ^[A-Za-z0-9_@%+=:,./-]+$ ]]; then
      printf 'git -C %s pull' "$UPG_ROOT"
    else
      printf 'git -C %s pull' "$(sh_squote "$UPG_ROOT")"
    fi
  elif [[ "$p" =~ ^[A-Za-z0-9_@%+=:,./-]+$ ]]; then
    printf 'bash %s upgrade' "$p"
  else
    printf 'bash %s upgrade' "$(sh_squote "$p")"
  fi
}

# upg_clean: refuse a root with uncommitted changes (ignored files do not count).
upg_clean() {
  local st
  st=$(git -C "$UPG_ROOT" status --porcelain 2>/dev/null) || upg_refuse "cannot read the state of $UPG_ROOT (git status)"
  [ -z "$st" ] || upg_refuse "$UPG_ROOT has uncommitted changes or untracked files (git -C $(sh_squote "$UPG_ROOT") status): commit, stash or remove them, then run upgrade again"
}

upg_env_file() {
  UPG_ENV=${DOC_SEARCH_ENV_FILE:-${XDG_CONFIG_HOME:-${HOME:-}/.config}/doc-search/env.sh}
  case $UPG_ENV in
    */*) ;;
    *) UPG_ENV=./$UPG_ENV ;;
  esac
}

# upg_env_preflight: refuse an env hook the rewrite cannot change safely.
upg_env_preflight() {
  local n
  if [ -z "${DOC_SEARCH_ENV_FILE:-}" ] && [ -z "${XDG_CONFIG_HOME:-}" ] && [ -z "${HOME:-}" ]; then
    upg_refuse "HOME is not set: the env hook goes in ~/.config/doc-search/env.sh (or set XDG_CONFIG_HOME or DOC_SEARCH_ENV_FILE)"
  fi
  upg_env_file
  [ ! -L "$UPG_ENV" ] || upg_refuse "$UPG_ENV is a symbolic link, and the upgrade never writes through one: set DOC_SEARCH_ENV_FILE to the file it points to, or change its DOC_SUPERPOWERS_ROOT line by hand after a --check"
  [ ! -L "$UPG_ENV.bak" ] || upg_refuse "$UPG_ENV.bak is a symbolic link, and the upgrade never writes through one: remove it"
  [ -e "$UPG_ENV" ] || return 0
  { [ -f "$UPG_ENV" ] && [ -r "$UPG_ENV" ] && [ -w "$UPG_ENV" ]; } || upg_refuse "$UPG_ENV is not a file you can read and write"
  n=$(grep -cE "$UPG_ENV_RE" "$UPG_ENV" || true)
  [ "${n:-0}" -le 1 ] || upg_refuse "$UPG_ENV assigns DOC_SUPERPOWERS_ROOT on $n lines: keep one, then run upgrade again"
}

# upg_env_root: the DOC_SUPERPOWERS_ROOT the env hook sets, read as the
# launcher reads it (sourced by sh when it parses, with the caller's value
# unset, so the launcher runs it anyway); "" when it sets none.
upg_env_root() {
  { [ -f "$UPG_ENV" ] && [ -r "$UPG_ENV" ] && sh -n "$UPG_ENV" 2>/dev/null; } || return 0
  # shellcheck disable=SC2016  # expands in the sh that sources the hook
  env -u DOC_SUPERPOWERS_ROOT sh -c '. "$1" >/dev/null 2>&1; printf "%s" "${DOC_SUPERPOWERS_ROOT:-}"' upg-env-hook "$UPG_ENV" </dev/null 2>/dev/null || true
}

# upg_sibling_preflight: a checkout upgrade makes its sibling release worktree
# only for the root reached through DOC_SUPERPOWERS_ROOT (plan D6), the one the
# env hook it rewrites names, and never into ~/.claude/skills, where Claude
# Code would load the sibling as a second skill.
upg_sibling_preflight() {
  local named named_p="" skills
  named=$(upg_env_root)
  [ -z "$named" ] || named_p=$(upg_phys "$named") || named_p=""
  if [ -z "$named_p" ] || [ "$named_p" != "$UPG_ROOT" ]; then
    upg_refuse "$UPG_ROOT is not the root DOC_SUPERPOWERS_ROOT names in $UPG_ENV ($([ -n "$named" ] && upg_safe "$named" || printf 'none')): upgrade adds a release worktree beside a checkout and points the env hook at it only for that root. Set DOC_SUPERPOWERS_ROOT=$(sh_squote "$UPG_ROOT") there, then run upgrade again"
  fi
  skills=$(upg_phys "${HOME:-/nonexistent}/.claude/skills") || skills=""
  if [ -n "$skills" ] && [ "$(dirname "$UPG_ROOT")" = "$skills" ]; then
    upg_refuse "$UPG_ROOT is in ~/.claude/skills, where the new release worktree beside it would load as a second skill: clone a release checkout elsewhere (git clone --branch vX.Y.Z $UPG_RELEASE_URL), point DOC_SUPERPOWERS_ROOT at it and link ~/.claude/skills/doc-superpowers to it (README → Installing without a plugin marketplace)"
  fi
}

# upg_strip_url <url>: <url> without a user and password
# (https://user:token@host/… → https://host/…), for messages and the cache.
upg_strip_url() {
  local src=$1 scheme rest auth
  case $src in
    *://*)
      scheme=${src%%://*}
      rest=${src#*://}
      auth=${rest%%/*}
      case $auth in
        *@*) src="$scheme://${auth##*@}${rest#"$auth"}" ;;
      esac
      ;;
  esac
  printf '%s' "$src"
}

# upg_fetch: the release versions (UPG_VERSIONS, sorted) and where they came
# from (UPG_SOURCE, and UPG_SHOWN: it without a credential, the only form any
# message or the cache names); UPG_GIT is the git that reads their notes.
upg_fetch() {
  local mkt url="" top tags
  if [ "$UPG_KIND" != plugin ]; then
    UPG_SOURCE=$(git -C "$UPG_ROOT" remote get-url origin 2>/dev/null) || upg_fetch_failed "$UPG_ROOT has no origin remote to fetch the release tags from"
    UPG_SHOWN=$(upg_strip_url "$UPG_SOURCE")
    GIT_TERMINAL_PROMPT=0 git -C "$UPG_ROOT" -c core.hooksPath=/dev/null fetch --quiet --tags origin </dev/null \
      || upg_fetch_failed "cannot fetch the release tags from $UPG_SHOWN (git -C $(sh_squote "$UPG_ROOT") fetch --tags origin)"
    UPG_GIT=(git -C "$UPG_ROOT" -c core.hooksPath=/dev/null)
    UPG_VERSIONS=$(git -C "$UPG_ROOT" tag --list | upg_versions)
    return 0
  fi
  if [ -n "$UPG_MKT" ]; then
    mkt="${HOME:-/nonexistent}/.claude/plugins/marketplaces/$UPG_MKT"
    if top=$(git -C "$mkt" rev-parse --show-toplevel 2>/dev/null) && [ "$(upg_phys "$top")" = "$(upg_phys "$mkt")" ]; then
      url=$(git -C "$mkt" remote get-url origin 2>/dev/null) || url=""
    fi
  fi
  [ -n "$url" ] || url=$(plugin_marketplace_url)
  [ -n "$url" ] || upg_fetch_failed "no repository to fetch the release tags from: no marketplace clone with an origin, and plugin.json names none"
  UPG_SOURCE=$url
  UPG_SHOWN=$(upg_strip_url "$url")
  git init -q --bare --template= "$UPG_SCRATCH/tags.git" || upg_fetch_failed "cannot create a scratch repository in $UPG_SCRATCH"
  UPG_GIT=(git --git-dir="$UPG_SCRATCH/tags.git" -c core.hooksPath=/dev/null)
  tags=$(GIT_TERMINAL_PROMPT=0 git ls-remote --tags --refs -- "$url" </dev/null) \
    || upg_fetch_failed "cannot list the release tags at $UPG_SHOWN (git ls-remote --tags)"
  UPG_VERSIONS=$(printf '%s\n' "$tags" | awk '{ sub(/^refs\/tags\//, "", $2); print $2 }' | upg_versions)
}

# upg_notes <version> <out>: RELEASE-NOTES.md at tag v<version>, at most
# UPG_MAX_NOTES bytes of it. The blob's size is read first, so a larger one is
# only ever read through head: no more than the capped prefix is written.
upg_notes() {
  local size
  if [ "$UPG_KIND" = plugin ]; then
    GIT_TERMINAL_PROMPT=0 "${UPG_GIT[@]}" fetch --quiet --depth 1 -- "$UPG_SOURCE" "refs/tags/v$1:refs/tags/v$1" </dev/null \
      || upg_fetch_failed "cannot fetch tag v$1 from $UPG_SHOWN"
  fi
  size=$("${UPG_GIT[@]}" cat-file -s "refs/tags/v$1:RELEASE-NOTES.md" 2>/dev/null) && [[ "$size" =~ ^[0-9]+$ ]] \
    || upg_refuse "tag v$1 has no RELEASE-NOTES.md: it is not a release commit"
  if [ "$size" -le "$UPG_MAX_NOTES" ]; then
    "${UPG_GIT[@]}" cat-file blob "refs/tags/v$1:RELEASE-NOTES.md" >"$2" 2>/dev/null \
      || upg_die "cannot read the notes of v$1"
  else
    # git stops on the closed pipe once head has its bytes; only head's status counts.
    { "${UPG_GIT[@]}" cat-file blob "refs/tags/v$1:RELEASE-NOTES.md" 2>/dev/null || true; } \
      | head -c "$UPG_MAX_NOTES" >"$2" || upg_die "cannot read the notes of v$1"
  fi
}

# upg_scan <notes file> <version>: refuse notes that do not open with
# <version>; UPG_SEC is their newest security release ("" for none). A
# security section above <version> (UPG_LATEST, for the newest tag's notes)
# is dropped: a release is never newer than the tag whose notes carry it.
upg_scan() {
  local out first v
  # The security-release marker is doc-tools.sh's (tools security-floor, the
  # rule doc_search.releases applies): "first <X.Y.Z>" for the first release
  # heading (none when there is none), then "release <X.Y.Z> <0|1>" per release section.
  out=$("$BASH" "$DOC_TOOLS" tools security-floor "$1" 2>/dev/null) || upg_die "cannot read $1 (doc-tools.sh tools security-floor)"
  first=$(printf '%s\n' "$out" | sed -n 's/^first //p')
  first=${first%%$'\n'*}
  [ "$first" = "$2" ] || upg_refuse "tag v$2 is not a release commit: its RELEASE-NOTES.md first release heading is $([ -n "$first" ] && printf 'v%s' "$(upg_safe "$first")" || printf 'missing')"
  UPG_SEC=""
  while IFS= read -r v; do
    if [ -n "$v" ] && ! upg_lt "$2" "$v"; then UPG_SEC=$v; fi
  done <<UPG_SCAN
$(printf '%s\n' "$out" | awk '$1 == "release" && $3 == 1 { print $2 }' | upg_sort)
UPG_SCAN
}

# upg_store_cache <notes file> <tag>: the release-notes cache doc-search check
# reads, each file written beside it and moved into place.
upg_store_cache() {
  local fetched tn tj mode
  if [ -z "${XDG_CACHE_HOME:-}" ] && [ -z "${HOME:-}" ]; then
    upg_refuse "neither XDG_CACHE_HOME nor HOME is set: no place for the release-notes cache"
  fi
  UPG_CACHE_DIR="${XDG_CACHE_HOME:-${HOME:-}/.cache}/doc-superpowers"
  [ ! -L "$UPG_CACHE_DIR" ] || upg_refuse "$UPG_CACHE_DIR is a symbolic link, and the release-notes cache is never written through one: remove it, then run upgrade again"
  # A new cache directory is 0700; an existing one keeps its mode (checked below).
  if [ ! -d "$UPG_CACHE_DIR" ]; then
    { mkdir -p "$(dirname "$UPG_CACHE_DIR")" && mkdir -m 700 "$UPG_CACHE_DIR"; } || upg_die "cannot create $UPG_CACHE_DIR"
  fi
  [ -O "$UPG_CACHE_DIR" ] || upg_refuse "$UPG_CACHE_DIR is not your own directory: the release-notes cache must be"
  # doc_search.release_cache reads only a directory no one else can write (no
  # 0o022 bit), so an upgrade never writes a cache that check would refuse.
  mode=$(file_mode "$UPG_CACHE_DIR") || upg_die "cannot read the mode of $UPG_CACHE_DIR"
  [ "${#mode}" -eq 3 ] || mode=${mode#?}
  case ${mode#?} in
    [0145][0145]) ;;
    *) upg_refuse "$UPG_CACHE_DIR is writable by its group or others (mode $mode), and doc-search check reads the release-notes cache only from a directory no one else can write: chmod go-w $(sh_squote "$UPG_CACHE_DIR"), then run upgrade again" ;;
  esac
  UPG_CACHE_SOURCE=$UPG_SHOWN
  fetched=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  tn=$(mktemp "$UPG_CACHE_DIR/.release-notes.md.XXXXXX") || upg_die "cannot create a temp file in $UPG_CACHE_DIR"
  _TMPS+=("$tn")
  tj=$(mktemp "$UPG_CACHE_DIR/.release-notes.json.XXXXXX") || upg_die "cannot create a temp file in $UPG_CACHE_DIR"
  _TMPS+=("$tj")
  cat "$1" >"$tn" || upg_die "cannot write $tn"
  printf '{"tag": %s, "fetched": %s, "source": %s}\n' "$(upg_json_str "$2")" "$(upg_json_str "$fetched")" \
    "$(upg_json_str "$UPG_SHOWN")" >"$tj" || upg_die "cannot write $tj"
  chmod 644 "$tn" "$tj" || upg_die "cannot chmod the release-notes cache"
  mv -f "$tn" "$UPG_CACHE_DIR/release-notes.md" || upg_die "cannot write $UPG_CACHE_DIR/release-notes.md"
  mv -f "$tj" "$UPG_CACHE_DIR/release-notes.json" || upg_die "cannot write $UPG_CACHE_DIR/release-notes.json"
}

# upg_env_write <new root>: the env hook's DOC_SUPERPOWERS_ROOT line set to
# <new root> (appended, or the file created, when there is none).
upg_env_write() {
  local line dir tmp mode=644
  line="DOC_SUPERPOWERS_ROOT=$(sh_squote "$1")"
  dir=$(dirname "$UPG_ENV")
  mkdir -p "$dir" || upg_die "cannot create $dir"
  tmp=$(mktemp "$dir/.env.sh.XXXXXX") || upg_die "cannot create a temp file in $dir"
  _TMPS+=("$tmp")
  if [ -f "$UPG_ENV" ]; then
    mode=$(file_mode "$UPG_ENV") || mode=644
    cp -p "$UPG_ENV" "$UPG_ENV.bak" || upg_die "cannot write $UPG_ENV.bak"
    if grep -qE "$UPG_ENV_RE" "$UPG_ENV"; then
      # shellcheck disable=SC2016  # awk program, not shell expansion
      UPG_LINE=$line awk '
        /^[[:space:]]*(export[[:space:]]+)?DOC_SUPERPOWERS_ROOT=/ {
          match($0, /^[[:space:]]*(export[[:space:]]+)?/)
          print substr($0, 1, RLENGTH) ENVIRON["UPG_LINE"]
          next
        }
        { print }' <"$UPG_ENV" >"$tmp" || upg_die "cannot rewrite $UPG_ENV"
    else
      cat "$UPG_ENV" >"$tmp" || upg_die "cannot read $UPG_ENV"
      if [ -n "$(tail -c 1 "$UPG_ENV")" ]; then
        echo >>"$tmp"
      fi
      printf 'export %s\n' "$line" >>"$tmp"
    fi
  else
    printf '# doc-search: the per-user env hook (the launcher sources it)\nexport %s\n' "$line" >"$tmp"
  fi
  sh -n "$tmp" 2>/dev/null || upg_die "the rewritten $UPG_ENV would not parse as sh: left as it was"
  chmod "$mode" "$tmp" || upg_die "cannot chmod $tmp"
  mv -f "$tmp" "$UPG_ENV" || upg_die "cannot replace $UPG_ENV"
}

# upg_relink <new root>: ~/.claude/skills/doc-superpowers, when it is a link
# that resolves inside the old root, pointed at the same place in <new root>.
upg_relink() {
  local link="${HOME:-}/.claude/skills/doc-superpowers" to
  [ -n "${HOME:-}" ] && [ -L "$link" ] || return 0
  to=$(upg_phys "$link") || return 0
  upg_under "$to" "$UPG_ROOT" || return 0
  ln -sfn "$1${to#"$UPG_ROOT"}" "$link" || upg_die "cannot relink $link"
  echo "  relinked $link -> $1${to#"$UPG_ROOT"}"
}

# upg_report <action> <new root> (JSON, or text for check and current).
upg_report() {
  local fix=""
  $UPG_BEHIND && fix=$(upg_fix)
  if $JSON; then
    printf '{"schema": "doc-superpowers-upgrade/1", "kind": %s, "root": %s, "installed": %s, "latest": %s, "target": %s, "newest_security": %s, "behind": %s, "below_security": %s, "action": %s, "new_root": %s, "fix": %s, "source": %s, "cache": %s}\n' \
      "$(upg_json_str "$UPG_KIND")" "$(upg_json_str "$UPG_ROOT")" "$(upg_json_str "$UPG_INSTALLED")" \
      "$(upg_json_str "$UPG_LATEST")" "$(upg_json_str "$UPG_TARGET")" "$(upg_json_opt "$UPG_NEWEST_SEC")" \
      "$UPG_BEHIND" "$UPG_BELOW" "$(upg_json_str "$1")" "$(upg_json_opt "$2")" "$(upg_json_opt "$fix")" \
      "$(upg_json_str "$UPG_CACHE_SOURCE")" "$(upg_json_str "$UPG_CACHE_DIR")"
    return 0
  fi
  [ "$1" = upgraded ] && return 0
  echo "doc-superpowers ($UPG_KIND install: $UPG_ROOT)"
  echo "  installed $UPG_INSTALLED"
  echo "  latest $UPG_LATEST"
  [ "$UPG_TARGET" = "$UPG_LATEST" ] || echo "  target $UPG_TARGET"
  echo "  newest security ${UPG_NEWEST_SEC:-none}"
  if $UPG_BEHIND; then
    echo "  behind: v$UPG_TARGET is available$($UPG_BELOW && printf '; below security release %s' "$UPG_NEWEST_SEC")"
    echo "  fix: $fix"
  elif $UPG_BELOW; then
    echo "  below security release $UPG_NEWEST_SEC"
  elif upg_lt "$UPG_LATEST" "$UPG_INSTALLED"; then
    echo "  current: $UPG_INSTALLED is newer than the newest release"
  else
    echo "  current: v$UPG_TARGET"
  fi
  echo "  cache: $UPG_CACHE_DIR/release-notes.md (v$UPG_LATEST, from $UPG_CACHE_SOURCE)"
}

cmd_upgrade() {
  local new="" have
  # The install's own git, never a caller's (a hook's GIT_DIR, say).
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_NAMESPACE
  upg_kind
  [ "$UPG_KIND" != none ] || upg_refuse "$UPG_ROOT is not a git checkout of its own, a Claude Code plugin install or the Codex install, so there is nothing to upgrade in place: install a release checkout (git clone --branch vX.Y.Z $UPG_RELEASE_URL)"
  UPG_INSTALLED=$("$BASH" "$DOC_TOOLS" tools version 2>/dev/null) || UPG_INSTALLED=""
  [[ "$UPG_INSTALLED" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || upg_refuse "cannot read the installed version (the first release heading of $UPG_ROOT/RELEASE-NOTES.md)"
  # Every refusal that needs no fetch, first.
  if ! $UPG_CHECK; then
    case $UPG_KIND in
      plugin)
        upg_refuse "doc-superpowers $UPG_INSTALLED here is a Claude Code plugin install ($UPG_ROOT), which Claude Code updates: claude plugin update doc-superpowers (upgrade --check says whether it is behind)"
        ;;
      codex) upg_clean ;;
      checkout)
        upg_clean
        if git -C "$UPG_ROOT" symbolic-ref -q HEAD >/dev/null 2>&1; then
          upg_refuse "$UPG_ROOT is on branch $(git -C "$UPG_ROOT" symbolic-ref --short -q HEAD): a branch checkout follows its branch (git pull). upgrade moves a release checkout, one detached at a tag (git clone --branch vX.Y.Z $UPG_RELEASE_URL)"
        fi
        upg_env_preflight
        ;;
    esac
  fi
  UPG_SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/doc-superpowers-upgrade.XXXXXX") || upg_die "cannot create a scratch directory"
  _TMPDIRS+=("$UPG_SCRATCH")
  upg_fetch
  [ -n "$UPG_VERSIONS" ] || upg_refuse "$UPG_SHOWN has no release tag (vX.Y.Z)"
  UPG_LATEST=${UPG_VERSIONS##*$'\n'}
  UPG_TARGET=$UPG_LATEST
  if [ -n "$UPG_TO" ]; then
    UPG_TARGET=${UPG_TO#v}
    case $'\n'"$UPG_VERSIONS"$'\n' in
      *$'\n'"$UPG_TARGET"$'\n'*) ;;
      *) upg_refuse "$UPG_TO is not a release tag at $UPG_SHOWN" ;;
    esac
  fi
  # The newest tag's notes: the cache, and the newest security release.
  upg_notes "$UPG_LATEST" "$UPG_SCRATCH/latest.md"
  upg_scan "$UPG_SCRATCH/latest.md" "$UPG_LATEST"
  UPG_NEWEST_SEC=$UPG_SEC
  if [ "$UPG_TARGET" != "$UPG_LATEST" ]; then
    upg_notes "$UPG_TARGET" "$UPG_SCRATCH/target.md"
    upg_scan "$UPG_SCRATCH/target.md" "$UPG_TARGET"
  fi
  UPG_BEHIND=false UPG_BELOW=false
  upg_lt "$UPG_INSTALLED" "$UPG_TARGET" && UPG_BEHIND=true
  [ -n "$UPG_NEWEST_SEC" ] && upg_lt "$UPG_INSTALLED" "$UPG_NEWEST_SEC" && UPG_BELOW=true
  if ! $UPG_CHECK; then
    if [ -n "$UPG_TO" ] && upg_lt "$UPG_TARGET" "$UPG_INSTALLED" && ! $FORCE; then
      upg_refuse "$UPG_TO is older than the installed $UPG_INSTALLED: add --force to go back to it"
    fi
    if [ "$UPG_KIND" = checkout ] && [ "$UPG_TARGET" != "$UPG_INSTALLED" ]; then
      new="$(dirname "$UPG_ROOT")/doc-superpowers-v$UPG_TARGET"
      if [ -e "$new" ] || [ -L "$new" ]; then
        upg_refuse "$new already exists: remove it, or point DOC_SUPERPOWERS_ROOT at it if it is that release"
      fi
      upg_sibling_preflight
    fi
  fi
  upg_store_cache "$UPG_SCRATCH/latest.md" "v$UPG_LATEST"
  if $UPG_CHECK; then
    upg_report checked ""
    $UPG_BEHIND && exit 1
    exit 0
  fi
  # Current: the target is what is installed, or (no --to) older than it.
  if [ "$UPG_TARGET" = "$UPG_INSTALLED" ] || { [ -z "$UPG_TO" ] && upg_lt "$UPG_TARGET" "$UPG_INSTALLED"; }; then
    upg_report current ""
    exit 0
  fi
  case $UPG_KIND in
    codex)
      git -C "$UPG_ROOT" -c core.hooksPath=/dev/null checkout --quiet --detach "refs/tags/v$UPG_TARGET" \
        || upg_die "git checkout --detach v$UPG_TARGET failed in $UPG_ROOT (still at $UPG_INSTALLED; the cache was written)"
      new=$UPG_ROOT
      ;;
    checkout)
      git -C "$UPG_ROOT" -c core.hooksPath=/dev/null worktree add --detach "$new" "refs/tags/v$UPG_TARGET" >/dev/null 2>&1 \
        || upg_die "git worktree add $new v$UPG_TARGET failed (the cache was written; nothing else changed)"
      UPG_DONE="The new release worktree $new was made (the old root is left as it is), and DOC_SUPERPOWERS_ROOT is unchanged: set it to $(sh_squote "$new") in $UPG_ENV by hand, or remove the worktree (git -C $(sh_squote "$UPG_ROOT") worktree remove $(sh_squote "$new"))."
      ;;
  esac
  have=$("$BASH" "$new/scripts/doc-tools.sh" tools version 2>/dev/null) || have=""
  [ "$have" = "$UPG_TARGET" ] || echo "WARN: $new reads as version ${have:-unknown}, not $UPG_TARGET" >&2
  if [ "$UPG_KIND" = checkout ]; then
    upg_env_write "$new"
    UPG_DONE="The new release worktree $new was made, and DOC_SUPERPOWERS_ROOT in $UPG_ENV points at it (the old file: $UPG_ENV.bak, when there was one)."
  fi
  if $JSON; then
    [ "$UPG_KIND" = checkout ] && upg_relink "$new" >/dev/null
    upg_report upgraded "$new"
    exit 0
  fi
  echo "doc-superpowers upgraded: $UPG_INSTALLED -> $UPG_TARGET ($UPG_KIND install)"
  if [ "$UPG_KIND" = codex ]; then
    echo "  $UPG_ROOT is detached at v$UPG_TARGET"
  else
    echo "  new root: $new (detached at v$UPG_TARGET)"
    echo "  DOC_SUPERPOWERS_ROOT set in $UPG_ENV$([ -f "$UPG_ENV.bak" ] && printf ' (the old file: %s.bak)' "$UPG_ENV")"
    upg_relink "$new"
    echo "  the old root is left as it is: $UPG_ROOT (git -C $(sh_squote "$UPG_ROOT") worktree list shows it; remove it once nothing uses it)"
  fi
  $UPG_BELOW && echo "  note: still below security release $UPG_NEWEST_SEC (--to)"
  echo "  cache: $UPG_CACHE_DIR/release-notes.md (v$UPG_LATEST, from $UPG_CACHE_SOURCE)"
  exit 0
}

# --- Main ------------------------------------------------------------------------------

if [ $# -lt 1 ]; then
  usage >&2
  exit 1
fi
COMMAND="$1"
shift
case "$COMMAND" in
  help | --help | -h)
    usage
    exit 0
    ;;
  install | uninstall | status | upgrade) ;;
  print-merge-driver)
    # The merge.doc-index.driver value install --git registers, for a host
    # that registers the driver itself. Needs no repository.
    [ $# -eq 0 ] || usage_error "print-merge-driver takes no options (got: $1)"
    printf '%s\n' "$(merge_driver_cmd)"
    exit 0
    ;;
  *)
    echo "Unknown command: $COMMAND" >&2
    usage >&2
    exit 1
    ;;
esac

if [[ ! -f "$DOC_TOOLS" ]]; then
  echo "ERROR: doc-tools.sh not found at $DOC_TOOLS" >&2
  echo "Is the doc-superpowers skill installed correctly?" >&2
  exit 1
fi
case "$SKILL_DIR" in
  *$'\n'*) die "the skill path holds a line break, which no hook line can carry: $SKILL_DIR" ;;
esac

DO_GIT=false DO_CLAUDE=false DO_CI=false DO_LEDGER=false DO_LEDGER_CLAUDE=false DO_SEARCH=false DO_SEARCH_GATE=false
# --claude named itself (not through --all, which never reports a ledger set).
CLAUDE_NAMED=false
OPT_BASE="" OPT_CRON="" OPT_STRICT="" OPT_COVSTRICT="" HELPERS=true FORCE=false TRANSIENT=false
# --marketplace-url: OPT_MARKET_SET=1 once given ("" then clears the record).
OPT_MARKET="" OPT_MARKET_SET=0
# --resolve-test-workflow: the same, OPT_RTW_SET=1 once given.
OPT_RTW="" OPT_RTW_SET=0
# --resolve-test-pr-input: the same, OPT_RPI_SET=1 once given.
OPT_RPI="" OPT_RPI_SET=0
# --resolve-pr-runs: the same, OPT_RPR_SET=1 once given.
OPT_RPR="" OPT_RPR_SET=0
WF_MODE=plain CSV_NAMES=""
SEEN_CI_OPTS=""
# --merge-driver-only: the git tier is the merge driver alone (no hook).
# --json: status as one JSON object.
DRIVER_ONLY=false JSON=false

# --to vX.Y.Z and --check: upgrade's (it also takes --force and --json).
# --check is status's too (CHECK: the drift check).
UPG_TO="" UPG_CHECK=false CHECK=false

# Which command takes which flag (anything else: exit 2).
allowed() {
  case "$COMMAND:$1" in
    upgrade:--to | upgrade:--check | upgrade:--force | upgrade:--json) return 0 ;;
    upgrade:*) return 1 ;;
    *:--git | *:--claude | *:--ci | *:--all | *:--ledger | *:--ledger-claude | *:--search | *:--search-gate | *:--merge-driver-only) return 0 ;;
    status:--json | status:--check) return 0 ;;
    install:--workflows | install:--base-branch | install:--cron | install:--ci-strict | install:--coverage-strict | install:--helpers | install:--force | install:--marketplace-url | install:--resolve-test-workflow | install:--resolve-test-pr-input | install:--resolve-pr-runs) return 0 ;;
    uninstall:--workflows | uninstall:--transient) return 0 ;;
  esac
  return 1
}

while [ $# -gt 0 ]; do
  arg="$1"
  shift
  name="${arg%%=*}"
  case "$arg" in
    --*=*) value="${arg#*=}" has_value=1 ;;
    *) value="" has_value=0 ;;
  esac
  case "$name" in
    --git | --claude | --ci | --all | --ledger | --ledger-claude | --search | --search-gate | --merge-driver-only | --json | --workflows | --base-branch | --cron | --ci-strict | --coverage-strict | --helpers | --force | --transient | --marketplace-url | --resolve-test-workflow | --resolve-test-pr-input | --resolve-pr-runs | --to | --check) ;;
    *) usage_error "unknown option: $arg" ;;
  esac
  allowed "$name" || usage_error "$name does not apply to $COMMAND"
  case "$name" in
    --to)
      if [ "$has_value" = 0 ]; then
        [ $# -gt 0 ] || usage_error "--to requires a value: a release tag, vX.Y.Z"
        value="$1"
        shift
      fi
      ;;
    --base-branch | --cron | --workflows | --helpers | --marketplace-url | --resolve-test-workflow | --resolve-test-pr-input | --resolve-pr-runs)
      if [ "$has_value" = 0 ]; then
        [ $# -gt 0 ] || die "$name requires a value"
        value="$1"
        shift
      fi
      ;;
    --ci-strict | --coverage-strict) ;;
    *) [ "$has_value" = 0 ] || usage_error "$name takes no value" ;;
  esac
  case "$name" in
    --git) DO_GIT=true ;;
    --claude) DO_CLAUDE=true CLAUDE_NAMED=true ;;
    --ci) DO_CI=true ;;
    --all) DO_GIT=true DO_CLAUDE=true DO_CI=true ;;
    --ledger) DO_LEDGER=true ;;
    --ledger-claude) DO_LEDGER_CLAUDE=true ;;
    --search) DO_SEARCH=true ;;
    --search-gate) DO_SEARCH_GATE=true ;;
    --merge-driver-only) DRIVER_ONLY=true ;;
    --json) JSON=true ;;
    --check) UPG_CHECK=true CHECK=true ;;
    --to)
      [[ "$value" =~ ^v[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}$ ]] \
        || usage_error "invalid --to '$value': a release tag, vMAJOR.MINOR.PATCH"
      UPG_TO="$value"
      ;;
    --base-branch)
      valid_branch "$value" || die "invalid --base-branch '$value': a branch name of letters, digits and . _ / - that git accepts"
      OPT_BASE="$value"
      ;;
    --cron)
      valid_cron "$value" || die "invalid --cron '$value': 5 fields of digits, names and * , - /"
      OPT_CRON="$value"
      ;;
    --marketplace-url)
      [ -z "$value" ] || valid_marketplace_url "$value" \
        || die "invalid --marketplace-url '$value': a git URL of letters, digits and . _ ~ : / @ % + = , - (no space, quote or \$), not starting with -"
      OPT_MARKET="$value" OPT_MARKET_SET=1
      ;;
    --resolve-test-workflow)
      [ -z "$value" ] || valid_workflow_file "$value" \
        || usage_error "invalid --resolve-test-workflow '$value': a workflow file name in .github/workflows/ (letters, digits and . _ -, ending .yml or .yaml), or empty for none"
      OPT_RTW="$value" OPT_RTW_SET=1
      ;;
    --resolve-test-pr-input)
      [ -z "$value" ] || valid_input_name "$value" \
        || usage_error "invalid --resolve-test-pr-input '$value': a workflow_dispatch input name (a letter or _, then letters, digits, _ and -), or empty for none"
      OPT_RPI="$value" OPT_RPI_SET=1
      ;;
    --resolve-pr-runs)
      [ -z "$value" ] || valid_pr_runs "$value" \
        || usage_error "invalid --resolve-pr-runs '$value': approved (a later step approves the pull request's own runs), or empty for none"
      OPT_RPR="$value" OPT_RPR_SET=1
      ;;
    --ci-strict)
      case "$has_value:$value" in
        0:* | 1:true) OPT_STRICT=true ;;
        1:false) OPT_STRICT=false ;;
        *) die "--ci-strict takes true or false (got: $value)" ;;
      esac
      ;;
    --coverage-strict)
      case "$has_value:$value" in
        0:* | 1:true) OPT_COVSTRICT=true ;;
        1:false) OPT_COVSTRICT=false ;;
        *) usage_error "--coverage-strict takes true or false (got: $value)" ;;
      esac
      ;;
    --helpers)
      case "$value" in
        true | false) HELPERS="$value" ;;
        *) die "--helpers must be 'true' or 'false' (got: $value)" ;;
      esac
      ;;
    --workflows)
      case "$value" in
        all) WF_MODE=all ;;
        none) WF_MODE=none ;;
        *) WF_MODE=csv; parse_workflow_csv "$value" ;;
      esac
      ;;
    --force) FORCE=true ;;
    --transient) TRANSIENT=true ;;
  esac
  case "$name" in
    --workflows | --base-branch | --cron | --ci-strict | --coverage-strict | --helpers | --force | --transient | --marketplace-url | --resolve-test-workflow | --resolve-test-pr-input | --resolve-pr-runs)
      SEEN_CI_OPTS="${SEEN_CI_OPTS:+$SEEN_CI_OPTS }$name"
      ;;
  esac
done
if [ -n "$SEEN_CI_OPTS" ] && [ "$DO_CI" != true ] && [ "$COMMAND" != status ] && [ "$COMMAND" != upgrade ]; then
  usage_error "${SEEN_CI_OPTS%% *} applies to the CI tier: add --ci (or --all)"
fi
if $DRIVER_ONLY && ! $DO_GIT; then
  usage_error "--merge-driver-only applies to the git tier: add --git (or --all)"
fi
if $JSON && { $DO_LEDGER || $DO_LEDGER_CLAUDE; }; then
  usage_error "--json reports the git, Claude and CI tiers; the ledger sets have no JSON status (drop --ledger / --ledger-claude)"
fi

# upgrade acts on the plugin install, not on a repository.
if [ "$COMMAND" = upgrade ]; then
  cmd_upgrade
  exit 0
fi

enter_repo

case "$COMMAND" in
  install)
    if ! $DO_GIT && ! $DO_CLAUDE && ! $DO_CI && ! $DO_LEDGER && ! $DO_LEDGER_CLAUDE && ! $DO_SEARCH && ! $DO_SEARCH_GATE; then
      if [[ -t 0 ]]; then
        echo "doc-superpowers hooks installer"
        echo ""
        echo "Which tiers would you like to install?"
        echo "  [1] Git hooks: pre-commit, post-merge, post-checkout, prepare-commit-msg, pre-push (+ the index merge driver)"
        echo "  [2] Claude Code hooks (per-user): pre-commit-gate, post-commit-sync, session-summary"
        echo "  [3] CI/CD workflows: $SHELL_WORKFLOWS"
        echo "      (the others are opt-in by name — $SHELL_OPTIN_WORKFLOWS (no AI) and the Claude-powered ones: install.sh install --ci --workflows=<names>; install.sh help lists them)"
        echo "  [a] All of the above"
        echo "  (The work ledger's hooks, doc-search's MCP server and its gate are sets of their own: install.sh install --ledger, --ledger-claude, --search and/or --search-gate.)"
        echo ""
        read -rp "Select (comma-separated, e.g. 1,2): " selection
        [[ "$selection" == *1* ]] && DO_GIT=true
        [[ "$selection" == *2* ]] && DO_CLAUDE=true
        [[ "$selection" == *3* ]] && DO_CI=true
        [[ "$selection" == *a* ]] && DO_GIT=true && DO_CLAUDE=true && DO_CI=true
      else
        usage >&2
        exit 1
      fi
    fi
    # Every check first: a refusal writes nothing.
    { $DO_LEDGER || $DO_LEDGER_CLAUDE; } && preflight_ledger_config
    $DO_SEARCH && preflight_search_config
    $DO_SEARCH_GATE && preflight_search_gate_config
    $DO_LEDGER && preflight_ledger
    $DO_LEDGER_CLAUDE && preflight_ledger_claude
    $DO_SEARCH && preflight_search
    $DO_SEARCH_GATE && preflight_search_gate
    $DO_GIT && preflight_git
    # --merge-driver-only installs the driver alone: without it, nothing to do.
    if $DO_GIT && $DRIVER_ONLY && [[ ! -f "$SKILL_DIR/scripts/merge-doc-index.sh" ]]; then
      die "--merge-driver-only: no merge driver to register: $SKILL_DIR/scripts/merge-doc-index.sh is missing (a partial or vendored copy of the plugin?); install from a full plugin checkout or the plugin cache"
    fi
    $DO_CLAUDE && preflight_claude
    $DO_CI && preflight_ci
    echo ""
    echo "Installing doc-superpowers hooks..."
    echo ""
    $DO_GIT && install_git
    $DO_CLAUDE && install_claude
    $DO_CI && install_ci
    $DO_LEDGER && install_ledger
    # After install_claude: the settings it wrote are the ones extended.
    $DO_LEDGER_CLAUDE && install_ledger_claude
    $DO_SEARCH && install_search
    # After install_search: the launcher the hooks run is in place.
    $DO_SEARCH_GATE && install_search_gate
    echo ""
    echo "Done."
    ;;

  uninstall)
    if ! $DO_GIT && ! $DO_CLAUDE && ! $DO_CI && ! $DO_LEDGER && ! $DO_LEDGER_CLAUDE && ! $DO_SEARCH && ! $DO_SEARCH_GATE; then
      if [[ -t 0 ]]; then
        read -rp "No tier specified. Uninstall all tiers? [y/N] " confirm
        if [[ "$confirm" =~ ^[Yy] ]]; then
          DO_GIT=true DO_CLAUDE=true DO_CI=true
        else
          echo "Cancelled."
          exit 0
        fi
      else
        echo "ERROR: specify tier flags (--git, --claude, --ci, --all, --ledger, --ledger-claude, --search, --search-gate)" >&2
        exit 1
      fi
    fi
    $DO_LEDGER && preflight_ledger
    $DO_LEDGER_CLAUDE && preflight_ledger_claude
    $DO_SEARCH && preflight_search
    $DO_SEARCH_GATE && preflight_search_gate
    $DO_GIT && preflight_git
    $DO_CLAUDE && preflight_uninstall_claude
    $DO_CI && preflight_uninstall_ci
    echo ""
    echo "Uninstalling doc-superpowers hooks..."
    echo ""
    $DO_GIT && uninstall_git
    $DO_CLAUDE && uninstall_claude
    $DO_CI && uninstall_ci
    $DO_LEDGER && uninstall_ledger
    # After uninstall_claude: a hook-lib.sh it kept for the set goes now.
    $DO_LEDGER_CLAUDE && uninstall_ledger_claude
    $DO_SEARCH && uninstall_search
    $DO_SEARCH_GATE && uninstall_search_gate
    echo ""
    echo "Done."
    ;;

  status)
    # --check: the drift check of the committed copies (the CI tier and the
    # --search set, or those of them named); exit 1 on a drift, a workflow
    # recorded installed but missing, or an install record that cannot be
    # read, else 0. With no tier named it checks both; naming only tiers it
    # does not check is a usage error (as --merge-driver-only without --git
    # is), never a "no copy drifted" over nothing.
    if $CHECK && ! $DO_GIT && ! $DO_CLAUDE && ! $DO_CI && ! $DO_LEDGER && ! $DO_LEDGER_CLAUDE && ! $DO_SEARCH && ! $DO_SEARCH_GATE; then
      DO_CI=true DO_SEARCH=true
    fi
    if $CHECK && ! $DO_CI && ! $DO_SEARCH; then
      usage_error "status --check: nothing checked (the drift check covers --ci and --search): add --ci or --search, or name no tier"
    fi
    if $JSON; then
      # The three tiers (all of them, or those named), one JSON object on
      # stdout, exit 0: the states are the verdict (under --check, the drift
      # check's exit). --search and --search-gate add doc-search's sets
      # (never part of the default, or of --all; the only members when they
      # are the only ones named).
      if ! $DO_GIT && ! $DO_CLAUDE && ! $DO_CI && ! $DO_SEARCH && ! $DO_SEARCH_GATE; then
        DO_GIT=true DO_CLAUDE=true DO_CI=true
      fi
      if $DO_GIT; then status_git; fi
      if $DO_CLAUDE; then status_claude; fi
      if $DO_CI; then status_ci; fi
      if $DO_SEARCH; then status_search; fi
      if $DO_SEARCH_GATE; then status_search_gate; fi
      status_json
      exit "$CK_FAIL"
    fi
    if ! $DO_GIT && ! $DO_CLAUDE && ! $DO_CI && ! $DO_LEDGER && ! $DO_LEDGER_CLAUDE && ! $DO_SEARCH && ! $DO_SEARCH_GATE; then
      DO_GIT=true DO_CLAUDE=true DO_CI=true DO_LEDGER=true DO_LEDGER_CLAUDE=true DO_SEARCH=true DO_SEARCH_GATE=true
    fi
    # status --claude: the ledger's Claude set lives in the same settings
    # file, so once any of it is installed it is reported too (an install
    # older than this one — a state-watch entry without MultiEdit — reads
    # outdated there, naming install --ledger-claude). Not status --all:
    # --all names the three tiers, never a ledger set.
    if $CLAUDE_NAMED && ! $DO_LEDGER_CLAUDE && lg_claude_present; then
      DO_LEDGER_CLAUDE=true
    fi
    echo ""
    echo "doc-superpowers hooks status"
    echo ""
    if $DO_GIT; then
      status_git
      echo ""
    fi
    if $DO_CLAUDE; then
      status_claude
      echo ""
    fi
    if $DO_CI; then
      status_ci
      echo ""
    fi
    if $DO_LEDGER; then
      status_ledger
      echo ""
    fi
    if $DO_LEDGER_CLAUDE; then
      status_ledger_claude
      echo ""
    fi
    if $DO_SEARCH; then
      status_search
      echo ""
    fi
    if $DO_SEARCH_GATE; then
      status_search_gate
      echo ""
    fi
    echo "Env overrides: DOC_SUPERPOWERS_STRICT=${DOC_SUPERPOWERS_STRICT:-unset} DOC_SUPERPOWERS_SKIP=${DOC_SUPERPOWERS_SKIP:-unset} DOC_SUPERPOWERS_LEDGER_SKIP=${DOC_SUPERPOWERS_LEDGER_SKIP:-unset}"
    if $CHECK; then
      if [ "$CK_FAIL" = 0 ]; then
        echo "Drift check: no copy drifted"
      else
        n=0
        [ -z "$CK_DRIFT" ] || n=$(printf '%s' "$CK_DRIFT" | grep -c .)
        echo "Drift check: failed ($n drifted; see the ⚠ and ✗ lines above)"
      fi
      exit "$CK_FAIL"
    fi
    ;;
esac
