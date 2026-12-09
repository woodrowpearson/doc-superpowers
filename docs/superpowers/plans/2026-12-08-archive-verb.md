# Archive Verb Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `doc-tools.sh archive` lists terminal docs and, only with `--apply`, moves them into `docs/archive/`.
doc-search hides terminal statuses per doc type, and the scheduled freshness workflow reports the candidates.

**Architecture:** The verb lives in `scripts/doc-tools.sh` beside `move-entry` and `deprecate-entry`.
- One awk pass reads every doc's status, one `git log` pass dates the quiet docs, and one `git grep` pass finds
  mentions.
- jq joins these with the index, the phrase table and the optional config into one JSON candidate list. Both the
  text output and `--json` are rendered from it.
- `--apply` moves files with `git mv`, then runs `move-entry --stdin` and `deprecate-entry` as child processes, with
  a trap that rolls back.

**Tech Stack:** bash 3.2, jq 1.6, awk (BSD and GNU), git ≥ 2.31 for the quiet rule; Python 3.11+ for doc-search.

**Spec:** `docs/superpowers/specs/2026-12-08-archive-verb-design.md`. It is the source of truth and is read in
full before any task. Every value below is copied from it.

## Global Constraints

- bash 3.2 and jq 1.6. No bash-4 construct and no jq-1.7 form (the static gates in `test-doc-tools.sh` enforce
  both). shellcheck runs at warning severity.
- Exit codes: 0 done, 1 refused or failed, 2 usage error.
- Nothing moves without `--apply`. A plain `--apply` moves `status` candidates only. `--apply` refuses (exit 1)
  when `GITHUB_ACTIONS` or `CI` is non-empty.
- The index is written only by the `move-entry --stdin` and `deprecate-entry` child processes. No file is written
  except through `git mv` and those two.
- No `bump-version`, and RELEASE-NOTES.md is not touched (the coordinator cuts one release). The release text goes
  in the PR body under `## Release notes (draft)`.
- No consumer content: fixtures and examples are invented. No machine-specific absolute path appears in a tracked file.
- After changing `scripts/doc-tools.sh` or anything under `scripts/hooks/ci/`, run
  `bash scripts/hooks/install.sh install --ci` and commit what it writes.
- Keep edits to the AI templates (`doc-audit-update.yml`, `doc-pr-full-cycle.yml`) and `commit-changes.sh` out
  of this plan: P1 edits them. Its CI refusal lives in the verb.
- Commits end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

- **A doc path with spaces or unicode.** It is listed, moved and re-keyed intact (NUL or TAB-safe plumbing, never
  word splitting). Test in Task 5.
- **A doc whose status line uses CRLF line endings.** It reads the same as LF (`Resolved\r` matches `resolved`).
  Test in Task 1.
- **An index entry whose file is gone from disk.** It is never a candidate and the run does not abort. Test in
  Task 1.
- **A destination directory that exists already (`docs/archive/plans/`).** The move works, and a rollback leaves
  that directory alone, removing only directories this run created. Test in Task 5.
- **Running from a subdirectory.** It is a usage error (exit 2) like every repository verb. The `repo` dispatch
  kind gives this for free; assert it in Task 1.

---

### Task 1: The verb, status reading, the phrase table, the status list

**Files:**
- Modify: `scripts/doc-tools.sh`: the verb table (beside `move-entry|cmd_move_entry|repo|stdin`, around line
  2216), the `--help` overview text, and a new `cmd_archive` after `cmd_undeprecate_entry` (around line 6416),
  with its awk and jq programs as `_AWK_ARCHIVE_STATUS` and `_JQ_ARCHIVE_*` variables beside it.
- Test: `scripts/test-doc-tools.sh` (new `test_archive_*` functions, registered in `run_tests`).

**Interfaces:**
- Produces:
  - **Verb row:** `archive|cmd_archive|repo|apply json base= quiet-days=`, with a usage text of the spec's two
    command-line forms.
  - **`_archive_candidates_json`:** prints the candidate JSON of the spec's *`--json`* shape on stdout. Task 2
    adds the quiet fields, Task 3 `blocked`, Task 4 `mentions`.
  - **`_ARCHIVE_DEFAULT_PHRASES`:** a JSON object `{"*": [...], "adr": [...], ...}`, copied from the spec's table.
  - **Config:** `docs/archive/config.json` is read as `{terminal: {<type>: [phrases]}, quiet_days: N}`. A type it
    lists replaces that type's defaults, and `*` always applies. An invalid config exits 1.
  - **Status reader:** front-matter `status:`, else the first `**Status**:` / `**Status:**` line within 20 lines
    after the front matter, outside fenced blocks. The text is lowercased, CR stripped, and leading markup
    `[*_\`\[(]` plus list or quote markers stripped. The output is `<path>\t<status text>` per doc.
  - **Phrase match:** the text equals the phrase, or starts with the phrase followed by a non-word character.

- [ ] **Step 1: Write the failing tests.** Each builds a throwaway repo with `setup`, `build-index` mapping lines,
  and invented docs.
  - `test_archive_lists_nothing_by_default_and_writes_nothing`: an empty candidate set prints
    `No archive candidates.`, exit 0, and the index bytes are unchanged.
  - `test_archive_status_front_matter_and_bold`: `status: Resolved` (issue), `**Status**: Superseded by ADR-7`
    (adr) and `**Status:** Rejected` (adr) are listed under `By status`. `**Status**: Accepted` (adr) and
    `**Status**: Implemented` (spec) are not.
  - `test_archive_status_window_and_fences`: a bold status on line 22 after the front matter, or one inside a
    fenced block, is not read.
  - `test_archive_status_template_line_is_draft`: a plan with `**Status**: Draft | In Review | Approved |
    Implemented | Superseded` is not a status candidate.
  - `test_archive_plan_implemented_is_terminal`: a plan with `status: Implemented` is a candidate; a spec with the
    same line is not.
  - `test_archive_crlf_status`: `status: Resolved\r\n` matches.
  - `test_archive_index_deprecated_is_status`: an entry deprecated with `deprecate-entry` is listed with detail
    `deprecated in index`.
  - `test_archive_superseded_by_alone_is_not_status`: `superseded_by` set (via `jq` on the fixture index), the
    entry not deprecated and the text `Accepted` is not under `By status`. With the text `Superseded` it is.
  - `test_archive_skips_archive_and_outside_docs`: `docs/archive/plans/x.md` and `README.md` entries are never
    listed.
  - `test_archive_missing_file_is_not_candidate`: an indexed doc deleted from disk is not listed; exit 0.
  - `test_archive_config_overrides_type`: `docs/archive/config.json` `{"terminal":{"plan":["shipped"]}}` makes
    `status: Shipped` a candidate and `status: Completed` not. `status: Deprecated` still is. An invalid config
    (`[`) exits 1.
  - `test_archive_json_shape`: `--json` gives `.candidates[0] | keys` ⊇ `doc, doc_type, reason, status, detail,
    dest` and `.summary.status == 1`.
  - `test_archive_dest_mirrors_path`: `docs/superpowers/plans/c.md` gives dest
    `docs/archive/superpowers/plans/c.md`.
  - `test_archive_usage`: `--json --apply` exits 2. `--quiet-days x` exits 2. Running from a subdirectory exits 2.
    `archive --help` exits 0.
- [ ] **Step 2: Run** `bash scripts/test-doc-tools.sh 2>&1 | grep -E 'archive|FAIL'`. Expected: the new tests
  FAIL (unknown subcommand).
- [ ] **Step 3: Implement** the verb row, `cmd_archive` (list path only; `--apply` prints
  `archive: --apply not implemented` and exits 1 until Task 5), `_archive_candidates_json` and the text renderer.
  The spec's *List output* sets the sections and order. With no quiet rule yet, the header is
  `Archive candidates`.
- [ ] **Step 4: Run** the suite. Expected: the archive tests PASS, with no other new FAIL.
- [ ] **Step 5: Commit** `feat(doc-tools): archive verb lists docs whose status is terminal for their type`.

### Task 2: The quiet rule

**Files:** modify `scripts/doc-tools.sh` (`cmd_archive`); test `scripts/test-doc-tools.sh`.

**Interfaces:**
- Consumes: `_archive_candidates_json` (Task 1).
- Produces:
  - top-level `base`, `base_commit`, `base_date`, `quiet_days`, `quiet_available`, `quiet_unavailable_reason`;
  - per candidate `last_change: {commit, date, days}` (commit abbreviated to 7);
  - `summary.quiet`.
- **Base:** `--base`, else `git symbolic-ref --short -q refs/remotes/origin/HEAD`, else `origin/main`.
- **N:** `--quiet-days`, else the config's `quiet_days`, else 30.
- **Unavailable reasons**, exact text:
  - `base <ref> not found`
  - `shallow clone`
  - `git older than 2.31`
- **Eligible:** a `plan` or `audit` entry that is not a status candidate, plus any entry with `superseded_by` and
  no terminal text (Task 1's I3 case).
- **Quiet:**
  - the doc exists at the base;
  - `git rev-parse <base>:<doc>`, `git rev-parse HEAD:<doc>` and `git hash-object <doc>` agree, and the doc has no
    staged change (`git diff --cached --quiet -- <doc>`);
  - its age in days is at least N, where age = (now − committer time of the first entry in one
    `git log --first-parent --diff-merges=first-parent --format=%x00%H%x09%ct --name-only <base> -- <eligible paths>`
    pass, per path) / 86400, floored.

- [ ] **Step 1: Write the failing tests.** Fixtures set `GIT_COMMITTER_DATE` and `GIT_AUTHOR_DATE` for
  deterministic ages, and a local branch named `main` serves as the base, passed with `--base main`.
  - `test_archive_quiet_squash_merge`: a plan committed on `main` 40 days ago is listed under
    `Landed and quiet` with `last_change.days >= 40`. With `--quiet-days 60` it is not.
  - `test_archive_quiet_merge_commit_dated_by_merge`: a plan written on a branch 90 days ago and merged into
    `main` with `--no-ff` 10 days ago is not quiet at 30 days, because the merge date counts.
  - `test_archive_quiet_feature_branch_only`: a plan that exists only on HEAD (a branch off `main`) is not quiet.
  - `test_archive_quiet_edit_at_head_or_worktree`: the same landed plan edited in a HEAD commit, then (on another
    fixture) edited in the worktree without committing, then staged, is not quiet in any of the three.
  - `test_archive_quiet_shallow_clone`: a `git clone --depth 1 file://…` of the fixture lists no quiet candidates,
    and `--json` gives `quiet_unavailable_reason == "shallow clone"`.
  - `test_archive_quiet_missing_base`: `--base nope` gives `base nope not found`; status candidates are still
    listed and the exit is 0.
  - `test_archive_quiet_zero_days`: `--quiet-days 0` lists a plan landed today.
  - `test_archive_header_names_base_commit`: the text header contains the base's 7-character hash and its date.
  - `test_archive_quiet_audit_type`: an `audit` doc with no status, landed 40 days ago, is quiet. A `guide` landed
    40 days ago is not.
- [ ] **Step 2: Run.** Expected: FAIL.
- [ ] **Step 3: Implement.** One `git log` pass; map the path to its first `%H %ct` with awk. When the git version
  is below 2.31 (parsed from `git --version`), the quiet rule is unavailable.
- [ ] **Step 4: Run.** Expected: PASS.
- [ ] **Step 5: Commit** `feat(doc-tools): archive lists landed-and-quiet plans and audit reports`.

### Task 3: Blocked candidates (destination, git, ledger, spec claims)

**Files:** modify `scripts/doc-tools.sh`; test `scripts/test-doc-tools.sh` (`setup` plus a fixture
`docs/ledger/config.json` and the ledger stubs the existing `test-ledger.sh` fixtures use; read them for the
minimal config).

**Interfaces:**
- Consumes: Task 1 and Task 2's JSON.
- Produces: per candidate `blocked: null | "<reason>"`, and `summary.blocked`. A section `Blocked (N)` is printed
  after the other two. The reasons, exact text:
  - `destination exists` (on disk or as an index key)
  - `not tracked by git`
  - `destination not in items.archive_globs`
  - `path named in <map file>` (the legacy or finalized map)
  - `spec claims not retired (<sidecar>)`
  - `tracker of unretired claim <id>`
  - `claims gate open (<dir>)`
- **Ledger host** = `docs/ledger/config.json` exists.
  - Run `DOC_TOOLS_LEDGER_OFFLINE=1 "$BASH" "$0" ledger ls --json`.
  - An indexed doc equal to an item's `path` is a status candidate exactly when `derived` starts with
    `superseded`, `won't fix`, `closed` or `shipped`, and `archived` is not true. Otherwise it is not a
    candidate, whatever its text.
  - If `ledger ls` exits non-zero, print `ledger items: unavailable (<first stderr line>)`: no item and no
    `issue`-typed doc is a status candidate.
  - Match `archive_globs` with the ledger's own glob semantics: `scripts/ledger/glob.sh` (read it, and source or
    call its matcher rather than re-implementing).
- **Spec claims host** = `docs/spec-claims/` exists. Read `docs/spec-claims/*.json` (not `config.json`, not
  subdirectories) with jq. Check the sidecar and claim field names against `references/spec-claims.md` before
  writing the jq.

- [ ] **Step 1: Write the failing tests.**
  - `test_archive_blocked_destination_exists`
  - `test_archive_blocked_untracked_file`
  - `test_archive_ledger_derived_decides`: a `Fixed` item with `owed: deploy` (so `derived` is
    `merged · owed: deploy`) is not a candidate. A closed item is. An `archived` item is not.
  - `test_archive_ledger_unavailable_no_issue_candidates`: a config that `ledger ls` rejects means no `issue` doc
    is listed, and the line `ledger items: unavailable` is printed.
  - `test_archive_ledger_archive_globs_block`: a config with `items.archive_globs: ["docs/old/*.md"]` blocks with
    `destination not in items.archive_globs`.
  - `test_archive_ledger_map_blocks`
  - `test_archive_claims_doc_sidecar_blocks_until_retired`
  - `test_archive_claims_tracker_blocks`
  - `test_archive_claims_open_gate_blocks_plan`: `gates/<stem>/chunk-1.json` and no `final.json` blocks; with
    `final.json` it does not.
- [ ] **Step 2: Run.** Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** this suite and `bash scripts/check-ci.sh ledger`. Expected: PASS.
- [ ] **Step 5: Commit** `feat(doc-tools): archive blocks moves that would break the ledger or spec claims`.

### Task 4: Mentions

**Files:** modify `scripts/doc-tools.sh`; test `scripts/test-doc-tools.sh`.

**Interfaces:**
- Produces: per candidate `mentions: [<file>, …]`, sorted and unique. A section `Mentioned elsewhere (fix these
  links after moving):` lists `<doc>: <file>, <file>`.
- **Patterns** per candidate: the repository path and the path below `docs/`. Search with one
  `git grep -F -o -z` over tracked files.
- **Excluded:** `docs/archive/*`, `docs/.doc-index.json` and the doc itself. A match of the shorter pattern inside
  the longer one counts once, for its candidate.

- [ ] **Step 1: Write the failing tests.**
  - `test_archive_mentions_paths`: a guide linking `../plans/a.md`, a JSON sidecar naming `docs/plans/a.md`, and a
    workflow naming it are all listed.
  - `test_archive_mentions_not_bare_filename`: a doc that mentions only `a.md` is not listed.
  - `test_archive_mentions_exclusions`
- [ ] **Step 2: Run.** Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run.** Expected: PASS.
- [ ] **Step 5: Commit** `feat(doc-tools): archive reports the files that mention each candidate`.

### Task 5: Apply

**Files:** modify `scripts/doc-tools.sh`; test `scripts/test-doc-tools.sh`.

**Interfaces:**
- Consumes: Tasks 1–4.
- Produces: `--apply [<doc>…]`, following the spec's *Apply* steps 1–5.
  - **Success:** prints `Archived N doc(s)`, one `<old> → <new>` line each, then the mentions section. Exit 0.
  - **CI refusal** (before anything is read): `archive: --apply refuses to run in CI (GITHUB_ACTIONS or CI is
    set); CI never moves files` on stderr, exit 1.
  - **A named doc that is not a candidate:** `archive: '<doc>' is not an archive candidate` on stderr; nothing
    moves, exit 1.
  - **Blocked docs:** a named blocked doc fails the batch. A plain `--apply` skips blocked docs and lists them
    under `Skipped (blocked):`.
  - **The child processes** are `"$BASH" "$0" move-entry --stdin` and `"$BASH" "$0" deprecate-entry <new>…`. Use
    the same `$0` resolution the existing self-calls in doc-tools.sh use; grep for `"$BASH" "$0"` first.
  - **Rollback** follows the spec's step 2. The remaining-lines message is `archive: could not undo every move;
    run these to restore:` followed by one `git mv -- <new> <old>` line each.

- [ ] **Step 1: Write the failing tests.**
  - `test_archive_apply_moves_status_only`: a plain `--apply` moves the status candidate (file at the dest, index
    key moved, entry `status: deprecated`, `git status` shows a rename) and leaves the quiet plan where it is.
  - `test_archive_apply_named_quiet`: `--apply <quiet plan>` moves it.
  - `test_archive_apply_named_non_candidate_refuses`: naming a living guide together with a candidate moves
    nothing; exit 1; the index bytes are unchanged.
  - `test_archive_apply_refuses_in_ci`: with `GITHUB_ACTIONS=true`, and separately with `CI=1`, the exit is 1 and
    nothing is moved. A list run with `CI=1` exits 0.
  - `test_archive_apply_keeps_superseded_by`
  - `test_archive_apply_rollback_on_move_entry_failure`: force the failure with a fixture that makes the index
    read-only or a symbolic link (move-entry refuses a symlinked index). The files are back, the index bytes are
    unchanged, a `docs/archive/plans/` directory the run created is gone, and one that existed before stays.
  - `test_archive_apply_rollback_on_term`: put a fake `git` first on `PATH` that delegates to the real git and
    `kill -TERM $PPID` on the second `mv`. The first move is undone.
  - `test_archive_apply_unrecoverable_prints_lines`: the fake git also fails the reverse `mv`. Stderr holds the
    `git mv -- <new> <old>` line; exit 1.
  - `test_archive_apply_path_with_space`: `docs/issues/a b.md` (Resolved) moves and re-keys.
  - `test_archive_apply_uncommitted_status_edit`: a doc set to `status: Resolved` in the worktree only moves.
- [ ] **Step 2: Run.** Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** the whole `test-doc-tools.sh` under both bashes:
  `bash scripts/check-ci.sh --bash /bin/bash doc-tools` and `bash scripts/check-ci.sh doc-tools`. Expected: PASS,
  including the static gates. The check names come from `bash scripts/check-ci.sh --help`.
- [ ] **Step 5:** run `bash scripts/hooks/install.sh install --ci`, then commit with what it writes:
  `feat(doc-tools): archive --apply moves candidates through move-entry and deprecate-entry`.

### Task 6: doc-search `terminal_statuses_by_type`

**Files:**
- Modify: `search/src/doc_search/config.py` (the defaults at line 53; the config dataclass around line 172; the
  parse around line 391), `search/src/doc_search/corpus.py` (`is_terminal`, line 200), `references/search.md`
  (one new row after the `search.terminal_statuses` row at line 106, and the *Terminal docs* paragraph at line
  130 only).
- Test: `search/tests/test_config.py`, `search/tests/test_corpus.py`.

**Interfaces:**
- **Produces:** `SearchConfig.terminal_statuses_by_type: Mapping[str, tuple[str, ...]]` (the field name follows
  the dataclass that holds `terminal_statuses`).
  - **Default:** exactly the spec's per-type single-word lists.
  - **A project's map:** merged over the default per type, so a type it gives replaces that type's list.
  - **Validation:** a value that is not an object of string lists raises the same config error kind
    `_str_list` raises.
- **`is_terminal(meta, cfg)`:** `status in terminal_statuses ∪ by_type.get(meta.doc_type, ())`, or the path is
  under the archive.

- [ ] **Step 1: Write the failing tests.**
  - `test_terminal_statuses_by_type_default`
  - `test_terminal_statuses_by_type_override_replaces_type`
  - `test_terminal_statuses_by_type_invalid`
  - `test_is_terminal_issue_resolved`: issue `Resolved` is terminal.
  - `test_is_terminal_spec_completed_not_hidden`: spec `Completed` and guide `Done` are not terminal.
  - `test_resolved_issue_hidden_by_default_shown_with_include_terminal`: through the searcher, as the existing
    `include_terminal` tests do.
- [ ] **Step 2: Run** `uv run --project search --frozen --all-extras pytest -q search/tests/test_config.py
  search/tests/test_corpus.py`. Expected: FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `bash scripts/check-ci.sh search`. Expected: PASS.
- [ ] **Step 5: Commit** `feat(doc-search): terminal statuses per doc type`.

### Task 7: The scheduled report

**Files:**
- Create: `scripts/hooks/ci/doc-superpowers-steps/archive-report.sh`
- Modify: `scripts/hooks/ci/doc-freshness-schedule.yml`
- Test: `scripts/test-doc-pr-release.sh`, `scripts/test-hooks.sh`
- Then the self-installed copies, via `install --ci`.

**Interfaces:**
- **`archive-report.sh`** follows `freshness-check.sh`'s header and env conventions.
  - Env: `DOC_TOOLS` (default `.github/scripts/doc-tools.sh`), `BASE_REF`, `RUNNER_TEMP`, `GITHUB_OUTPUT`,
    `GITHUB_STEP_SUMMARY`.
  - It runs `"$DOC_TOOLS" archive --json --base "$BASE_REF"` and writes the result to
    `$RUNNER_TEMP/archive.json`.
  - Outputs: `status=ok|error`, `count` (status + quiet), `report` (the path).
  - It appends to `$GITHUB_STEP_SUMMARY`: a `### Archive candidates` heading, then up to 200 rows
    `- \`<doc>\` — <reason>: <detail>`, then the line `Run locally: doc-tools.sh archive` and, when count > 0,
    `doc-tools.sh archive --apply <docs>`. With `status=error` the summary reads `could not list archive
    candidates`.
  - It always exits 0.
- **Template:**
  - A step `List archive candidates` (`id: archive`, `env: BASE_REF: origin/__BASE_BRANCH__`) after the claims
    step. Its `run:` must be a single line naming the script path, so the installer's path scan vendors it.
  - The create step passes `ARCHIVE_STATUS` and `ARCHIVE_REPORT`, and the issue body appends `### Archive
    candidates` when `ARCHIVE_STATUS` is `ok` and the count is > 0, or the error line when it is `error`.
  - Neither `if:` condition changes, and the close step does not change (D8).

- [ ] **Step 1: Write the failing tests.**
  - In `test-doc-pr-release.sh`, test `archive-report.sh` against a stub `DOC_TOOLS` in three cases:
    - ok with candidates: outputs, summary rows, exit 0;
    - ok with none: `count=0`, summary says none;
    - the stub exits 1: `status=error`, exit 0.
  - Also in `test-doc-pr-release.sh`, test the template:
    - the step's position after `claims` and its `BASE_REF`;
    - the create and close `if:` conditions unchanged (compare with `git show HEAD:<template>` taken before the
      edit, or with a pinned string);
    - `permissions` unchanged.
  - In `test-hooks.sh`, `install --ci` with `doc-freshness-schedule` vendors `archive-report.sh`.
- [ ] **Step 2: Run** `bash scripts/check-ci.sh pr-release` and `bash scripts/check-ci.sh hooks` (names from
  `--help`). Expected: FAIL.
- [ ] **Step 3: Implement.** Then run `bash scripts/hooks/install.sh install --ci`.
- [ ] **Step 4: Run** both suites, `bash scripts/check-ci.sh self-install` and `bash scripts/check-ci.sh zizmor`.
  Expected: PASS.
- [ ] **Step 5: Commit** `feat(ci): the scheduled freshness report lists archive candidates`, including the
  installer output.

### Task 8: Skill flow, references, help, README, CLAUDE.md

**Files:**
- Modify: `skills/doc-superpowers/SKILL.md`
  - Quick Reference and Usage: the `archive` action.
  - Action Routing: a row.
  - A new `### \`archive\`` section after `sync`.
  - The `sync` and `update` steps.
  - The *Doc archived* row at line 192, the recipe at line 206, and line 487: they point at the verb.
- Modify: `references/doc-spec.md`: beside the archive recipe, the verb, the phrase table (by reference to the
  spec's table, copied), the quiet rule, the config and the exit codes. Also the *Command line* paragraph's verb
  list, if it enumerates verbs.
- Modify: `references/hooks.md` (the schedule template's new step and step summary), `scripts/help/ci.txt`,
  `scripts/help/overview.txt` (still ≤ 24 lines and ≤ 80 columns: reword one line to name `archive`), `README.md`,
  `AGENTS.md` (if it lists actions).
- Modify: `CLAUDE.md`: the Commands line for `/doc-superpowers archive` and `doc-tools.sh archive`, the Key
  Files row for `doc-tools.sh` (the subcommand count and the list), the directory map (`archive-report.sh` in
  the steps list), and the Testing counts.
- Test: `scripts/test-spec-status-model.sh`: add a pin that SKILL.md's `archive` section names `archive --apply
  <doc>` and never instructs a plain `--apply`, and that it says the flow only lists in CI.

**The skill section** says what the spec's *Skill flow* says, steps 1–5 and the CI paragraph, in SKILL.md's
voice.

- [ ] **Step 1: Write the failing pin.** `test_skill_archive_flow_names_docs` in `test-spec-status-model.sh`.
- [ ] **Step 2: Run** `bash scripts/check-ci.sh spec-status-model`. Expected: FAIL.
- [ ] **Step 3: Write** the docs.
- [ ] **Step 4: Run** `bash scripts/check-ci.sh --fast`, then update the CLAUDE.md test counts from the summary
  lines of a full run of the suites you changed. The counts are read from `check-ci.sh` output, never computed by
  hand.
- [ ] **Step 5:** `bash scripts/doc-tools.sh check-freshness`. Re-baseline every doc you edited and actually read
  against its code with `update-index`. Run `bash scripts/leak-scan.sh`. Commit `docs: the archive verb in the
  skill, references, help and README`.

### Task 9: Whole-branch verification (no code)

- [ ] Run the full `bash scripts/check-ci.sh` under the heavy-run lock, in the background (the lock path is in
  the session's notes, never in a file).
- [ ] Run `bash scripts/doc-tools.sh check-freshness`: clean.
- [ ] Run the `/bin/bash` leg with gnubin removed from PATH.
- [ ] Run `doc-tools.sh archive` on this repository itself and paste its output into the PR body as a
  demonstration. Plans and issues here are real candidates; move none of them in this PR.
