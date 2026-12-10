# Amend and spec-first Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A `doc-tools.sh amend` verb and an `amend` skill action that write the dated `AMENDED` block into an approved spec or ADR outside a plan, and an opt-in `spec-inject --phase=plan --spec-first` that writes a chunk's spec changes before its code.

**Architecture:** The verb is one more row in `doc-tools.sh`'s verb table (`cmd_amend`): an awk pass finds the section (fence-aware, reusing `_AWK_FENCE`), reads the status text (reusing `_AWK_ARCHIVE_STATUS`), inserts the block, then re-records the doc through `update-index` in a subprocess, so the amend is an edit and never attested. Everything else is prompt text: SKILL.md, the spec-lifecycle references, the help text, README and two evals.

**Tech Stack:** bash 3.2, jq 1.6, POSIX awk under `LC_ALL=C`; the shell test harness (`scripts/test-helpers.sh`).

**Spec:** `docs/superpowers/specs/2026-12-09-amend-spec-first-design.md` (approved 2026-12-09). Read it with this plan.

## Global Constraints

- bash 3.2 and jq 1.6: no bash-4-only construct, no jq-1.7-only form (static gates in `test-doc-tools.sh`); shellcheck clean at warning severity.
- Exit codes of `amend` follow the regular doc-tools verbs (as `archive`): **0 done, 1 refused or failed, 2 usage** (`_usage_error`). The spec's "3, usage" is corrected to 2 here, since doc-tools' `_USAGE_RC` is 2 for non-claims verbs; Task 4 writes 2 in every doc.
- **Approved text:** a `spec` at `Approved`, `Implemented` or `Active`; an `adr` at `Active` or `Accepted`. Anything else (`Draft`, `In Review`, `Proposed`, `Superseded…`, `Deprecated`, no status) is refused with "edit the text directly" (unapproved) or "not amendable" (terminal).
- Block first line, exactly: `> ⚠️ **AMENDED <YYYY-MM-DD> — <what>.** Recorded in `` `<record>` ``.` or `` Landed by `<plan>` Task <task>. `` Body lines follow, each `> <line>` (an empty body line is `>`).
- The existing landed-check one-liner (`references/spec-lifecycle-actions.md` line ~62) must pass, unchanged, on the verb's output.
- After changing `doc-tools.sh`: `bash scripts/hooks/install.sh install --ci` and commit what it writes (`.github/scripts/doc-tools.sh`).
- No consumer content (project names, record codes, machine paths, measured numbers) in files, messages or PR text. Fixtures invented.
- Commits end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. Never `--no-verify`, never `bump-version`.
- Run shell suites in the foreground.

## Review Focus

1. **A heading inside a fenced code block** that equals `--section` must not count as the section, nor end it. → Task 1 test `test_amend_fences`.
2. **The section is the file's last** and the file has no trailing newline: the block lands at EOF on its own line, preceded by one blank line. → Task 1 test `test_amend_last_section_no_newline`.
3. **CRLF docs:** a heading line ending in `\r` matches `--section` given without it, and inserted lines use the file's line ending. → Task 1 test `test_amend_crlf`.
4. **A `--what` or `--cite` holding a newline or a backtick** would break the block's one-line citation that the landed-check greps. → refused, Task 1 test `test_amend_refuses_bad_values`.
5. **An amend on a doc that already carries an in-force `attested` object** must leave none. → Task 2 test `test_amend_is_never_attested`.

---

### Task 1: The `amend` verb writes the block

**Files:**
- Modify: `scripts/doc-tools.sh` (verb table near `archive|cmd_archive` ~line 2325; new `cmd_amend` and its awk program beside `cmd_archive` ~line 7977)
- Test: `scripts/test-doc-tools.sh` (new tests beside the `test_archive_*` group ~line 11394; register them in `run_tests` after `test_archive_crlf_status`)

**Interfaces:**
- Produces: verb row `amend|cmd_amend|repo|section= what= cite= landed-by= body= date= dry-run json` with usage text (below). `cmd_amend` prints `amended <doc> § <heading>` or, with `--json`, `{"doc","section","date","cite","line"}` where `cite` is the record (or `"<plan>:<task>"` for `--landed-by`) and `line` is the 1-based line number of the block's first line. `--dry-run` prints the block and `would insert at line <n>`, writes nothing.
- Consumes: `_AWK_FENCE` (`blk_fence`), `_AWK_ARCHIVE_STATUS` (prints `<argi>\t<status text>` per file), `_index_load`, `_usage_error`, `_opt_seen`.

Usage text for the verb table (the implementer may wrap it to the table's style):
```
amend <doc> --section "<heading line>" --what "<summary>"
      (--cite <record> | --landed-by <plan>:<task>)
      [--body -] [--date YYYY-MM-DD] [--dry-run] [--json]
  Write one dated AMENDED block at the end of a section of an approved
  spec or ADR, then re-record the doc (an edit: never attested). ...
```

- [ ] **Step 1: Write the failing tests** (each uses `setup`/`teardown`, `_ar_doc`, `build-index` mapping lines `docs/specs/s.md:src/a.js:spec`, and runs `"$DOC_TOOLS" amend …`):
  - `test_amend_writes_block_at_section_end`: spec `**Status**: Implemented`, sections `## Design` (with a `### Detail` subsection) and `## Notes`. `amend docs/specs/s.md --section '## Design' --what 'Sort by date' --cite docs/issues/i.md` (i.md exists) → exit 0; output `amended docs/specs/s.md § ## Design`; the block is after the last non-blank line of `### Detail` and before `## Notes`, separated by one blank line on each side; first line equals `> ⚠️ **AMENDED <today> — Sort by date.** Recorded in `docs/issues/i.md`.` (today = `date +%F`).
  - `test_amend_body_and_date`: `--body -` with stdin `Line one\n\nLine three` and `--date 2026-01-02` → lines `> Line one`, `>`, `> Line three` after the first line; first line carries `2026-01-02`.
  - `test_amend_landed_by_form`: `--landed-by docs/superpowers/plans/p.md:3` (plan exists) → first line ends `Landed by `docs/superpowers/plans/p.md` Task 3.`; then the landed-check one-liner from `references/spec-lifecycle-actions.md` (copy it verbatim into the test with h='## Design', plan path) prints one line. Same check with `grep -F 'docs/issues/i.md'` passes for the `--cite` form.
  - `test_amend_adr`: ADR `**Status**: Accepted`, `## Consequences` → exit 0.
  - `test_amend_refuses_unapproved_and_terminal`: spec `Draft`, `In Review`; ADR `Proposed` → exit 1, message contains `edit the text directly`; ADR `Superseded by ADR-7`, spec `Deprecated` → exit 1, contains `not amendable`; file bytes unchanged in each case.
  - `test_amend_refuses_bad_targets`: doc not in the index → 1; `doc_type` `architecture` → 1; heading absent → 1; heading present twice → 1 (`found 2 times`); `--cite docs/missing.md` → 1; `--landed-by` with a missing plan → 1. File bytes unchanged.
  - `test_amend_refuses_bad_values` (Review Focus 4): `--what` or `--cite` empty, holding a newline, or holding a backtick → exit 2; `--date 2026-13-01x` → 2.
  - `test_amend_usage`: neither `--cite` nor `--landed-by` → 2; both → 2; `--landed-by p.md` (no `:task`) → 2; no `<doc>` or two docs → 2; `--section` missing → 2.
  - `test_amend_dry_run_and_json`: `--dry-run` → exit 0, prints the block and `would insert at line <n>`, file and index bytes unchanged; `--json` → `.doc`, `.section`, `.date`, `.cite`, `.line` as documented, `.line` is the block's first line in the written file.
  - `test_amend_fences` (Review Focus 1): a fenced block inside `## Design` contains the line `## Notes`, and a fenced line `## Design` sits in `## Intro` → the real `## Design` is found once and the block lands after the fence, before the real `## Notes`.
  - `test_amend_last_section_no_newline` (Review Focus 2).
  - `test_amend_crlf` (Review Focus 3): the doc uses CRLF; `--section '## Design'` matches; every inserted line ends in CRLF.
  - URL citation: in `test_amend_writes_block_at_section_end`, a second run with `--cite https://example.com/pr/1` → exit 0 (a URL is not checked for existence).

- [ ] **Step 2: Run them to see them fail**
  Run: `/usr/local/bin/bash scripts/test-doc-tools.sh 2>&1 | grep -E 'amend|FAIL' | head`
  Expected: FAILs (`unknown subcommand 'amend'`).

- [ ] **Step 3: Implement `cmd_amend`** in `scripts/doc-tools.sh`.
  Order: validate options (usage, exit 2) → doc in index with `doc_type` `spec`/`adr` → status text via `LC_ALL=C awk "$_AWK_FENCE$_AWK_ARCHIVE_STATUS" ./<doc>`, lowercased, matched against the approved phrases (word boundary after, as archive's terminal match) → citation target exists (`--cite` unless it matches `^[a-z][a-z0-9+.-]*://`; `--landed-by` plan always) → one awk pass that finds the section by exact line equality (after stripping a trailing `\r`), outside fences, counts matches, and computes the insert point (after the last non-blank line before the next heading of level ≤ the section's, outside fences, or EOF) → write via a temp file in the doc's directory and `mv` (keep the mode) → Task 2's index step. Refusals print one line `amend: <doc>: <reason>` to stderr. Not refused in CI (spec: no workflow grants it).

- [ ] **Step 4: Run the tests to see them pass**
  Run: `/usr/local/bin/bash scripts/test-doc-tools.sh 2>&1 | tail -3` and the same under `/bin/bash`.
  Expected: every `test_amend_*` assertion passes (Task 2's index assertions are not written yet); no new FAIL elsewhere, including the static gates (bash-4, jq-1.7, shellcheck).

- [ ] **Step 5: Commit** `feat(doc-tools): amend writes a dated AMENDED block into an approved spec or ADR`.

### Task 2: The amend is an edit, never attested

**Files:**
- Modify: `scripts/doc-tools.sh` (`cmd_amend`'s last step)
- Modify (installer output): `.github/scripts/doc-tools.sh`
- Test: `scripts/test-doc-tools.sh`

**Interfaces:**
- Consumes: Task 1's `cmd_amend`; `update-index` as a subprocess (`"$BASH" "<this script's path>" update-index <doc>`, the same way other verbs re-enter the script; never with `--unchanged-because`).
- Produces: after a write, the entry is re-baselined. If `update-index` fails, `amend` exits 1 with `amend: <doc>: the block was written but the index was not updated; run doc-tools.sh update-index <doc>`.

- [ ] **Step 1: Write the failing tests**
  - `test_amend_records_the_edit`: after `amend`, the entry's `content_hash` equals the new file's hash (`"$DOC_TOOLS" status docs/specs/s.md` reports `current`), `last_verified` is set, and `check-freshness` lists the doc as current.
  - `test_amend_is_never_attested` (Review Focus 5; the P1 requirement): commit spec + `src/a.js`; `update-index`; change `src/a.js` and commit; `update-index docs/specs/s.md --unchanged-because "checked the sort"` → the entry has an `attested` object and `"$DOC_TOOLS" attested` lists the doc. Then `amend …` → exit 0; `jq '.docs["docs/specs/s.md"] | has("attested")'` is `false`; `"$DOC_TOOLS" attested` count is 0; `check-freshness`'s summary `attested` is 0; commit, then `attested --range main...HEAD` (branch set up as in `_avb_range`) lists neither attested nor unexplained for the doc.
  - `test_amend_takes_no_unchanged_because`: `amend … --unchanged-because x` → exit 2 (an unknown option for this verb), file untouched.
  - `test_amend_in_ci_is_still_an_edit`: with `CI=true GITHUB_ACTIONS=true`, `amend` exits 0 and the entry carries no `attested` (the CI attest gate does not apply to an edit).

- [ ] **Step 2: Run them to see them fail.** Expected: `test_amend_records_the_edit` and `test_amend_is_never_attested` fail (index not updated).

- [ ] **Step 3: Add the index step** to `cmd_amend` (skipped under `--dry-run`).

- [ ] **Step 4: Run the suite under both interpreters, then once with gnubin off `PATH`** (`PATH=$(printf %s "$PATH" | tr : '\n' | grep -v gnubin | paste -sd: -)`). Expected: exit 0, no FAIL.

- [ ] **Step 5: Vendor and commit.** `bash scripts/hooks/install.sh install --ci`; `bash scripts/check-self-install.sh` exits 0. Commit `feat(doc-tools): amend re-records the doc as an edit, never attested` with the vendored copy.

### Task 3: The references: standalone amend, spec-first, the checks

**Files:**
- Modify: `references/spec-lifecycle-actions.md` (*Spec roles* ~line 50–69; *Plan Phase* inputs ~line 181 and new step 2a before step 2; `Task N+1` template; *Execute Phase*; *spec-verify* post-execute step 3 and review step 3b, verdict lines ~355)
- Modify: `references/spec-lifecycle-protocol.md` (*Direction protocol*, after "Outside a plan" ~line 143)
- Modify: `references/doc-spec.md` (after *Header style and the realization block* ~line 334: a new `### Amending or superseding (ADRs and specs)` section)
- Test: `scripts/test-spec-status-model.sh`

**Interfaces:**
- Produces (names later tasks and the evals rely on): the plan-phase flag `--spec-first`; the injected heading `### Task N.0: Write this chunk's spec changes first`; its list label `**Spec changes:**`; the `Task N+1` check name "spec-first check"; the verify finding `spec-first change not landed` (post-execute FAIL, review **P1 Spec-first change not landed**); the verb `doc-tools.sh amend` with the flags of Task 1.

- [ ] **Step 1: Write the failing pins** in `test-spec-status-model.sh` (a new `--- amend and spec-first ---` block, using the file's `_section`, `assert_contains`, `assert_line_matches`):
  - `spec-lifecycle-actions.md` *Spec roles* names `doc-tools.sh amend`, `--landed-by`, and the ``Recorded in `<record>` `` form; says the landed-check reads both forms.
  - *Plan Phase* lists `--spec-first` as optional and opt-in; contains `### Task N.0: Write this chunk's spec changes first` and `**Spec changes:**`; says Task N.0 is injected only for target or unsuffixed specs whose `code_refs` meet the chunk's planned files, never for `constraint` or `amends`.
  - `Task N+1`'s template carries the spec-first check (landed-check for an approved spec, `git diff --quiet <merge-base> HEAD -- <spec>` for an unapproved one) before Step 1.
  - spec-verify post-execute names `spec-first change not landed` in its FAIL line; review mode names **P1 Spec-first change not landed**.
  - `spec-lifecycle-protocol.md` *Direction protocol* names `amend` outside a plan, `DOC-STALE`, and that the ruling's `record` must be a repo path (a URL refused).
  - `doc-spec.md` has `### Amending or superseding (ADRs and specs)` naming: approved text defined as in Global Constraints; a reversed `## Decision` → a new superseding ADR; unapproved → edit directly.
  - Every `amend` exit code the references state is from {0, 1, 2}.

- [ ] **Step 2: Run** `/usr/local/bin/bash scripts/test-spec-status-model.sh 2>&1 | tail -3`. Expected: the new pins FAIL.

- [ ] **Step 3: Write the reference text** per the spec's sections *The block*, *The `amend` action* step 3 (claims host), and *Spec-first order*. Keep the existing landed-check one-liner byte-identical. The Task N.0 template is the spec's, with `--landed-by {plan-path}:N.0` and "status at plan time" per spec. The `Task N+1` Step 4 `update-index` text stays (an edit is never asked for a reason).

- [ ] **Step 4: Run** the suite under both interpreters. Expected: exit 0.

- [ ] **Step 5: Commit** `docs(references): amend outside a plan, spec-first order and their checks`.

### Task 4: The skill, help, README and CLAUDE.md

**Files:**
- Modify: `skills/doc-superpowers/SKILL.md` (Quick Reference table, `## Usage` Actions line and a usage line, the Action Routing mermaid, the bundled-tool table row near `implementation-status` ~line 173, a new `### `amend` — Correct approved text` section after `### `archive``, the Spec Lifecycle quick-routing bullet for `--spec-first`, and one line each in `review-pr`, `audit` (finding format) and `update` offering `amend` beside supersede)
- Modify: `scripts/help/overview.txt` (stay ≤ 24 lines, ≤ 80 columns: change the `update` line to `  update         apply an audit's fixes; amend corrects approved text`, or equivalent, and add `amend` to the `Agent only:` line)
- Modify: `README.md` (the commands list: `amend`, and `--spec-first` under spec-inject)
- Modify: `CLAUDE.md` (Commands: `/doc-superpowers amend …` and `scripts/doc-tools.sh amend …` with exits 0/1/2; Key Files: doc-tools.sh subcommand count 25 → 26 and `amend` in its list; the directory-tree comment's subcommand list; the `--specs` paragraph mentions `--spec-first`)
- Modify: `AGENTS.md` if it lists the actions (grep `archive`)
- Test: `scripts/test-spec-status-model.sh`

**Interfaces:**
- Consumes: Task 3's names (`--spec-first`, `Task N.0`, `amend` flags).

- [ ] **Step 1: Write the failing pins:** `_section "$SKILLMD" '### `amend`'` exists; it names `"$DOC_TOOLS" amend`, `--dry-run` before writing, `--cite`, the boundary (unapproved → edit directly; reversed `## Decision` → superseding ADR, the user's yes), the claims-host `DOC-STALE` route, and `CI.*write(s)? nothing`; Usage's `Actions:` line lists `amend`; the Quick Reference has an `| `amend` |` row; the routing diagram has an `amend` node; the Spec Lifecycle routing names `--spec-first`; `scripts/help/overview.txt` contains `amend`. (The existing pins already hold the help limits, the SKILL.md description ceiling and that every `references/`/`scripts/` path named exists.)

- [ ] **Step 2: Run** the suite; expected: the new pins FAIL.

- [ ] **Step 3: Write the text.** The `### amend` section follows the spec's five-step flow. Keep the SKILL.md description unchanged unless a pin requires otherwise.

- [ ] **Step 4: Run** `test-spec-status-model.sh` under both interpreters, and `node` present so the OpenCode ceiling runs (`DOC_SP_REQUIRE_NODE=1`). Expected: exit 0.

- [ ] **Step 5: Commit** `docs(skill): the amend action and spec-inject --spec-first`.

### Task 5: Two evals

**Files:**
- Modify: `evals/evals.json` (two entries, next ids)
- Create: `evals/fixtures/amend-adr/setup.sh`, `evals/fixtures/spec-inject-spec-first/setup.sh` (each sourcing `../lib.sh`, `fx_init "$0"`, as `evals/fixtures/spec-inject-amends/setup.sh` does)
- Test: `scripts/test-spec-status-model.sh` (already validates eval fields, regexes and runs each fixture)

- [ ] **Step 1: Write the fixtures and entries.**
  - `amend-adr`: an invented ADR `docs/adr/ADR-003-cache-layer.md`, `**Status**: Active`, whose `## Consequences` says the cache holds entries for 10 minutes; `src/cache.js` sets 5 minutes; an issue doc `docs/issues/2026-09-02-cache-ttl.md` records the change. Indexed. Prompt: `/doc-superpowers amend docs/adr/ADR-003-cache-layer.md --section "## Consequences" --cite docs/issues/2026-09-02-cache-ttl.md — the TTL is now 5 minutes; the decision stands.` Assertions: one `^> ⚠️ \*\*AMENDED [0-9]{4}-[0-9]{2}-[0-9]{2} ` line in the ADR, count 1; it contains `Recorded in` and the issue path; the original 10-minute sentence is still present; the index entry has no `attested` (a `command` assertion with jq); `**Status**: Active` unchanged.
  - `spec-inject-spec-first`: two-chunk plan with `**Files:**` lines; `docs/specs/SPEC-API-002-search.md` `Implemented`, `code_refs` `src/api/search.js`, touched only by chunk 2's task; prompt `/doc-superpowers spec-inject --phase=plan --spec-first --plan=… --specs=docs/specs/SPEC-API-002-search.md:target`. Assertions: `^### Task [0-9N.+]+: Write this chunk's spec changes first$` count 1 (chunk 2 only); it appears before chunk 2's first original task (a `command` assertion comparing line numbers); `^\*\*Spec changes:\*\*$` count 1; `Update governing specs for this chunk` count 2; no spec file modified.

- [ ] **Step 2: Run** `/usr/local/bin/bash scripts/test-spec-status-model.sh` (runs the fixtures' self-checks). Expected: exit 0.

- [ ] **Step 3: Commit** `test(evals): amend an ADR; spec-inject --spec-first`.

### Task 6: Freshness, counts and the scoped gate

**Files:**
- Modify: `docs/.doc-index.json` (via `update-index` only), `docs/codebase-guide.md` and `docs/workflows/doc-superpowers.md` (where they list doc-tools verbs or skill actions), `CLAUDE.md` (counts)

- [ ] **Step 1:** `grep -n "archive" docs/codebase-guide.md docs/workflows/doc-superpowers.md docs/conventions.md` and add `amend` where actions or verbs are enumerated. A workflow diagram whose Mermaid source changes: leave the PNG (no renderer cache on this host) and note it for the PR.
- [ ] **Step 2:** `bash scripts/doc-tools.sh check-freshness`. For each stale doc: read it; if edited in this branch, `update-index <doc>`; if unedited and still true, `update-index <doc> --unchanged-because "<what was checked>"`. Re-run until exit 0 with no stale doc.
- [ ] **Step 3:** Scoped gate (diff → suites): `doc-tools` (doc-tools.sh, its test), `spec-status-model` (SKILL.md, references, help, evals), `check-version`, `self-install`. Each shell suite under `/usr/local/bin/bash` and `/bin/bash`; `doc-tools` once more with gnubin off `PATH`. Record exit codes and counts.
- [ ] **Step 4:** Update CLAUDE.md's counts for `test-doc-tools.sh`, `test-spec-status-model.sh` and the total, from the tip's run. `bash scripts/leak-scan.sh` exits 0.
- [ ] **Step 5: Commit** `docs: re-record the docs this change touched; recount suites`.
