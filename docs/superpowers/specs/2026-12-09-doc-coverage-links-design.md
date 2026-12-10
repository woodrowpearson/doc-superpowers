# Code coverage and doc links — design

**Status:** approved 2026-12-09 (owner's answers to decisions 1–6, relayed by the coordinator; the coverage calls marked as the builder's were accepted) · **Scope:** `check-freshness`
and `status` (a doc-source reason), a new read-only `coverage` verb, the PR freshness step and its
comment, `review-pr`, `audit`, the git and Claude pre-commit messages (new docs left out of the index),
`init`'s `code_refs` rule, the installer's CI options, their tests, references, help, SKILL.md and
README · **Release:** in the doc-truth program's one release, v3.22.0 (this change bumps no version) ·
**Depends on:** P1 (attested stamps), merged in `5991b6b`.

## What this decides

Two gaps in what makes a doc stale, from the doc-truth handoff (P2):

1. **Coverage.** A doc goes stale only when one of its `code_refs` changes. Code that no living doc
   lists changes silently. This adds a report of the code a change touches that no living doc covers,
   and of the docs a change adds that the index leaves out.
2. **Doc links.** No doc depends on another doc. An ADR or spec that changes never marks the diagram or
   doc drawn from it stale, and a fact recorded only in a doc (infrastructure built by hand) can never
   reach the docs that should follow it. This adds a link from a doc to the docs it derives from, keyed
   by path, so an edit of a source marks the derived doc stale with its own reason.

A third item, a report of diagram PNGs whose Mermaid source changed since they were rendered, is
deferred to its own follow-up (decision 6); the PR names it as one.

## Why

ADRs, specs and the diagrams drawn from them are the cornerstone of spec-driven development in the
projects that use doc-superpowers. A consumer was seen with a large share of its changed code covered
by no living doc, and a diagram stamped current after an edge it should draw was built and
recorded in another doc. Neither shows up anywhere today.

## What exists today (recon)

- **Doc paths already work as `code_refs`, mechanically.** `check-freshness` looks every ref up in the
  compared tree (`_oid_lookup`) and compares object ids: a ref naming an indexed doc records that doc's
  blob, so an edit of the source makes the citing doc stale (`reason: code_changed`). `move-entry`
  (both forms) already repoints other entries' `code_refs` and the matching `code_oids` key when the
  cited doc moves, keeping the recorded id (the GH #22 case, `references/doc-spec.md` → *Renames*), and
  P1 made it repoint `attested.refs` keys the same way. `archive --apply` moves through
  `move-entry --stdin`, so a link to an archived doc already follows the move. `update-index`'s P1
  rule already asks for a reason when a source moved and the citing doc's text did not.
- **What is missing for links:** the report cannot tell a moved source doc from moved code; nothing
  says what happens when a source is retired (deprecated or archived); and SKILL.md's `init` rule
  (step 12) describes `code_refs` as "the code the doc describes".
- **What is missing for coverage:** nothing computes it. `check-freshness --code-refs-from` filters
  docs by changed paths (the inverse question), and `check-freshness`' `untracked_docs` lists docs on
  disk the index lacks, but no hook or CI step reports them.
- **This repository's own index** already cites `.md` files as code (`skills/doc-superpowers/SKILL.md`,
  `references/doc-spec.md`, `README.md`). So "a doc source" cannot mean "a `.md` path": it must mean
  "a path the index holds as a doc".

## Goals, non-goals, anti-goals

**Goals.**
- A change that edits an ADR or spec marks the docs derived from it stale, reported as a source change,
  distinct from a code change.
- A link to a doc that moves or is archived follows the move, with no stale reading and no lost link.
- A PR shows the code it changes that no living doc covers, and the docs it adds that the index lacks.
  Report-only by default.
- `review-pr` and `audit` read the same lists.

**Non-goals.**
- Deciding *which* doc should cover an uncovered file. The report names files; a person or `update`
  chooses the doc.
- Transitive staleness. A derived doc follows its source's *text*. When the source's own code moves,
  the source goes stale; the derived doc does so only once the source is edited.
- Hook cost on large indexes (P5). Coverage is not added to the hooks in this release (decision 4).
- doc-search changes.

**Anti-goals.**
- A coverage number that pressures people into listing `.` or `docs/` as a ref to make the report go
  quiet. The report names the files; it publishes no percentage.
- Breaking a consumer that reads `reason == "code_changed"` or counts `current` / `stale` today when
  it has no doc links.
- A hook that writes the index unasked.

## Decision 1 (owner, decided: A): how a doc link is stored

Both shapes are keyed by path, so `move-entry --stdin` and `archive --apply` repoint them, and both
feed P1's `attested.refs` unchanged (its keys are paths, "generic by design").

**A. A doc path in `code_refs`, classified at report time (owner: chosen).** A ref that equals an index
key (a doc the index holds, live or not) is a *doc source*. Everything else stays code. Nothing new is
stored:

- `check-freshness` / `status`: a stale doc keeps `code_refs_changed` (every moved ref, as today) and
  gains `sources_changed: [<doc path>…]`, the moved refs that are doc sources, when there are any.
  `reason` is `sources_changed` when every moved ref is a doc source, else `code_changed` as today. The
  summary gains `sources_changed: <n>`, the stale docs with at least one source moved (already counted
  in `stale`). A project with no doc links reads exactly what it reads today.
- Writers, merge driver, `move-entry`, `archive`, `update-index`'s attested rule, `set-code-refs`,
  mapping lines: unchanged. They already handle these refs.
- SKILL.md / `doc-spec.md`: `code_refs` is "the paths this doc follows: the code it describes, and the
  indexed docs it is derived from". `init` step 12 may list a source doc it wrote in the same run (the
  baseline is the working tree for a doc never committed, so it reads current once the run is committed), still
  never `.`, `docs/` or a file steps 8–9 rewrite.
- A directory ref counts as code even when it holds docs (`.` holds every doc). To derive from all
  ADRs, list them. *(Builder's call, stated here so it can be corrected.)*
- **Trade-off:** cheapest by far (one classification in the freshness jq, docs and tests). The field
  name stops meaning "code only", and a doc source and a code ref cannot be told apart in the raw
  index, only in the report.

**B. A separate `derives_from` field.** `derives_from: [<doc path>…]` plus `source_oids: {path: id}`,
recorded and compared exactly as `code_refs` / `code_oids`:

- New writer surface: a fourth mapping-line field or a `set-sources` verb (single and `--stdin`),
  `build-index` / `add-entry` / `update-index` recording `source_oids`, `move-entry` repointing both
  fields, `check-freshness`' scan looking the sources up.
- The merge driver: `source_oids` joins the R7 verification record as a sixth field, and
  `derives_from` merges as substitutions like `code_refs` (its own copy of the record helpers, and new
  cases replayed by `audit-merges`). P1's validity rule 3 extends to `source_oids`.
- **Trade-off:** intent is explicit in the index, and `code_refs` keeps meaning code; coverage can never
  be satisfied by a doc path. Roughly three times the change, most of it in the merge driver, the
  riskiest file in the repository, and a pre-P2 writer or driver handles the new fields only as
  opaque data (a mixed-version team can lose a `source_oids` update in a merge).

Rejected: a link stored only in the doc's text (front matter or a marker): it needs a parser in every
reader and a link nothing in the index can repoint.

## Decision 2 (owner, decided: report, keep the verdict): what a retired source does

A doc source that is deprecated, superseded or archived (moved under `docs/archive/`) no longer
governs. The derived doc is still drawn from it.

- **Report it, keep the verdict (owner: chosen).** A current or stale doc gains
  `sources_retired: [<doc path>…]` (sources whose entry is `deprecated`, or under `docs/archive/`),
  and the summary `sources_retired: <n>`. Shown in `review-pr`, `audit` and the PR comment as a list,
  never a failure. The archive move itself never makes the derived doc stale (the content is the same).
- Alternative: mark the derived doc stale (`reason: source_retired`) until its link is repointed to the
  successor or dropped. Stronger, but an archive run then turns a page of docs stale at once with no
  text to fix, which is the bulk-stamp pressure P1 was built against.

## Decision 3 (owner, decided: one PR, links first): do coverage and doc links ship together

- **One PR, two independent series of commits (owner: chosen).** Both change the freshness report, the PR
  comment, `review-pr` and the same docs; one review and one rebase cost less than two, and the program
  ships one release anyway. Under A, links are small and land first in the branch.
- Alternative: two PRs, links first. Smaller reviews; the second rebases over the first's report and
  comment changes.

## Coverage

### The `coverage` verb

```
coverage [--range <base>...<head>] [--tree <tree-ish>]
```

Read-only, run from the repository root, judged from git objects only (no working-tree read), like
`attested --range`.

- **With `--range`:** the head's index (`git show <head>:docs/.doc-index.json`), and the paths the
  range adds or modifies: `git diff -z --name-only --no-renames --diff-filter=d <base>...<head>`
  (deletions never need a doc; a rename is a delete plus an add, so the new path counts).
- **Without it:** every path tracked at `--tree` (default HEAD), against that tree's index. This is
  the whole-repository report `audit` reads.
- **A doc path** is an index key, or a `.md` file under `docs/` (the set `check-freshness` calls
  untracked when the index lacks it). Never "code".
- **Excluded from code:** the index file, its lock and temp files, everything under `docs/`, and the
  literal paths in the optional `docs/coverage/config.json` (`{"exclude": ["<path>"…]}`, same segment
  matching as refs: `vendor` excludes `vendor/x` but not `vendor2/x`). *(Builder's call: the default
  excludes `docs/` whole, so a PNG or JSON beside the docs is never reported. Correct it if a project
  keeps code under `docs/`.)*
- **Covered:** a code path is covered when a living entry (not deprecated, not a record, not under
  `docs/archive/`) has a ref equal to it or to one of its parent directories, or the ref `.`. The same
  segment rule as `check-freshness --code-refs` (`src/m1` covers `src/m1/a.js`, never `src/m10/a.js`).
  A doc source ref (decision 1A) covers nothing but itself.
- **Unindexed docs:** the doc paths in scope (added in the range, or all of them without `--range`)
  that the index does not hold, outside `docs/archive/`.
- **Output** (JSON, the only form):
  `{"range": "<base>...<head>" | null, "tree": "<oid>", "changed": <n code paths in scope>,
  "uncovered_count": n, "uncovered": ["<path>"…], "unindexed_count": m, "unindexed": ["<path>"…],
  "excluded": <n>}`, lists sorted, paths as git gives them under `-z` (never quoted).
- **Exit 0** on a readable index, whatever the counts. A bad range, a head without the index, a
  malformed config: exit 1 with one line, never an empty list. Usage errors: 2.
- Cost: one `ls-tree` or `diff`, one jq over the index's refs and the path list. No per-path git call.

### Surfacing

**PR freshness step** (`freshness-check.sh gate` with a range), exactly as P1 added `attested`:

- Runs `doc-tools.sh coverage --range <base>...<head>` and adds `uncovered` and `unindexed` arrays to
  `freshness-report.json` (or `coverage_error`, one line, when the verb cannot run). The key names sit
  beside `attested` / `unexplained` and reuse none of them.
- Prints **Uncovered code in this change** and **New docs not in the index** sections to the log
  (control characters replaced, fixed labels, first 200 entries).
- `doc-freshness-pr.yml`'s comment step also creates its comment when either list is non-empty, and
  shows them as lists of inline code spans (backticks replaced), at most 50 each with a count of the
  rest, as it shows attested stamps.
- Report-only unless decision 5's strict option is on.

**`review-pr`** (SKILL.md, after step 3b): run `"$DOC_TOOLS" coverage --range "$BASE...HEAD"` and add a
**Coverage** section: the uncovered files, and the new docs the index lacks, with the `add-entry` line
for each. Empty: "Coverage: every changed file is covered". A failure: "could not run: <line>". The AI
review template's `--allowedTools` gains the verb (`doc-review-pr.yml`'s `review` job), pinned by
`test-spec-status-model.sh`.

**`audit`** (SKILL.md): runs `coverage` without a range and lists the uncovered paths grouped by top
directory in the report's coverage section, as candidates for a doc's `code_refs` or for
`docs/coverage/config.json`'s `exclude`. `doc-freshness-schedule` is left alone in this release.

**`doc-freshness-pr`'s doc-links lines.** The stale table already shows `reason`; a `sources_changed`
row reads as such. `sources_retired` is not added to the PR check (builder-check call 2).

### Decision 4 (owner, decided: a report-only hook line): new docs left out of the index, at commit time

The handoff notes a consumer whose own pre-commit hook indexes new docs, and a large untracked-doc
count elsewhere.

- **Report, do not write (owner: chosen).** The git `pre-commit` hook and the Claude `pre-commit-gate`
  print one line per staged added `.md` under `docs/` (not `docs/archive/`) that the staged index does
  not hold (the freshness result's `untracked_docs` met with the staged added paths), with the
  `add-entry` advice. Inside the existing budget. Never blocks, not even under
  `DOC_SUPERPOWERS_STRICT=1` (builder-check call 3b).
- Alternative: the hook runs `add-entry` with no refs and stages the index. That is the consumer's
  pattern, but an entry with no `code_refs` never goes stale and covers nothing, so the doc looks
  tracked while nothing follows it; and a hook that writes and stages the index is new behaviour the
  hooks' consent table does not cover.
- Alternative: CI only (the `unindexed` list above), no hook change. Smallest; the reminder comes a
  push later.

### Decision 5 (owner, decided: `--coverage-strict`, default off): coverage's strict option

- **A separate installer option (owner: chosen):** `hooks install --ci --coverage-strict[=true|false]`,
  recorded in `installed.json` beside `strict`, rendered into `doc-freshness-pr.yml` as
  `DOC_SUPERPOWERS_COVERAGE_STRICT`. On, the gate fails (after the comment is written) when
  `uncovered` or `unindexed` is non-empty. Default off. Kept apart from `--ci-strict` because projects
  that run strict today would otherwise start failing on upgrade for code they never mapped.
- Alternative: no strict option in this release; report-only everywhere, strict later once projects
  have seen their numbers.
- Alternative: reuse `--ci-strict` (one switch; the upgrade break above).

## Decision 6 (owner, decided: deferred): the diagram PNG-vs-source report

`diagram list` pairs each Mermaid block with its PNG but records nothing about what the PNG was
rendered from.

- **Defer to its own follow-up (owner: chosen).** It shares nothing with the index or `check-freshness`.
  A reliable report needs the renderer to record what it rendered (a source hash in a PNG text chunk or
  a manifest), which means re-rendering every PNG to adopt it, and that needs the pinned browser
  download this host does not have (owner ruling: no download).
- Alternative, in P2 and without the renderer: `diagram list` gains `png_behind: true|false|null` from
  git history, comparing the block's source in the commit that last changed the PNG with the source now
  (null when the PNG is untracked or the block cannot be matched by its PNG link). Report-only, shown by
  `audit`. Cheap, but a block edited and re-rendered in a commit that did not change the PNG's bytes
  (a comment-only edit) reads behind until the next render.

## Tests (by suite)

- **`test-doc-tools.sh`**: doc-source classification (`reason`, `sources_changed`, the summary count;
  mixed code and doc refs; a directory ref holding docs stays code; no links reads as today);
  `sources_retired` (deprecated, archived) per decision 2; **a link to a doc that `archive --apply`
  moves follows the move** (the citing entry's ref and `code_oids` key repointed, current once
  committed, `sources_retired` lists it) and the same through `move-entry --stdin`; `update-index` on a
  doc whose source moved needs `--unchanged-because` (P1's rule, no new code); `coverage` with and
  without `--range` (covered by file, by parent directory, by `.`, `src/m1` vs `src/m10`; a deprecated,
  record or archived entry covers nothing; deletions ignored; a rename's new path counted; `docs/` and
  config excludes; unindexed docs; a path with a tab or quote; bad range, missing index, bad config,
  usage errors); bash 3.2 and jq 1.6 by the existing static gates.
- **`test-doc-pr-release.sh`**: `freshness-check.sh`'s coverage section (none, some, the verb failing)
  in report mode and, per decision 5, strict mode; the comment's create condition and escaping.
- **`test-hooks.sh`**: per decision 4, the not-indexed line in `pre-commit` and `pre-commit-gate`
  (an added doc, an indexed one, one under `docs/archive/`, strict).
- **`test-spec-status-model.sh`**: the `review-pr` and `audit` steps, the new `--allowedTools` grant,
  the help-text limits, SKILL.md paths.
- **`test-merge-driver.sh`**: under 1A nothing changes; under 1B the new record field's cases.

## Documentation

`references/doc-spec.md` (the `code_refs` row, *Freshness*, a *Coverage* paragraph, the index field
table), `references/hooks.md` (the PR check's new sections and, per decision 5, the option and its
`installed.json` key), `scripts/help/ci.txt` within its limits, SKILL.md (`init` step 12's rule,
`check-freshness`' row, `review-pr`, `audit`, the tool row for `coverage`), README, `docs/` where the
freshness report is described, CLAUDE.md (the verb count and list, the test counts). Release-notes
text in the PR body. Not a security release.

## Left to the builder

- Where the doc-source classification runs (the freshness results jq already holds the snapshot's
  keys).
- The exact log and comment wording, within the shapes above.
- Whether `coverage` shares `_JQ_FRESH_EXTRACT`'s segment matcher (preferred: one `def`).
- The `coverage` verb's help text and its place in `--help`'s list.

## Builder-check calls (2026-12-09)

An independent builder read this spec after the owner's answers. Its questions, settled as the builder's
calls (none changes an owner decision):

1. **Record docs in the unindexed lists.** An unindexed doc has no `doc_type`, so records cannot be told
   apart. `docs/coverage/config.json`'s `exclude` applies to doc paths too (a project that keeps
   design specs or plans out of its index lists `docs/superpowers` or `docs/plans` there). The advice
   names both forms: `add-entry` with refs, or `<doc>::plan` (a record type, no refs). This repository
   adds no such config; its new specs and plans are listed, report-only.
2. **`sources_retired` in the PR check.** The PR step and comment keep reporting only stale and missing
   docs; `sources_retired` reaches people through `check-freshness`, `review-pr` and `audit`. No new
   comment trigger.
3. **Strict edges.** (a) Under `--coverage-strict` a coverage verb that cannot run fails the gate (fail
   closed, as the templates' rule says). (b) The hooks' not-indexed line never blocks, not even under
   `DOC_SUPERPOWERS_STRICT=1`: the owner chose a report-only hook line, and a strict project must not
   start blocking commits on upgrade.
4. **Installer surfaces.** `--coverage-strict` is recorded as `tiers.ci.coverage_strict` (only when on)
   and read back everywhere `ci_strict` is: `infer_choice`, the drift check (`status --check` must not
   report a coverage-strict workflow as drifted), `status --json`'s `choices.coverage_strict`. `setup`
   gets no item in this release (a later `setup --apply` keeps the recorded value, since `install --ci`
   respects recorded choices); named as a follow-up.
5. **`update` order.** `update` re-baselines a stale doc's stale sources before the docs derived from
   them, and runs `update-index` on a doc and its edited sources in one run (SKILL.md `update` step 3).

Corrections to the text above: the freshness results jq does not hold the index keys; the
classification is applied where the full snapshot is read (`check-freshness`' final jq, and `status`
given the snapshot), never inside the scan, so `--code-refs` filtering does not change it. A source
doc written in the same `init` run reads current only once committed (`check-freshness` judges refs
in HEAD). The hooks list added docs with `git diff --cached --name-only --no-renames --diff-filter=A
-z`, so an edit of a doc that was never indexed is not reported.
