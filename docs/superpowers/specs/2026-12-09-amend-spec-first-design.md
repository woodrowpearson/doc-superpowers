# Amending ADRs and specs, and spec-first order — design

**Status:** approved 2026-12-09 (owner's answers to the four decisions below, all as recommended; the design's own calls accepted) · **Scope:** a standalone `amend` action and
a `doc-tools.sh amend` verb that write the dated `AMENDED` block outside a plan, for specs and ADRs;
a spec-first option in `spec-inject --phase=plan` with its check in `spec-verify`; their tests,
references, help, SKILL.md, README and the CLAUDE.md counts · **Release:** in the doc-truth
program's one release (v3.22.0), cut by the coordinator (this change bumps no version) · **Depends
on:** P1 (attested stamps, merged).

## What this decides

Today a spec's or ADR's approved text can be corrected in one place only: inside a plan, as a
`:amends` spec, where `spec-inject` checks that the plan's task wrote a dated `AMENDED` block that
cites the plan (`references/spec-lifecycle-actions.md` → *Spec roles*). Outside a plan there is no
flow, no format check and nothing for ADRs, so a correction found in a review, an audit or a later
session is either a silent rewrite of approved text or not made at all, and the doc is stamped
instead. And inside a plan, `spec-inject` puts every spec task at the end of its chunk, after the
code, so a target spec's changed behaviour is written (if at all) after the code that changed it.

This change adds:

1. **`amend`** — a skill action, backed by a small verb, that writes one dated `AMENDED` block into a
   named section of a spec or an ADR, citing a record of why, and records the doc as edited.
2. **`spec-inject --phase=plan --spec-first`** — an option that injects, at the start of each chunk,
   a task that writes the chunk's changed behaviour into its target specs before any code task runs.
   The end-of-chunk spec task stays, for status. `spec-verify` checks that the promised blocks landed.

## Why

The owner's view: ADRs and specs lead the code in spec-driven development. P1 makes a no-edit stamp
of a moved doc explain itself, and P3 retires finished docs; neither gives a way to *change* approved
text on the record. Without one, the honest options are a rewrite (history lost: the reader cannot
tell what the decision said before) or an attested stamp that says "still true" when it is not. The
owner ruled on 2026-12-09 that P1 and P3 do not cover this symptom.

The evidence for spec-after-code order is the weakest of the program's four mechanisms (12-08
handoff, *Re-measuring*). That argues for spec-first as an option first, not a new default.

## Goals, non-goals, anti-goals

**Goals.**
- A correction to approved text outside a plan has one supported, recorded shape: the same dated
  `AMENDED` block a plan writes, citing what drove it, so the existing landed-check reads it.
- An amend is an edit: its `update-index` re-baselines the doc and drops any `attested` object (P1).
  It never takes `--unchanged-because`, and is never reported as attested.
- On a claims host, an amend that changes what a claimed sentence means is a `DOC-STALE` ruling
  outside a plan, recorded through the existing Direction protocol, never around it.
- A plan can put the spec change before the code that changes it, and the verify step can tell that
  the promised spec change landed.

**Non-goals.**
- Superseding a whole doc (`Supersedes:` / `Superseded by:` and P3's `archive` stay as they are).
- Proving the amended text is true (spec claims' job).
- Checking the commit order of the spec edit and the code (the plan's task order is the mechanism;
  history order is not verified).
- Changing the hooks' stale messages to offer `amend` (P1 just rewrote them and P5 is changing the
  hooks; a later change can add the route).
- Any CI workflow running `amend` (no `--allowedTools` grant).

**Anti-goals.**
- An amend that rewrites the original sentence in place: the block appends, the old text stays.
- A second amendment syntax beside the plan's: one block shape, one landed-check.
- A spec-first default that adds tasks to every consumer's plans before the option has been used.
- An amend used to reverse an ADR's decision (that is a new ADR that supersedes it; see decision 1).

## The block

Unchanged from today's in-plan shape, with a second citation form for a record outside a plan:

```markdown
> ⚠️ **AMENDED 2026-12-09 — <what changed>.** Recorded in `<record>`. <the corrected statement,
> one or more `> ` lines>
```

- In a plan the first line keeps `Landed by `<plan path>` Task <N>.` (unchanged).
- Outside a plan it reads ``Recorded in `<record>`.``, where `<record>` is a repository path (an
  issue doc, a ledger item, an ADR, a plan) or a URL (a pull request). It is required: an amendment
  with no recorded reason is the silent reconciliation the program exists to stop.
- The existing landed-check (`awk … | grep -F '<plan-or-record>'`) passes on both forms unchanged,
  because it matches any dated block in the section and greps the whole block for the citation.
- On a ledger host, a `<record>` that is a plan path is read as an amendment pointer by `ledger
  upkeep` exactly as a plan citation is today; nothing changes there.

## `doc-tools.sh amend` (the verb)

```
amend <doc> --section "<heading line>" --what "<summary>"
      (--cite <record> | --landed-by <plan path>:<task>)
      [--body -] [--date YYYY-MM-DD] [--dry-run] [--json]
```

**Approved text** (used throughout): a spec at `Approved`, `Implemented` or `Active`; an ADR at
`Active` (or `Accepted`). `Draft`, `In Review` and `Proposed` are not approved: their text is edited
directly, with no block.

- Inserts one block at the **end** of the named section (before the next heading of the same or a
  higher level, outside fenced code; subsections belong to the section, as the landed-check reads
  them). The body comes from stdin with `--body -`, else the block is the first line alone.
- Refuses (exit 1, nothing written): the doc not in the index; its `doc_type` not `spec` or `adr`;
  its status not approved (the message says to edit the text directly);
  the section heading not found, or found more than once; the doc's status terminal for its type
  (P3's per-type list, plus `superseded` / `deprecated`); a `<record>` path that does not exist in
  the working tree (a URL is not checked); `--what` or `--cite` empty or holding a newline.
- After writing, runs the same code path as `update-index <doc>`. The doc's `content_hash` changed,
  so it is an edit: re-baselined, `attested` dropped. The verb accepts no `--unchanged-because`
  (exit 2, usage).
- `--dry-run` prints the block and where it would go, writes nothing.
- Prints one line (`amended <doc> § <heading>`), or with `--json` an object
  `{doc, section, date, cite, line}`. Exit 0 done, 1 refused or failed, 2 usage (doc-tools' regular verbs, as `archive`).
- bash 3.2 and jq 1.6; the section scan is an awk program that treats fences as the landed-check does.

`--cite` and `--landed-by` are mutually exclusive, and one is required (exit 2 otherwise).
`--landed-by <plan>:<task>` writes the in-plan form (``Landed by `<plan>` Task <task>.``); its plan path
must exist. The plan's `:amends` tasks and spec-first's Task N.0 use it. The landed-check is unchanged.

## The `amend` action (the skill flow)

`/doc-superpowers amend <doc> [--section "<heading>"] [--cite <record>]`

1. Read the doc and its index entry; refuse a doc the verb would refuse, with its reason.
2. **Which change is this?** Show the boundary and route:
   - Not approved yet (`Draft`, `In Review`, `Proposed`) → edit the text directly; no block.
     Then `update-index`.
   - The change reverses or replaces what an ADR **decided** (its `## Decision` no longer holds) →
     not an amend: a new ADR that supersedes it (Safety Rules: the user's yes, then `archive` when
     the old one is terminal). See decision 1.
   - The whole doc is replaced → supersede, not amend.
   - Otherwise (a correction, a clarification, a narrowed scope, a consequence learned, a value
     that changed with the decision still standing) → amend.
3. **Claims host** (`docs/spec-claims/` exists) and the section holds a claim anchor whose sentence
   the amendment changes: follow the Direction protocol outside a plan — the default presumption is
   `CODE-DIVERGES`, so ask the user which direction; for `DOC-STALE`, write the block, the claim's
   new `states` (and `quote_occurrence` when the block re-quotes the sentence) and a ruling with
   `record` = the amend's `<record>`, which must then be a repository path (a claims ruling's
   `record` must be an existing repo path, V6: a URL is refused here, not relaxed in V6), `by` = the user (checked against
   `doc_stale_outside_plan_requires` when the host sets it). For `CODE-DIVERGES`, do not amend.
4. Draft `--what` and the body from the user's words; show the block and its place (`--dry-run`);
   on the user's yes, run the verb. In a CI run nobody answers: report the proposed block, write
   nothing.
5. Report the line the verb printed, and that the doc was recorded as edited.

`review-pr`, `audit` and `update` gain one line each: a finding that approved text is wrong offers
`amend` as the fix, next to supersede.

## Spec-first order (`spec-inject --phase=plan --spec-first`)

Opt-in (decision 3). With the flag, the plan phase adds, at the **start** of each chunk, before its
first task:

```markdown
### Task N.0: Write this chunk's spec changes first

**Target specs this chunk's tasks touch** (planned files ∩ each spec's `code_refs`, at inject time):
- {spec-path} — status at plan time: {status}

- [ ] **Step 1:** For each spec above, read the sections this chunk's tasks change. If the chunk
  changes behaviour the spec states: not approved, edit the text directly; approved, write a
  dated `AMENDED` block that cites this plan
  (`Landed by `{plan-path}` Task N.0.`), with `doc-tools.sh amend … --landed-by {plan-path}:N.0`.
  If it changes nothing the spec states, write "no stated behaviour changes" under this step.
- [ ] **Step 2:** Record each spec and section you changed in the **Spec changes** list below; the
  end-of-chunk task and `spec-verify` check them.
- [ ] **Step 3:** Commit the spec changes before any code task of this chunk.

**Spec changes:**
- (filled in by Step 2: `{spec-path}` — `{section heading}`)
```

- **Which specs:** target specs (`:target`, or unsuffixed) whose `code_refs` meet the files the
  chunk's tasks list (`**Files:**` lines, as `superpowers:writing-plans` writes them), by the index's
  path-segment rule. A chunk with none gets no Task N.0. Constraint and `:amends` specs never appear
  (an amendment already has its own task).
- **End of chunk:** `Task N+1` keeps its four steps and gains one check before Step 1: each entry in
  Task N.0's **Spec changes** list passes the landed-check (an approved spec) or, for a spec that
  was not approved, the spec file differs from the branch base (`git diff --quiet <merge-base> HEAD
  -- <spec>` exits 1; the merge-base is resolved as `spec-inject --phase=execute` resolves it); a
  miss is reported before status is touched.
  Step 4's `update-index` then sees an edit, so no reason is asked; it is never attested.
- **Claims host:** the block appends and leaves the claimed sentence in place, so the claim still
  anchors; the chunk's claims gate (Task N+1g) finds the old `states` red and Step 3 rules it
  `DOC-STALE` against `chunk-{C}.json` exactly as today. No new claims rule.
- **`spec-verify --mode=post-execute --plan`:** reads every Task N.0's **Spec changes** list and runs
  the same check (landed-check for an approved spec, the base diff for one that was not); a miss is
  a FAIL ("spec-first change not landed"). Review
  mode reports it as a P1 finding. Without `--plan` there is nothing to read: no check, no WARN.
- `spec-inject --phase=execute` is unchanged.

## Tests

- **doc-tools suite:** the verb's insert (end of section, subsections, fenced `#` lines, the last
  section of the file), each refusal, `--dry-run` writes nothing, `--json`, usage errors.
  **Never attested (P1):** an entry with an `attested` object in force, refs moved, then `amend` →
  the entry's `content_hash` changed, `attested` absent, `check-freshness` reports it current and
  not attested, `attested --range` lists nothing for it; `amend … --unchanged-because x` exits 2 (usage).
  The landed-check one-liner from the reference passes on the verb's output in both citation forms.
- **spec-status-model suite:** SKILL.md's new action, routing and usage lines; the reference's new
  sections and the `--spec-first` and `amend` flags read from the code; the help text limits.
- **Evals:** one eval for `amend` (fixture: an approved spec, a stale section, an issue doc as the
  record) and one for `spec-inject --spec-first` (fixture: a two-chunk plan, one target spec).

## Docs touched

`references/spec-lifecycle-actions.md` (*Spec roles* gains the standalone form; the plan phase gains
`--spec-first`; spec-verify gains its check), `references/spec-lifecycle-protocol.md` (the amend flow
outside a plan, one paragraph), `references/doc-spec.md` (ADR and spec templates: when to amend and
when to supersede), SKILL.md (Quick Reference, Usage, routing, an `amend` section, the spec routing
line), `scripts/help/claims.txt` or `overview.txt` (one line), README, CLAUDE.md (Commands, Key
Files, counts), `docs/workflows/doc-superpowers.md` if its action list names every action.

## Calls made in the design (the builder check's questions, settled here)

- What "approved" means: defined once under the verb; the verb refuses unapproved docs, so the
  boundary is in code, not only in the prompt.
- A URL `--cite` is fine for the verb, but on a claims host a `DOC-STALE` ruling needs a repo path
  (V6 unchanged).
- A spec-first change to a not-yet-approved spec is checked by a diff against the branch base, not
  by a recorded text snapshot.
- `--cite` and `--landed-by` are mutually exclusive.
- Final review (2026-12-10): the unapproved-spec check diffs Task N.0's recorded commit, not the branch base, which passed vacuously after Draft → In Review.

## Owner decisions (answered 2026-12-09, not reopened)

Answers: 1 — ADRs are amended for corrections that leave the decision standing; a reversed
`## Decision` is a new superseding ADR. 2 — a small `doc-tools.sh amend` verb plus the skill flow.
3 — opt-in `--spec-first`. 4 — `--cite` required, or `--landed-by`; the two are mutually exclusive.
The recommendations and alternatives as they were put:

1. **May ADRs be amended, or only superseded?** Recommended: amended, for a correction that leaves
   the decision standing (a fact, a consequence learned, a narrowed scope, a value that changed);
   superseded when `## Decision` no longer holds. Alternatives: supersede only (ADR purity; every
   small correction becomes a new ADR and the old one goes terminal, so most corrections will be
   stamped instead); amend anything (decision history hidden inside blocks).
2. **Verb or skill-only flow?** Recommended: a small verb plus the skill flow. The verb makes the
   block shape, the section placement and the "never attested" rule mechanical and testable, and
   in-plan amendments can use it. Alternative: skill-only (no shell code; the format and the
   index step rest on the prompt, and the P1 test can only test `update-index`).
3. **Spec-first default or opt-in?** Recommended: opt-in `--spec-first` this release; revisit as a
   default once a consumer has run it. Alternative: default on for target specs at `Approved` /
   `Implemented` / `Active` only, with `--no-spec-first` (leads the code by default, but adds a task
   to most consumers' plans on the weakest evidence of the four mechanisms).
4. **Citation outside a plan required?** Recommended: required (`--cite`, a path or URL).
   Alternative: optional, with the block carrying a free-text reason (easier, but unrecorded).
