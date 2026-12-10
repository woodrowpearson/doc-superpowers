# Spec Lifecycle Actions — Detailed Procedures

Read this file when executing `spec-generate`, `spec-inject`, or `spec-verify`. For routing logic (which action to use when), see the Spec Lifecycle Routing diagram in SKILL.md. For wrapper skill integration patterns, see `spec-lifecycle-protocol.md`.

---

## Spec Status Model — Canonical Transition Rules

**Every action in this file MUST follow this model. Do not restate these rules elsewhere — cite this section.**

### Vocabulary

| Class | Statuses | Automation behaviour |
|---|---|---|
| **Ladder** | `Draft` → `In Review` → `Approved` → `Implemented` | Participate in automated transitions |
| **Exempt** | `Active`, `Deprecated`, `Superseded`, **and any status not listed in the ladder** | Never transitioned by any action |

The exempt class is open-world. A spec carrying an unrecognized status is exempt — leave it alone. Do not treat it as a data-entry error to be corrected, and do not extend automation by enumerating exempt values.

Match statuses case-insensitively and with surrounding whitespace trimmed, so `implemented` and `` `In Review` `` with a trailing space resolve to their ladder values rather than falling into the exempt class. A value that still does not match a ladder status after that normalization is genuinely exempt, and is never silently corrected. `Active`, `Deprecated` and `Superseded` (matched the same way) are sanctioned exempt values, not unrecognized ones; any other exempt value is outside the documented vocabulary and is reported by `spec-verify`'s unrecognized-status line.

### Rules

- **R1 — Read before write.** Parse the spec's current `Status` before assigning any value. Never write `Status` without having read it first.
- **R2 — Monotonic.** Transitions move forward along the ladder only. Never write a status earlier in the ladder than the current value. A regression is always a defect, never an intended outcome.
- **R3 — Open-world exemption.** If the current `Status` is not a ladder value, make no transition, add no Implementation Notes, and make no `code_refs` write. Leave the spec untouched.
- **R4 — Scope-gated advancement.** Advance a spec to `Implemented` only when this work implemented the spec's surface **and** that surface is fully covered.
- **R5 — Claim-gated advancement.** **Claims-enabled projects only** (`docs/spec-claims/` exists): a target spec advances to `Implemented` only when every claim the plan names for it is `built` with a passing verdict at the final gate (`claims attest --final`); with the configuration extension, `gated` also qualifies. `:amends` specs remain exempt from `Status` writes but not from claim checks.

`Approved` needs no special-casing: it sits past `In Review` on the ladder, so R2 alone prevents a `Draft → In Review` step from regressing it.

### Spec roles — implementation target, constraint reference, amendment

A path passed via `--specs` is one of:

- **target** — the work is expected to implement this spec's surface and advance its status.
- **constraint** — the work must respect this spec (e.g. a field allowlist it must not violate) but must **not** advance it.
- **amendment** — the work is expected to correct **what this spec says** while building none of its surface. The spec moves toward reality, or toward a new ruling: its claims about behaviour, presentation, or contract change, and its status does not.

Resolution, in precedence order:

1. **Explicit marker.** `--specs=<path>:target` or `--specs=<path>:constraint`, or `--specs=<path>:amends`. An explicit marker always wins. The suffix is optional — unsuffixed paths remain valid.
   ```
   --specs=docs/specs/SPEC-UI-010-collection-view.md:target,docs/specs/SPEC-API-006-backend.md:constraint,docs/specs/SPEC-UI-041-recents.md:amends
   ```
2. **Inferred.** For an unsuffixed path, intersect the work's changed files (`git diff` against the branch base) with the spec's `code_refs` in `.doc-index.json`, using the index's own path-segment rule: a changed file intersects a ref it equals or lies under (`src/m1/a.js` meets `src/m1` and `src/`, never `src/m10`). The tool computes it: `git diff -z --name-only --no-renames <base>...HEAD | $DOC_TOOLS check-freshness --code-refs-from - | jq --arg s '<spec-path>' '.docs | has($s)'` (`-z`: git quotes no name, so every changed path can match). Non-empty intersection (`true`) → **target**. Empty intersection → **constraint**. Inference never yields **amendment**: an amendment is a claim about what the work promised to write *in the spec*, which no diff of the code can express. The role exists only when the caller declares it.

A spec resolved as **constraint** is never written: no `Status` change, no Implementation Notes, no `code_refs` refinement, no `update-index` call.

A spec resolved as **amendment** is **status-neutral by construction**: an amendment neither completes nor reopens a spec, so R2 and R3 hold exactly as they do for a constraint — no `Status` change, no Implementation Notes, no `code_refs` refinement. Unlike a constraint it *is* written, in one specific way. The correction is recorded inline in the section it corrects, as a dated block that cites the plan that made it:

```markdown
> ⚠️ **AMENDED YYYY-MM-DD — <what changed>.** Landed by `<plan path>` Task <N>. <what the
> section used to assert, what is true now, and why>.
```

Write the citation on the block's **first line**, next to the date (`**AMENDED YYYY-MM-DD` and ``Landed by `<plan path>` ``). The landed-check reads the **whole block** — its dated first line and the `> ` lines that follow it — so a block in the earlier layout, citation on its last line, passes too. A citation outside the block (a following paragraph) does not count.

**The landed-check** is one command. `{section-heading}` is the full heading line of the section the block amends (e.g. `## Design`); `{spec-path}` is the spec; `{plan-path}` is the plan that promised the amendment:

```bash
awk -v h='{section-heading}' '{ sub(/\r$/, "") } /^(```|~~~)/ { f = !f } !f && /^#+ / { n = index($0, " ") - 1; if (s && n <= l) s = 0; if ($0 == h) { s = 1; l = n } } s && !f && /^> .*\*\*AMENDED [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] / { if (b != "") print b; b = $0; next } b != "" && /^>/ { b = b " " $0; next } b != "" { print b; b = "" } END { if (b != "") print b }' '{spec-path}' | grep -F '{plan-path}'
```

It prints the matching block (its lines joined into one) → **PASS**; it prints nothing → **FAIL**. Both stages are load-bearing. The `awk` finds each dated block in that section (its subsections included; a `#` line inside a code fence is not a heading) and joins the block's `> ` lines. The `grep -F` proves the block cites this plan: a bare `grep 'AMENDED 20'` passes vacuously on any spec some earlier work amended, so the citation filter is what makes the check about this plan rather than about the file's history. A block in another section, or a citation outside the block, is not this amendment. The first rule drops a line's trailing carriage return, so a CRLF doc's headings still match. The fence toggle flips on any line that starts with ```` ``` ```` or `~~~`, whatever its length, so a section holding a longer fence that contains a shorter one can end early. The placeholders sit inside single quotes: a heading or path containing `'` cannot be checked this way — report that instead of running a broken command.

`update-index <spec-path>` runs after the edit, because the spec's bytes changed even though its `Status` did not. Whole-doc supersession is a different operation and is unaffected: `Supersedes:` / `Superseded by:` replaces a document, an AMENDED block corrects a passage. Reach for one where the other belongs and the spec's history stops being readable.

**Outside a plan** (a review, an audit, a later session), the same block is written into an approved spec or ADR with `doc-tools.sh amend <doc> --section "<heading line>" --what "<summary>" --cite <record>` (when to amend and when to supersede: `references/doc-spec.md` → *Amending or superseding*). Its first line then reads ``Recorded in `<record>`.`` in place of the plan citation. `<record>` is required: a repository path (an issue doc, a ledger item, an ADR, a plan) or a URL (a pull request). With `--landed-by <plan path>:<task>` instead, the verb writes the in-plan form, ``Landed by `<plan path>` Task <task>.``; an amendment task or spec-first's Task N.0 may use it. The landed-check reads both forms unchanged: put the cited record where it says `{plan-path}`. The verb re-records the doc with `update-index` as an edit, never as attested. It refuses a doc that is not approved (edit the text directly) or is terminal (not amendable), a code fence that never closes, and a record path outside the repository. Exit 0 done, 1 refused or failed, 2 usage.

**Boundary.** *A co-move of a value or line inside a spec the plan `implements` or `constrains` is not an amendment; `amends` is for a spec whose stated behaviour the plan changes and whose surface the plan does not build.* The sentence is phrased in the role names a wrapper's plan frontmatter may use — where such a wrapper maps `implements` onto **target** and `constrains` onto **constraint** — so that its contract and this one can carry one byte-identical boundary test.

**Timing.** Role inference needs the changed-file set, which does not exist during `spec-inject --phase=plan` — nothing is implemented yet at plan-authoring time. So at injection time the explicit marker is the only role signal available, and injected tasks are written as instructions the executing agent evaluates against `git diff` **at execution time**. `spec-inject --phase=plan` never bakes an *inferred* role into the plan text: it copies each explicit marker from `--specs` into the injected tasks verbatim and records `infer` for an unsuffixed path, so an explicit `:constraint` cannot be lost and re-inferred as a target. At per-chunk execution the changed-file set reflects only the chunks run so far, so a spec whose surface lands in a later chunk infers as **constraint** in earlier ones and is skipped; this self-corrects at finalize, when the full range is visible, but it does make the inferred-constraints report noisier mid-plan. An **amendment** has no such timing problem: it is explicit-only, so its marker is available at injection time and is never re-resolved against a diff later.

### Coverage completeness

For a **target** spec, classify how much of its surface this work implemented:

- **Full** — the whole surface is implemented → eligible for `Implemented`, subject to R2.
- **Partial** — the spec has surfaces this work deliberately deferred → hold at `In Review` and record the remaining scope in Implementation Notes. Subject to R2: "hold at `In Review`" means *do not advance to `Implemented`* — never write `In Review` over a later status. A partially-covered spec already at `Approved` or `Implemented` stays exactly where it is.

Coverage is a **target**-only classification. Constraints and amendments have no surface this work was expected to implement, so they are never classified as full or partial and never appear in a coverage verdict.

### Evaluation order

Check in this order; the first rule that blocks a write wins:

1. **Role** — resolved as constraint → stop, write nothing. Resolved as amendment → stop as well: write no `Status`, no Implementation Notes, no `code_refs`. (An amendment's inline block is written by the plan task that performs it, never by the status machinery here; what this file owns for an amendment is checking that the block landed.)
2. **R3** — current status is exempt → stop, write nothing.
3. **R4** — scope and coverage determine the target status.
3b. **R5** — claims enabled and the final gate does not show every named claim of this spec `built` (or `gated`) and passing → hold short of `Implemented` (R2 still applies).
4. **R2** — target status is earlier on the ladder than the current status → stop, write nothing.
5. Write.

A constraint spec at `Draft` is left alone by step 1; an amendment spec at `Implemented` is left alone by the same step, whatever its status; a target spec at `Active` is left alone by step 2. None of them reaches R4.

---

## `spec-generate` — Generate Formal Specs from Design Doc

Use after brainstorming produces a design spec. Decomposes a narrative design document into formal `SPEC-{CAT}-NNN-{slug}.md` files with full metadata, indexing, and freshness tracking.

**Input:** `--design-doc=<path>` — Path to the narrative design spec.

1. **Run discovery** (if not already run in this session).
2. **Bootstrap if needed**: If `docs/specs/` doesn't exist, create it with `template.md` and `README.md` from `references/doc-spec.md`. If `.doc-index.json` doesn't exist, step 8 creates it. `build-index` refuses empty input, so there is no empty bootstrap.
3. **Parse the design doc** — Read the narrative design spec and identify distinct specification domains using the 9 CAT codes (ARCH, AUTH, DATA, API, UI, PIPE, OPS, INFRA, TEST) as a classification lens.
4. **Check for idempotency** — If the design doc already has a `## Generated Specs` section, read it to identify previously generated specs. Only generate specs for newly identified domains not already listed.
5. **Check for overlapping existing specs** — For each identified domain, scan `docs/specs/` for existing specs in that category:
   - If the design doc **replaces** the existing spec's scope entirely → with the user's yes (SKILL.md *Safety Rules*: confirm before moving docs; in CI, report it instead), create the new spec with `Supersedes: <path-to-old>`, update the old spec's `Superseded by` field, and move the old spec with `git mv` to `docs/archive/specs/` and re-key its entry with `doc-tools.sh move-entry <old> <archived>`. Its deprecation waits for step 8, once the new spec is indexed. **Claims-enabled projects:** first retire each live claim in the old spec's sidecar — status `retired` with a `RETIRE` ruling (its `record` the new spec, its `reason` the supersession, its `by` whoever approved it, or the principal the policy's `doc_stale_outside_plan_requires` names) — and commit the retirements with the move: a sidecar whose claims are all retired may name an archived doc, while one with a live claim on a moved spec is a blocking V1 finding (`references/spec-claims.md`).
   - If the design doc **extends** existing scope → Create a new spec numbered by step 6's rule (one past the highest number for that category in `docs/specs/` **and** `docs/archive/specs/`, never reused), no supersession.
   - If the design doc covers the **same scope with the same intent** → Do not create a duplicate. Flag for human review: "Existing SPEC-{CAT}-NNN already covers this scope. Update existing or supersede?"
5b. **Stale content scan for overlapping specs** — For specs identified as "extends" or "overlaps" in Step 5 (i.e., NOT superseded/archived, but still active):
   1. **Extract removal keywords** from the design doc — scan for section headings containing "Delete", "Remove", "Drop", "Deprecate", "Replace", and collect the component/feature names listed for removal or replacement.
   2. **Grep each overlapping spec** for those keywords. Count matches per spec.
   3. **Classify severity:**
      - **HIGH** (>5 matches): Spec has significant stale content describing removed architecture. Recommend immediate deprecation notices.
      - **MEDIUM** (1–5 matches): Spec has some stale references. Note in "Specs Requiring Updates" table.
   4. **Report findings** — Output a table:
      ```
      | Spec | Stale Refs | Severity | Key Terms |
      |------|-----------|----------|-----------|
      | SPEC-PIPE-007 | 34 | HIGH | sweep mode, EdgeTAM |
      ```
   5. **Offer deprecation notices** — "N specs have stale content (M total references). Apply deprecation notices now?"
      - **If yes:** For each stale section in affected specs, prepend a blockquote deprecation notice:
        ```markdown
        > **Deprecated (YYYY-MM-DD):** This section references {removed feature} which has been superseded by {new approach}. See [SPEC-{NEW}]({path}) for current architecture.
        ```
        Then call `doc-tools.sh update-index` for each modified spec.
      - **If no:** Defer to `spec-inject` execute phase (current behavior). The "Specs Requiring Updates" table from Step 9 will still list them.
   6. **Include stale reference count in design doc table** — When writing the "Specs Requiring Updates" table (appended in Step 9), add a `Stale Refs` column so severity is visible to downstream consumers.
6. **Generate formal specs** — For each identified domain, create `SPEC-{CAT}-NNN-{slug}.md` using the template from `references/doc-spec.md`:
   - `Status`: Draft
   - `Category`: matched CAT code
   - `NNN`: the next number after the highest one for that category in `docs/specs/` **and** `docs/archive/specs/` — a number is never reused, even after its spec is archived
   - `Author`: inherited from design doc or `git config user.name`
   - `Supersedes` / `Superseded by`: linked if replacing existing specs (step 5)
   - `Source`: path to the design doc (Markdown-header only, NOT indexed in `.doc-index.json`)
   - Content: extracted and formalized from the relevant design doc sections
6b. **Claim stubs** (claims-enabled projects only — `docs/spec-claims/` exists): for each requirement, decision, invariant or interface a generated spec states, write a stub claim into that spec's sidecar, `docs/spec-claims/<DOC-ID>.json` (`<DOC-ID>` is the spec's `SPEC-{CAT}-NNN` prefix), with these fields: `id` of the form `<DOC-ID>#<slug>`; `quote` copied verbatim from the generated normative text, so it anchors in the spec as written; `states`, the normative content the quote states; `kind`, one of `behaviour`, `interface` or `config`, or a host kind from config `kinds`; `subject`, the repo paths that implement it, best effort, as with `code_refs`; `status` `unbuilt`; `enforced_by`, e.g. `test`; `test: null`; and `tracker` = the design doc's path. V1 requires every field from `id` to `enforced_by`, and an `unbuilt` claim needs an open `tracker` (V5). Then run `$DOC_TOOLS claims render`, which writes each spec's claim status block, and `$DOC_TOOLS claims validate --all`. Without `docs/spec-claims/` this step does nothing: no sidecar is written and the specs are unchanged.
7. **Populate `code_refs`** — For each spec, extract `code_refs` from the design doc's references to code: file paths and directories. Each ref is a literal repository path that exists in the work tree (a file, or a directory) — never a module, package, class or symbol name, and never a glob: `doc-tools.sh` compares the content git holds at that exact path, so a name that is not a path is recorded `missing` and the spec can never go stale. Translate a named module into the file or directory that holds it. If the design doc doesn't reference specific code, set `code_refs` to the existing project directories most likely affected by the spec's category (from discovery); if none exists yet, leave the list empty (`<spec-path>::spec`) and set it with `set-code-refs` once the code lands. These initial `code_refs` are best-effort — they get refined during `spec-inject` (execute phase) with `set-code-refs`.
8. **Update indexes** — Index each new spec by piping its mapping line (`<spec-path>:<code_refs_csv>:spec`) to `doc-tools.sh add-entry`. If step 2 found no `.doc-index.json`, pipe the lines to `doc-tools.sh build-index` instead. `update-index` only refreshes entries that already exist: for a new spec it reports the path as not in the index and exits 1. Then, for each spec step 5 superseded, run `doc-tools.sh deprecate-entry <archived-path> --superseded-by <new-spec-path>`. It stores the deprecation and sets the new spec's `replaces`. Update `docs/specs/README.md` index table.
9. **Link back to design doc** — Append a `## Generated Specs` section to the design doc listing all formal specs produced:
   ```markdown
   ## Generated Specs

   | Spec | Category | Path |
   |------|----------|------|
   | SPEC-AUTH-001-oauth-flow | AUTH | docs/specs/SPEC-AUTH-001-oauth-flow.md |
   ```
   If Step 5b identified specs with stale content, also append a `## Specs Requiring Updates` section:
   ```markdown
   ## Specs Requiring Updates

   | Spec | Stale Refs | Severity | Status |
   |------|-----------|----------|--------|
   | SPEC-PIPE-007 | 34 | HIGH | Deprecation notices applied |
   | SPEC-UI-001 | 12 | HIGH | Deferred to spec-inject |
   | SPEC-PIPE-005 | 3 | MEDIUM | Deferred to spec-inject |
   ```
   The `Status` column reflects whether deprecation notices were applied (Step 5b.5) or deferred.
10. **Sync CLAUDE.md** — If any new files or directories were created (spec files, `docs/specs/` bootstrap, new category dirs), update CLAUDE.md to reflect the new paths and any new commands. **SEE** `references/doc-spec.md` for CLAUDE.md update rules. This ensures Claude sessions see the new spec infrastructure immediately.
11. **Sync README.md** — If any new actions or capabilities were documented in the generated specs, update README.md per `references/doc-spec.md` README.md update rules. This ensures the project's public documentation reflects the new spec infrastructure.
12. **Output**: Report list of generated spec paths. These paths are the `--specs` input for downstream `spec-inject` and `spec-verify` actions.

**Decomposition decision tree:**
- Does the design span multiple CAT domains? → Generate one spec per domain
- Does a domain have sub-concerns that benefit from separate tracking? → Split (e.g., AUTH-001 for OAuth flow, AUTH-002 for session management)
- Is the design doc small and focused? → Generate one spec, one category

---

## `spec-inject` — Inject Spec Maintenance into Plans and Track During Execution

Two modes: **plan phase** (inject spec tasks into implementation plan) and **execute phase** (detect drift and update spec status after each chunk).

### Plan Phase

**Input:**
- `--phase=plan`
- `--plan=<path>` — Path to the implementation plan
- `--specs=<paths>` — Comma-separated paths to governing specs (output of `spec-generate`). Each path may carry an optional role suffix — `<path>:target` or `<path>:constraint`, or `<path>:amends` — declaring whether the work is expected to advance that spec, leave it untouched, or correct what it says. Unsuffixed paths are resolved by inference at execution time; inference never yields **amendment**. See **Spec Status Model → Spec roles**.
- `--spec-first` — Optional, opt-in. Adds a `Task N.0` at the start of each chunk that writes the chunk's changed behaviour into its target specs before any code task runs (step 1d). Without it the plan gets no `Task N.0`.

1. **Read the plan document** and identify chunk boundaries. Plans produced by `superpowers:writing-plans` use `## Chunk N: <name>` headings (each chunk ≤1000 lines). If the plan doesn't use that convention, treat each `### Task N:` heading as a chunk boundary instead.
1b. **Claims lines** (claims-enabled projects only) — give each implementation task a `**Claims:** <ids>` line naming the claims it builds (comma-separated, e.g. `**Claims:** SPEC-AUTH-001#token-ttl`), or `**Claims:** none — <reason>` when it builds none. A task whose behaviour comes from an issue or a design doc names no `none`: promote the decision into a governing doc first, then name its claim. `claims validate` (V12) checks these lines: every `unbuilt` claim of a target or `infer` spec is named on some task, and a task that changes code carries a line. Inject these only when `docs/spec-claims/` exists; otherwise the plan is unchanged.
1c. **Related work** (ledger-enabled projects only: `docs/ledger/config.json` exists; `references/ledger.md`) — before the plan's first task, run `$DOC_TOOLS ledger sweep --plan {plan-path}` and paste what it prints — a `## Related work` table, `| Item | Why related | Mark |`, the confirmed relations first, then the candidates — into the plan as its `## Related work` section (replace an earlier one; the sweep reads its rows back). The plan's author fills every Mark cell with `include` or `exclude: <reason>`; an included candidate can be confirmed with `$DOC_TOOLS ledger link <item> --consumes|--changes|--relates …`. Then run `$DOC_TOOLS ledger validate --plan {plan-path}`. Route both on the ledger's exit family, as the claims gate's Step 1 does: exit 0 → done, but each ` (advisory)` line `validate --plan` prints is an unmarked row: ask the author to mark it (a host that wants it blocking passes `--strict`, which makes it exit 1); exit 1 → findings: show them; exit 2 → it could not run (a contracts adapter failing, the base not resolving): fix the cause and re-run, never treat it as clean; exit 3 → a usage error (for the sweep, an unknown `--contracts` or `--keys` value): correct the command line. Without `docs/ledger/config.json` the plan gets no section.
1d. **Spec-first injection** (with `--spec-first` only) — at the **start** of each chunk, before its first task, insert `Task N.0`. It lists the target or unsuffixed specs whose `code_refs` meet the files the chunk's tasks list (their `**Files:**` lines), by the index's path-segment rule: `printf '%s\n' <files> | $DOC_TOOLS check-freshness --code-refs-from - | jq --arg s '<spec-path>' '.docs | has($s)'`. A chunk with none gets no `Task N.0`, and it never lists a `constraint` or `amends` spec (an amendment already has its own task). The injector resolves `N` (the number of the chunk's first task, so `Task N.0` comes before it; the same `N` goes into `--landed-by {plan-path}:N.0`), `{plan-path}` (this invocation's `--plan=`), each `{spec-path}` and its `{status}` (the spec's `**Status**:` value, read now). The chunk's `Task N+1` stays, for status, and checks what `Task N.0` recorded (its spec-first check).
   ```markdown
   ### Task N.0: Write this chunk's spec changes first

   **Target specs this chunk's tasks touch** (planned files ∩ each spec's `code_refs`, at inject time):
   - {spec-path} — status at plan time: {status}

   - [ ] **Step 1:** For each spec above, read the sections this chunk's tasks change. If the chunk
     changes behaviour the spec states: not approved by its status at plan time (above), edit the
     text directly; approved (`Approved`, `Implemented`, `Active`), write a dated `AMENDED` block that cites this plan
     (``Landed by `{plan-path}` Task N.0.``), with `doc-tools.sh amend … --landed-by {plan-path}:N.0`.
     If it changes nothing the spec states, write "no stated behaviour changes" under this step.
   - [ ] **Step 2:** Record each spec and section you changed in the **Spec changes** list below; the
     end-of-chunk task and `spec-verify` check them.
   - [ ] **Step 3:** Commit the spec changes before any code task of this chunk, then add that
     commit's sha (`git rev-parse HEAD`) to each entry you recorded in Step 2.

   **Spec changes:**
   - (filled in by Steps 2 and 3: `{spec-path}` — `{section heading}` — `{commit}`)
   ```
2. **Per-chunk injection** — Append a spec update task at the end of each chunk. It lists the governing specs relevant to that chunk, each with its role **copied from `--specs`** (`target`, `constraint`, `amends`), or `infer` where the caller gave no marker — so an explicit marker reaches the executing agent verbatim and is never re-inferred:
   ```markdown
   ### Task N+1: Update governing specs for this chunk

   **Specs** (roles copied from `--specs`; `infer` = resolve against `git diff` when this task runs):
   - {spec-path} — {target | constraint | amends | infer}

   **Before Step 1, the spec-first check** (only when this chunk has a `Task N.0`): check each entry in its **Spec changes** list, deciding approved by the status at plan time that `Task N.0` recorded, as its Step 1 did. An approved spec: the landed-check (**Spec Status Model → Spec roles**) with that section and this plan passes. A spec that was not: `git diff --quiet <commit>^ <commit> -- <spec>` exits 1, so the commit the entry records (Step 3's) changed the file; exit 0, or a commit that does not resolve, is a miss. Not a diff against the branch base: once this task moves the spec `Draft` → `In Review`, that diff passes whatever `Task N.0` did. Report a miss before any status is touched. A spec amended through `doc-tools.sh amend` was re-recorded there, so Step 4 skips it unless Steps 1–3 wrote anything to it (its text or its `code_refs`); for a spec edited directly, Step 4's `update-index` sees an edit, so no reason is asked, and it is never attested.

   - [ ] **Step 1: Update spec status (guarded)**
   Read each spec's current `Status` first, then apply the **Spec Status Model**. Use the role recorded above; resolve an `infer` spec per **Spec Status Model → Spec roles** against the changes so far:
     - Role **constraint** (recorded, or inferred for this work) → leave untouched, and skip Steps 2–4 as well.
     - Role **amends** → leave `Status`, Implementation Notes and `code_refs` untouched, and skip Steps 2–4 as well, exactly like a constraint. `Task N+1a` owns an amendment spec end to end, including the single `update-index` its changed bytes need; running Step 4 here too would refresh the same edit twice.
     - `Draft` → set `In Review`.
     - `In Review` / `Approved` / `Implemented` → leave unchanged (R2 — never regress).
     - Any other status (`Active`, `Deprecated`, `Superseded`, …) → leave unchanged (R3), and skip Steps 2–4 as well: an exempt spec gets no Implementation Notes, no `code_refs` change and no `update-index`.
   - [ ] **Step 2: Verify implementation notes**
   Check that the spec's Implementation Notes section matches what was built in this chunk. Add notes for actual file paths created/modified.
   - [ ] **Step 3: Refine code_refs**
   If the files this chunk created or modified differ from the spec's `code_refs`, run `doc-tools.sh set-code-refs {spec-path} --refs <csv>` — literal paths, replacing the best-effort estimates from `spec-generate`. Never hand-edit the index.
   - [ ] **Step 4: Update index**
   Skip a spec listed in `Task N.0`'s **Spec changes** that was amended through `doc-tools.sh amend` when Steps 1–3 wrote nothing to it: the verb re-recorded its index entry; when Steps 1–3 wrote anything to it (its text or its `code_refs`), run `update-index` once for it, as below. For a spec edited directly, and for every other spec, run `doc-tools.sh update-index {spec-path}` once you have read the spec against its code — it records that code's content as the spec's new baseline (a baseline reset, never a verification); when it reports moved refs and the spec's text did not change, `doc-tools.sh update-index {spec-path} --unchanged-because "<what you checked>"`.
   ```
2b. **Claims gate injection** (claims-enabled projects only) — in each chunk, **before** its `Task N+1`, insert the chunk's claims gate, so the Implementation Notes `Task N+1` writes cite the gate's verdicts. The injector resolves the placeholders at inject time: `{C}` is the chunk's number (`## Chunk {C}:`; in a plan without chunk headings, the chunk's position, counting from 1), `{plan-path}` is this invocation's `--plan=` argument, and `{plan-stem}` is the plan's file name without its extension. Inject these only when `docs/spec-claims/` exists; otherwise the plan is unchanged.
   ````markdown
   ### Task N+1g: Claims gate (chunk {C})

   **Run by the orchestrating agent, not a delegated implementer**: reconciliation may need a judge it dispatches.

   - [ ] **Step 1: Run the gate** — `$DOC_TOOLS claims gate --plan {plan-path} --chunk {C}`. Exit 0 → Step 4. Exit 1 → Step 2. Exit 2 → the gate could not run: fix the cause and re-run; never treat it as green. Exit 3 → a usage error: the command line is wrong (for example `--holds` without `--by`) and nothing ran; correct it and re-run, never treat it as green.
   - [ ] **Step 2: Promote what this chunk built** — for each named claim still `unbuilt` whose test now passes, one at a time: `$DOC_TOOLS claims promote <id>`, then commit what it wrote (the claim's sidecar and doc) before the next promote. `promote` needs a clean tree. `promote` proves test claims only: a `lint` or `log` claim whose check now passes, or a `judge` claim a reviewer judges built, moves to `built` by a reviewed status edit instead (its `status` in the sidecar, then `$DOC_TOOLS claims render`), committed the same way; the gate runs its check.
   - [ ] **Step 3: Reconcile every red claim before the next chunk starts** (**Direction protocol**) — fix the code; or rule `DOC-STALE` (dated `AMENDED` block + new `states` + `quote_occurrence` when the block re-quotes the sentence + a ruling whose `record` is `docs/spec-claims/gates/{plan-stem}/chunk-{C}.json`); or defer as `diverged` (a `CODE-DIVERGES` ruling + an open tracker). Adjudicate each V9 item: when `states` still holds, re-run Step 1 as `$DOC_TOOLS claims gate --plan {plan-path} --chunk {C} --holds <id> --by <principal>` (one `--holds` per held id; `--by` names who judged it, and `--holds` without it exits 3), else a ruling. Commit each ruling **together with** the current `chunk-{C}.json` (Step 1 wrote it, red), so the pre-commit check (`validate --staged`, V6) finds the record the ruling cites. A ruling citing any other record (an issue doc, an earlier chunk's record) does not count here and leaves the gate red (`silent reconciliation`). **A `DOC-STALE` on a test claim that is already `built`/`gated`** changes its `states`, so the commit passes with the advisory `re-promote owed` and the gate stays red until you run `$DOC_TOOLS claims promote <id>` and commit what it wrote. The order is: DOC-STALE commit (with the record) → `promote` → commit → re-run Step 1. A `lint`, `log` or `judge` claim is not promoted, so its `DOC-STALE` owes no re-promotion: commit it with the record and re-run Step 1. Whatever the reconciliation (a code fix, a ruling, a deferral), end it by re-running Step 1, and repeat until it exits 0: a ruling is in `chunk-{C}.json` only once a gate run after its commit has written it there, and one the record leaves out is a silent reconciliation for the next chunk's gate and for attest.
   - [ ] **Step 4: Commit the record** — `git add docs/spec-claims/gates/{plan-stem}/chunk-{C}.json`. Task N+1's Implementation Notes cite this record's verdicts.
   ````
2c. **Ledger notices injection** (ledger-enabled projects only) — at the end of each chunk, after its spec update task (and after any `Task N+1a`), append the chunk's notices gate, `{C}` resolved as in step 2b. It is independent of the claims gate: a project with both gets both. Without `docs/ledger/config.json` inject nothing.
   ````markdown
   ### Task N+1n: Ledger notices (chunk {C})

   **Run by the orchestrating agent, not a delegated implementer**: a `stop` notice may need the user's call.

   - [ ] **Step 1: Run the gate** — `$DOC_TOOLS ledger notices --gate` (the current branch, against every other branch in flight and the base since this branch's merge-base). Exit 0 → done: read any `heads-up` and `info` lines, which do not block. Exit 1 → an unacked `stop` notice: Step 2. Exit 2 → the gate could not run (a base that does not resolve, an offline `--fetch`) or could not verify (the in-flight fetch failed, so only a stale copy or the refs here could decide): fix the cause and re-run (`--fetch` retries the fetch); never treat it as green. Exit 3 → a usage error: correct the command line and re-run. With in-flight awareness off (config `inflight.enabled`), it prints one line and exits 0.
   - [ ] **Step 2: Reconcile every `stop` before the next chunk starts** — each names the other branch (or the base), the overlap (a contract this branch's items consume or change, or an item two branches claim), what changed and the action. Reconcile: bring the other side's change in and adapt this work, or agree with the other branch's owner who goes first. When the overlap does not affect this work, ack it in this branch's next commit with a trailer line `Ledger-Ack: <id> — <one clause saying why>`; an ack is per notice, and the notice fires again if the other side moves. Re-run Step 1 until it exits 0.
   ````
3. **Amendment task injection** — For each `:amends` spec, append ONE `Task N+1a`, in the chunk that contains Task {N} — the plan task whose body quotes the `⚠️ **AMENDED` block for that spec — after that chunk's spec update task. Earlier chunks get none: the block cannot exist before Task {N} runs, so a check there could only FAIL. Two amendment specs landed in one chunk yield two tasks, kept distinguishable by the spec path in the title. When no plan task quotes a block for an `:amends` spec, inject nothing for it and report "no plan task lands the amendment for {spec-path}". The injector resolves every placeholder below at inject time and writes the resolved values into the emitted task, so the executing agent is never left to look one up:
   - `{spec-path}` — the spec this task covers.
   - `{plan-path}` — this invocation's `--plan=` argument, so the check is about *this* plan.
   - `{status}` — the spec's current `**Status**:` value, read now. This is the plan-time value the finalize task later compares against, and the emitted task is the only place it is recorded; nothing else captures it.
   - `{N}` — the number of the plan task whose body quotes the `⚠️ **AMENDED` block for `{spec-path}`. Find it by scanning the plan for that block at inject time.
   - `{section-heading}` — the heading line of the section of `{spec-path}` that the block amends (e.g. `## Design`), as Task {N} names it.

   A value containing `'` or a line break would break the quoted landed-check: report it instead of injecting the task.
   ````markdown
   ### Task N+1a: Land the spec amendment for {spec-path}

   **Files:**
   - Modify: {spec-path}

   Status at plan time: {status}

   - [ ] **Step 1: Read what was promised**
   Open the plan task whose body quotes the `⚠️ **AMENDED` block for {spec-path}: Task {N}. Read it alongside the section `{section-heading}` of {spec-path}. The amendment text that task quotes is the acceptance criterion — nothing else is.
   - [ ] **Step 2: Verify the block is present and cites this plan** (the landed-check, **Spec Status Model → Spec roles**)
   ```bash
   awk -v h='{section-heading}' '{ sub(/\r$/, "") } /^(```|~~~)/ { f = !f } !f && /^#+ / { n = index($0, " ") - 1; if (s && n <= l) s = 0; if ($0 == h) { s = 1; l = n } } s && !f && /^> .*\*\*AMENDED [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] / { if (b != "") print b; b = $0; next } b != "" && /^>/ { b = b " " $0; next } b != "" { print b; b = "" } END { if (b != "") print b }' '{spec-path}' | grep -F '{plan-path}'
   ```
   PASS iff a dated `AMENDED` block exists in the named section **and** the block (any of its `> ` lines) cites this plan. Both halves are load-bearing: a bare `grep 'AMENDED 20'` passes vacuously on any spec some earlier work amended, so the citation filter is what makes the check about this plan rather than about the file's history. No match → **FAIL**; the amendment did not land.
   - [ ] **Step 3: Update index**
   Run `doc-tools.sh update-index {spec-path}` — the spec's bytes changed even though its `Status` did not. This task is the single owner of that call: `Task N+1` skips Steps 2–4 for an amendment spec precisely so the index is refreshed exactly once.
   - [ ] **Step 4: Write nothing else**
   No `Status` write, no Implementation Notes entry, no `code_refs` refinement (**Spec Status Model → Spec roles**). The amendment is the record.
   ````
4. **Final chunk injection** — In the last chunk, also add a spec finalization task, with the same role list:
   ```markdown
   ### Task N+2: Finalize all governing specs

   **Specs** (roles copied from `--specs`; `infer` = resolve against the whole plan's `git diff`):
   - {spec-path} — {target | constraint | amends | infer}

   - [ ] **Step 1: Advance implemented specs (scope-gated)**
   For each governing spec, take its role from the list above — resolve an `infer` spec by intersecting this plan's changed files (`git diff` against the branch base) with the spec's `code_refs` (**Spec Status Model → Spec roles**) — then apply the **Spec Status Model**:
     - **constraint** (recorded `constraint`, or `infer` with no intersection with `code_refs`) → leave `Status` unchanged and add no Implementation Notes. It was passed as a read-only reference, not an implementation target.
     - **amendment** (recorded `amends`) → leave `Status` unchanged and add no Implementation Notes. Assert two things instead: the landed-check in that spec's `Task N+1a` passes (the dated `AMENDED` block is in its section and cites this plan), and `Status` still equals the `Status at plan time:` value recorded in that `Task N+1a` (the plan-phase injector captured it; do not re-derive it here — a value read now would agree with itself no matter what moved). No match, or a status that has left that value, is a **FAIL** — the plan promised a correction and the spec does not carry it.
     - **target** at an exempt status (`Active`, `Deprecated`, `Superseded`, …) → leave unchanged (R3). `Active` reference specs sit outside the ladder and never transition.
     - **target**, fully covered by this plan → set `Implemented`, subject to R5.
     - **target**, partially covered (the spec has surfaces this plan deferred) → do **not** advance to `Implemented`. Never write a status earlier than the current value (R2): if the spec is at `Draft` or `In Review`, hold it at `In Review`; if it is already at `Approved` or `Implemented`, leave it exactly as it is. Record the remaining scope in Implementation Notes either way.
   - [ ] **Step 2: Fill Implementation Notes**
   For each target Step 1 advanced or held short of `Implemented`, ensure the Implementation Notes section has actual file paths, decisions made, and any deviations from the original design, and record what realized it in the spec's `Realized-by:` block: `doc-tools.sh set-implementation <spec-path> --ref "<kind: ref>" --status <complete | partial>` (`complete` for a target Step 1 advanced, `partial` for one it held; the ref names this work, e.g. `commit: <sha>`, or `PR: #<n>` once the PR exists). Skip specs Step 1 left untouched.
   - [ ] **Step 3: Final index update**
   Run `doc-tools.sh update-index` for each spec modified in Steps 1–2. Do not re-index untouched specs.
   ```
4b. **Final claims gate injection** (claims-enabled projects only) — in the last chunk, before `Task N+2`, insert the final gate, its placeholders resolved as in step 2b. Inject these only when `docs/spec-claims/` exists; otherwise the plan is unchanged.
   ````markdown
   ### Task N+2g: Final claims gate

   **Run by the orchestrating agent, not a delegated implementer**: reconciliation may need a judge it dispatches.

   - [ ] **Step 1: Run the final gate** — `$DOC_TOOLS claims attest --plan {plan-path} --final`. It writes `docs/spec-claims/gates/{plan-stem}/final.json` even when red, so the record exists before a ruling cites it. Exit 0 → Step 3. Exit 1 → Step 2. Exit 2 → the attest could not run: fix the cause and re-run; never treat it as green.
   - [ ] **Step 2: Reconcile every red item** (**Direction protocol**) — as in the chunk gate's Step 3: fix the code; or rule `DOC-STALE`; or defer as `diverged`. A ruling made here cites `docs/spec-claims/gates/{plan-stem}/final.json` as its `record`, and is committed **together with** that `final.json` (Step 1 wrote it, red). A ruling citing anything else is never absorbed and keeps the attest red. **A `DOC-STALE` on a test claim that is already `built`/`gated`** is followed by `$DOC_TOOLS claims promote <id>` and a commit of what it wrote: the same DOC-STALE commit → `promote` → commit sequence as the chunk gate. A `lint`, `log` or `judge` claim owes no re-promotion. Then re-run Step 1, which records the ruling (and a test claim's re-promotion) in `final.json`'s `reconciliations`; repeat until it exits 0.
   - [ ] **Step 3: Commit the record** — `git add docs/spec-claims/gates/{plan-stem}/final.json`, then commit.
   - [ ] **Step 4: Report the amendment batch** — paste the output of `$DOC_TOOLS claims rulings --range <merge-base>..HEAD --format markdown` into the PR description, for the human who reviews docs.
   ````
5. **Output**: Modified plan document with spec maintenance tasks injected. Tasks follow the same checkbox syntax as other plan tasks.

### Execute Phase

**Input:**
- `--phase=execute`
- `--specs=<paths>` — Paths to governing specs, each with an optional `:target` / `:constraint` / `:amends` role suffix
- `--plan=<path>` — Optional. The plan being executed. Supplied, it tells this phase whether the plan carries injected spec tasks (see **One per-chunk writer**) and lets the amendment branch below verify that an `AMENDED` block cites *this* plan; omitted, that branch degrades as described there.

Runs after each plan chunk completes (not after every individual task).

**One per-chunk writer.** In a chunk, exactly one writer touches a governing spec's `Status`, Implementation Notes, `code_refs` and index entry. When `--plan` names a plan carrying injected spec tasks (`### Task N+1: Update governing specs for this chunk`, from `--phase=plan`), those tasks are the writer: this phase then writes nothing and only reports — drift flags, and amendments pending or landed. Otherwise this phase is the writer, and it applies exactly the gate of `Task N+1` Step 1: `Draft` → `In Review` and nothing further, with the same skips for constraint, amendment and exempt specs. Advancing a spec to `Implemented` belongs to finalization (`Task N+2`), never to a per-chunk writer. With `--spec-first`, `Task N.0`'s `amend` writes the index entry of a spec it amends through the verb, and `Task N+1` Step 4 skips that spec unless Steps 1–3 wrote anything to it (its text or its `code_refs`).

**With `--spec-first`**, nothing changes here: the chunk's `Task N.0` writes the spec changes, and its `Task N+1` checks them.

**With claims enabled**, the plan's `Claims gate (chunk N)` task is the chunk's verifier: this phase reports its record's verdicts and does not judge drift by agent.

**With the work ledger enabled**, the plan's `Ledger notices (chunk N)` task decides an in-flight `stop` — reconcile it, or ack it with a `Ledger-Ack:` trailer — not this phase: it never judges notices, and a plan written before the ledger was enabled carries no such task (run `$DOC_TOOLS ledger notices` at the chunk boundary and report what it prints).

1. **Check freshness** — For each governing spec run `$DOC_TOOLS status <spec-path>` (or one `$DOC_TOOLS check-freshness` and read the specs' entries — it takes no doc argument). A spec reads stale when the content of one of its `code_refs` differs from the content recorded in `.doc-index.json` when it was last re-baselined (`code_oids`); its own edits show as `doc_modified` (`content_hash`).
2. **Determine alignment vs. drift** — If code changed but spec wasn't updated (flagged stale), the agent reads three inputs: (a) the spec's relevant section content, (b) the code changes in files matching the spec's `code_refs`, (c) the plan task description that was just executed. The key question: "Does the implementation achieve what the spec describes, even if through a different mechanism?"
   - **Aligned** (implementation achieves spec intent), and this phase is the writer: Update the spec's `Status` per the **Spec Status Model** with the per-chunk gate — read the current status first, `Draft` → `In Review` only, never regress, and leave exempt statuses and constraint specs untouched (no notes, no `code_refs`, no index write for them either). Update the spec's Implementation Notes to reflect actual approach taken. Refine `code_refs` with `$DOC_TOOLS set-code-refs <spec-path> --refs <csv>` if actual file paths differ from initial estimates. Call `doc-tools.sh update-index` to re-baseline the spec (a baseline reset, never a verification). No human intervention. When the plan's `Task N+1` is the writer, report "aligned" and write nothing. It never calls `update-index` while a claim of that spec fails.
   - **Drifted** (implementation contradicts spec intent, omits requirements, or introduces unspecified behavior): Flag for human review with a deviation note: what the spec says, what the code does, and why they diverge. Do not auto-update spec content. **Claims-enabled projects:** rule the direction (**Direction protocol**, `spec-lifecycle-protocol.md`) before editing either side — not in this phase, but at the chunk's `Claims gate (chunk N)` task, Step 3, whose record (`docs/spec-claims/gates/<plan-stem>/chunk-<N>.json`) is the ruling's `record`. This phase flags the deviation and leaves the ruling to that step.
   - **Amendment** (`:amends`): this branch is not about code at all, so neither alignment nor drift applies — the spec's *text* was supposed to change, and a staleness flag on it is the expected outcome rather than a finding. Write no `Status`, no Implementation Notes, no `code_refs`. Until Task {N} — the plan task that writes the block — has run, report "amendment pending (Task {N})" and check nothing. From then on, run the landed-check (**Spec Status Model → Spec roles**); with no `--plan` the citation half cannot be checked — report block-present and emit `WARN: amendment citation unverified (no --plan)`. When this phase is the writer, then call `doc-tools.sh update-index` to refresh the hash; when the plan's `Task N+1a` is, leave that call to it. With claims enabled an `:amends` spec's claims are still checked at the gate.
3. **Status transitions**: governed by the **Spec Status Model** — `Draft` → `In Review` (first implementation) → `Approved` → `Implemented` (verification passes). This phase itself only ever writes `Draft` → `In Review`. Monotonic (R2); exempt statuses, constraint specs and amendment specs never transition (R3, roles). Never write `Status` without reading the current value first (R1). `Approved` is human-set — no action ever writes it; it appears on the ladder so R2 can protect specs that carry it.
4. **Output**: Updated spec files (if aligned and this phase is the writer) or deviation flags (if drifted).

---

## `spec-verify` — Verify Spec Compliance Post-Execution and During Review

Two modes: **post-execute** (final compliance check before merging) and **review** (spec findings for code review).

### Post-Execute Mode

**Input:**
- `--mode=post-execute`
- `--specs=<paths>` — Paths to governing specs, each with an optional `:target` / `:constraint` / `:amends` role suffix
- `--design-doc=<path>` — Path to original design doc (for the five-way coverage check)
- `--plan=<path>` — Optional. The plan whose amendments are being verified. Required for a **full** amendment check: without it the landed-check cannot tell an `AMENDED` block this plan wrote from one some earlier work left behind. See the **amendment** bullet in the Status check. With claims enabled, step 0 needs it: without it the verdict is "claims verdict owed".

0. **Claims verdict** (claims-enabled projects only): run `$DOC_TOOLS claims attest --plan <plan> --final`; exit 1 → FAIL; exit 2 → report "claims verdict owed", never PASS; include its amendment batch. Claims enabled and no `--plan`: there is no plan to attest, so step 0 reports "claims verdict owed", never PASS. Step 0 writes a file: `attest --final` refuses a dirty tree (exit 2; changes under `docs/spec-claims/gates/` aside) and rewrites `docs/spec-claims/gates/<plan-stem>/final.json`. Run it on committed work, and commit the `final.json` it rewrites when it changed.
1. **Existence check** — Run `doc-tools.sh check-freshness` across all specs in scope. If governing specs don't exist, that's a finding.
2. **Staleness check** — Are any specs still flagged stale after all tasks completed? This catches specs that `spec-inject` (execute phase) flagged for review but were never addressed.
3. **Status check** — For each governing spec, resolve its role and status class per the **Spec Status Model**, then check only what applies:
   - **target** at a ladder status → expect `Implemented`. Still at `Draft`, `In Review`, or `Approved` means implementation tasks were skipped or the plan didn't cover that spec's scope — report which of the two it is (unless one of the next two branches applies).
   - **target** held short of `Implemented` — at `In Review`, or at `Approved` where R2 kept it — with the remaining scope recorded in Implementation Notes → **not a finding**. This is the Spec Status Model's sanctioned outcome for a partially-covered target (see **Coverage completeness**: finalize holds a `Draft`/`In Review` target at `In Review` and leaves an `Approved` one where it is), not a skipped task. Report it as informational. Absent that recorded scope it falls under the branch above — the Implementation Notes are what distinguish a deliberate hold from a skipped task.
   - **target** held short of `Implemented` by **R5** (**Spec Status Model → R5**; claims-enabled projects only) → **not a finding** of this check: the hold is the model's outcome while the plan's claims for it do not pass, and step 0's claims verdict is what reports them. Report it as informational.
   - **target** at an exempt status (`Active`, `Deprecated`, `Superseded`, …) → **not a finding**. `Active` reference specs are continuously evolving and never reach `Implemented` by design.
   - **constraint** → **not a finding** at any status. The work was never expected to advance it.
   - **amendment** → status is **not a finding** at any value, for the same reason: the work was never expected to advance it. What *is* checked is a different question — *does the spec now say what the plan said it would say* — and it is a landed-check, never a code-vs-spec or status comparison:
     run **the landed-check** (**Spec Status Model → Spec roles**) with the section the plan's Task {N} amends. A match is a PASS. No match is a **FAIL**: the plan promised a correction the spec does not carry. Both stages matter — the first finds a dated block in that section, the second proves it belongs to this plan; a bare `grep 'AMENDED 20'` passes on any previously-amended spec and so verifies nothing about this work.
     **Without `--plan`** the second stage cannot run (and the section is unknown). Degrade to block-present only — a dated block anywhere in the spec, `grep -E '^> .*\*\*AMENDED [0-9]{4}-[0-9]{2}-[0-9]{2} ' <spec-path>` — and emit exactly this line, verbatim: `WARN: amendment citation unverified (no --plan)`. Never report a degraded check as a full pass — the whole point of the role is that a promised amendment is provable, and an unproven one must say so.
   - **spec-first** (the plan was injected with `--spec-first`; needs `--plan`) → read every `Task N.0`'s **Spec changes** list and run `Task N+1`'s spec-first check on each entry: the landed-check for a spec approved at plan time, the recorded commit's diff for one that was not. A miss is a **FAIL**: "spec-first change not landed". Without `--plan` there is nothing to read: no check, no WARN.

   Then emit four **P3 informational** lines. These are never findings and never cause a FAIL — they exist because the suppressions above are otherwise silent in the failing direction:
   - **Inferred constraints** — list specs treated as constraint references *by inference* rather than by an explicit `:constraint` marker: "N spec(s) treated as constraint references by inference — pass `:constraint` to confirm, or fix their `code_refs` if they were meant to be implementation targets." Role inference is circular: wrong `code_refs` produce a constraint verdict, the constraint branch skips the `code_refs` refinement step, so the `code_refs` stay wrong and the spec silently never advances. Specs marked `:constraint` explicitly are not listed — the caller already said so.
   - **Unrecognized statuses** — list specs at an unrecognized status, i.e. one outside the documented vocabulary (a typo such as `Implemenetd`, or a value from a downstream vocabulary): "N spec(s) at an unrecognized status — automation will never transition these." R3 correctly declines to write them; reporting them is what keeps them from being invisible forever.
   - **Amendments verified** — list `:amends` specs whose block was found and attributed: "N amendment(s) verified as landed." A degraded check (no `--plan`) is listed here with its WARN, not counted as verified.
   - **Held short of `Implemented`** — list partially-covered targets held by design: "N spec(s) held at `In Review` by design (or left at `Approved`) — remaining scope recorded in Implementation Notes." Without this line a deliberate hold is indistinguishable from a skipped task in the report, which is the ambiguity the recorded scope exists to resolve. A target R5 holds is listed here too, as held by R5.
4. **Coverage check** — Five-way alignment across five artifact relationships:

   **Design doc → Specs:** Parse the design doc's major sections (identified by `##` headings that describe system behavior or architecture). For each section, check whether a governing spec exists whose `Source` field points to this design doc AND whose category and content correspond to that section's domain. Missing correspondence = "design intent without formal spec."

   **Specs → Code:** For each governing spec, check whether its `code_refs` directories/files exist and contain implementation. A spec with empty or nonexistent `code_refs` targets = "spec without implementation." A **target** spec whose `code_refs` exist but whose status is still `Draft` = "spec with untouched implementation." Constraint references and specs at exempt statuses are excluded — by design they hold populated `code_refs` and are never advanced, so an unadvanced status is not evidence of untouched implementation (see **Spec Status Model**). Amendment specs are excluded for a stronger reason: this work built none of their surface by definition, so "spec without implementation" and "spec with untouched implementation" are both meaningless verdicts for them.

   **Code → Specs:** For files changed during this implementation (identified via `git diff` against the branch base), check whether each changed file falls within any governing spec's `code_refs`. Changed files with no governing spec = "unspecified implementation."

   **CLAUDE.md → Filesystem:** Check that CLAUDE.md sections (Directory Structure, Key Files, Commands) accurately reflect the current project state, including any new spec directories, generated docs, or changed paths from this implementation. Stale CLAUDE.md sections = "config file drift." This matters because CLAUDE.md is loaded at session start — stale entries mean future Claude sessions work with incorrect context.

   **README.md → Capabilities:** Check that what README.md says the project does (features, commands, usage examples) accurately reflects the project's current capabilities. Stale README.md sections = "public doc drift." This matters because README.md is the project's public documentation — outdated entries mislead users and contributors.

5. **PASS/FAIL verdict:**
   - **PASS:** Every spec required to be `Implemented` by the Status check (step 3) is `Implemented` AND every `:amends` spec's amendment landed and is attributed to this plan AND every spec-first change landed AND no unresolved deviations AND no "design intent without formal spec" findings AND CLAUDE.md and README.md are current AND (claims disabled OR `claims attest --final` exit 0)
   - **FAIL:** Any spec required to be `Implemented` by the Status check (step 3) is not, OR any `:amends` spec whose `AMENDED` block is absent or not attributed to this plan, OR any spec-first change not landed, OR any unresolved deviation, OR any "design intent without formal spec" finding, OR CLAUDE.md/README.md staleness detected, OR claims enabled and `claims attest --final` exits 1 (exit 2 is "claims verdict owed": never PASS)

   Specs the Status check exempts — constraint references, targets held short of `Implemented` (at `In Review`, or at `Approved`) with recorded remaining scope, targets R5 holds (their claims reach the verdict through step 0), and specs at `Active` / `Deprecated` / `Superseded` / any other non-ladder status — never contribute to a FAIL verdict. Neither do the P3 informational lines. An amendment spec is exempt from the *status* half on the same footing, but its landed-check is a real verdict and does contribute: it is the only leg in this file that can catch a promised amendment that never happened, because the constraint branch skips the spec entirely and the target branch compares code against the spec's text — the wrong direction when the text is what was supposed to change. A degraded (no-`--plan`) check contributes a WARN, never a FAIL.

   **Recovery:** update per `references/doc-spec.md` CLAUDE.md / README.md update rules and commit the edits, then re-run `spec-verify` (with claims enabled, step 0's `attest --final` refuses an uncommitted change: exit 2, "claims verdict owed").

6. **Compliance report** — Use the format from `references/output-templates.md` (Spec Compliance Report section).

   If FAIL, the report is surfaced to the user before `finishing-a-development-branch` proceeds. The user decides whether to fix or accept.

### Review Mode

**Input:**
- `--mode=review`
- `--changed-files=<paths>` — Files changed in the PR/branch
- `--specs=<paths>` — Optional. Governing specs with their role suffixes, when the caller knows them. Needed for the amendment finding below.
- `--plan=<path>` — Optional. Same role as in post-execute mode: it is what lets the amendment check attribute a block to this plan.

`<base>` below is the base the changed files are measured against: the PR's base branch (e.g. `origin/main`), or, for local work, the branch's base.

1. **Map changed files to governing specs** — Pipe the changed files to `$DOC_TOOLS check-freshness --code-refs-from -`, NUL-separated: `git diff -z --name-only --no-renames <base>...HEAD | $DOC_TOOLS check-freshness --code-refs-from -` (`-z`: git quotes no name, so every changed path can match; a `--changed-files` list may be piped one path per line instead). It keeps exactly the docs whose `code_refs` share a path segment with a changed file; the spec entries among them are the affected specs.
2. **Check the affected specs' freshness** — the same report: are any stale relative to the changes?
3. **Coverage gap detection** — Are there changed files that have no governing spec at all? Flag as "unspecified changes."
3b. **Amendment landed-check** — For each spec passed with `:amends`, run the same two-stage check as post-execute mode (**the landed-check**, **Spec Status Model → Spec roles**). No match → a **P1 Amendment not landed** finding (review mode has no verdict; the finding is its output). Without `--plan`, degrade to block-present and attach the same verbatim WARN line as post-execute mode — `WARN: amendment citation unverified (no --plan)` — and do not report it as verified.
   With `--plan` naming a plan injected with `--spec-first`, run the same spec-first check on every `Task N.0`'s **Spec changes** list. A miss is a **P1 Spec-first change not landed** finding. Without `--plan`, no check.
3c. **Claims** (claims-enabled projects only): `$DOC_TOOLS claims run --planes-of <base>...HEAD` and `claims validate --all`'s V9 items; a red claim is a **P1 Claim red** finding. In a doc-superpowers CI run, skip step 3c: `doc-spec-verify.yml`'s non-AI `claims` job is the 3c check. It runs `claims validate --all` and `claims run --all` on the PR, then `claims attest --plan <plan> --final` for each plan the PR touches, and a finding fails that job. The AI step is granted neither verb, because both run the PR's own adapters.
4. **Produce review findings** — Standard doc-superpowers severity format:
   - **P1 Stale**: Spec exists but hasn't been updated to reflect code changes
   - **P1 Amendment not landed**: A spec passed as `:amends` carries no dated `AMENDED` block attributed to this plan
   - **P1 Spec-first change not landed**: An entry in a `Task N.0`'s **Spec changes** list fails its check (no block citing this plan, or an unapproved spec its recorded commit did not change)
   - **P1 Claim red**: A claim of a governing spec fails its verdict, or a V9 item is open (claims-enabled projects only)
   - **P2 Incomplete**: Changed files have no governing spec
   - **P3 Style**: Spec metadata inconsistencies

   Output is ready for synthesis into a review report by whatever wrapper or process invoked this action.
