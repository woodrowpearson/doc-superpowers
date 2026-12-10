# Hook cost on large indexes: design (P5)

**Status:** approved by the owner, 2026-12-09 (decisions below). **Branch:** `claude/hook-cost`.
**Brief:** P5 in `docs/plans/2026-12-09-doc-truth-wave2-handoff.md` (on the handoff branch).

## Why

A project with a large doc index does not install the git or Claude hook tiers, because a commit's freshness check
took minutes. With no hooks, none of the stale-doc reminders reach it. The budget watchdog (20 s for git hooks,
7 s for `pre-commit-gate` and `post-commit-sync`, 2 s for `session-summary`) keeps a commit from hanging, but a
skipped check gives no reminder. The goal is a check whose cost follows the change being committed, not the size of
the index or the depth of the history.

## What was measured

All numbers come from synthetic repositories only, with invented content, built by a generator under the session's
scratch area (`gen.sh <dir> <docs> <history>`, written with `git fast-import`):

- **Corpus A:** 3,000 indexed docs and 6,000 code files in 300 modules. The history is 2,000 commits, each rewriting
  3 code files. Every doc cites 3 to 5 files, mostly in its home module. 20% also cite the module directory, and 1%
  cite `src/`. Docs are recorded at ten baselines spread over the history. The index is 2.4 MB. 2,438 of the 3,000
  docs are stale.
- **Corpus B:** as A, with 10,000 docs (an 8.0 MB index).
- **Corpus C:** as A, with 8,000 history commits.

Host: an Intel Mac mini that is always loaded (load average 1.7 to 3.0 during the runs). The numbers are recorded,
but under the owner ruling a release is not gated on bench budgets measured on this host. Budgets were off for the
runs (`DOC_SUPERPOWERS_HOOK_BUDGET=0`, and the Claude hooks' fixed `BUDGET` set to 0 in scratch copies), so each row is
the hook's full cost.

### Every hook, corpus A, before (wall seconds)

| Hook | 1 staged path no doc cites | 1 staged | 10 staged | 100 staged |
|---|---|---|---|---|
| pre-commit | 0.87 | 3.00 | 5.93 | 25.39 |
| prepare-commit-msg (editor commit) | 0.88 | 3.05 | 5.75 | 25.26 |
| Claude pre-commit-gate (budget 7 s) | | 3.22 | 6.11 | 25.13 |
| Claude post-commit-sync (budget 7 s) | | 3.18 | 5.47 | 24.87 |
| Claude session-summary (budget 2 s) | | 3.13 | 5.24 | 24.66 |

Other rows: pre-commit with 1 code file, the doc and the index staged: 3.30 s. post-checkout between two branches
20 files apart: 6.95 s. post-merge of 20 files: 7.44 s. The full `check-freshness`, unscoped: 148 s.

An editor commit runs both pre-commit and prepare-commit-msg, so it pays the check twice. `session-summary` runs past
its 2 s budget even for 1 modified file, so on this corpus it never reports.

### Where the time goes

A bash 5 `-x` trace with `EPOCHREALTIME`, summed per line, shows:

1. **`commits_behind`: 90% or more of every scoped run.** `_freshness_scan` runs one
   `git rev-list --count <code_commit>..HEAD -- <refs>` for each distinct stale (baseline, refs) group. Each call
   takes about 55 ms on 2,000 commits and about 80 ms on 8,000. With 100 staged paths it ran 21.2 s of 23.8 s. The
   cost grows with the number of stale docs in scope times the history depth: on corpus C, 10 staged paths took
   15.6 s. **Five of the seven hook calls throw the number away.** Only pre-commit and `pre-commit-gate` print it,
   as the "(N commits behind)" suffix on each stale line. post-checkout, post-merge, prepare-commit-msg,
   post-commit-sync and session-summary never read it.
2. **The index read: the fixed cost.** The extract jq (`_JQ_FRESH_EXTRACT`) takes 0.47 s on corpus A and 1.50 s on
   corpus B. Of that, 1.2 s on corpus B is the scope test `hit`, which normalizes every ref and builds every
   ancestor directory for each entry (`normref`, `dirs`). Replacing `hit` with two object lookups took the same run
   to 0.29 s. That variant is a bound, not the fix: it drops the directory-argument case. The rest of the fixed
   cost is the shape check (0.06 s on A, 0.17 s on B) and the final report jq, which slurps the whole index for the
   untracked set (0.06 s and 0.15 s). The total fixed cost was 0.87 s on A and 2.1 to 2.4 s on B.
3. **Not significant:** the per-ref `git cat-file --batch-check` (one batch call), the doc hashes, the bash record
   loops, and the hooks' own jq.

### Prototype, corpus A: `commits_behind` skipped (scratch copy of doc-tools.sh)

| Scoped `check-freshness` | as is | `commits_behind` skipped |
|---|---|---|
| 1 path | 2.83 | 0.84 |
| 10 paths | 5.16 | 0.90 |
| 100 paths | 23.82 | 1.33 |
| unscoped | 148 | 4.28 |
| corpus C, 10 paths | 15.63 | 0.90 |
| corpus B, 10 paths | 15.96 | 2.28 |

## Goals

- Every git hook and Claude hook stays under its budget on corpus A, with 100 staged paths, by a wide margin. On
  corpus A, `session-summary` fits its 2 s budget.
- Hook cost grows with the change: with the docs that change reaches, not with the history depth or the number of
  index entries beyond one read.
- A bench script, `scripts/bench-hooks.sh`, is not in CI and records the budget. A smoke run of it at a small scale
  goes in `test-hooks.sh`, as `bench-ledger.sh 300 --scale 3` is in `test-ledger.sh`.

## Non-goals

- The unscoped CLI `check-freshness`, at 148 s on corpus A, is not a hook. The flag below makes it fast when asked.
  Its default, exact `commits_behind`, stays as it is. Batching the default is a follow-up (*Follow-ups*).
- Raising budgets. A budget skip is not a fix.

## Anti-goals

- A hook reports a different stale set from `check-freshness`. The verdicts must stay identical. Only the
  `commits_behind` number may be absent.
- A cache that can serve a verdict for an index or tree it was not built from.

## Approaches

**A. Hooks stop asking for `commits_behind` (recommended).** A new flag, `check-freshness --no-commits-behind`,
reports `commits_behind: null` on stale docs. Null is the field's documented "not evaluated" value, already used for
record docs and for a baseline that is not an ancestor. Every hook call passes the flag. pre-commit and
`pre-commit-gate` drop the "(N commits behind)" suffix. Verdicts, summary counts and every other field are unchanged.
This removes the 90% at no loss for five hooks and a cosmetic loss for two. It needs no new state. A prototype
measured 100 staged paths at 1.33 s, down from 23.8 s.

**B. Batch `commits_behind` instead of dropping it.** Run one `git log --format=%H --name-only base..HEAD` for each
distinct baseline (0.09 s on 2,000 commits, 0.33 s on 8,000), then count each group's matching commits in awk. This
keeps the suffix, and it could later serve the unscoped CLI. The cost still grows with history depth times the number
of distinct baselines, which a long-lived index has hundreds of. The count also differs from `rev-list --count --
<refs>` on merges, because that command's history simplification is per pathspec set. Keeping the counts exact on
merge-heavy histories would need more work. This approach costs more code and more risk for a number that two hooks
print as a suffix.

**C. A cached path-to-entries prefix map.** Keep a map under `.git/doc-superpowers/`, keyed by the index blob's
object id, from each ref to its entry keys, so a hook reads only its paths' entries. This removes the fixed index
read, which is 0.5 s on A and 1.5 s on B. A hook would then write a cache, the cache needs a key covering both the
index and the schema, and on a fresh clone the first run still pays the full read. It is not needed if the cheaper
scope test (below) brings corpus B's fixed cost under about 1 s.

**Recommendation: A, plus a cheaper scope test in `_JQ_FRESH_EXTRACT`.** The current `hit` normalizes every ref and
builds all of its ancestor directories. The replacement keeps exact results: a fast path for an already-normal ref,
the `under` lookup, and the "a listed path is a directory above this ref" test done only at the distinct lengths of
the listed paths, as a prefix lookup at each length, instead of over every ancestor. It is checked against the old
`hit` by a differential test over generated refs and lists, with `.`, `//`, a trailing `/` and directory arguments
included. B is a follow-up if the owner wants the suffix back. C is the remedy if a later corpus shows the fixed cost
over budget.

## Proposed recorded budget

`scripts/bench-hooks.sh [--scale K] [--history-commits C] [--keep] <N>` follows `bench-ledger.sh`'s shape: it uses
the same option and exit conventions, prints the load average in its header, times an over-budget row up to twice
more and keeps the best, and exits 0, 1, 2 or 3. It builds the corpus A shape at N docs and times every row in the
table above, with the budgets off. Proposed budgets at N = 3,000 with 2,000 history commits:

- every git hook and the two 7 s Claude hooks, at 100 staged paths: **≤ 2 s**;
- `session-summary`, 10 modified files: **≤ 1.5 s**, under its 2 s budget with room for the hook's own `git add -A`;
- reported with no budget: the scoped `check-freshness` at N = 10,000, and the unscoped `check-freshness`.

The test-hooks smoke is `bench-hooks.sh 300 --history-commits 200 --scale 3`.

## Behaviour and documentation changes

- `check-freshness --no-commits-behind`: the help text in `doc-tools.sh` and the `references/` page that lists
  `check-freshness`'s options.
- pre-commit and `pre-commit-gate` lose the "(N commits behind)" suffix. This affects `references/hooks.md`, the
  hook tests that pin the suffix, and `scripts/help/hooks.txt` if it names the suffix.
- The installed hooks' text changes, so consumers re-run `install.sh install --git --claude` to pick it up.
  `doc-tools.sh` is vendored into the CI tier, so this repository runs `install --ci` and commits what it writes.
- Scoped suites: `doc-tools`, `hooks`, `spec-status-model` if `references/` or help changes, plus `self-install` and
  `check-version`.

## Follow-ups (not this PR)

- Batch the unscoped CLI's `commits_behind` (approach B) for `check-freshness` itself (148 s on corpus A).
- An editor commit runs the check twice, in pre-commit and prepare-commit-msg. prepare-commit-msg could reuse
  pre-commit's report, keyed by the tree id. After A it costs about 1 s, so this is deferred.

## Decisions (owner, 2026-12-09)

1. Approach A: `check-freshness --no-commits-behind` reports `commits_behind: null` on stale docs; every hook call
   passes it; plus the cheaper scope test in `_JQ_FRESH_EXTRACT`, held equal to the old one by a differential test.
2. pre-commit and `pre-commit-gate` drop the "(N commits behind)" suffix.
3. The flag is named `--no-commits-behind`.
4. The budgets and `scripts/bench-hooks.sh` as proposed: not in CI, a smoke run in `test-hooks.sh` at 300 docs, ×3.

The two follow-ups stay out of this PR and are listed in its body.
