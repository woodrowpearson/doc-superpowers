# Attested stamp (P1) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A no-edit `update-index` of a doc whose code moved needs a recorded reason, stored as an
`attested` object on the index entry and shown everywhere freshness is reported.

**Architecture:** One jq validity `def` (`attested_in_force`) in `doc-tools.sh` is shared by every
reader; the merge driver carries a byte-identical copy. `update-index` decides per doc under the index
lock (record/deprecated, edited, nothing moved, moved) and writes, keeps, refreshes or drops the
object. A new read-only `attested` verb lists attestations and unexplained stamps over a range; the PR
freshness step, its comment, `review-pr` and the AI templates surface them.

**Tech Stack:** bash 3.2, jq 1.6, git; GitHub Actions YAML + actions/github-script; the repository's
shell test harness (`scripts/test-helpers.sh`).

**Spec:** `docs/superpowers/specs/2026-12-08-attested-stamp-design.md` (read it whole before any task;
the plan does not repeat it).

## Global Constraints

- bash 3.2 and jq 1.6 in every shipped script; the static gates in `test-doc-tools.sh` (no bash-4-only
  construct, no jq-1.7-only form, shellcheck at warning severity) must stay green.
- `schema_version` stays 3. No version bump, no RELEASE-NOTES.md edit, no `bump-version`.
- `attested` shape: `{"reason", "at", "content_hash", "refs": {"<path>": {"from", "to"}}}`; absent when
  not attested.
- Validity rules 1–4 exactly as the spec's *The index entry* (rule 4: `at >= last_verified`, string
  comparison).
- Flags: `--unchanged-because "<reason>"`, `--bulk-attest`; batch limit 5 (more than 5 attested docs
  in a run needs `--bulk-attest`); reason ≤ 500 chars after normalization.
- CI gate: `GITHUB_ACTIONS=true` or `CI=true` skips an attested stamp unless
  `DOC_SUPERPOWERS_ALLOW_ATTEST=1`.
- No consumer content anywhere (names, codes, paths, numbers): fixtures are invented. No home or
  `/Volumes/` path in a tracked file (`scripts/leak-scan.sh`).
- After changing `doc-tools.sh`, a step script or a template: `bash scripts/hooks/install.sh install --ci`
  and commit what it writes.
- Commits end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
- Focused suites: `bash scripts/check-ci.sh <name>` (`doc-tools`, `hooks`, `spec-status-model`,
  `doc-pr-release`, `merge-driver`, `spec-claims`, `ledger`), each under the default bash; the
  full run is the last task's.

## Review Focus

1. **Existing callers that stamp after a code change without editing the doc** (fixtures across all
   seven suites, `init`'s step 12, `index-resolve`): they now exit 1. Every suite must be re-run after
   Task 2 and each such fixture given `--unchanged-because` only where the test is about something else;
   a test that asserted the old silent stamp becomes a test of the new skip.
2. **A ref whose path holds spaces, `,`, or a newline** in `attested.refs` keys and in the skip report:
   pinned by a test in Task 2 (space and comma) — a newline ref stays the existing ".." convention.
3. **Uncommitted code change** (working tree differs from HEAD): `update-index` must detect it as moved
   (the working-tree capture), not HEAD. Pinned in Task 2.
4. **A reason with backticks, `|`, `<script>`, `@user`, `#12`** rendered in the PR comment: one list
   item, inert. Pinned in Task 6.
5. **Two concurrent `update-index` runs on different docs, one attesting**: both land (the lock
   serializes). Pinned in Task 2 with two background runs.

---

### Task 1: Validity def and the readers (`check-freshness`, `status`)

**Files:**
- Modify: `scripts/doc-tools.sh` (`_JQ_FRESH_EXTRACT` ~1191, `_JQ_FRESH_RESULTS` ~1238,
  `_freshness_scan` ~1306 pass 1/2, `cmd_check_freshness` summary ~4790)
- Test: `scripts/test-doc-tools.sh`

**Interfaces:**
- Produces: shell variable `_JQ_ATTESTED` holding
  `def attested_in_force($e): <bool>;` (rules 1–4 over one entry object) and
  `def attested_view($e): {reason, at, refs: [{ref, from, to}]} ;` (refs sorted by `ref`). Every later
  task's jq uses these by prefixing `"$_JQ_ATTESTED"` to its program.
- Produces: `check-freshness` / `status` result field `attested` (the view) on current, non-record docs
  whose entry has one in force; `summary.attested` (int).

- [ ] **Step 1: Write failing tests** `test_check_freshness_attested_in_force`,
  `test_check_freshness_attested_inert_cases`, `test_status_attested`. Fixture: `setup`; build-index;
  change `src/index.js`, commit; write the entry by hand with jq: `code_oids` = current ids (via
  `git rev-parse HEAD:src/`), `last_verified` = `"2026-12-08T10:00:00Z"`, `attested` =
  `{reason:"r",at:"2026-12-08T10:00:00Z",content_hash:<entry hash>,refs:{"src/":{from:"x",to:<id>}}}`.
  Assert `.docs[k].status == "current"`, `.docs[k].attested.reason == "r"`, `.summary.attested == 1`,
  `.summary.current` unchanged. Inert cases (each asserts `has("attested") == false` and
  `summary.attested == 0`): content_hash differs (rule 2); `to` differs (rule 3); every ref key absent
  from `code_oids` (rule 3); `at` = `"2026-12-08T09:00:00Z"` < `last_verified` (rule 4); `reason` `""`
  (rule 1). Plus: `at` later than `last_verified` stays in force (the index-resolve case); a stale doc
  with a valid object does not show it; a record doc does not. Older-writer cases
  (`test_attested_older_writer_paths`, hand-written to stand in for a pre-P1 writer): re-stamp after a
  real edit (hash changed → inert), after newly moved code (ids changed → inert), after another ref
  moved (`last_verified` past `at` → inert, rule 4), re-stamp with nothing moved (`last_verified` past
  `at` → inert); `build-index --force` drops the field.
- [ ] **Step 2: Run** `bash scripts/check-ci.sh doc-tools` → the new tests FAIL.
- [ ] **Step 3: Implement** `_JQ_ATTESTED`; extend `_JQ_FRESH_EXTRACT` to carry one extra field per
  doc (the view as compact JSON when in force, else `""`) and `_JQ_FRESH_RESULTS` / the `_rec_put`
  record (now 9 fields per doc — update the stride and the comment) to emit `attested` for `current`
  non-record docs; add `attested` to the summary.
- [ ] **Step 4: Run** `bash scripts/check-ci.sh doc-tools` → PASS (whole suite).
- [ ] **Step 5: Commit** `feat(doc-tools): attested validity rule; check-freshness and status report it`.

### Task 2: `update-index` decides, writes and refuses

**Files:**
- Modify: `scripts/doc-tools.sh` (`cmd_update_index` ~4801, its registry line `update-index|…` ~2190
  and help text, `_report_keys` use)
- Test: `scripts/test-doc-tools.sh`; fixtures in every other suite that now break (Review Focus 1)

**Interfaces:**
- Consumes: `_JQ_ATTESTED` (Task 1).
- Produces: registry options `unchanged-because=` and `bulk-attest`; exit codes: 1 for skipped docs or
  the batch limit or the CI gate (as for unknown keys), the usage code for reason errors. Report group
  `Attested` (before `Refreshed`). Helper `_attest_reason <raw>` → normalized reason on stdout, or
  `_usage_error update-index …`.

- [ ] **Step 1: Write failing tests** in `test-doc-tools.sh` (fixture: build-index, commit a code
  change, doc untouched — "moved, unedited"):
  - `test_update_index_moved_unedited_needs_reason`: exit 1; stderr names the doc, `src/`, and
    `--unchanged-because`; entry's `last_verified` and `code_oids` unchanged.
  - `test_update_index_attests_with_reason`: `--unchanged-because "  still\ntrue  "` → exit 0; entry
    `.attested.reason == "still true"`, `.at == .last_verified`, `.content_hash == entry content_hash`,
    `.refs["src/"].from` = old id, `.to` = new id; stdout contains `Attested`; `check-freshness` shows
    it.
  - `test_update_index_edit_drops_attested`, `test_update_index_reverify_keeps_and_refreshes_at`
    (nothing moved: object kept, `at` == new `last_verified`), `test_update_index_drops_inert`,
    `test_update_index_reason_ignored_when_not_needed` (edited doc + reason: no object, exit 0),
    `test_update_index_record_and_deprecated_need_no_reason`.
  - `test_update_index_mixed_batch` (one needing a reason without one, one edited: the edited applied,
    exit 1).
  - `test_update_index_batch_limit`: 5 moved docs + reason → exit 0; 6 → exit 1, index byte-identical,
    stderr names `--bulk-attest`; 6 + `--bulk-attest` → exit 0, six objects.
  - `test_update_index_reason_usage_errors`: empty, whitespace-only, 501 chars, `--bulk-attest` alone →
    usage exit code, nothing written.
  - `test_update_index_ci_gate`: `GITHUB_ACTIONS=true` → exit 1, stderr names
    `DOC_SUPERPOWERS_ALLOW_ATTEST`; `CI=true` same; with `DOC_SUPERPOWERS_ALLOW_ATTEST=1` → attested; an
    edited doc under the gate → re-baselined, exit 0.
  - `test_update_index_uncommitted_code_moves` (working-tree change, not committed: needs a reason).
  - `test_update_index_ref_with_space_and_comma` (keys preserved verbatim in `refs`).
  - `test_update_index_legacy_entry` (no `code_oids`; with `code_commit`: moved per its refs at that
    commit; without: every ref moved, `from: null`).
  - `test_update_index_move_entry_rehash_reads_unedited` (the spec's strict case, pinned).
  - `test_update_index_concurrent_attest` (two background runs, both land).
  - `test_update_index_init_paths`: a never-committed doc added with `add-entry` then `update-index` →
    no reason needed; a doc regenerated at a path committed then deleted, refs changed since →
    skipped, exit 1 (the spec's caveat, pinned).
- [ ] **Step 2: Run** `bash scripts/check-ci.sh doc-tools` → new tests FAIL.
- [ ] **Step 3: Implement.** In `cmd_update_index`, after `_entry_facts` and before the patch: one jq
  pass over the locked snapshot and `$raw` that classifies each live doc (`record`, `deprecated`,
  `edited`, `still`, `moved`) and computes the moved refs `{ref: {from, to}}` (stored `code_oids` value
  or `null` vs the new id; legacy entries: ids at `code_commit` via the lookup `upgrade-entries` uses,
  `_oid_lookup` with the commit's tree). Then in shell: enforce reason/gate/limit (limit and usage
  errors before any write); the patch row per doc becomes `merge` (+ `attested` when attesting, or the
  refreshed `at` when kept) or `unset: ["attested"]` + `merge` when dropping. Skipped docs are not in
  the patch.
- [ ] **Step 4: Run** `bash scripts/check-ci.sh doc-tools` → PASS.
- [ ] **Step 5: Run every other suite** (`hooks`, `spec-status-model`, `doc-pr-release`,
  `merge-driver`, `spec-claims`, `ledger`) and fix each fixture that now fails for this reason by
  passing `--unchanged-because "<fixture: why>"` or editing the doc, per Review Focus 1. Record the
  list of fixtures changed in the commit body.
- [ ] **Step 6: Commit** `feat(doc-tools): update-index needs a reason to stamp a moved, unedited doc`.

### Task 3: `move-entry` repoints `attested.refs`

**Files:** Modify `scripts/doc-tools.sh` (`cmd_move_entry` repoint jq ~5171-5400). Test
`scripts/test-doc-tools.sh`.

**Interfaces:** Consumes the object shape only.

- [ ] **Step 1: Failing test** `test_move_entry_repoints_attested_refs`: entry B attested on ref
  `docs/a.md` (a doc cited as a ref); `move-entry docs/a.md docs/b.md` → B's `.attested.refs` has key
  `docs/b.md` with the same `{from,to}`, not `docs/a.md`; the `--stdin` form likewise.
- [ ] **Step 2: Run** → FAIL. **Step 3:** apply the same key substitution `code_oids` gets.
  **Step 4: Run** `doc-tools` → PASS. **Step 5: Commit** `feat(doc-tools): move-entry repoints attested refs`.

### Task 4: The `attested` verb

**Files:** Modify `scripts/doc-tools.sh` (new `cmd_attested`, registry line `attested|cmd_attested|repo|range= tree=`,
help, `--help` list). Test `scripts/test-doc-tools.sh`.

**Interfaces:**
- Consumes: `_JQ_ATTESTED`.
- Produces: `doc-tools.sh attested [--range <base>...<head>] [--tree <tree-ish>]` → JSON
  `{range, count, attested:[{doc,doc_type,reason,at,refs:[{ref,from,to}]}], unexplained_count, unexplained:[{doc,doc_type,last_verified,refs:[{ref,from,to}]}]}`;
  exit 0 on a readable index, 1 with one stderr line on a bad range or a head without the index, usage
  code for `--range` and `--tree` together or a range not `<a>...<b>`.

- [ ] **Step 1: Failing tests** `test_attested_lists_in_force`, `test_attested_tree`,
  `test_attested_range_new_changed_unchanged` (base without, head with → listed; same object both →
  not; reason changed → listed; only `at` changed → not), `test_attested_range_inert_at_head`,
  `test_attested_range_renamed_doc` (listed as new), `test_attested_range_unexplained` (head entry
  hand-stamped: `last_verified` changed, same `content_hash`, `code_oids` changed, no object → in
  `unexplained` with the changed refs; non-cases: edited, attested, nothing moved, record),
  `test_attested_range_errors` (unresolvable base → exit 1; head without index → exit 1).
- [ ] **Step 2: Run** → FAIL. **Step 3: Implement** with `git merge-base`, `git show <c>:docs/.doc-index.json`
  (snapshots shape-validated like `_index_load`), one jq pass. **Step 4: Run** `doc-tools` → PASS.
- [ ] **Step 5: Commit** `feat(doc-tools): attested verb lists attested and unexplained stamps`.

### Task 5: Merge driver carries `attested` in R7

**Files:** Modify `scripts/merge-doc-index.sh` (header comment R7, `VERIFY`/`vrec` ~234-241, the
record branch of `merge_fields` ~300-366, the re-key path ~372-431). Test
`scripts/test-merge-driver.sh`; agreement test in `scripts/test-doc-tools.sh`.

**Interfaces:** Consumes the `attested_in_force` def — copied verbatim into the driver between marker
lines `# BEGIN attested_in_force (copy of doc-tools.sh _JQ_ATTESTED)` / `# END attested_in_force`.

- [ ] **Step 1: Failing tests** in `test-merge-driver.sh`, one per spec case 1–7 (named
  `test_attested_case1_one_side` … `test_attested_case7_rekey`), plus
  `test_attested_merged_result_never_inert` and `test_attested_refs_repointed_both_sides_tied` (two
  branches each repoint a different attested ref, `last_verified` tied → exit 0, both keys
  substituted). In `test-doc-tools.sh`: `test_attested_def_matches_merge_driver` (the text between the
  markers equals `_JQ_ATTESTED`'s `attested_in_force` def).
- [ ] **Step 2: Run** `bash scripts/check-ci.sh merge-driver` → FAIL.
- [ ] **Step 3: Implement**: `attested` the record's fifth field (absent a value); after any record
  pick, drop an `attested` not in force against the merged entry; `attested.refs` keys merged
  three-way in cases 4 and 7 with the `code_oids` key merge.
- [ ] **Step 4: Run** `merge-driver` and `doc-tools` → PASS; `bash scripts/doc-tools.sh audit-merges`
  on this repo exits 0.
- [ ] **Step 5: Commit** `feat(merge-driver): attested travels with the verification record`.

### Task 6: CI surfacing and the unattended-workflow guard

**Files:**
- Modify: `scripts/hooks/ci/doc-superpowers-steps/freshness-check.sh` (the report jq ~135, the log
  sections, the strict `::error::` ~178), `scripts/hooks/ci/doc-freshness-pr.yml` (comment script ~60-125),
  `scripts/hooks/ci/doc-superpowers-steps/commit-changes.sh` (new check after the HEAD check ~220),
  `scripts/hooks/ci/doc-audit-update.yml:113-114`, `scripts/hooks/ci/doc-pr-full-cycle.yml:132-133`,
  `scripts/hooks/ci/doc-review-pr.yml:108` (`review` job `--allowedTools`), then the self-installed
  copies via `install --ci`.
- Test: `scripts/test-doc-pr-release.sh`, `scripts/test-spec-status-model.sh`.

**Interfaces:**
- Consumes: the `attested` verb (Task 4).
- Produces: `freshness-report.json` top-level `attested` and `unexplained` arrays (present only when
  the verb ran; absent on failure, with `attested_error: "<line>"`).

- [ ] **Step 1: Failing tests** (`test-doc-pr-release.sh`): report arrays with none / some / verb
  failing; strict mode with attestations and no stale docs exits 0; the strict `::error::` text offers
  `--unchanged-because` and not a bare `update-index` as the fix; the comment script (run under `node`
  with a stubbed `github`/`context`, as existing comment tests do) creates a comment when only
  `attested` is non-empty, renders a reason ``a`b|<x>@u #1`` as one list item inside a code span with
  the backtick replaced, never in a table row; `commit-changes.sh` refuses an added and a changed
  `attested` (exit non-zero, nothing committed), accepts a removed one and an unchanged one
  ; `index-resolve.sh`'s cite re-record succeeds with no reason (extend its existing fixture so the
  merged code moved a ref)
  (`test-spec-status-model.sh`): both AI templates carry the new prompt sentence and not the old; the
  `review` job grants `Bash(.github/scripts/doc-tools.sh attested:*)`.
- [ ] **Step 2: Run** `doc-pr-release`, `spec-status-model` → FAIL.
- [ ] **Step 3: Implement** per the spec's *Surfacing* and *Unattended AI workflows*. Prompt sentence
  (both templates): "List for a human the docs that are unchanged but still true; never edit a doc only
  to re-stamp it." Then `bash scripts/hooks/install.sh install --ci`.
- [ ] **Step 4: Run** both suites and `bash scripts/check-ci.sh self-install` and `zizmor` → PASS.
- [ ] **Step 5: Commit** `feat(ci): PR check and comment list attested and unexplained stamps; guard unattended stamps`.

### Task 7: Hook messages

**Files:** Modify `scripts/hooks/git/prepare-commit-msg:188`, `scripts/hooks/claude/post-commit-sync.sh:157`,
`scripts/hooks/claude/session-summary.sh:122`, `scripts/hooks/claude/pre-commit-gate.sh:262`. Test
`scripts/test-hooks.sh`.

- [ ] **Step 1: Failing tests**: each message contains `--unchanged-because` and the phrase "still
  true", and none ends its fix with a bare `update-index <doc>)` re-verify. Existing anchors kept.
- [ ] **Step 2: Run** `hooks` → FAIL. **Step 3:** change the four messages per the spec's table.
  **Step 4: Run** `hooks` → PASS. **Step 5: Commit** `feat(hooks): stop offering a bare re-verify`.

### Task 8: Documentation, counts, and this repo's own freshness

**Files:** `skills/doc-superpowers/SKILL.md` (tool rows for `update-index` and `attested`,
*Index-write routing*, *Who may re-baseline*, `init` step 12 caveat, `update` SYNC, `sync` stale
bullet, `review-pr` new step after step 3 — the spec's wording, reasons quoted as data), `references/hooks.md`
(`DOC_SUPERPOWERS_ALLOW_ATTEST`, the comment's sections, commit-step check), `references/doc-spec.md`
(index entry fields), `scripts/help/ci.txt`, `README.md`, `SECURITY.md` (threat model: reasons),
`docs/codebase-guide.md`, `docs/workflows/doc-superpowers.md`, `docs/architecture/system-overview.md`
where they describe `update-index`/freshness, `CLAUDE.md` (the `doc-tools.sh` row: 24 subcommands,
`attested` named; the test counts from `check-ci.sh`'s summary). Tests: `spec-status-model`.

- [ ] **Step 1:** edit the docs; keep help within its limits (`test-spec-status-model.sh` pins them).
- [ ] **Step 2: Run** `spec-status-model` and `writing` → PASS; `bash scripts/leak-scan.sh` → no findings.
- [ ] **Step 3: Re-baseline this repo's docs**: `bash scripts/doc-tools.sh check-freshness` lists the
  stale ones; each doc edited in this task is re-recorded with `update-index`; any stale doc read and
  still true gets `--unchanged-because "<why>"` (dogfood). `check-freshness` → 0 stale, 0 missing.
- [ ] **Step 4:** run all seven suites once each to collect the counts; update CLAUDE.md's counts.
- [ ] **Step 5: Commit** `docs: attested stamps across SKILL.md, references, help, README, SECURITY`.

### Task 9: Verification and draft PR

- [ ] **Step 1:** `git fetch origin && git rebase origin/main` (if moved); re-run Task 8 step 3–4 if the
  rebase touched counts or the index.
- [ ] **Step 2:** the full run in the background under the heavy-run lock (path from the session brief,
  never written to a file): `lockf -k <lock> bash scripts/check-ci.sh` → every suite PASS under both
  bashes.
- [ ] **Step 3:** `bash scripts/doc-tools.sh check-freshness` → clean.
- [ ] **Step 4:** the `/bin/bash` 3.2 leg with gnubin removed from PATH:
  `env PATH="$(printf %s "$PATH" | tr : '\n' | grep -v gnubin | paste -sd: -)" bash scripts/check-ci.sh --bash /bin/bash`
  → PASS, or name the gap.
- [ ] **Step 5:** push; open a draft PR with `## Release notes (draft)` and
  `## Verification (GitHub Actions did not run)` (cause, SHA, host, bash and python versions,
  check-ci summary lines, freshness result, the BSD-tools run, "Linux leg not run (no Docker image
  pulled)"). Check the PR text and the diff by hand for consumer content.
