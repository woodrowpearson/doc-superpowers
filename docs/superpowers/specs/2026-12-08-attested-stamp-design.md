# A "current" stamp shows its evidence — design

**Status:** draft 2026-12-08, the owner's rulings below are decided · **Scope:** `update-index`,
`check-freshness`, `status`, a new `attested` verb, `move-entry`'s ref repoints, the index merge
driver's record rule (R7), the PR freshness step, `review-pr`, the hook and strict-CI messages, their
tests, references, help, SKILL.md and README · **Release:** the next minor after v3.21.0 (P3 may take
it first; whichever merges second rebases and takes the one after).

## What this decides

`update-index` re-baselines a doc. Today it does so whether the doc was rewritten, read and found
true, or never read. After this change, re-baselining a doc whose code moved while its text did not
needs a recorded reason. The index keeps the reason and the refs that moved, and every place that
reports freshness shows the doc as current *attested*: current because someone said why, not because
the text was changed to match. A reviewer can then read the reason and disagree.

## Why

ADRs, specs and the diagrams drawn from them are the cornerstone of spec-driven development in the
projects that use doc-superpowers. A stamp is not a check: `update-index` resets the baseline and
stamps `last_verified` with no record of whether anyone read the doc. Every staleness report offers
a bare `update-index` as the way out, so a stale doc can be made current by stamping it, alone or in
bulk, and nothing afterwards tells that stamp from a real update. A consumer was seen stamping docs
whose code had changed in the same change, without touching the doc, and clearing whole stale lists
in one go.

## Owner's rulings (2026-12-08, not reopened)

- **Approach A.** A no-edit re-baseline of a doc whose code moved needs a reason. Rejected: B, refusing
  every no-edit stamp (agents game it with meaningless edits, and it forces churn on ADRs that did not
  change); C, letting only spec claims verify (opt-in, so nearly everything would read unverified).
- **What an edit is.** Any difference between the doc's `content_hash` now and the one recorded at its
  last baseline is an edit, and needs no reason.
- **The `attested` object**, its validity rule, no schema bump, `--unchanged-because`, skip-and-exit-1
  for a missing reason, `--bulk-attest` above 5, R7 carrying it, `check-freshness`'s fields, the
  `attested [--range]` verb, the message changes, and doc-search left out: all as specified below.

## Goals, non-goals, anti-goals

**Goals.** A no-edit re-baseline of a moved doc is deliberate, explained and visible in the index, in
`check-freshness`, in the PR freshness check and in `review-pr`. Clearing a whole stale list stays
possible but takes an explicit flag. The shape is generic enough for P2's doc-to-doc sources.

**Non-goals.** Proving that a doc is true (that is spec claims' job). Showing attested docs in
doc-search's `status` or search header (left for later). Coverage of code no doc lists, doc-to-doc
links, archiving (P2, P3). Closing the earlier-edit gap below.

**Anti-goals.** Pushing agents to make meaningless edits to escape the reason (why B was rejected).
Breaking a consumer that counts `current` and `stale` today. Making `init`, `update` after a real
edit, or `doc-index-resolve` need a reason. Wording that lets an attested stamp read as a claims
verdict.

## Terms

- **Moved ref.** A code ref whose object id in the working tree differs from the one the entry
  records in `code_oids` (a ref with no recorded id counts as moved, as `check-freshness` already
  treats it).
- **Edit.** The doc's `content_hash` in the working tree differs from the entry's `content_hash`.
- **Attestation needed.** The entry is not a record doc (`doc_type` `plan`, `issue`, `audit`,
  `design-spec`, or a key under `docs/archive/`), is not deprecated, has no edit, and has at least one
  moved ref. In other words: stamping a doc whose code moved against the working tree (the capture
  `_entry_facts` makes for `update-index`, not `check-freshness`, which compares HEAD or `--tree`) and
  whose text did not.
- **Attested stamp.** An `update-index` of such a doc that carried a reason.

**`content_hash` is not only written at a baseline.** `move-entry` re-hashes a moved doc, and
`add-entry` / `build-index --force` record the working-tree hash with `last_verified: null`. So a doc
moved and edited, then `move-entry`'d, reads as not edited, and its next `update-index` needs a
reason. That errs on the strict side and is kept; a test pins it.

**Known gap (owner's ruling).** A doc edited earlier for an unrelated reason (a typo fix), whose
baseline was never reset, reads as edited. When its code later moves, one unread `update-index`
passes with no reason. The rule matches how the doc-truth measurement script classifies stamps
(edited = `content_hash` changed in the stamping commit), so the post-release re-measure compares like
with like. Narrowing it (an edit counts only if it is at or after the newest commit to the moved refs)
costs per-doc history walks and breaks down after squash merges; it was considered and declined.

## The index entry

One new optional field, `attested`, absent on every entry that does not carry one:

```json
"docs/architecture/system-overview.md": {
  "content_hash": "sha256:…",
  "code_refs": ["src/server/", "deploy/Dockerfile"],
  "code_oids": {"src/server/": "<tree oid>", "deploy/Dockerfile": "<blob oid b>"},
  "code_commit": "<sha>",
  "doc_type": "architecture",
  "last_verified": "2026-12-08T10:00:00Z",
  "attested": {
    "reason": "Base image bump only; the diagram draws no image versions.",
    "at": "2026-12-08T10:00:00Z",
    "content_hash": "sha256:…",
    "refs": {
      "deploy/Dockerfile": {"from": "<blob oid a>", "to": "<blob oid b>"}
    }
  }
}
```

- `reason` — the text given to `--unchanged-because`, normalized (below).
- `at` — the `last_verified` that the attested stamp wrote.
- `content_hash` — the doc's hash the reason speaks for (equal to the entry's at write time).
- `refs` — one key per moved ref, by its path as it appears in `code_refs`; `from` the id the entry
  recorded before (or `null` when it had none), `to` the id recorded now. Values follow `code_oids`'
  conventions (`"missing"` for a ref with nothing tracked).

**Keyed by path, generically.** `refs` is keyed by the source's path, not by "code". P2 adds doc-to-doc
sources (working name `derives_from`), recorded with a content id the way `code_oids` are, under the
reason `sources_changed`. A doc source that moved fits the same `{path: {from, to}}` shape and the
same rule: a no-edit re-baseline of a doc whose sources moved needs a reason. P2 extends the "moved"
set; it does not change this object.

**Validity, so nothing stale can lie.** Readers treat `attested` as in force only when:

1. it is an object with a non-empty string `reason` and an object `refs`;
2. its `content_hash` equals the entry's `content_hash`; and
3. for every key in `refs` that is also a key of the entry's `code_oids`, `to` equals that id, and at
   least one key is.

Otherwise it is **inert**: ignored by every reader and dropped by the next writer that touches the
entry's verification record. Rule 3 ignores refs no longer listed (a `set-code-refs` that drops one),
and makes the object inert when every attested ref is gone.

**No schema bump.** `schema_version` stays 3. `doc-tools.sh` does not refuse a higher version, and any
pre-P1 writer stamps 3 back, so a bump would protect nothing. The validity rule does instead.

**What a pre-P1 doc-tools does to an entry carrying `attested`:**

- `update-index` merges its fields into the entry (`+=`), so it **keeps** `attested`. After a real edit
  the entry's `content_hash` changes: rule 2 makes the object inert. After an unexplained stamp over
  newly moved code, `code_oids` changes: rule 3 makes it inert. After a re-stamp where nothing moved
  and nothing was edited, the object stays in force, which is right: the same text against the same
  code.
- `move-entry`, `set-code-refs`, `set-doc-type`, `deprecate-entry`, `upgrade-entries` keep it
  (field-preserving). A `move-entry` repoint that renames a ref leaves the old key in `refs`: rule 3
  ignores it, and the object goes inert if that was its only ref. Acceptable for a mixed-version team.
- `build-index --force` re-records entries and **drops** it. Fine.
- The pre-P1 merge driver merges `attested` as an ordinary field, independent of the record. A mix of
  one side's record with the other side's `attested` fails rule 2 or 3 unless it is exactly right.

Tests cover both the keep and the drop paths (a fixture index written by hand to stand in for a
pre-P1 writer's output: an entry with `attested` whose `content_hash` was then changed, one whose
`code_oids` were, and one re-stamped with nothing moved).

## `update-index`

```
update-index <doc>... [--unchanged-because "<reason>"] [--bulk-attest]
```

The per-doc decision, made under the index lock from the entry and the facts `update-index` already
gathers (`_entry_facts`: the working-tree hash and `code_oids`):

| The doc | No reason given | Reason given |
|---|---|---|
| record or deprecated | re-baselined as today; `attested` dropped | same; reason ignored |
| edited | re-baselined; `attested` dropped (the text changed) | same; reason ignored |
| not edited, nothing moved | re-baselined; a valid `attested` kept | same; reason ignored |
| not edited, refs moved | **skipped**: reported with its moved refs; exit 1 | re-baselined; `attested` written |

- A reason given for a doc that does not need one is ignored for that doc and does not fail the run.
  This keeps callers that cannot know in advance (a batch, a CI step) simple.
- One reason covers every doc that needs one in the run. Different reasons mean separate runs.
- A newly written `attested` replaces any earlier one. Its `refs` are the refs that moved since the
  previous baseline.
- **Skipped docs.** Like an unknown key today: reported on stderr, the rest of the batch applied, exit
  1 at the end. The report names each skipped doc, its moved refs, and the two ways on: edit the doc
  to match its code, or, having read it, re-run with `--unchanged-because "<why it is still true>"`.
- **Batch limit.** When more than 5 docs in one run would be attested and `--bulk-attest` is not
  given, the run writes nothing and exits 1, naming the count and the flag. With `--bulk-attest` every
  attested doc carries the one reason. The limit is fixed (no config key) in this release.
- **Reason text.** Required non-empty after trimming. Control characters and newlines become single
  spaces; runs of spaces collapse. More than 500 characters, or `--unchanged-because` given empty, is
  a usage error (the verb's usage exit code, nothing written). `--bulk-attest` without
  `--unchanged-because` is a usage error.
- **Report.** The existing `Refreshed` / `Re-verified` / `Unchanged` lines stay. A new `Attested`
  group lists the docs that got an attested stamp, with the reason once, before `Refreshed`; those
  docs are not also listed as `Refreshed`.
- **Who drops an inert object.** Only `update-index` (every write of the record) and the merge driver.
  Other writers (`set-code-refs`, `move-entry`, `upgrade-entries`) keep the field as it is; readers
  ignore it while inert. `move-entry` still repoints its `refs` keys (below).
- **Legacy entries** (no `code_oids`, pre-v3). Their "recorded" ids are taken as `upgrade-entries`
  computes them: each ref's content at the entry's `code_commit`. With no usable `code_commit`, every
  ref with content counts as moved, `from: null`. (Builder may share `upgrade-entries`' lookup.)

**Writers that re-baseline without a reason, by construction:**

- `init` step 12: the docs were just written and indexed by `build-index` / `add-entry`, whose
  `code_oids` for a path git never committed come from the working tree: nothing moved, so no reason.
  A doc `init` rewrote over an existing entry is an edit. **Caveat:** a doc regenerated at a path git
  once committed and later deleted takes the deletion commit as its baseline (`_doc_commits`), so if
  its refs changed since then, step 12's `update-index` skips it (exit 1). Rare; SKILL.md's step 12
  says what to do (read it against its code, which `init` just did, and record that as the reason),
  and a test pins the behaviour.
- `doc-index-resolve`'s cite re-record: the step rewrites cite line numbers, so the doc's text
  differs from the merged entry's `content_hash`: an edit. Should a resolved doc ever equal its
  recorded hash while code moved, `update-index` skips it and the step fails closed, as it already
  does for any `update-index` failure. A test pins the normal path needing no reason.

## Readers

**`check-freshness`** (and `status`, which runs the same walk). A current doc whose entry carries an
`attested` in force gains `"attested": {reason, at, refs}` in its result; `status` stays `"current"`.
The summary gains `"attested": <n>`, the count of current docs with one (already counted in
`current`). Stale, missing, deprecated and record docs never show it. Existing consumers that count
`current` and `stale` read the same numbers as before.

**`doc-tools.sh attested`** — a new read-only verb.

```
attested [--range <base>...<head>] [--tree <tree-ish>]
```

- With no option: every entry in the index (the working copy's, or `--tree`'s) whose `attested` is in
  force.
- With `--range <base>...<head>`: the head's index (`git show <head>:docs/.doc-index.json`) against the
  merge base's. An entry is listed when its `attested` is in force at the head and differs from the
  base entry's (absent there, inert there, or a different `at`). Moved keys are matched by key only
  (a doc renamed in the range lists as new).
- Output, JSON like `check-freshness`:
  `{"range": "<base>...<head>" | null, "count": n, "attested": [{"doc", "doc_type", "reason", "at", "refs": [{"ref", "from", "to"}]}]}`,
  sorted by doc path.
- Exit 0 always on a readable index (a count of 0 is not a failure). An unresolvable range, or a head
  without the index, is exit 1 with one line, never an empty list.
- Validity is decided from the entry alone: the verb needs no git lookup beyond reading the two
  index blobs.

**Wording.** An attested stamp is someone's stated reason, not a verification. It is never called a
verdict, a check or a verification, and it is kept apart from spec claims' `claims attest` (a gate
record). SKILL.md's `update-index` row (*Records a baseline reset, never a verification*) gains one
sentence saying so; the verb's help says it.

## Surfacing

**PR freshness check** (`doc-superpowers-steps/freshness-check.sh`, run by `doc-freshness-pr`). After
its existing report, with a range, it runs `doc-tools.sh attested --range <base>...<head>` and, when
the count is not 0, prints an **Attested in this change** section: each doc, its reason and its moved
refs. Report-only in both modes: attestation never fails the check, strict or not (a reviewer
disagrees in review). If the verb fails, the section says it could not run; the freshness verdict is
unaffected. The step script is vendored, so `install.sh install --ci` is re-run and its output
committed.

**`review-pr`** (SKILL.md). A new step after the freshness check: run
`"$DOC_TOOLS" attested --range "$BASE...HEAD"` and add an **Attested stamps** section to the review,
each doc with its reason and refs, so the reviewer can disagree. Count 0: "Attested stamps: none". A
failed run: "could not run: <line>", never "none". The AI templates whose prompts run `review-pr`
grant the verb: `doc-review-pr.yml`'s `review` job gains `Bash(.github/scripts/doc-tools.sh attested:*)`
in its `--allowedTools` (its `respond` job runs no `review-pr` and is left alone), and
`doc-pr-full-cycle.yml`'s `doc-tools.sh:*` grant already covers it. `test-spec-status-model.sh` pins
the new grant.

**`check-freshness` and `status` output** as above. `audit`, `sync` and `update` in SKILL.md read the
new field where they read freshness: `sync`'s `stale` bullet names `--unchanged-because` for a doc
read and found true.

**Messages that offered a bare re-verify** now offer the two honest ways on: update the doc, or, having
read it against its code, record why it is still true.

| Where | Today | After |
|---|---|---|
| `scripts/hooks/git/prepare-commit-msg` | Update them … then re-verify each (`update-index <doc>`) | Update them …, then `update-index <doc>`; a doc you read and found still true: `update-index <doc> --unchanged-because "<why>"` |
| `scripts/hooks/claude/post-commit-sync.sh` | … each doc you reviewed (`update-index <doc>`) | the same two ways |
| `scripts/hooks/claude/session-summary.sh` | re-verify each one you reviewed | the same two ways |
| `scripts/hooks/claude/pre-commit-gate.sh` (strict) | update the docs … and re-verify them | the same two ways |
| `freshness-check.sh` strict `::error::` | … re-verify with `update-index` | the same two ways |

Each changed message keeps its existing tests' anchors where they check meaning, and gains an
assertion that a bare `update-index <doc>` is no longer offered as the whole fix.

## The merge driver (R7)

`attested` becomes the fifth field of the verification record that R7 merges as one unit:
`content_hash`, `code_oids`, `code_commit`, `last_verified`, `attested` (absent is a value). Whichever
side's record R7 takes, its `attested` (or its absence) comes with it. The cases:

1. Only one side changed the record: that side's, `attested` included (the existing per-key rule).
2. Both re-recorded; one side's record matches the three-way merge of `content_hash` and `code_oids`:
   that side's whole record, `attested` included.
3. Both re-verified the same `content_hash`, different refs, so `code_oids` merge key by key and the
   rest comes from the newer side: `attested` is the newer side's **and** is then checked against the
   merged entry; when it fails the validity rule it is dropped from the result (a merged record must
   never carry an object that speaks for ids it does not hold).
4. Neither side re-verified and only `code_oids` differ (refs moved or added): `attested` is the
   base's when both kept it, else merged as any field; validity then applies as in 3.
5. Both sides re-recorded and both or neither match the three-way merge (the doc changed on one side,
   its code on the other): the newer side's whole record, as today, `attested` included, then checked
   as in 3.
6. A tie (same `last_verified`, different records, `attested` the only difference): a conflict, as any
   tie of two different records is today.
7. The re-key path (a `git mv` + `move-entry` on one side): `attested` travels with the record; the
   mover's repointed `refs` keys follow the same substitution as `code_oids` keys.

`move-entry` (both forms) repoints `attested.refs` keys exactly as it repoints `code_oids` keys, so a
renamed ref keeps its attestation. `audit-merges` replays the new cases unchanged.

## Tests (by suite)

- **`test-doc-tools.sh`**: the four rows of the decision table; reason ignored where not needed; skip
  and exit 1 with the rest applied; the batch limit at 5 and 6, with and without `--bulk-attest`;
  reason normalization, length and empty-reason usage errors; `--bulk-attest` alone; the `Attested`
  report group; a re-verify that keeps and an edit that drops `attested`; legacy entries with and
  without `code_commit`; record and deprecated entries; `check-freshness` / `status` fields and
  `summary.attested`; the validity rule's three inert cases and the pre-P1 keep and drop paths;
  `move-entry` repointing `refs` keys; `attested` with no option, with `--tree`, with `--range` (new,
  changed, unchanged, inert at head, renamed doc, bad range, head without index); bash 3.2 and jq 1.6
  (the existing static gates cover the new code).
- **`test-merge-driver.sh`**: cases 1–7, and a result that would carry an inert `attested`.
- **`test-hooks.sh`**: each changed hook message.
- **`test-doc-pr-release.sh`**: `freshness-check.sh`'s attested section (none, some, verb failing), in
  report and strict modes, and that it never changes the exit code.
- **`test-spec-status-model.sh`**: the `review-pr` step and its wording, the templates'
  `--allowedTools`, SKILL.md paths, help-text limits.
- **`index-resolve`** (in `test-doc-pr-release.sh`): a cite re-record needs no reason.

## Documentation

- `references/`: the index-entry schema (wherever the index fields are listed), `hooks.md`'s CI and
  message text, and `spec-lifecycle-actions.md` only if it names `update-index` as verification.
- `scripts/help/`: no topic names `update-index` today; `ci.txt` gains the PR check's attested section,
  within the pinned limits.
- SKILL.md: the `update-index` row, *Index-write routing*, *Who may re-baseline*, `sync`, `update`'s
  SYNC step, `review-pr`'s new step, the tool row for `attested`.
- README and `docs/` (codebase guide, workflows) where `update-index` is described.
- CLAUDE.md: the verb count and list in the `doc-tools.sh` row, and the test counts (the only place
  they live).
- Release-notes text drafted in the PR body under `## Release notes (draft)`; RELEASE-NOTES.md and
  the version are left alone (the coordinator cuts one release for the program). Not a security
  release.

## Left to the builder

- Where in `cmd_update_index` the decision runs (the patch already holds the new `code_oids`; the old
  ones and the stored hash come from the same locked snapshot).
- How the validity rule is shared between `check-freshness`, `attested`, `update-index` and the merge
  driver (one jq `def`, defined once in `doc-tools.sh`; the driver carries its own copy, as it already
  does for its record helpers, with a test that the two agree).
- The exact message wording, within the table above.
- The `attested` verb's help text and its place in `--help`'s list.

## Open (for the coordinator's ruling)

1. **Where the PR check shows attested stamps.** The step's log only, or the PR comment too (the
   comment today reads only `freshness-report.json` and is posted only when something is stale or the
   check failed). Pick: the comment too: a second report file, a comment also when only attestations
   exist, reasons escaped as Markdown, template tests, `install --ci` re-render.
2. **Unattended AI workflows writing attested stamps.** `doc-audit-update.yml` and
   `doc-pr-full-cycle.yml` grant `doc-tools.sh:*`, and nobody answers questions there. Pick: forbid it
   in code: under `GITHUB_ACTIONS=true`, `update-index` refuses an attested stamp (the doc is skipped,
   exit 1, as for a missing reason) unless `DOC_SUPERPOWERS_ALLOW_ATTEST=1` is set in the job's env
   (the agent cannot set it: its grant must start with the script path). The prompts say to list such
   docs for a human instead. `doc-index-resolve` never attests, so it needs nothing.
