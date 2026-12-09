# Code coverage and doc links Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Report a moved source doc as its own reason (`sources_changed`) and a retired one (`sources_retired`), and report the code a change touches that no living doc covers and the docs it adds that the index lacks.

**Architecture:** Doc links are doc paths in `code_refs` (decision 1A): nothing new is stored; `check-freshness` and `status` classify a ref that is an index key as a doc source, in one jq `def` applied to their results. Coverage is a new read-only `coverage` verb judged from git objects only, surfaced by the PR freshness step, the PR comment, `review-pr` and `audit`; `--coverage-strict` (installer, default off) makes the PR check fail on it. The git and Claude pre-commit hooks print one report-only line per staged doc the staged index lacks.

**Tech Stack:** bash 3.2, jq 1.6, git; GitHub Actions templates (github-script).

**Spec:** `docs/superpowers/specs/2026-12-09-doc-coverage-links-design.md` (approved 2026-12-09).

## Global Constraints

- bash 3.2 and jq 1.6: the static gates in `test-doc-tools.sh` (no bash-4 construct, no jq-1.7 form, shellcheck at warning severity) must pass.
- No new stored index field; `schema_version` stays 3. Under 1A, writers, `move-entry`, `archive` and the merge driver are unchanged.
- A project with no doc links reads exactly what it reads today: `reason` stays `code_changed`, `sources_changed` / `sources_retired` keys are absent from a result when empty; summary counts `sources_changed` and `sources_retired` are always present (0).
- Report-only by default everywhere. Only `--coverage-strict` (default off, separate from `--ci-strict`) fails a check on coverage. Hooks never write the index.
- New JSON keys never reuse `attested`, `unexplained` or `attested_error`.
- Untrusted text (paths) in the log: control characters printed as `?`, lines start with a fixed label. In the PR comment: inline code spans with backticks replaced, never table cells.
- No consumer content (project names, record codes, machine paths, measured numbers) in files, fixtures, commits or PR text. Fixtures invented.
- After changing `doc-tools.sh`, a CI template or a CI step script: `bash scripts/hooks/install.sh install --ci` and commit what it writes.
- Commits end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`. Never `--no-verify`, never `bump-version`.
- Run suites in the foreground. Scoped suites only (see Task 8).

## Review Focus

1. A doc that cites a doc and code, where only code moved: `reason` stays `code_changed`, no `sources_changed` key (Task 1 test `test_doc_links_mixed_refs`).
2. A changed path holding a tab, a quote or a leading dash in the range (`git diff -z`): reported exactly, never quoted, never treated as an option (Task 3 test `test_coverage_odd_paths`).
3. A range whose base has no index, or whose head deletes the index: base without index is fine (only the head's index is read); head without one is exit 1 with one line (Task 3 `test_coverage_errors`).
4. A rename of a covered file to an uncovered directory: the new path is reported uncovered, the old one is not (deletion) (Task 3 `test_coverage_range_basics`).
5. The coverage verb failing in CI under report mode never changes the freshness exit code; under `--coverage-strict` it fails closed (Task 5 `test_freshness_check_coverage_strict`).

---

### Task 1: Doc sources in `check-freshness` and `status`

**Files:**
- Modify: `scripts/doc-tools.sh` (`cmd_check_freshness` ~4926, `cmd_status` ~8011, a new jq string `_JQ_DOC_LINKS` beside `_JQ_FRESH_RESULTS` ~1289; the `check-freshness` and `status` help entries ~2243, ~2472)
- Test: `scripts/test-doc-tools.sh` (new tests registered in the run list near `test_attested_lists_in_force`)
- Docs: `references/doc-spec.md` (the `code_refs` row ~1094, *Freshness* ~1085, the check-freshness result description), `skills/doc-superpowers/SKILL.md` (the `check-freshness` row line 158, `init` step 12's `code_refs` rule line 378, *Freshness output* near line 245)

**Interfaces:**
- Produces: `_JQ_DOC_LINKS` defining `def doc_links($idx): …` — input: the `results` object `{key: result}`; `$idx`: the snapshot's `.docs` object; output: the same object with, per result:
  - status `stale` and non-record: `sources_changed: [<moved ref that is a key of $idx>…]` (order of `code_refs_changed`) when non-empty; `reason: "sources_changed"` when every entry of `code_refs_changed` is such a key, else unchanged.
  - status `current` or `stale`, not `record: true`: `sources_retired: [<ref of $idx[key].code_refs that is a key of $idx whose entry has status "deprecated" or whose key starts with "docs/archive/">…]` (order of `code_refs`) when non-empty.
- Summary (check-freshness only) gains `sources_changed: <n stale docs with a sources_changed key>` and `sources_retired: <n docs with a sources_retired key>`.
- A directory ref is a doc source only if it is itself an index key (never: index keys are `.md` files).

- [ ] **Step 1: Write the failing tests** in `scripts/test-doc-tools.sh`:
  - `test_doc_links_source_moved`: index `docs/adr/a.md` (code_refs `src/`) and `docs/arch.md` (code_refs `docs/adr/a.md`), `update-index` both, commit; edit `docs/adr/a.md`, commit. `check-freshness`: `.docs["docs/arch.md"].reason == "sources_changed"`, `.sources_changed == ["docs/adr/a.md"]`, `.code_refs_changed == ["docs/adr/a.md"]`, `.summary.sources_changed == 1`; `status docs/arch.md` gives the same three fields.
  - `test_doc_links_mixed_refs`: `docs/arch.md` cites `docs/adr/a.md,src/`. Only `src/` moves → `reason == "code_changed"`, no `sources_changed` key, `summary.sources_changed == 0`. Both move → `reason == "code_changed"`, `sources_changed == ["docs/adr/a.md"]`.
  - `test_doc_links_no_links_unchanged`: a plain fixture (code refs only, stale) → `reason == "code_changed"`, result has neither new key; `summary.sources_changed == 0`, `summary.sources_retired == 0`.
  - `test_doc_links_retired`: `docs/arch.md` cites `docs/adr/a.md`; `deprecate-entry docs/adr/a.md` → `docs/arch.md` current with `sources_retired == ["docs/adr/a.md"]`, `summary.sources_retired == 1`; a record doc (`doc_type plan`) citing it carries no `sources_retired`.
  - `test_doc_links_follow_archive`: `docs/issues/i.md` (doc_type `issue`, `**Status:** fixed` so `archive` lists it) cited by `docs/arch.md`; commit; `archive --apply docs/issues/i.md`; commit. Then `.docs["docs/arch.md"].code_refs == ["docs/archive/issues/i.md"]` in the index, its `code_oids` holds that key with the pre-move id, `check-freshness` reads `docs/arch.md` `current` with `sources_retired == ["docs/archive/issues/i.md"]`.
  - `test_doc_links_follow_move_stdin`: the same link moved with `printf 'docs/adr/a.md\tdocs/adr/b.md\n' | move-entry --stdin` after `git mv`; commit → current, code_refs repointed, no `sources_retired`.
  - `test_doc_links_attest_needed`: source edited, `update-index docs/arch.md` without a reason → exit 1, skipped naming `docs/adr/a.md`; with `--unchanged-because "only wording"` → attested, `attested.refs` has key `docs/adr/a.md`.

- [ ] **Step 2: Run** `bash scripts/test-doc-tools.sh test_doc_links_source_moved` (each new test name) — expect FAIL on the new fields (`test_doc_links_follow_*` and `test_doc_links_attest_needed` may pass on the move/attest parts already; they still fail on `sources_retired`).

- [ ] **Step 3: Implement** `_JQ_DOC_LINKS` and apply it: in `cmd_check_freshness`' final jq as `results | doc_links($idx[0].docs) as $docs` (summary counts from `$docs`); in `cmd_status` add `--slurpfile idx "$snap"` and `results | doc_links($idx[0].docs) | …`. Update the `check-freshness` / `status` help entries to name the two fields.

- [ ] **Step 4: Run** the new tests and `bash scripts/test-doc-tools.sh` whole — expect PASS, no regressions.

- [ ] **Step 5: Docs.** `doc-spec.md`: `code_refs` is "the paths this doc follows: the code it describes, and the indexed docs it is derived from"; under *Freshness* a *Doc sources* paragraph (classification, `sources_changed` reason and list, `sources_retired`, no transitive staleness, a mutual link: edit both, then `update-index` both in one run; a directory ref is code). SKILL.md: the `check-freshness` row names both fields; step 12's rule allows "an indexed doc it is derived from, including one this run wrote" and keeps the ban on `.`, `docs/` and files steps 8–9 rewrite; the freshness-output paragraph names `sources_changed` / `sources_retired`; `update` step 3: a stale doc's stale sources are updated first, and a doc and its edited sources are re-recorded in one `update-index` run; `review-pr` and `audit` name `sources_retired` docs from the check-freshness they already run (a repoint to the successor or a dropped link is the fix).

- [ ] **Step 6: Commit** `feat(doc-tools): report doc sources: sources_changed and sources_retired`.

### Task 2: Run `install --ci` and the spec-status-model suite for Task 1

**Files:** `.github/scripts/doc-tools.sh` (installer output)

- [ ] **Step 1:** `bash scripts/hooks/install.sh install --ci`; `git status` shows only `.github/scripts/doc-tools.sh`.
- [ ] **Step 2:** `bash scripts/test-spec-status-model.sh` — PASS (SKILL.md paths and wording pins).
- [ ] **Step 3: Commit** `chore(ci): re-vendor doc-tools.sh`.

### Task 3: The `coverage` verb

**Files:**
- Modify: `scripts/doc-tools.sh` (verb table entry after `attested` ~2477; `cmd_coverage` after `cmd_attested` ~8172; a jq string `_JQ_COVERAGE`)
- Test: `scripts/test-doc-tools.sh`
- Docs: `references/doc-spec.md` (a *Coverage* paragraph after *Archiving*; the command-line exit-code paragraph lists `coverage` with the read-only verbs)

**Interfaces:**
- Produces: `doc-tools.sh coverage [--range <base>...<head>] [--tree <tree-ish>]`, verb table line `coverage|cmd_coverage|repo|range= tree=`. `--range` and `--tree` exclusive (usage, exit 2). Range parsing and errors exactly as `cmd_attested` (three dots; base/head must name commits; merge base required; head without a valid index: exit 1, one line `ERROR: coverage: --range: '<h>' holds no docs/.doc-index.json.`). Without `--range`: the tree is `--tree`'s or HEAD; that tree without the index: exit 1, one line.
- Paths in scope: with `--range`, `git diff -z --name-only --no-renames --diff-filter=d <mb> <head>` (merge base to head); without, `git ls-tree -r -z --name-only <tree>`. NUL-separated throughout, handed to jq with `--rawfile`, never argv.
- Classification (one jq, `_JQ_COVERAGE`, sharing the segment matcher with `_JQ_FRESH_EXTRACT` through one `def`):
  - doc path: a key of the index, or `^docs/.*\.md$`. `unindexed`: doc paths not keys of the index and not under `docs/archive/`.
  - excluded (not code): `docs/.doc-index.json` and anything under `docs/`; doc paths. Paths matched (segment rule) by `docs/coverage/config.json`'s `exclude` are excluded from BOTH lists (a project lists `docs/superpowers` there to keep its unindexed design specs out of `unindexed`) (read from the judged tree: `<head>:docs/coverage/config.json` / `<tree>:…`; absent = `[]`; present but not `{"exclude": [string…]}` → exit 1, one line `ERROR: coverage: docs/coverage/config.json: …`).
  - covered: a remaining code path `p` is covered when some entry that is not deprecated, not `is_record`, not under `docs/archive/` has a ref `r` with `r == "."`, `r == p`, or `r` a parent directory of `p` by path segments (`src/m1` covers `src/m1/a.js`, not `src/m10/a.js`; a trailing `/` on `r` ignored).
- Output (one JSON object, lists sorted): `{"range": "<as given>"|null, "tree": "<tree oid>", "changed": <code paths in scope>, "uncovered_count": n, "uncovered": [...], "unindexed_count": m, "unindexed": [...], "excluded": <excluded paths in scope, doc paths included>}`. Exit 0 whatever the counts.

- [ ] **Step 1: Write the failing tests:**
  - `test_coverage_range_basics`: index `docs/a.md` refs `src/m1`; on a branch add `src/m1/x.js`, `src/m10/y.js`, `lib/z.js`, delete `src/old.js`, `git mv src/m1/keep.js lib/keep.js`; `coverage --range main...topic` → `uncovered == ["lib/keep.js","lib/z.js","src/m10/y.js"]`, `changed == 4`, deletion not counted; `range == "main...topic"`.
  - `test_coverage_living_only`: the only covering entry deprecated / `doc_type plan` / keyed under `docs/archive/` → uncovered; ref `.` on a living entry → nothing uncovered.
  - `test_coverage_docs_and_excludes`: a change adding `docs/new.md` (unindexed), `docs/archive/old.md` (neither list), `docs/img/x.png` (excluded), `vendor/a.js` and `docs/superpowers/s.md` with config `{"exclude":["vendor","docs/superpowers"]}`, and `vendor2/b.js` → `unindexed == ["docs/new.md"]`, `uncovered == ["vendor2/b.js"]`, `excluded == 5`; an indexed doc changed in the range is in neither list.
  - `test_coverage_whole_tree`: no option → every tracked code path not covered, and the tree's unindexed docs; `--tree HEAD` ignores working-copy edits to the index.
  - `test_coverage_odd_paths`: files named `src/a	b.js` (tab), `src/q"x.js`, `-lead.js` added → all three listed verbatim.
  - `test_coverage_errors`: two-dot range → exit 2; `--range a...b --tree HEAD` → 2; positional arg → 2; unknown base → 1 one line; head without index → 1 one line; malformed config (`{"exclude":"vendor"}`) → 1 one line; base without index → exit 0.

- [ ] **Step 2: Run** each test — expect FAIL (`unknown subcommand`).
- [ ] **Step 3: Implement** `cmd_coverage` and `_JQ_COVERAGE` as specified; factor the segment matcher out of `_JQ_FRESH_EXTRACT` into a shared jq `def` string if it can be shared without changing `check-freshness`' output (else a copy with a comment naming the other).
- [ ] **Step 4: Run** the new tests and the whole suite (static gates included) — PASS.
- [ ] **Step 5: Docs** in `doc-spec.md` as listed; `install --ci` to re-vendor.
- [ ] **Step 6: Commit** `feat(doc-tools): coverage verb: uncovered code and unindexed docs` (with the re-vendored copy).

### Task 4: The PR freshness step and comment

**Files:**
- Modify: `scripts/hooks/ci/doc-superpowers-steps/freshness-check.sh` (after the attested block; header comment), `scripts/hooks/ci/doc-freshness-pr.yml` (comment script; header comment)
- Test: `scripts/test-doc-pr-release.sh`

**Interfaces:**
- Consumes: Task 3's verb and output.
- Produces in `freshness-report.json` (gate mode with a range): `uncovered` and `unindexed` arrays, or `coverage_error` (one line, same extraction as `attested_err`). New step outputs `uncovered=<n>` and `unindexed=<n>` (absent when the verb failed). Log sections, each line prefixed `  - ` after a fixed header, control characters as `?`, first 200: `Uncovered code in this change (no living doc lists it):` and `New docs not in the index (doc-tools.sh add-entry):`; on failure `Coverage: could not run: <line>`.
- Comment: two sections `### Uncovered code in this change (<n>)` and `### New docs not in the index (<n>)`, each `- ` + `code(path)`, 50 shown then `- …and N more: see the job log.`; `Coverage: could not run: <code(err)>` on error; the create condition gains `|| cover > 0` where `cover = uncovered.length + unindexed.length + (coverage_error ? 1 : 0)`.

- [ ] **Step 1: Write failing tests** (beside the attested ones in `test-doc-pr-release.sh`): coverage none (arrays empty, no log sections), some (arrays, log lines, a control character rendered `?`), verb failing (stub `DOC_TOOLS` whose `coverage` exits 1 → `coverage_error`, exit 0 in report and in `DOC_SUPERPOWERS_STRICT=1` with nothing stale); the template's comment script contains the create condition and the two headings (string pins as for attested).
- [ ] **Step 2: Run** them — FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** `bash scripts/test-doc-pr-release.sh` — PASS.
- [ ] **Step 5:** `install --ci`; commit `feat(ci): the PR freshness check reports uncovered code and unindexed docs`.

### Task 5: `--coverage-strict`

**Files:**
- Modify: `scripts/hooks/install.sh` (option parse ~4007/4022/4041/4089/4113; `CI_COVSTRICT` resolution beside `CI_STRICT` ~2623; render `__COVERAGE_STRICT__` ~925 and ~3129; `infer_choice` ~2557 learns `coverage_strict` from `DOC_SUPERPOWERS_COVERAGE_STRICT: "1"`; the drift check (`status --check`, `ck_choices` and the re-render ~3128) renders the recorded value so a coverage-strict workflow never reads drifted; the choices line ~3005/3301; `status --json` `ci.choices.coverage_strict` ~3382; help text ~425), `scripts/hooks/state.sh` (read/write `coverage_strict`: `state_set_choices` gains an 8th argument; `_STATE_WRITE_JQ` writes `.coverage_strict` only when `true`, deletes it when `false` or empty, so existing `installed.json` files are unchanged), `scripts/hooks/ci/doc-freshness-pr.yml` (`env: DOC_SUPERPOWERS_COVERAGE_STRICT: "__COVERAGE_STRICT__"`), `freshness-check.sh` (gate: with `DOC_SUPERPOWERS_COVERAGE_STRICT=1`, after outputs and log, `::error::` and exit 1 when `uncovered + unindexed > 0`, or when the verb failed: fail closed)
- Docs: `references/hooks.md` (CI options line 19, the status JSON example line 117, the `doc-freshness-pr` row line 155, a sentence on coverage), `scripts/help/ci.txt` (the option, within 50 lines / 80 columns), `CLAUDE.md` Commands paragraph (CI options list)
- Test: `scripts/test-hooks.sh`, `scripts/test-doc-pr-release.sh`

**Interfaces:** `hooks install --ci --coverage-strict[=true|false]`; recorded as `.tiers.ci.coverage_strict: true` only when on; `status --json` → `.tiers.ci.choices.coverage_strict` (boolean). Rendered value `1` or `0`.

- [ ] **Step 1: Failing tests:** `test-hooks.sh`: install with `--coverage-strict` renders `DOC_SUPERPOWERS_COVERAGE_STRICT: "1"` and records `coverage_strict: true`; a later plain `install --ci` keeps it (state respected); `--coverage-strict=false` renders `"0"` and removes the key; default install renders `"0"` and writes no key; `--coverage-strict=maybe` → usage error; `--coverage-strict` without `--ci` → exit 2; `status --json` shows it; `status --check` after a coverage-strict install reports no drift. `test-doc-pr-release.sh` `test_freshness_check_coverage_strict`: strict + uncovered → exit 1 with `::error::` after outputs; strict + verb failing → exit 1; strict + none → 0; `--ci-strict` alone + uncovered → 0.
- [ ] **Step 2: Run** — FAIL. **Step 3: Implement.** **Step 4: Run** both suites — PASS.
- [ ] **Step 5:** `install --ci` (this repo stays `coverage_strict` off: its rendered template shows `"0"`, `installed.json` unchanged); `bash scripts/check-self-install.sh` passes. Commit `feat(hooks): --coverage-strict installer option (default off)`.

### Task 6: Pre-commit hooks: staged docs the index lacks

**Files:**
- Modify: `scripts/hooks/git/pre-commit` (the parse jq ~239: a fourth count and section), `scripts/hooks/claude/pre-commit-gate.sh` (its report, same rule)
- Test: `scripts/test-hooks.sh`

**Interfaces:** `untracked_docs` from the existing check-freshness result, met with the staged ADDED paths (`git diff --cached --name-only --no-renames --diff-filter=A -z`, one extra call), outside `docs/archive/`. Section text (exact): `doc-superpowers: <n> new doc(s) not in the index` then `  <doc>` per doc, then `  Index each: printf '%s\n' '<doc>:<code_refs>:<doc_type>' | doc-tools.sh add-entry (a record such as a plan: '<doc>::plan').` It NEVER blocks, not even under `DOC_SUPERPOWERS_STRICT=1` (spec builder-check call 3b): with only this section the hook exits 0; with other blocking findings STRICT blocks for those. `QUIET` silences it. The hook never writes.

- [ ] **Step 1: Failing tests** (git and Claude hook each): staged new `docs/new.md` not indexed → the section; staged and indexed → none; staged under `docs/archive/` → none; an unstaged untracked doc → none; a staged EDIT of a committed but never-indexed doc → none; STRICT with only this section → not blocked (git exit 0 / Claude exit 0); the index file unchanged (hash before/after).
- [ ] **Step 2: Run** — FAIL. **Step 3: Implement.** **Step 4: Run** `bash scripts/test-hooks.sh` — PASS.
- [ ] **Step 5: Docs:** `references/hooks.md` pre-commit description; `scripts/hooks/install.sh` help line for pre-commit (~264) if it lists what it reports. Commit `feat(hooks): pre-commit names staged docs the index lacks (report only)`.

### Task 7: The skill: `review-pr`, `audit`, the AI review grant

**Files:**
- Modify: `skills/doc-superpowers/SKILL.md` (new `review-pr` step 3c after 3b line 449; `audit` step 2b after line 393; the tool row for `coverage` after the `attested` row), `references/output-templates.md` (audit report: a *Coverage* section), `scripts/hooks/ci/doc-review-pr.yml` (`review` job `--allowedTools` gains `Bash(.github/scripts/doc-tools.sh coverage:*)`)
- Test: `scripts/test-spec-status-model.sh`

**Interfaces:** step 3c text: run `"$DOC_TOOLS" coverage --range "$BASE...HEAD"`; **Coverage** section: `uncovered` paths (candidates for a doc's `code_refs` or `docs/coverage/config.json`'s `exclude`), `unindexed` docs each with its `add-entry` line; both empty: "Coverage: every changed file is covered"; non-zero exit: "could not run: <its one line>", never "covered". Paths are quoted as data. Audit 2b: `coverage` without a range, uncovered grouped by top directory, no percentage.

- [ ] **Step 1: Failing pins** in `test-spec-status-model.sh`: SKILL.md contains the `coverage --range "$BASE...HEAD"` step and the "never \"covered\"" failure wording; `doc-review-pr.yml`'s review job grants the coverage verb; `doc-pr-full-cycle.yml`'s grant already covers it (assert unchanged).
- [ ] **Step 2: Run** — FAIL. **Step 3: Edit.** **Step 4: Run** — PASS.
- [ ] **Step 5:** `install --ci` (template changed only if installed here: no-op expected). Commit `feat(skill): review-pr and audit report coverage`.

### Task 8: Docs, counts, freshness, gate

**Files:** `README.md` (freshness / CI sections: doc sources, coverage, `--coverage-strict`), `docs/` docs that describe the freshness report or the verb list (find with `grep -rln 'attested' docs --include=*.md | grep -v superpowers`), `CLAUDE.md` (doc-tools.sh row: 26 subcommands with `coverage`; the tree comment's verb list; test counts for changed suites, counted at the tip), `docs/.doc-index.json` (re-record only docs read and edited: `update-index <doc>`; an unedited doc whose code moved: read it, then `--unchanged-because`).

- [ ] **Step 1:** Edit the docs. **Step 2:** `bash scripts/doc-tools.sh check-freshness` → exit 0 and nothing stale. **Step 3:** scoped gate: `git diff --name-only origin/main...HEAD` → suites `doc-tools`, `doc-pr-release`, `hooks`, `spec-status-model` (+ `check-version`, `self-install`), each under `/usr/local/bin/bash` and `/bin/bash`, and once with gnubin off `PATH` for suites whose scripts call sed/grep/find; record exit codes and counts. **Step 4:** recount CLAUDE.md. **Step 5:** commit `docs: doc sources and coverage; recount suites`.

### Follow-up (not in this plan)

- Diagram PNG-vs-source report (decision 6): named in the PR body as a follow-up.
