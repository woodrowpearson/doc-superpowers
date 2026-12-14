# Doc truth, wave 2 and release: handoff for the next coordinator

**Written:** 2026-12-09, by the wave-1 coordinator, for a fresh account on another host. **Reads with:**
[`2026-12-08-doc-truth-handoff.md`](2026-12-08-doc-truth-handoff.md). That file has the *Why*, the mechanisms, the
P2 and P4 briefs and the constraints, and nothing here repeats them. Where the two files differ, this one wins.

## How to start

1. **Get both handoff files.** They are on branch `claude/unruffled-yonath-0ec424` (PR #105, draft, docs only). Either:
   - merge #105 first, so children read them on `main`; or
   - `git fetch origin claude/unruffled-yonath-0ec424` and read them from there.
2. **Check where P1 is.** Read *State at handoff*, then run `gh pr list --search "attested"` and
   `git log origin/main --oneline -5`. If P1 is not merged yet, finish it before anything in wave 2.
3. **Coordinate; don't implement.** Start one child session per project, each in its own worktree from `origin/main`
   at a fresh context. Give it its brief and *Rules for every child* below. Verify and merge each draft PR (*Merging*),
   then cut the release (*Release*).

## State at handoff

| Line | What | State |
|---|---|---|
| P3, archive verb | `doc-tools.sh archive`, the skill's `archive` action, the schedule report, doc-search's `terminal_statuses_by_type` | **Merged:** #112, merge commit `2b5cf01d` |
| P1, attested stamps | `update-index --unchanged-because`, `--bulk-attest`, the `attested` verb, R7 carries `attested`, the PR comment shows `attested` and `unexplained` | **Rebased onto `2b5cf01d`. The scoped gate was running and the draft PR was not open yet.** Branch `claude/attested-stamp-d72291`. If no PR exists, finish the branch: scoped gate, PR, merge. |
| P2, coverage and doc links | brief in the 12-08 handoff | not started; starts after P1 merges |
| P4, amend and spec-first | brief in the 12-08 handoff | not started; starts after P1 merges |
| P5, hook cost on large indexes | brief below | not started; starts after P1 merges |
| Release v3.22.0 | one minor release covering every merged project | after the last merge |

The version label in the merged docs is already `3.22.0`. No line has run `bump-version`.

## Owner rulings in force (do not reopen)

- **Flow.** Each child runs `superpowers:brainstorming`, then `writing-plans`, then `subagent-driven-development`,
  then `finishing-a-development-branch`, and ends in a draft PR. Children push their branch and open the PR, but never
  mark it ready or merge it. The coordinator merges.
- **One release at the end** (v3.22.0) covers every project that merged. Children never run `bump-version`. Each PR
  body carries a `## Release notes (draft)` section, which the release child assembles. It is not a security release.
- **Scoped tests only** (2026-12-09). Each child maps `git diff --name-only origin/main...HEAD` to the suites that test
  those files, for example:
  - `doc-tools.sh` → `doc-tools`
  - `merge-doc-index.sh` → `merge-driver`
  - `scripts/hooks/ci/**` → `doc-pr-release`
  - `scripts/hooks/**` → `hooks`
  - SKILL.md, `references/` and `scripts/help/` → `spec-status-model`
  - `scripts/ledger/**` → `ledger`
  - `search/**` → `search`
  - `scripts/writing/**` → `writing`
  - a changed test file → its own suite

  It adds `check-version`, plus `self-install` when anything vendored changed. The shell suites run under both bash
  5.x and `/bin/bash` 3.2, and once more with the BSD tools (gnubin off `PATH`) when the suite's scripts call sed,
  grep or find. The PR's *Verification* section lists the mapping, each suite's exit code and counts, and every suite
  it skipped as "not run: outside the change's scope (owner ruling)". After a rebase onto a moved main, the scope also
  takes in the suites for whatever the new base changed in the same files.
- **GitHub Actions is billing-locked** on this account: every job fails unstarted. Merges go ahead on local evidence,
  and each PR body has a "Verification (GitHub Actions did not run)" section. No billing action, no admin bypass, no
  workflow edits, no `--no-verify`.
- **No download or install without the owner's yes.** That covers `npm ci`, `uvx`, a new uv wheel and the Chrome
  download. `zizmor` and `dep-audit` need a uvx download, so they are listed as "not run: needs a download, waiting for
  the owner's yes". **The v3.22.0 tag waits** for that yes and for both to pass on `main`. The release PR may merge
  before then.
- **No consumer content** in this repository's history: no project names, record codes, paths or measured numbers, in
  files, commit messages or GitHub text. Fixtures are invented. Check the diff, the messages and the PR body by hand
  before every push.
- **P1 design** (merged with P1): any `content_hash` difference counts as an edit. The `attested` object is
  `{reason, at, content_hash, refs{ref:{from,to}}}`. A stamp is valid while its `content_hash` matches and `at` ≥
  `last_verified`, so an invalid one is inert. More than 5 stamps need `--bulk-attest`. AI workflows can't attest:
  the code gate, the `commit-changes.sh` check and the prompt rule enforce this, and it is documented as not a
  security boundary.
- **P3 design** (merged): candidates are a status match, or a plan or audit report that has landed and been quiet for
  ≥ N days (moved only by name). `--apply` is refused under `CI`. The schedule step never fails the job.

## Briefs

Every brief carries the *Rules for every child* section below, and a `Depends on:` line.

### P2: code coverage and doc links

The 12-08 handoff's P2 section, plus:
- `Depends on:` P1, merged. P1 added `attested` to the index entry and `summary.attested` / `unexplained` to
  `check-freshness` and `freshness-report.json`. A new reason such as `sources_changed` sits beside these and must not
  reuse their keys.
- **Key a doc link by path, as `code_refs` are keyed,** so that `move-entry --stdin` and `archive --apply` repoint it
  the way P1's `attested.refs` are repointed. Test that a link to an archived doc follows the move.
- The owner picks between a doc path in `code_refs` and a separate `derives_from` field at the brainstorm.

### P4: amend and spec-first order

The 12-08 handoff's P4 section, plus:
- `Depends on:` P1, merged. An amend is an edit, so its stamp is never attested. Test this.
- **Its first question goes to the owner:** do P1 and P3 already cover the symptom? If the owner is away, an
  independent Opus consult answers it, and the answer is logged. If the answer is "covered", P4 closes with a short
  note in the release notes and no PR.

### P5: hook cost on large indexes

- `Depends on:` P1, merged. P1 changed `update-index` and `check-freshness`, which the hooks call.
- **Symptom:** a consumer with a large index does not install the git or Claude hook tiers. Its pre-commit, measured
  on v3 before the hooks had a budget, took minutes per commit, so none of the reminders reach that project.
- **Already in place:** every git hook and the Claude hooks run the freshness check under a budget watchdog. The
  budget is `DOC_SUPERPOWERS_HOOK_BUDGET`, else `hooks.conf`'s `hook_budget`, else 20 s. Past the budget the hook
  prints "check skipped (budget)" and lets the commit through (`scripts/hooks/claude/hook-lib.sh`, the shared
  settings region copied into each git hook). The calls are `check-freshness --code-refs-from -` in post-checkout
  and post-merge, and `check-freshness --tree <tree> --code-refs-from -` in prepare-commit-msg.
- **First step: measure, then design.** Build a synthetic repository with a large index, the size of
  `bench-ledger.sh 3000`'s corpus or larger, invented content only. Time each hook, and `check-freshness` with and
  without `--code-refs-from`. Find where the time goes: jq per entry, `git` calls per ref, the index read. A budget
  skip is not a fix: a skipped check delivers no reminder.
- **Then:** make the hooks' path cost grow with the staged change rather than the index, with a recorded budget
  such as `bench-ledger.sh`'s, checked by a bench script that is not in CI, and a smoke test in `test-hooks.sh`.
  The brainstorm decides the approach, for example an index read once per hook, a prefix map from path to entries,
  or batched `git` calls.
- **Done:**
  - the bench numbers before and after, in the PR body and the commit body, from synthetic data only;
  - the hooks under budget on the synthetic large index;
  - the hook docs, `references/hooks.md` and the help text updated if behaviour changed.

### Release v3.22.0

Start this after the last merge, or once wave 2 is stalled on a project that can't pass: release what merged and
say why the rest is left out.
- `Depends on:` every merged line.
- **One release PR:**
  - `bash scripts/doc-tools.sh bump-version 3.22.0`, then `check-version`;
  - a `## v3.22.0 (<date>)` section in RELEASE-NOTES.md, built from each merged PR's `## Release notes (draft)`, with
    no `### Security` heading;
  - a one-line local-verification note, as in v3.21.0;
  - the scoped gate for what the bump touches: `check-version`, `spec-status-model`, `self-install`.
- The coordinator merges the PR. **The tag** (a lightweight `v3.22.0` on the release commit, pushed once, then
  `check-version --tag`) waits for the owner's yes to the download, and for `zizmor` and `dep-audit` to pass on
  `main`.

## Rules for every child

- Read the 12-08 handoff's *Constraints for every child*. **Scoped tests only**, as above: this replaces its "run
  `bash scripts/check-ci.sh` before the PR".
- bash 3.2 and jq 1.6. After changing `doc-tools.sh` or a CI helper, run `bash scripts/hooks/install.sh install --ci`
  and commit what it writes.
- Update the test counts in CLAUDE.md (the only place they live) for every suite whose count changed, counted at the
  final tip.
- `bash scripts/doc-tools.sh check-freshness` exits 0 at the tip. Re-record a doc only after reading it.
- If a host lock exists for heavy runs, run each gate under it. Use no other lock.
- Diagrams: `bash scripts/doc-tools.sh diagram render` needs its cache (`npm ci` into `~/.cache/doc-superpowers/diagram/`)
  and a Chrome. On a host without them, that is a download: ask the owner first, or leave the PNG and say so in the PR.
- Fix every finding a review rates Critical or Important. File Minor ones under *Known minor findings* in the PR body.

## Merging (coordinator)

For each draft PR:
1. The tip is up to date with `origin/main`. If not, the child rebases, re-runs its scoped gate and re-runs freshness.
2. Read the PR body: *Verification* with the scope mapping and counts, and `## Release notes (draft)`.
3. Run these yourself in a checkout at the tip:
   - `check-freshness`, `check-version`;
   - `bash scripts/leak-scan.sh`;
   - a grep of the diff, the commit messages and the PR body for consumer content and machine paths;
   - each commit's author identity.

   Re-run a gate only when its evidence is missing or looks wrong.
4. `gh pr ready <n>`, then `gh pr merge <n> --merge --match-head-commit <tip>` (the repository uses merge commits).
5. Tell every open line that main moved. The next PR to merge rebases first.

The wave-2 lines overlap in SKILL.md, `scripts/help/`, CLAUDE.md's counts, README and `docs/.doc-index.json` (the
merge driver resolves the index). Whichever PR is ready first merges first.

## To file (not yet GitHub issues; the owner decides)

- **doc-search:** two lock-timing tests flaked once under load and passed on rerun:
  `search/tests/test_buildlock.py::test_a_holder_that_dies_mid_build_lets_the_waiter_build` and
  `::test_a_stuck_holder_is_waited_for_a_bounded_time`. A background build thread outlives its test and leaks into the
  next one. Likely fix: join the thread in teardown, or key the recorder per test.
- **doc-freshness-schedule:** the weekly issue's claims section pastes status text that carries `@mentions`, which
  ping people. This predates the program. The archive section already neutralizes them.
- **Archive report:** rows are rendered twice, by jq in the step and by JavaScript in the template, and the
  JavaScript slice can split a surrogate pair. Fix: the step writes one rendered section, and the issue appends it.

## For the owner

- Fix the billing lock, then re-run `tests.yml` on `main`. It is the first full-suite run of this program: every
  merge so far rests on local scoped evidence. Any failure means a patch release.
- Say yes or no to the `zizmor` and `pip-audit` download that the tag waits for.
- PR #105 (this file and the 12-08 handoff) is still open as a draft.
