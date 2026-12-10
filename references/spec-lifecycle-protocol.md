# Spec Lifecycle Protocol — Integration Guide

Reference for wrapper skill authors integrating doc-superpowers spec lifecycle actions into their pipelines. doc-superpowers actions are context-agnostic composable primitives — they have zero knowledge of what wrapper skill invokes them.

## Lifecycle Overview

5 pipeline interception points mapped to 3 actions:

| Pipeline Point | When | Action | Mode | With claims enabled |
|---|---|---|---|---|
| Post-brainstorm | Design doc written | `spec-generate` | — | Also writes claim stubs (`unbuilt`, tracker = the design doc) for each requirement / decision it generates |
| During plan | Implementation plan being written | `spec-inject` | `plan` | Also injects a `Claims gate (chunk N)` task in each chunk, before its spec-update task, and a `Final claims gate` task before the finalize tasks; each implementation task carries `**Claims:** <ids>` or `**Claims:** none — <reason>` |
| During execute | After each plan chunk completes | `spec-inject` | `execute` | The chunk gate is the plan's `Claims gate (chunk N)` task (`claims gate`), run by the orchestrating agent: every red claim is reconciled (Direction protocol) before the next chunk starts, and `chunk-<n>.json` records the verdicts; this phase reports them |
| Pre-finish | All tasks done, before merging | `spec-verify` | `post-execute` | The final gate, `claims attest --final`: every chunk has a record (matched by patch-id), every claim the plan names re-runs at HEAD, every ruling appears in a record, and the amendment batch is emitted; whether a target may reach `Implemented` is **Spec Status Model → R5** (`spec-lifecycle-actions.md`) |
| During review | Alongside other review participants | `spec-verify` | `review` | Adds the claims verdict for the test claims of every runner whose `paths` match a changed file (`claims run --planes-of`), and `claims validate --all`'s V9 items |

Claims are enabled when `docs/spec-claims/` exists. Two of the points then become **gates with recorded verdicts** — the chunk gate writes `chunk-<n>.json` and the final gate `final.json` — and review adds a claims verdict that records nothing. The per-chunk gate is a plan task, so it runs on every execute path, including one that never re-enters the wrapper. Without `docs/spec-claims/` the right column does not apply and every action behaves as described below.

**With the work ledger on** (`docs/ledger/config.json`; `references/ledger.md`), the *During plan* point does two more things, independent of claims: `spec-inject --phase=plan` pastes `ledger sweep --plan <plan>` into the plan as a `## Related work` table for the author to mark, and gives each chunk a `Ledger notices (chunk N)` task that runs `ledger notices --gate` before the next chunk starts (`spec-lifecycle-actions.md` → Plan Phase, steps 1c and 2c). A wrapper makes no extra call: the gate is a plan task, run on every execute path. Without the config neither is injected.

```
Design doc ──→ spec-generate ──→ formal SPEC-{CAT}-NNN files
                                      │
Plan doc ──→ spec-inject (plan) ──→ plan + spec maintenance tasks
                                      │
Chunk done ──→ spec-inject (execute) ──→ spec status updates / drift flags
                                      │
All done ──→ spec-verify (post-execute) ──→ compliance report (PASS/FAIL)
                                      │
PR review ──→ spec-verify (review) ──→ freshness + coverage findings
```

## Action Reference

### spec-generate

**Input:**
- `--design-doc=<path>` — Path to the narrative design spec

**Output:**
- N formal `SPEC-{CAT}-NNN-{slug}.md` files in `docs/specs/`
- Updated `.doc-index.json` entries
- Updated `docs/specs/README.md` index
- Modified design doc with `Generated Specs` section appended
- Updated CLAUDE.md (if new directories or commands were bootstrapped)
- Updated README.md (if new actions or features were added)
- List of generated spec paths (for downstream `--specs` parameters)

**Prerequisites:**
- Design doc must exist (committed or not: it is read, never indexed)
- `docs/specs/` is bootstrapped when missing (mkdir + template + README)
- `references/doc-spec.md` must be accessible (for spec template)

**Error handling:**
- Missing design doc → error with path suggestion
- No `docs/specs/` directory → bootstrap it (mkdir + create template + README)
- No `.doc-index.json` → created from the new specs' mapping lines by `doc-tools.sh build-index` (only when no index exists; it refuses empty input). An existing index gets them through `add-entry`.

---

### spec-inject

**Input (plan phase):**
- `--phase=plan`
- `--plan=<path>` — Path to the implementation plan
- `--specs=<paths>` — Comma-separated paths to governing specs. Each path may carry an optional role suffix — `<path>:target` or `<path>:constraint`, or `<path>:amends` — declaring whether the work is expected to advance that spec, leave it untouched, or correct what it says. The injected tasks carry each explicit marker verbatim; unsuffixed paths are recorded `infer` and resolved by intersecting changed files with the spec's `code_refs` at execution time. That inference never yields the amendment role, which is explicit-only.

The plan-phase `--plan` is also consumed by the amendment tasks it injects, which cite it so the landed-check can attribute a block to this plan.

**Amendment blocks** (the contract a wrapper's plan and the spec share): a dated blockquote in the amended section, `> ⚠️ **AMENDED YYYY-MM-DD — <what changed>.** …`, whose `> ` lines include ``Landed by `<plan path>` Task <N>``. Put the citation on the block's first line (the current layout); a citation on any later line of the same block — the earlier layout put it last — is accepted too. A citation outside the block (a following paragraph), or a block in another section, does not count. The landed-check that enforces this is defined once in `spec-lifecycle-actions.md` (**Spec Status Model → Spec roles**).

**Output (plan phase):**
- Modified plan document with spec maintenance tasks appended to each chunk. Injected tasks are status-aware and scope-aware: they read a spec's current `Status` before writing, carry the caller's explicit role markers, and resolve an unmarked spec as target vs. constraint at execution time. Constraint specs are never written, and neither are exempt-status specs. A spec passed `:amends` additionally gets one `Task N+1a`, in the chunk whose task writes its dated `AMENDED` block, that verifies the block landed in its section and cites this plan; that task writes no `Status`, no Implementation Notes and no `code_refs` — amendment specs are never advanced.

**Input (execute phase):**
- `--phase=execute`
- `--specs=<paths>` — Paths to governing specs, each with an optional `:target` / `:constraint` / `:amends` role suffix
- `--plan=<path>` — Optional. Tells the phase whether the plan carries injected spec tasks — then they are the chunk's one writer and this phase only reports — and enables the amendment landed-check to attribute a block to this plan; without it the check degrades to block-present and reports the citation as unverified.

**Output (execute phase):**
- Updated spec files (status `Draft` → `In Review` only, Implementation Notes, `code_refs` via `set-code-refs`) if aligned and this phase is the chunk's writer
- Deviation flags if drifted (what spec says vs. what code does)

**Prerequisites:**
- Governing specs must exist (output of `spec-generate`)
- `.doc-index.json` must exist with entries for governing specs
- For plan phase: plan document must exist
- For execute phase: code changes must be committed

**Error handling:**
- Missing governing specs → warning listing missing paths
- No `.doc-index.json` → error: no index exists — run `spec-generate` (it creates one from the new specs), or `doc-tools.sh build-index` for existing docs
- Plan without chunk boundaries → fall back to `### Task N:` headings

---

### spec-verify

**Input (post-execute mode):**
- `--mode=post-execute`
- `--specs=<paths>` — Paths to governing specs, each with an optional `:target` / `:constraint` / `:amends` role suffix
- `--design-doc=<path>` — Path to original design doc
- `--plan=<path>` — Optional. Required for a full amendment check (the block must cite this plan); without it the check degrades to block-present with `WARN: amendment citation unverified (no --plan)`

**Output (post-execute mode):**
- Structured compliance report with PASS/FAIL verdict (includes CLAUDE.md and README.md currency check, and every `:amends` spec's landed-check)

**Input (review mode):**
- `--mode=review`
- `--changed-files=<paths>` — Files changed in the PR/branch
- `--specs=<paths>` — Optional. Governing specs with their role suffixes; needed for the amendment finding
- `--plan=<path>` — Optional. Lets the amendment check attribute a block to this plan

**Output (review mode):**
- Review findings in standard doc-superpowers severity format — no verdict; an amendment that did not land is a **P1 Amendment not landed** finding

**Prerequisites:**
- `.doc-index.json` must exist with `code_refs` populated
- For post-execute: governing specs must exist
- For review: changed files list must be provided

**Error handling:**
- Missing `.doc-index.json` → error: no index exists — suggest `init`, or `doc-tools.sh build-index` for existing docs
- No governing specs found → finding: "No formal specs govern this implementation"
- No changed files match any `code_refs` → report: "No spec-governed files changed"

---

## Direction protocol

This protocol applies to claims-enabled projects (`docs/spec-claims/` exists). Without claims, the wiring below is unchanged, and the three directions are offered as a recommended framing for the question put to the user.

When a doc and the code disagree, neither side is edited until the direction is ruled and recorded. The disagreement may be a failing claim, an edit to a claimed quote or `states`, a configuration conflict (the configuration extension, `references/spec-claims.md`), or a mismatch found by any audit or review.

| Direction | Meaning | What changes |
|---|---|---|
| `CODE-DIVERGES` | the doc is the intent | the code is fixed, or the claim goes `diverged` with a tracker |
| `DOC-STALE` | the approved text was wrong or incomplete | the doc's normative text (dated `AMENDED` block) and the claim's `states`; the ruling records why — an implementation finding, a later decision. "The code is what runs" is evidence of behaviour, never of intent. |
| `RETIRE` | the decision is withdrawn | the claim is `retired`; the sentence is struck or removed |

The ruling is recorded on the claim in its sidecar (`docs/spec-claims/<DOC-ID>.json`): `date`, `direction`, `by`, `record` and `reason` (`reason` is required for `DOC-STALE` and `RETIRE`).

**Deviation is expected; an unreconciled deviation is the failure.** No plan or spec is perfect. Inside a plan, the chunk gate is where deviations are reconciled, with the full context and no presumption. **Outside a plan** (an audit, a review, a later session), nobody recorded a reason to depart from approved text, so the default presumption is `CODE-DIVERGES`.

**Amending outside a plan.** `amend` (the skill action, through `doc-tools.sh amend`) writes a dated `AMENDED` block into approved text outside a plan, citing a record. When the section holds a claim anchor whose sentence the amendment changes, the amend goes through this protocol, never around it: the presumption is `CODE-DIVERGES`, so ask the user which direction. For `DOC-STALE`, write the block, the claim's new `states` (and `quote_occurrence` when the block re-quotes the sentence) and a ruling whose `record` is the amend's `<record>` and whose `by` is the user (checked against `doc_stale_outside_plan_requires` when the host sets it); that `record` must be a repository path, so a URL is refused here (V6 is unchanged). For `CODE-DIVERGES`, do not amend.

**Policy** (`docs/spec-claims/config.json` `policy`, host-set; doc-superpowers ships the defaults in brackets):
- `in_plan_ruling_requires_gate_record` [`true`] — a `DOC-STALE`/`RETIRE` ruled at a gate is valid only when its `record` is a gate record (`docs/spec-claims/gates/<plan-stem>/chunk-<n>.json` or `final.json`) of a plan whose governing specs list that doc as target (an unsuffixed spec counts) or amendment (V6), so the in-plan latitude cannot be obtained by labelling.
- `outside_plan_presumption` [`CODE-DIVERGES`] — the default direction for a deviation found outside a plan. It states the presumption; no check enforces it.
- `doc_stale_outside_plan_requires` [any principal: `null`] — a host may require a named principal (e.g. the doc owner) for `DOC-STALE`/`RETIRE` on approved text outside a plan; the ruling's `by` must then equal it.

Mechanically, a ruling is outside a plan when it is a ruling whose `record` is not a gate record; the gate-record test is structural (the path shape above), never the record's content.

The `by` field names a principal; doc-superpowers records it and checks the `record` path, and makes no claim to verify who ruled.

---

## Integration Patterns

### Wiring into a wrapper skill

At each pipeline point, invoke the corresponding doc-superpowers action. Pass results downstream where needed.

```
Post-brainstorm:
  After design doc committed →
    invoke doc-superpowers spec-generate --design-doc=<path>
    Store generated spec paths for downstream use

During plan:
  After writing-plans produces plan →
    invoke doc-superpowers spec-inject --phase=plan --plan=<path> --specs=<paths>
    (modifies plan in-place — no further action needed)

During execute:
  After each plan chunk completes →
    invoke doc-superpowers spec-inject --phase=execute --specs=<paths> --plan=<path>
    If deviation flags returned → surface to user
    Claims-enabled: a red claim or a flagged deviation → rule the direction (Direction protocol) before editing either side
      — within a plan, at its `Claims gate (chunk N)` task: that chunk's record (chunk-<n>.json) is the ruling's `record`,
      and a reconciliation made outside the gate is a silent reconciliation that keeps `claims attest --final` red

Pre-finish:
  After all tasks, before finishing →
    invoke doc-superpowers spec-verify --mode=post-execute --specs=<paths> --design-doc=<path> --plan=<path>
    If FAIL → surface report to user, let them decide
    Claims-enabled: surface the report and its amendment batch; every unreconciled deviation needs a ruling (Direction protocol)

During review:
  Alongside other review participants →
    invoke doc-superpowers spec-verify --mode=review --changed-files=<paths> --specs=<paths> --plan=<path>
    Merge findings into review report
```

### Standalone usage

All actions are user-invocable outside wrapper skills:

```
/doc-superpowers spec-generate --design-doc=docs/superpowers/specs/2026-03-14-feature-design.md

/doc-superpowers spec-inject --phase=plan --plan=docs/superpowers/plans/2026-03-14-feature.md --specs=docs/specs/SPEC-AUTH-001-oauth-flow.md

/doc-superpowers spec-inject --phase=execute --specs=docs/specs/SPEC-AUTH-001-oauth-flow.md --plan=docs/superpowers/plans/2026-03-14-feature.md

/doc-superpowers spec-verify --mode=post-execute --specs=docs/specs/SPEC-AUTH-001-oauth-flow.md --design-doc=docs/superpowers/specs/2026-03-14-feature-design.md --plan=docs/superpowers/plans/2026-03-14-feature.md

/doc-superpowers spec-verify --mode=review --changed-files=src/auth/oauth.py,src/auth/session.py

/doc-superpowers spec-verify --mode=review --changed-files=src/ui/recents.js --specs=docs/specs/SPEC-UI-041-recents.md:amends --plan=docs/superpowers/plans/2026-03-14-feature.md
```

## Host Project Assumptions

doc-superpowers expects these to exist (or bootstraps them):

| Artifact | Created by | Bootstrapped by |
|----------|-----------|----------------|
| `docs/specs/` directory | `init` action | `spec-generate` (mkdir + template + README) |
| `docs/specs/template.md` | `init` action | `spec-generate` |
| `docs/specs/README.md` | `init` action | `spec-generate` |
| `docs/.doc-index.json` | `init` (`doc-tools.sh build-index`, only when no index exists) | `spec-generate` (same) |
| Spec template in `references/doc-spec.md` | Bundled with skill | (always available) |
| `docs/spec-claims/` (sidecars, optional `config.json`, gate records) | The host — optional: its existence enables claims | Never bootstrapped: without it every `claims` verb is inert |
| Runner adapters (named in `docs/spec-claims/config.json` `runners`) | The host — one small executable per test framework (`references/spec-claims.md`) | Never bootstrapped: reference helpers in `references/spec-claims.md` |
| `docs/ledger/config.json` (and `ledgers.json`) | The host, or `init`'s *Ledger (opt-in)* step (`ledger init --accept`) — optional: its existence enables the work ledger | Never bootstrapped by a spec action: without it every `ledger` verb but `init` is inert |
