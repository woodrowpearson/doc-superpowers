#!/usr/bin/env bash
# scripts/bench-hooks.sh — the freshness hooks' performance check.
#
#   bench-hooks.sh [--scale K] [--history-commits C] [--keep] <N>
#
# Builds one synthetic repository (deterministic: fixed seeds and a
# Park–Miller generator; written with `git fast-import`; invented content
# only) and times every git hook and Claude hook of the doc-freshness tiers,
# installed from this checkout, with their budgets off:
#
#   corpus     N indexed docs and N/10 modules of 20 code files (at least
#              10 modules); C history commits (default 2,000) after a
#              baseline, each rewriting 3 code files; the docs recorded at
#              ten baselines spread over the history, so most are stale.
#              Each doc cites 3 to 5 files, mostly in its home module; one
#              in five also cites the module directory, one in a hundred
#              cites src/ itself (a coarse ref every src change reaches).
#
# Rows (seconds, wall clock) and budgets:
#   pre-commit, prepare-commit-msg (an editor commit), the Claude
#   pre-commit-gate and post-commit-sync, at 100 staged files    < 2 s
#   pre-commit with one file, its doc and the index staged         < 2 s
#   post-checkout between branches 20 files apart, post-merge of
#   those 20 files                                                 < 2 s
#   the Claude session-summary with 10 modified files              < 1.5 s
#   reported, no budget: check-freshness over the 100 files counting
#   commits_behind (what the hooks ran before --no-commits-behind), and
#   the unscoped check-freshness --no-commits-behind
#
# Every budget is multiplied by --scale (test-hooks.sh's smoke runs
# `bench-hooks.sh 300 --history-commits 200 --scale 3`). A measurement over
# its budget is taken up to twice more and the smallest time stands, so a
# scheduling hiccup on a loaded host is not a failure; a row over budget
# three times fails. The header prints the load average. Budgets measured on
# a loaded host are recorded, not a release gate.
#
# Exit: 0 every budget met · 1 a budget exceeded · 2 could not run · 3 usage.
# Runs doc-tools.sh and the hooks under the bash running this script
# (`/bin/bash scripts/bench-hooks.sh 3000` measures bash 3.2).
set -euo pipefail

B_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
B_DT="$B_DIR/doc-tools.sh"
B_INSTALL="$B_DIR/hooks/install.sh"
B_BASH="${BASH:-bash}"

b_usage() {
  echo "usage: bench-hooks.sh [--scale K] [--history-commits C] [--keep] <N>" >&2
  exit 3
}

B_SCALE=1
B_HIST=2000
B_KEEP=0
B_N=""
while [ $# -gt 0 ]; do
  case "$1" in
    --scale) [ $# -ge 2 ] || b_usage; B_SCALE=$2; shift 2 ;;
    --scale=*) B_SCALE=${1#*=}; shift ;;
    --history-commits) [ $# -ge 2 ] || b_usage; B_HIST=$2; shift 2 ;;
    --history-commits=*) B_HIST=${1#*=}; shift ;;
    --keep) B_KEEP=1; shift ;;
    -h|--help) b_usage ;;
    -*) echo "bench-hooks.sh: unknown option '$1'" >&2; b_usage ;;
    *) [ -z "$B_N" ] || b_usage; B_N=$1; shift ;;
  esac
done
case "$B_N" in ''|*[!0123456789]*) b_usage ;; esac
case "$B_HIST" in ''|*[!0123456789]*) b_usage ;; esac
case "$B_SCALE" in ''|*[!0123456789.]*|*.*.*) b_usage ;; esac
[ "$B_N" -ge 100 ] || { echo "bench-hooks.sh: N must be at least 100" >&2; exit 3; }
[ "$B_HIST" -ge 20 ] || { echo "bench-hooks.sh: --history-commits must be at least 20" >&2; exit 3; }

b_die() {
  echo "bench-hooks: could not run: $*" >&2
  exit 2
}

for b_tool in git jq awk; do
  command -v "$b_tool" >/dev/null 2>&1 || b_die "$b_tool not found"
done
[ -f "$B_DT" ] && [ -f "$B_INSTALL" ] || b_die "doc-tools.sh and hooks/install.sh must sit beside this script"
if command -v sha256sum >/dev/null 2>&1; then B_SHA=(sha256sum)
elif command -v shasum >/dev/null 2>&1; then B_SHA=(shasum -a 256)
else b_die "neither sha256sum nor shasum found"; fi

# Budgets (seconds) × scale.
b_budget() { awk -v b="$1" -v k="$B_SCALE" 'BEGIN { printf "%.3f", b * k }'; }
B_HOOK=$(b_budget 2)
B_STOP=$(b_budget 1.5)

# Wall-clock seconds, to the millisecond where perl is there (else whole
# seconds).
if command -v perl >/dev/null 2>&1 && perl -MTime::HiRes -e 1 2>/dev/null; then
  b_now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
else
  b_now() { date +%s; }
fi

B_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/bench-hooks.XXXXXX") || b_die "mktemp failed"
b_cleanup() {
  if [ "$B_KEEP" = 1 ]; then
    echo "bench-hooks: kept $B_ROOT"
  else
    rm -rf "$B_ROOT"
  fi
}
trap b_cleanup EXIT

# doc-tools.sh under this script's bash: the hooks run "$DOC_TOOLS".
B_SHIM="$B_ROOT/doc-tools"
printf '#!/bin/sh\nexec "%s" "%s" "$@"\n' "$B_BASH" "$B_DT" > "$B_SHIM"
chmod +x "$B_SHIM"

B_REPO="$B_ROOT/repo"
B_M=$((B_N / 10))
[ "$B_M" -ge 10 ] || B_M=10
B_K=20
B_FILES=$((B_M * B_K))

# --- The corpus --------------------------------------------------------------
b_build() {
  mkdir -p "$B_REPO"
  cd "$B_REPO"
  git init -q .
  git symbolic-ref HEAD refs/heads/main
  git config user.email bench@example.com
  git config user.name bench
  git config commit.gpgsign false
  # Commit 0 holds every code file and doc; commits 1..C each rewrite 3
  # code files.
  awk -v N="$B_N" -v M="$B_M" -v K="$B_K" -v H="$B_HIST" '
  function rnd() { seed = (seed * 16807) % 2147483647; return seed / 2147483647 }
  function blob(s) { printf "data %d\n%s\n", length(s), s }
  function code(m, f, r,   s, i) { s = "module m" m " file f" f " rev " r "\n"
    for (i = 0; i < 12; i++) s = s "line " i " of an invented source file\n"; return s }
  function doc(d,   s, i) { s = "# Doc " d "\n\n"
    for (i = 0; i < 20; i++) s = s "Invented prose line " i " for doc " d ".\n"; return s }
  BEGIN { seed = 42; t = 1700000000
    printf "commit refs/heads/main\ncommitter bench <bench@example.com> %d +0000\n", t; blob("baseline")
    for (m = 0; m < M; m++) for (f = 0; f < K; f++) {
      printf "M 100644 inline src/m%d/f%d.txt\n", m, f; blob(code(m, f, 0)) }
    for (d = 0; d < N; d++) { printf "M 100644 inline docs/d/d%d.md\n", d; blob(doc(d)) }
    printf "\n"
    for (c = 1; c <= H; c++) {
      printf "commit refs/heads/main\ncommitter bench <bench@example.com> %d +0000\n", t + c * 60; blob("step " c)
      for (j = 0; j < 3; j++) { m = int(rnd() * M); f = int(rnd() * K)
        printf "M 100644 inline src/m%d/f%d.txt\n", m, f; blob(code(m, f, c)) }
      printf "\n" }
  }' | git fast-import --quiet || b_die "git fast-import failed"
  git checkout -q -f main || b_die "cannot check out the corpus"

  local b n c meta="$B_ROOT/meta"
  mkdir -p "$meta"
  : > "$meta/baselines"
  for b in 0 1 2 3 4 5 6 7 8 9; do
    n=$((B_HIST - b * B_HIST / 10))
    c=$(git rev-parse "main~$n")
    echo "$b $c" >> "$meta/baselines"
    git ls-tree -r -t "$c" src | awk -v b="$b" -F'\t' '
      { split($1, a, " "); p = $2; if (a[2] == "tree") p = p "/"; print b "\t" p "\t" a[3] }'
  done > "$meta/oids.tsv"
  awk -v N="$B_N" -v M="$B_M" -v K="$B_K" '
  function rnd() { seed = (seed * 16807) % 2147483647; return seed / 2147483647 }
  BEGIN { seed = 7
    for (d = 0; d < N; d++) { h = int(rnd() * M); n = 3 + int(rnd() * 3)
      printf "%d\t%d", d, d % 10
      for (i = 0; i < n; i++) { m = (rnd() < 0.8) ? h : int(rnd() * M); printf "\tsrc/m%d/f%d.txt", m, int(rnd() * K) }
      if (rnd() < 0.2) printf "\tsrc/m%d/", h
      if (rnd() < 0.01) printf "\tsrc/"
      printf "\n" } }' > "$meta/refs.tsv"
  (cd docs/d && find . -name '*.md' | sed 's|^\./||' | LC_ALL=C sort | xargs "${B_SHA[@]}") \
    | awk '{ print "docs/d/" $2 "\tsha256:" $1 }' > "$meta/hash.tsv"
  # shellcheck disable=SC2016  # jq program, not shell expansion
  jq -n -R --rawfile refs "$meta/refs.tsv" --rawfile oids "$meta/oids.tsv" \
    --rawfile bl "$meta/baselines" --rawfile hs "$meta/hash.tsv" '
    ($bl | split("\n") | map(select(. != "") | split(" ")) | map({key: .[0], value: .[1]}) | from_entries) as $B
    | ($oids | split("\n") | map(select(. != "") | split("\t"))
       | reduce .[] as $o ({}; .[$o[0] + "|" + $o[1]] = $o[2])) as $O
    | ($hs | split("\n") | map(select(. != "") | split("\t")) | map({key: .[0], value: .[1]}) | from_entries) as $Hs
    | {schema_version: 3, generated_by: "doc-superpowers", generated_at: "2026-01-01T00:00:00Z",
       docs: ($refs | split("\n") | map(select(. != "") | split("\t"))
         | map(. as $r | ("docs/d/d" + $r[0] + ".md") as $k | ($r[2:] | unique) as $cr
           | {key: $k, value: {content_hash: $Hs[$k], code_refs: $cr, code_commit: $B[$r[1]],
               doc_type: "guide", replaces: null, superseded_by: null,
               last_verified: "2026-01-01T00:00:00Z", implementation: [],
               code_oids: (reduce $cr[] as $c ({}; .[$c] = $O[$r[1] + "|" + $c]))}})
         | from_entries)}' > docs/.doc-index.json || b_die "cannot write the index"
  "$B_BASH" "$B_INSTALL" install --git --claude >/dev/null 2>&1 || b_die "install.sh install --git --claude failed"
  git add -A docs .gitattributes 2>/dev/null || git add -A docs
  git -c core.hooksPath=/dev/null commit -q -m "index" || b_die "cannot commit the index"
  # The Claude hooks with their fixed budget off, beside their library.
  mkdir -p "$B_ROOT/claude"
  local f
  for f in .claude/hooks/doc-superpowers/*.sh; do
    sed 's/^BUDGET=[0-9]*$/BUDGET=0/' "$f" > "$B_ROOT/claude/${f##*/}"
  done
  B_HOOKS=$(git rev-parse --git-path hooks)
  case "$B_HOOKS" in /*) ;; *) B_HOOKS="$B_REPO/$B_HOOKS" ;; esac
  # The rows run each hook by its path; git itself (the setups' checkout,
  # commit and merge) runs none.
  mkdir -p "$B_ROOT/no-hooks"
  git config core.hooksPath "$B_ROOT/no-hooks"
  B_BASE=$(git rev-parse HEAD)
}

# --- Timing ------------------------------------------------------------------
B_FAIL=0
B_T=""
# b_time <cmd…>: wall seconds of one run into B_T (output discarded).
b_time() {
  local t0 t1
  t0=$(b_now)
  "$@" >/dev/null 2>&1 || true
  t1=$(b_now)
  B_T=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.2f", b - a }')
}
# b_row <label> <budget or -> <setup function> <cmd…>: the setup runs before
# each take, so every take measures the same state.
b_row() {
  local label="$1" budget="$2" setup="$3" best="" take=0 verdict
  shift 3
  while [ "$take" -lt 3 ]; do
    "$setup"
    b_time "$@"
    if [ -z "$best" ] || awk -v a="$B_T" -v b="$best" 'BEGIN { exit !(a < b) }'; then best=$B_T; fi
    take=$((take + 1))
    [ "$budget" != - ] || break
    awk -v a="$best" -v b="$budget" 'BEGIN { exit !(a <= b) }' && break
  done
  if [ "$budget" = - ]; then
    verdict="reported"
  elif awk -v a="$best" -v b="$budget" 'BEGIN { exit !(a <= b) }'; then
    verdict="ok (< ${budget}s)"
  else
    verdict="OVER (budget ${budget}s, best of 3)"
    B_FAIL=$((B_FAIL + 1))
  fi
  printf '  %-58s %7ss  %s\n' "$label" "$best" "$verdict"
}

b_reset() {
  git checkout -q -f main
  git reset -q --hard "$B_BASE"
  git clean -qfd src docs
}
# The first <n> code files, spread over the modules, from offset <s>.
b_pick() { git ls-files src | awk -v n="$1" -v s="$2" -v t="$B_FILES" 'NR % int(t / n) == s && c < n { print; c++ }'; }
b_touch() { while IFS= read -r p; do echo "edit" >> "$p"; done; }

s_staged100() { b_reset; b_pick 100 1 > "$B_ROOT/p100"; b_touch < "$B_ROOT/p100"; xargs git add -- < "$B_ROOT/p100"; }
s_committed100() { s_staged100; git commit -q -m "bench"; }
s_modified10() { b_reset; b_pick 10 2 | b_touch; }
s_doc_index() {
  local d
  b_reset
  b_pick 1 3 > "$B_ROOT/p1"; b_touch < "$B_ROOT/p1"; xargs git add -- < "$B_ROOT/p1"
  d=docs/d/d5.md
  echo "more" >> "$d"
  "$B_SHIM" update-index "$d" >/dev/null 2>&1 || true
  git add "$d" docs/.doc-index.json
}
s_side() {
  local i p
  b_reset
  git branch -f side "$B_BASE"
  git checkout -q side
  i=1
  b_pick 20 4 > "$B_ROOT/p20"
  while IFS= read -r p; do
    echo "side $i" >> "$p"; git add "$p"
    git commit -q -m "side $i"
    i=$((i + 1))
  done < "$B_ROOT/p20"
  git checkout -q main
}
s_merged() { s_side; git merge -q --no-edit side >/dev/null; }
s_none() { b_reset; }

b_gate() { printf '%s' '{"tool_input":{"command":"git commit -m bench"}}' | "$B_BASH" "$B_ROOT/claude/pre-commit-gate.sh"; }
b_sync() { printf '%s' '{"tool_input":{"command":"git commit -m bench"}}' | "$B_BASH" "$B_ROOT/claude/post-commit-sync.sh"; }
b_stop() { printf '{}' | "$B_BASH" "$B_ROOT/claude/session-summary.sh"; }
b_checkout() { "$B_BASH" "$B_HOOKS/post-checkout" "$B_BASE" "$(git rev-parse side)" 1; }
b_cf_behind() { "$B_SHIM" check-freshness --code-refs-from "$B_ROOT/p100"; }

load=$( (uptime 2>/dev/null || true) | sed 's/.*load average[s]*: *//')
echo "bench-hooks: N=$B_N docs, $B_FILES code files, $B_HIST history commits, scale $B_SCALE, bash ${BASH_VERSION:-?}, load ${load:-?}"
b_build
echo "  corpus: $(git rev-list --count HEAD) commits, index $(wc -c < docs/.doc-index.json | tr -d ' ') bytes"

export DOC_TOOLS="$B_SHIM" DOC_SUPERPOWERS_HOOK_BUDGET=0
unset DOC_SUPERPOWERS_SKIP DOC_SUPERPOWERS_QUIET DOC_SUPERPOWERS_STRICT

b_row "pre-commit (100 staged)" "$B_HOOK" s_staged100 "$B_BASH" "$B_HOOKS/pre-commit"
b_row "prepare-commit-msg, editor commit (100 staged)" "$B_HOOK" s_staged100 \
  "$B_BASH" "$B_HOOKS/prepare-commit-msg" "$B_ROOT/COMMIT_EDITMSG"
b_row "Claude pre-commit-gate (100 staged)" "$B_HOOK" s_staged100 b_gate
b_row "Claude post-commit-sync (100 committed)" "$B_HOOK" s_committed100 b_sync
b_row "pre-commit (1 file, its doc and the index staged)" "$B_HOOK" s_doc_index "$B_BASH" "$B_HOOKS/pre-commit"
b_row "post-checkout (20 files apart)" "$B_HOOK" s_side b_checkout
b_row "post-merge (20 files)" "$B_HOOK" s_merged "$B_BASH" "$B_HOOKS/post-merge" 0
b_row "Claude session-summary (10 modified)" "$B_STOP" s_modified10 b_stop
b_row "check-freshness, 100 files, counting commits_behind" - s_staged100 b_cf_behind
b_row "check-freshness --no-commits-behind, unscoped" - s_none "$B_SHIM" check-freshness --no-commits-behind
b_reset

if [ "$B_FAIL" -gt 0 ]; then
  echo "bench-hooks: FAIL ($B_FAIL row(s) over budget)"
  exit 1
fi
echo "bench-hooks: ok"
