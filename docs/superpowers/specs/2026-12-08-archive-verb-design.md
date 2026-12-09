# Archive verb for terminal documents — design

**Status:** Draft — 2026-12-08. Project P3 of the doc-truth program.

## Intent

Terminal documents are rarely archived, so search and agents keep being pointed at them. Terminal documents
include superseded records, fixed or closed issues, finished plans and old audit reports. Today archiving is a
manual recipe (`git mv`, `move-entry`, `deprecate-entry`) that runs only inside `update` / `sync`, and nothing
finds the candidates. doc-search hides only `deprecated`, `superseded` and `archived` statuses and
`docs/archive/`, so a `Resolved` issue or a finished plan stays in default results.

P3 adds a `doc-tools.sh archive` verb that finds these documents and, only when asked, moves them. It also adds
a skill flow that shows the list and gets the user's yes. doc-search hides more terminal statuses by default. The
scheduled freshness report lists what is waiting.

## Goals

- One read-only command that lists every indexed doc whose status is terminal for its doc type. It also lists
  every plan or audit report that landed on the base branch and has been quiet for N days.
- One apply flag that moves the listed docs into `docs/archive/` through the existing index verbs, all or nothing.
- A skill action, plus a step in `sync` and `update`, that shows the list and moves only on the user's yes.
- doc-search's default hidden statuses widened to the terminal words that mean "done" in every doc type.
- A report-only section in the scheduled freshness issue.

## Non-goals

- Rewriting links that point at a moved doc. The verb reports them, and the skill flow fixes them with the user.
- Docs that are not in the doc index. `check-freshness` already lists them as `untracked`. Index them first.
- Hosted ledger items (`gh#<n>`). They are not files.
- Writing a finished status into plans from `release` or `spec-verify` (see *Decisions*, D9).
- Any move from a hook or a CI workflow.

## Anti-goals

The work fails, even if it runs, when any of these happens:

- Anything moves without `--apply`, or a plain `--apply` moves a doc that only the age rule found.
- A living doc moves because of its status word, such as an `Implemented` spec or an `Accepted` ADR.
- The index is written directly instead of through `move-entry --stdin` and `deprecate-entry`.
- A failed apply leaves files moved but the index unchanged, or the index changed but the files not moved.
- A hook or a CI step moves a file.

## Constraints

- bash 3.2 and jq 1.6. No new dependency.
- The verb follows doc-tools' exit family: 0 done, 1 refused or failed, 2 usage.
- Versions change only through `bump-version`. This is a minor release and not a security release.
- After `doc-tools.sh` or a CI step changes, `install.sh install --ci` is run and its output committed.
- P1 runs in parallel and adds an `attested` object to entries and `summary.attested` to `check-freshness`. This
  verb reads the index's `doc_type`, `status` and `superseded_by` fields only, and never parses `check-freshness`
  output.
- PR #106 also edits `references/search.md`. This change touches only the `search.terminal_statuses` row and the
  *Terminal docs* paragraph there.
- Fixtures and examples are invented.

## Approaches

The owner was asked how the verb should recognise a finished plan. In this repository every plan has landed, but
plans carry the template line `Draft | In Review | …` or `status: Draft`, none has all its checkboxes ticked, and
audit reports carry no status. Three ways were laid out:

- **A. Status only.** A doc is a candidate only when its status says so. This makes no false moves, but almost
  no plan is found today.
- **B. A status match, plus "landed and quiet".** A plan or audit report whose last change is on the base branch
  and at least N days old is also a candidate. These are listed separately as a weaker reason and move only when
  named one by one.
- **C. B with one list.** Quiet docs are treated like status matches and move with a plain `--apply`.

**The owner chose B (2026-12-08):**

- A status match is a candidate.
- A plan or audit report also counts when its last change is on the base branch and at least N days old
  (default 30).
- These are listed separately, as a weaker reason.
- `--apply` moves them only when each is named. A plain `--apply` moves status matches only.

## Design

### Command line

```
doc-tools.sh archive [--json] [--base <ref>] [--quiet-days <N>]
doc-tools.sh archive --apply [<doc>...] [--base <ref>] [--quiet-days <N>]
```

- **No `--apply`:** lists candidates and writes nothing. Exit 0 whether or not there are candidates.
- **`--apply` with no paths:** moves every `status` candidate and no `quiet` candidate.
- **`--apply <doc>...`:** moves exactly the named docs. Each must be a current candidate of either kind. A named
  doc that is not a candidate, or that cannot be moved (see *Apply*), refuses the whole batch: exit 1 and nothing
  is moved.
- **`--base <ref>`:** the base branch for the quiet rule. The default is the one `review-pr` uses: the ref
  `origin/HEAD` points at, else `origin/main`.
- **`--quiet-days <N>`:** a whole number, default 30 or the config's value. `0` makes any landed doc quiet.
- **`--json`:** list only. Usage error with `--apply`.

### What a candidate is

The verb reads `docs/.doc-index.json`. Entries whose key is under `docs/archive/` are never candidates, and
neither are keys outside `docs/` (they have no archive destination, see below). For each remaining entry it reads:

- **The index's own state.** An entry with `status: "deprecated"` or a non-null `superseded_by` is a `status`
  candidate of any doc type, with detail `deprecated in index` or `superseded by <doc>`. These docs were retired
  but never moved.
- **The doc's status text.** Front-matter `status:` comes first. Otherwise it is the first `**Status**:` line
  (either colon placement) within 20 lines after the front matter, outside fenced blocks. This is the same rule
  and the same window that doc-search's `corpus.py` uses, so a doc this verb calls terminal by status is one
  doc-search reads the same way.
  - The text is normalised: lowercased, and leading markup (`* _ \` [ (` and list or quote markers) stripped.
  - It matches a terminal phrase when it starts with the phrase followed by a word boundary. `superseded by
    ADR-0004` matches `superseded`, and `won't fix` matches `won't fix`. Matching by phrase is a superset of
    doc-search's first-word rule.
- **The doc type** is the entry's `doc_type`. An entry with no type gets only the phrases every type shares.

### Terminal phrases per doc type (defaults)

| doc type | terminal phrases |
|---|---|
| every type (and untyped) | `deprecated`, `superseded`, `archived` |
| `adr` | + `rejected`, `withdrawn` |
| `spec` | (shared only; `Implemented` and `Active` are living) |
| `design-spec` | + `rejected`, `abandoned`, `withdrawn` (`Implemented` is a record of living code, not terminal) |
| `plan` | + `completed`, `complete`, `done`, `finished`, `implemented`, `abandoned`, `cancelled`, `canceled` |
| `audit` | + `completed`, `done`, `closed` |
| `issue` | + the work ledger's fixed, closed and wontfix classes: `fixed`, `resolved`, `done`, `completed`, `closed`, `obsolete`, `won't fix`, `wontfix`, `wont-fix`, `not planned` |
| living types (`architecture`, `guide`, …) | (shared only) |

- **On a ledger host** (`docs/ledger/config.json` exists), the ledger decides for its own items, so the two
  cannot disagree:
  - The verb runs `doc-tools.sh ledger ls --json` once.
  - Any indexed doc whose path is an item's `path` (whatever its `doc_type`, and wherever `items.globs` put it) is
    a `status` candidate exactly when its `class` is `fixed`, `closed` or `wontfix` and it is not `archived`. The
    ledger's own status field names and phrase lists apply, and the phrase table is not used for it.
  - An `issue`-typed doc that is not a ledger item falls back to the table.
  - If `ledger ls` cannot run (exit 2), the list says `ledger items: unavailable (<reason>)` and lists no ledger
    item. Nothing is guessed.
- **`docs/archive/config.json`** (optional; my call, see D7) can override the table per doc type, plus
  `quiet_days`:

  ```json
  { "terminal": { "plan": ["completed", "shipped"], "runbook": ["retired"] }, "quiet_days": 45 }
  ```

  A type listed there replaces that type's defaults, apart from the shared phrases, which always apply. An
  invalid config exits 1 and writes nothing.

### The quiet rule (plans and audit reports only)

A `plan` or `audit` entry that is not already a `status` candidate becomes a `quiet` candidate when all of these
hold:

1. **The base resolves.** If it does not, no quiet candidates are listed and the list says
   `quiet: unavailable (base <ref> not found)`.
2. **The repository is not shallow** (`git rev-parse --is-shallow-repository`). In a shallow clone the newest
   commit to touch a doc may be a boundary commit with the wrong date. The list says `quiet: unavailable (shallow
   clone)` and lists none. The scheduled workflow checks out with `fetch-depth: 0`, so it is not affected.
3. **The doc exists on the base** (`git cat-file -e <base>:<doc>`). A plan that never left a feature branch is
   never quiet.
4. **The doc is the same at the base, at HEAD and in the working tree.** Its blob at `<base>`, its blob at HEAD
   and the working file (index and worktree included, so an uncommitted or staged edit counts) all agree. A plan
   being edited on this branch or in this worktree is not quiet.
5. **Its last change on the base is at least N days old.** The age is the committer date of the newest
   first-parent commit on `<base>` that changed the doc (`git log --first-parent -1 --format=%H%x09%ct <base> --
   <doc>`).
   - With `--first-parent`, a merge commit counts as changing the doc when it differs from its first parent.
   - The date is therefore the day the work reached the base: a squash merge is dated by the squash, and a merge
     commit by the merge, never by an old commit on the feature branch.
   - All quiet-eligible docs are covered by one `git log --first-parent --name-only` pass over `<base>`, limited
     to their paths. The first time a path appears gives its last change, so the cost does not grow with one
     `git log` per doc.

The rule cannot see a plan that is being edited on another unmerged branch or another machine. That is why quiet
candidates move only by name, after a person looks at the list. The skill flow says so when it shows them.

### Destination

A candidate's destination is `docs/archive/` followed by its path below `docs/`:

- `docs/plans/a.md` → `docs/archive/plans/a.md`
- `docs/issues/b.md` → `docs/archive/issues/b.md`
- `docs/superpowers/plans/c.md` → `docs/archive/superpowers/plans/c.md`

This matches the `docs/archive/<type>/` convention for the standard layout, matches the ledger's default
`items.archive_globs` (`docs/archive/issues/*.md`), and cannot collide across two plan directories.

**On a ledger host**, a ledger item's destination must match one of `items.archive_globs`. If it does not, the
candidate is listed with `blocked: destination not in items.archive_globs`, because a moved item matching neither
`items.globs` nor `archive_globs` would drop out of the ledger. An item whose path is a value in the ledger's
legacy or finalized maps is blocked too (`blocked: path named in <map file>`): a moved item would break that
lookup, and the verb writes no ledger file.

**Spec claims.** When `docs/spec-claims/` exists, a candidate named by a sidecar's `doc` field is blocked while any
of that sidecar's claims is not `retired` (`blocked: spec claims not retired (<sidecar>)`). Moving it would turn
every such claim into a V1 finding, and the next commit's claims check would fail. The skill flow tells the user to
retire or move those claims first (`references/spec-claims.md`). A sidecar whose claims are all retired does not
block. The verb never writes a sidecar.

### List output

```
Archive candidates (base origin/main, quiet after 30 days)

By status (3) — `archive --apply` moves these:
  docs/issues/2026-01-04-cache-miss.md      issue  Resolved          → docs/archive/issues/…
  docs/adr/0003-queue.md                    adr    Superseded by 0007 → docs/archive/adr/0003-queue.md
  docs/plans/2026-02-01-old-plan.md         plan   deprecated in index → docs/archive/plans/…

Landed and quiet, no terminal status (2) — move only by name (`archive --apply <doc>`):
  docs/plans/2026-03-10-importer.md         plan   Draft   last change 2026-03-14 (abc1234), 92 days
  docs/plans/2026-04-02-audit-report.md     audit  —       last change 2026-04-02 (def5678), 73 days

Mentioned elsewhere (fix these links after moving):
  docs/adr/0003-queue.md: docs/architecture/overview.md, docs/adr/0007-stream.md
```

- Each section is printed only when it has rows.
- Nothing found prints `No archive candidates.`
- Blocked candidates (destination taken, not tracked by git, outside `archive_globs`) are listed under
  `Blocked`, each with its reason. A plain `--apply` skips them and reports them.

**Mentions:** tracked `*.md` files, outside `docs/archive/` and other than the doc itself, that contain the doc's
repository path or its file name. This is one `git grep -F -o` pass with every candidate's path and file name as
patterns. File names catch relative links, and the dated names that plans and issues use are specific enough.

**`--json`:**

```
{ "base", "base_resolved", "quiet_days", "quiet_available", "quiet_unavailable_reason",
  "candidates": [ { "doc", "doc_type", "reason": "status"|"quiet", "status", "detail", "dest",
                    "last_change": {"commit","date","days"}|null, "blocked": null|"<reason>",
                    "mentions": ["<file>", …] } ],
  "summary": { "status", "quiet", "blocked" } }
```

### Apply

All checks run before anything moves.

1. **Preflight every doc in the batch.**
   - It is a current candidate. A named doc is checked against both kinds.
   - The file is tracked by git.
   - The destination neither exists on disk nor is an index key.
   - On a ledger host, the destination matches `archive_globs`.
   - Any failure means exit 1 and nothing moved. A plain `--apply` leaves blocked docs out instead of failing; a
     named doc that is blocked fails the batch.
2. **Move the files:** `mkdir -p` each destination directory, then `git mv <old> <new>` for each doc. If one fails,
   the ones already moved are moved back in reverse, and the verb exits 1.
3. **Re-key the index** with one `move-entry --stdin` batch of `<old>\t<new>` lines, through the verb's own
   dispatch so all of `move-entry`'s checks run. `move-entry` also repoints other entries' `replaces`,
   `superseded_by` and `code_refs`. If it fails, every `git mv` is reversed and the verb exits 1, leaving the index
   unchanged (the batch is all or nothing).
4. **Deprecate:** run `deprecate-entry <new>...` on the moved docs. It keeps each existing `superseded_by`. After a
   successful `move-entry` every new key exists, so this cannot report a missing key. If it fails anyway, the verb
   prints the command to re-run and exits 1, without reversing: the files and keys already agree.
5. **Report** `Archived N doc(s)`, the moves, and the mentions left to fix.

The verb stages only what `git mv` stages, writes the index file and never commits. A status candidate with
uncommitted edits can be moved: that is the common case of a user who has just set `status: Resolved`.

### Skill flow

There is a new action, `/doc-superpowers archive`, and the same flow runs as a step at the end of `sync` and
`update`:

1. Run `"$DOC_TOOLS" archive` and show its output as it is. No candidates: say so and stop.
2. Ask one question with the choices:
   - move the status candidates;
   - move these named docs (any mix of status and quiet);
   - move nothing.
   For quiet candidates, say plainly that the age rule cannot see another branch still using a plan.
3. On a yes, run `archive --apply` or `archive --apply <doc>...`.
4. For each mention reported, update the link to the new path (each is an edit to the mentioning doc, under the
   normal `update` rules), then show the diff.
5. Commit nothing unless the user asks.

The *Safety Rules*' "Confirm before moving docs" covers this. The manual recipe rows in SKILL.md (*Doc
archived*, the `update` and `sync` archive lines) point at the verb as the way to do it.

### doc-search's default `terminal_statuses`

The default widens from `["deprecated", "superseded", "archived"]` to the words that mean "done" in every doc type
in which they appear:

`deprecated`, `superseded`, `archived`, `rejected`, `withdrawn`, `abandoned`, `cancelled`, `canceled`,
`completed`, `done`, `finished`, `fixed`, `resolved`, `closed`, `obsolete`, `wontfix`.

- **Left out:** `implemented` (a living spec), `accepted`, `active`, `approved`, `complete` (too often a
  descriptive word in a living doc's status line). `won't fix` and `not planned` are also left out: doc-search
  reads only the first word, and `won` and `not` would hide the wrong docs. Such a doc is hidden once it is
  archived.
- **The change is narrow:** the default in `search/src/doc_search/config.py`, its tests, and the
  `search.terminal_statuses` row and *Terminal docs* paragraph in `references/search.md`. No parsing changes.
- **It changes what a search returns by default.** A repository that wants the old set sets
  `search.terminal_statuses` in `docs/search/config.json`. The release notes say this.

### Surfacing

- **Skill:** the `archive` action and the `sync` and `update` steps above.
- **Scheduled freshness report:**
  - A new step script, `doc-superpowers-steps/archive-report.sh`, runs the vendored `doc-tools.sh archive --json
    --base origin/<base branch>` and keeps the result in `$RUNNER_TEMP`. Only scalars reach step outputs
    (`status`, `count`, `report`), as `freshness-check.sh` does.
  - `doc-freshness-schedule.yml` runs it after the freshness step, and the issue script appends an *Archive
    candidates* section (status and quiet rows, up to 200, with the `archive --apply` lines to run locally).
  - **The section never opens the issue on its own** (my call, D8). It is added when the issue is created or
    updated for stale docs or claims.
  - The step never fails the job on candidates. It fails only when the verb cannot run, and then the section reads
    "could not list archive candidates".
  - The PR workflow is unchanged.
- **No hook notice.** Hooks run per commit, the list is a repository-wide scan, and a large index already makes
  the pre-commit tier too slow for one consumer. The scheduled report and the skill steps are enough.

### Documentation

- `references/doc-spec.md`: the verb, the phrase table, the quiet rule and the config, beside the archive recipe
  it replaces.
- `references/hooks.md` and `scripts/help/ci.txt`: the new report section and its step script.
- `references/search.md` (narrow, as above).
- `scripts/doc-tools.sh --help` and the verb's `--help`.
- `scripts/help/overview.txt`, which already has 24 lines (the limit): one line is reworded to name `archive`.
- SKILL.md: Quick Reference, the routing table, the new action, and the `sync` and `update` steps. README.
- CLAUDE.md: Commands, Key Files and the test counts. RELEASE-NOTES.md.

### Tests

- **`test-doc-tools.sh`:**
  - Status reading: front matter, bold either way, the 20-line window, fenced blocks, the template line read as
    `draft`.
  - Phrases per type, including `Implemented` spec and `Accepted` ADR as negatives.
  - Index-deprecated and `superseded_by` entries.
  - The config override, the ledger-host phrases and `archive_globs` blocking.
  - The quiet rule: a squash-merged plan, a merge-commit plan dated by the merge, a plan only on a feature branch,
    an edit at HEAD, an uncommitted edit, a shallow clone, a missing base, `--quiet-days 0`.
  - Apply: a plain `--apply` leaves quiet docs, named quiet docs move, a named non-candidate refuses the whole
    batch, a destination taken, an untracked file, rollback when `move-entry` fails (forced with a fixture),
    deprecation kept with `superseded_by`, mentions.
  - `--json` shape, exit codes, `--help`, and the static gates (bash 3.2, jq 1.6, shellcheck).
- **`test-doc-pr-release.sh`:** `archive-report.sh` (ok, candidates, could not run) and the schedule template's
  wiring and least privilege.
- **`test-hooks.sh`:** the installer vendors the new step with `doc-freshness-schedule`.
- **`test-spec-status-model.sh`:** SKILL.md's new action and the commands it names, and the help limits.
- **doc-search pytest:** the new default list, and that a `Resolved` issue is hidden by default and shown with
  `include_terminal`.

## Decisions (mine, for the owner to check)

- **D1.** Candidates come from the doc index only; untracked docs are out of scope.
- **D2.** Status is read with doc-search's rule (front matter first, else a bold status line in the first 20
  lines) and matched by phrase prefix.
- **D3.** The phrase table above. The notable calls: `Implemented` is terminal for a plan but not for a spec or
  design spec, and an ADR's `rejected` is terminal.
- **D4.** A quiet doc must be identical at the base, at HEAD and in the working tree. The age comes from the
  first-parent commit on the base, and the rule is off in a shallow clone.
- **D5.** The destination mirrors the path below `docs/`.
- **D6.** Mentions are reported, never rewritten by the verb. The skill flow fixes them with the user.
- **D7.** An optional `docs/archive/config.json` for project vocabularies and `quiet_days`, because consumers name
  their statuses differently. It sits beside the archived docs, which it describes.
- **D8.** The scheduled section never opens the issue by itself, and does not keep it open: the existing "close
  when nothing is stale" step is unchanged. So candidates appear in the issue only while it is open for another
  reason. There is no hook notice. (Sent to the coordinator for a ruling.)
- **D11.** On a ledger host, the ledger's own `ls --json` classes decide for its items (above).
- **D12.** A candidate stays where it is (`Blocked`) when unretired spec claims or a ledger map name its path.
  The verb writes no file other than through `git mv`, `move-entry` and `deprecate-entry`.
- **D9.** `release` and `spec-verify` do not start writing a finished status into plans. The quiet rule covers
  finished plans without it, and a writer there would overlap with P4's spec-first work. This is a possible
  follow-up.
- **D10.** doc-search's default widens to the single words listed above.

## Left to the builder

- Function names and where the awk and jq programs live in `doc-tools.sh` (or a sourced helper beside it, if
  `tools install` vendors it).
- The exact wording of messages, within the shapes above.
- How the rollback test forces a `move-entry` failure.
