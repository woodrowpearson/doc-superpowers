# Doc truth: four upstream fixes, handoff for the session after the account switch

**Written:** 2026-12-08, from a root-cause brainstorm with the owner. **Status:** not started; deferred by the owner
until the next account switch.

**How to run it.** The receiving session coordinates: it starts one child session per project below (each in its own
worktree of this repository, `context: fresh`, with the project's section of this file as its brief). Each child
runs the full superpowers flow end to end: `superpowers:brainstorming` (design doc in
`docs/superpowers/specs/`, the owner approves it), `superpowers:writing-plans`,
`superpowers:subagent-driven-development`, `superpowers:finishing-a-development-branch` (draft PR). Follow the
waves in *Sequencing*. Decisions the owner has already made are marked **Decided**; do not reopen them.

## Why

The owner's view: ADRs, specs and the diagrams drawn from them are the cornerstone of spec-driven development in the
projects that use doc-superpowers. Two symptoms undermine that:

1. Docs whose code changed are stamped current (accurate) when they are not. This hits ADRs, specs and diagrams.
2. Terminal documents (superseded records, closed or fixed items, finished plans) are rarely archived, so search and
   agents keep being pointed at them. Code is not always tied to the docs that govern it, so a code change does not
   reach those docs. Sometimes the spec follows the code instead of leading it.

## What was measured (2026-12-08)

The owner's two consuming projects, origin/main over 60 days, read-only. Here they are **consumer 1** (relies on
doc-superpowers' own tooling only) and **consumer 2** (a much larger index, with its own archive script and its own
coverage hook). Their names and numbers stay out of this repository; the owner has them locally. The method is
reproducible with [`2026-12-08-doc-truth-measure.py`](2026-12-08-doc-truth-measure.py) (see *Re-measuring*).

The two consumers use the same tool and fail in opposite directions:

- **Consumer 1 stamps without editing.** Most stamps on docs that were already stale, made with no change to the
  doc's text, came in bulk "make the stale docs true again" PRs of ten or more docs. A larger number were made in the
  same PR that changed the doc's code, again without touching the doc. A spot check found an ADR stamped after
  one of its refs (a Dockerfile) changed. The ADR may still be true, but nothing records that anyone checked. About a
  quarter of the code files changed in the window are covered by no living doc, so those changes never mark
  anything stale. Almost nothing is archived or deprecated.
- **Consumer 2 almost never stamps without editing, and pays for it in neglect.** Hundreds of living docs are stale
  at once, ADRs and specs included. Its own scripts archive terminal docs and deprecate them in the index (over a
  thousand). Its own pre-commit hook indexes new docs. Under 1% of its changed code is uncovered. It does not
  install doc-superpowers' git or Claude hook tiers at all: on its index, v3's pre-commit took 80–280 s.
- **A diagram case.** A consumer's architecture doc was stamped current the day after an edge in front of the
  service was built. The doc's diagram still drew no edge. The edge was recorded in another doc, and the infrastructure
  lives outside the code paths the diagram's doc lists. Nothing connects the two docs.

## Mechanisms (all in this repository)

1. **A stamp is not a check.** `update-index` (`scripts/doc-tools.sh` `cmd_update_index`, at line 4801 on 3.21.0)
   resets the baseline and stamps `last_verified` whether the doc was rewritten, read and found true, or not read at
   all. Its report already tells `Refreshed` from `Re-verified`, but nothing is stored. SKILL.md (lines 158, 206)
   says to run it only after reading the doc, and nothing enforces that. Every place that reports staleness offers
   it as the way out: `scripts/hooks/git/prepare-commit-msg:188`, `scripts/hooks/claude/post-commit-sync.sh:157`,
   `session-summary.sh:122`, `pre-commit-gate.sh:262`, and the strict CI failure in
   `scripts/hooks/ci/doc-superpowers-steps/freshness-check.sh:178`.
2. **Freshness follows only the listed code paths.** A doc goes stale only when one of its `code_refs` changes
   (`check-freshness`, SKILL.md line 212). Code covered by no doc changes silently, and nothing reports it. No
   doc depends on another doc: a newly accepted ADR, or a fact recorded in another doc, never marks a diagram or a
   spec stale. Diagram PNGs are not index entries.
3. **No archive verb.** Archiving is `git mv` + `move-entry` + `deprecate-entry` by hand, with the user's yes
   (SKILL.md lines 192, 206, 487), and only inside `update` / `sync`. Nothing finds terminal docs. doc-search hides
   only `deprecated`, `superseded` and `archived` statuses and `docs/archive/` (`search/src/doc_search/config.py:53`,
   `corpus.py:201`), so a `fixed` / `closed` / `completed` item or plan stays in default results.
4. **Amending only exists inside a plan.** The `:amends` role (`references/spec-lifecycle-actions.md` lines 50–67,
   SKILL.md line 603) works only inside `spec-inject` / `spec-verify`. ADRs have nothing like it. `spec-inject` puts
   each spec-update task at the end of its chunk (`spec-lifecycle-actions.md` line 186), after the code. The evidence
   for this mechanism is the weakest of the four (see *Re-measuring*, last bullet).

## The projects

### P1 — A "current" stamp shows its evidence

**Decided (owner, 2026-12-08): approach A.** When `update-index` re-baselines a doc whose code moved since its last
baseline while its own text did not change, it refuses unless given a reason (working name
`--unchanged-because "<reason>"`).
- The entry stores the reason, which refs moved (old → new oid) and that the stamp was a no-edit one.
- `check-freshness` reports such a doc as current *attested*, distinct from current.
- The PR freshness check (`doc-freshness-pr`) and `review-pr` list every attested stamp in the range with its reason,
  so a reviewer can disagree.
- Above a batch limit, attested stamps need an explicit flag: clearing a whole stale list stays possible, but
  deliberate.

Rejected: B, refusing every no-edit stamp (agents game it with meaningless edits, and it forces churn on ADRs that
didn't change). Also rejected: C, letting only spec claims verify (opt-in, so nearly everything would read
unverified).

Left for the child's brainstorm and design:
- Field names and shape, and whether this needs index `schema_version` 4.
- "Text did not change" means `content_hash` equals the recorded baseline. Decide the case where the doc changed
  earlier but its baseline was never reset.
- The merge driver (`scripts/merge-doc-index.sh`): the new fields belong to the verification record that R7 merges
  as one unit (see its header comment).
- The batch limit's default and the flag's name.
- What attested looks like in `status`, `check-freshness` JSON, doc-search's `status` / search header (optional),
  the hooks' messages (stop offering a bare re-verify as the way out) and the strict CI message.
- Writers that legitimately re-baseline unread text need a rule: `init` step 12 (docs just written: they are edits)
  and `index-resolve`'s cite re-record (an edit of cite lines). Make sure neither needs a reason.
- An attested stamp is not a claims verdict. Keep the two apart in the wording (SKILL.md line 158).

Done:
- The verb, the schema, merge-driver cases and the CI and `review-pr` surfacing, with tests in the matching suites.
- `references/`, `scripts/help/`, SKILL.md and README updated.
- The test counts in CLAUDE.md, which is the only place they live.
- A release.
- After release, `measure.py` on a consumer separates attested stamps from edited ones.

### P2 — Code coverage and doc-to-doc links

Two parts. The child's brainstorm decides whether they ship together.

- **Coverage.** Report the code a change touches that no living doc covers. For example, a `check-freshness`
  option or a new verb over `--range <base>...HEAD`, surfaced in `doc-freshness-pr` and `review-pr` (report-only by
  default, strict as an option). Separately, consider upstreaming consumer 2's pattern of indexing new docs at commit
  time: its large untracked-doc count shows docs left out of the index entirely.
- **Doc links.** A doc can depend on another doc, so that an ADR or spec changing marks the diagrams and docs drawn
  from it stale. Candidate shapes for the brainstorm, the owner to pick:
  - allow doc paths as ordinary `code_refs`. This is the cheapest, but the `code_refs` rule in SKILL.md line 374 and
    `init` assume code.
  - a separate field (working name `derives_from`) recorded with the source doc's content id, the way `code_oids`
    are, and reported as its own reason (`sources_changed`).

  Facts that live outside the repository (infrastructure built by hand) can only be caught through the doc that
  records them, so the link is the mechanism for them too.
- **Diagrams.** The `diagram` verbs already pair each Mermaid block with its PNG. Consider reporting a PNG whose
  source changed since it was rendered.

Depends on P1, because both change the index entry and `check-freshness`. Start after P1 merges.

### P3 — An archive verb for terminal documents

A `doc-tools.sh archive` verb (and the matching skill flow) that finds docs whose status is terminal for their doc
type, then moves each into `docs/archive/<type>/` with `move-entry --stdin` and `deprecate-entry`. It lists
by default and moves only with an explicit apply flag. Moving needs the user's yes under the Safety Rules, so the
skill shows the list first. Consumer 2's own archive script is the prior art: a status trigger per doc type, one
`move-entry --stdin` batch, then `deprecate-entry`, never a direct index write.

Left for the brainstorm:
- The terminal statuses per doc type. An `Implemented` spec is living, not terminal. A plan whose work landed,
  or an issue that is `fixed` or `closed`, is terminal.
- Whether doc-search's default `terminal_statuses` should widen to match, so that items not yet moved are hidden
  too.
- Where it runs: an `update` / `sync` step, a report in the scheduled freshness workflow, a hook notice. Never an
  unattended move.
- How it treats work-ledger items, which have their own status vocabulary (`references/ledger.md`).

Independent of P1 and P2.

### P4 — Amending ADRs and specs, and spec-first order

Start the brainstorm by asking the owner whether P1–P3 already cover the symptom. If not:
- a standalone amend flow (skill action, possibly a verb) that writes the dated `AMENDED` block outside a plan,
  for specs and ADRs. Whether ADRs may be amended or only superseded is the owner's call.
- a spec-first option in `spec-inject`: a task at the start of a chunk that writes a target spec's changed
  behaviour before the code, with the end-of-chunk task kept for status.

Depends on P1 (an amend is an edit, so its stamp is never attested). Start after P1 merges.

### Observed, not yet a project

- **Hook cost on large indexes.** Consumer 2 does not install the git and Claude tiers because pre-commit took
  80–280 s on its index, so none of the reminders reach it. Ask the owner whether this becomes P5.
- **doc-search memory.** In flight separately: the shared daemon runs the cloud leg on top of the local indexes.
  It has its own session and branch, started 2026-12-08. Not part of this handoff.

## Sequencing

- **Wave 1:** P1 and P3 in parallel. Their code barely overlaps (P1: `update-index`, `check-freshness`, the merge
  driver, the freshness CI step. P3: a new verb and doc-search config). Both touch SKILL.md, `scripts/help/`,
  RELEASE-NOTES.md and the CLAUDE.md counts, so the second to merge rebases.
- **Wave 2:** P2 and P4, each started after P1 merges. They overlap only in the shared files above.
- **Releases:** one minor release per project unless the owner bundles them. None is a security release (CLAUDE.md
  → Versioning).

## Constraints for every child

- **No consumer content in this repository's history.** No project names, record codes, paths or measured numbers,
  in files, commit messages or GitHub text. Fixtures and examples are invented. Before every commit or PR, check the
  diff and the message by hand.
- bash 3.2 and jq 1.6 compatible. Run `bash scripts/check-ci.sh` before the PR.
- After changing `doc-tools.sh` or a CI helper, run `bash scripts/hooks/install.sh install --ci` and commit what it
  writes.
- Versions only through `bump-version`.

## Re-measuring

`python3 -I docs/plans/2026-12-08-doc-truth-measure.py <repo> <days> <out.json>`. Read-only. It walks origin/main's
first-parent commits that touch `docs/.doc-index.json` and reports:

- **Stamp classes.** Each entry whose `last_verified` changed is one of: `E-doc-edited`, `S-stamp-on-stale` (no edit,
  a ref already differed from its baseline at the parent), `S-stamp-same-commit-as-code` (no edit, the same merge
  changed a ref), or `V-reverify-nothing-moved`. Counts are split by doc-type group and by batch size.
- **Coverage.** Code files changed in the window that no living doc's `code_refs` covers.
- **Terminal docs** that search would still return.
- **An order-of-operations count.** This one is coarse: it pairs each ADR or spec with commits touching its refs and
  asks whether the spec changed within 14 days before or after. Rank nothing on it alone.

For the current stale counts, run `bash scripts/doc-tools.sh check-freshness --tree origin/main` from the consumer's
root. It is read-only.
