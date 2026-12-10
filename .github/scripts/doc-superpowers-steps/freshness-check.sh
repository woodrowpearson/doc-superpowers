#!/usr/bin/env bash
# The freshness step of the CI templates: runs the vendored
# `doc-tools.sh check-freshness`, keeps its result on disk, and writes only
# scalars to $GITHUB_OUTPUT. (An index-sized value in one step output, and
# from there in one env var, breaks at Linux's 128 KiB per-string limit.)
#
# Usage: freshness-check.sh gate|audit|scope
#   gate   doc-freshness-pr.yml. The docs this change leaves stale or missing.
#          A check that cannot run is a ::warning:: with status=failed and no
#          count (never "0 stale"), and under DOC_SUPERPOWERS_STRICT=1 an
#          ::error:: and exit 1. STRICT with docs out of date also exits 1,
#          after the outputs are written (the PR comment step still runs).
#   audit  doc-freshness-schedule.yml. The whole index. A check that cannot
#          run always exits 1 (the tracking issue is never closed on it).
#   scope  the AI templates' gate. How many indexed docs the change touches
#          (through a code ref, or the doc's own path). A check that cannot
#          run exits 1: the agent is neither run nor skipped on a guess.
#
# Env:
#   RANGE          <base>...<head>. Judge only the docs whose code_refs share a
#                  path segment with a path changed in it (check-freshness
#                  --code-refs-from), plus the indexed docs the change edits
#                  or deletes. Unset, or a side empty (no PR context): the
#                  whole index.
#   SCOPE_DOCS     scope only: an ERE (jq test); only index keys matching it
#                  count as affected (doc-spec-verify.yml: the specs).
#   DOC_SUPERPOWERS_STRICT  gate only: "1" = strict.
#   DOC_SUPERPOWERS_COVERAGE_STRICT  gate only: "1" = with a range, uncovered
#                  code or an unindexed doc, or a coverage verb that cannot
#                  run, is an ::error:: and exit 1, after the outputs are
#                  written. Separate from DOC_SUPERPOWERS_STRICT.
#   DOC_TOOLS      default .github/scripts/doc-tools.sh (the vendored copy)
#   RUNNER_TEMP    where the files go (set by the runner)
#   GITHUB_OUTPUT  step-output file (set by the runner)
#
# Files, in $RUNNER_TEMP: changed-files.txt; freshness.json (the check's raw
# result); freshness-all.json (with a RANGE: the unscoped result, for the
# docs the change deleted); freshness-report.json ({summary, docs}: only the
# stale and missing docs; in gate mode with a range also attested and
# unexplained, doc-tools.sh attested --range's two lists, or attested_error,
# one line, when that verb could not run) and uncovered and unindexed,
# doc-tools.sh coverage --range's two lists, or coverage_error, one line);
# attested.json and coverage.json (the verbs' output).
# Attested and unexplained stamps are report-only: never a failure, strict or
# not. Uncovered code and unindexed docs are report-only too, unless
# DOC_SUPERPOWERS_COVERAGE_STRICT=1.
#
# Outputs: status=ok|failed|no-index. With ok also stale, missing, count
# (stale + missing), affected (record and deprecated docs never count) and
# report (the report file's path).
#
# Exit codes: 0; 1 as above; 2 bad usage.
set -euo pipefail

MODE="${1:-}"
case "$MODE" in
  gate | audit | scope) ;;
  *)
    echo "Usage: $0 gate|audit|scope" >&2
    exit 2
    ;;
esac
if [ -z "${GITHUB_OUTPUT:-}" ]; then
  echo "GITHUB_OUTPUT is not set (this runs as a GitHub Actions step)" >&2
  exit 2
fi

INDEX=docs/.doc-index.json
DOC_TOOLS="${DOC_TOOLS:-.github/scripts/doc-tools.sh}"
STRICT="${DOC_SUPERPOWERS_STRICT:-0}"
COVERAGE_STRICT="${DOC_SUPERPOWERS_COVERAGE_STRICT:-0}"

out() {
  printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"
}

# fail <why>: the check could not run. Never a count.
# Under DOC_SUPERPOWERS_COVERAGE_STRICT=1 with a range, a check that could not
# run never reached coverage, so it fails closed too.
fail() {
  out status failed
  if [ "$MODE" = gate ] && [ "$STRICT" != 1 ] \
     && { [ "$COVERAGE_STRICT" != 1 ] || [ -z "${RANGE:-}" ]; }; then
    echo "::warning::doc-superpowers: the freshness check could not run: $1. Nothing is known to be current (DOC_SUPERPOWERS_STRICT is off, so the PR is not blocked)."
    exit 0
  fi
  if [ "$MODE" = gate ] && [ "$STRICT" != 1 ]; then
    echo "::error::doc-superpowers: the freshness check could not run: $1, so coverage was not checked (DOC_SUPERPOWERS_COVERAGE_STRICT=1)."
    exit 1
  fi
  echo "::error::doc-superpowers: the freshness check could not run: $1."
  exit 1
}

if [ -z "${RUNNER_TEMP:-}" ] || [ ! -d "$RUNNER_TEMP" ]; then
  fail "RUNNER_TEMP is not a directory"
fi
command -v jq >/dev/null 2>&1 || fail "jq is not installed"

# The range: both sides resolved, or none.
base="" head=""
if [ -n "${RANGE:-}" ]; then
  case "$RANGE" in
    *...*)
      base="${RANGE%%...*}"
      head="${RANGE#*...}"
      ;;
    *) fail "RANGE '$RANGE' is not <base>...<head>" ;;
  esac
  if [ -n "$base" ] && [ -n "$head" ]; then
    b=$(git rev-parse --verify --quiet "$base^{commit}") \
      || fail "cannot resolve the range base '$base' (is the history fetched? actions/checkout needs fetch-depth: 0)"
    h=$(git rev-parse --verify --quiet "$head^{commit}") || fail "cannot resolve the range head '$head'"
    base="$b" head="$h"
  else
    base="" head=""
  fi
fi

if [ ! -e "$INDEX" ]; then
  if [ -n "$base" ] && git cat-file -e "$base:$INDEX" 2>/dev/null; then
    fail "$INDEX exists at the base ($base) but not here: the change deletes the index"
  fi
  echo "::notice::doc-superpowers: no $INDEX here (init has not run), so there is nothing to check."
  out status no-index
  exit 0
fi
[ -x "$DOC_TOOLS" ] || fail "$DOC_TOOLS is missing or not executable (re-run the doc-superpowers installer: install --ci)"

changed="$RUNNER_TEMP/changed-files.txt"
raw="$RUNNER_TEMP/freshness.json"
all="$RUNNER_TEMP/freshness-all.json"
report="$RUNNER_TEMP/freshness-report.json"
: > "$changed"
if [ -n "$base" ]; then
  # -z: git quotes no name (it quotes one holding '"', a backslash or a tab
  # even with core.quotePath=false, and a quoted name matches no ref).
  git diff -z --name-only --no-renames "$base...$head" | tr '\000' '\n' > "$changed" \
    || fail "git diff $base...$head failed"
  "$DOC_TOOLS" check-freshness --code-refs-from "$changed" > "$raw" \
    || fail "doc-tools.sh check-freshness exited non-zero (its message is above)"
  "$DOC_TOOLS" check-freshness > "$all" \
    || fail "doc-tools.sh check-freshness exited non-zero (its message is above)"
else
  "$DOC_TOOLS" check-freshness > "$raw" \
    || fail "doc-tools.sh check-freshness exited non-zero (its message is above)"
  cp "$raw" "$all" || fail "cannot copy $raw"
fi

# The report: the stale and missing docs in scope, plus the indexed docs the
# change deleted (a scoped check misses them when their refs are unchanged).
# Affected: the docs in scope and the indexed docs the change touched,
# neither deprecated nor a record, and matching SCOPE_DOCS when given.
# shellcheck disable=SC2016  # jq program
jq -n --slurpfile s "$raw" --slurpfile a "$all" --rawfile ch "$changed" --arg re "${SCOPE_DOCS:-}" '
  def result($r): if ($r | type) == "object" and ($r.docs | type) == "object" then $r.docs
                  else error("not a check-freshness result") end;
  result($s[0]) as $scoped
  | result($a[0]) as $every
  | ($ch | split("\n") | map(select(. != "")) | map({key: ., value: true}) | from_entries) as $chg
  | (($scoped | with_entries(select(.value.status == "stale" or .value.status == "missing")))
     + ($every | with_entries(select(.value.status == "missing" and ($chg[.key] // false))))) as $bad
  | (($scoped + ($every | with_entries(select($chg[.key] // false))))
     | with_entries(select(.value.status != "deprecated" and .value.record != true))
     | with_entries(select($re == "" or (.key | test($re))))) as $aff
  | {summary: {stale: ([$bad[] | select(.status == "stale")] | length),
               missing: ([$bad[] | select(.status == "missing")] | length),
               affected: ($aff | length)},
     docs: $bad}' > "$report" \
  || fail "cannot read the check's result as check-freshness JSON"

# gate with a range: the attested and unexplained stamps the change brings
# (doc-tools.sh attested --range), added to the report as two arrays. Report
# only: they never change the verdict or the exit code. When the verb cannot
# run, the arrays are absent and attested_error holds one line instead.
attested_err=""
if [ "$MODE" = gate ] && [ -n "$base" ]; then
  att="$RUNNER_TEMP/attested.json"
  if "$DOC_TOOLS" attested --range "$base...$head" > "$att" 2> "$att.err" \
    && jq --slurpfile a "$att" '
         if ($a | length) == 1 and ($a[0].attested | type) == "array" and ($a[0].unexplained | type) == "array"
         then . + {attested: $a[0].attested, unexplained: $a[0].unexplained}
         else error("not an attested result") end' "$report" > "$report.new" 2>/dev/null \
    && mv "$report.new" "$report"; then
    :
  else
    # Its ERROR line (a tool-version WARN may come first), else its first line.
    attested_err=$(grep -m 1 '^ERROR' "$att.err" 2>/dev/null || grep -m 1 '[^[:space:]]' "$att.err" 2>/dev/null || true)
    attested_err="${attested_err:-doc-tools.sh attested gave no list}"
    jq --arg e "$attested_err" '. + {attested_error: $e}' "$report" > "$report.new" \
      && mv "$report.new" "$report" \
      || fail "cannot write $report"
  fi
fi

# gate with a range: the code no living doc lists and the docs the index
# lacks (doc-tools.sh coverage --range), added to the report as two arrays and
# as the step outputs uncovered and unindexed. Report only. When the verb
# cannot run, the arrays and outputs are absent and coverage_error holds one
# line instead.
coverage_err=""
cov_uncovered="" cov_unindexed=""
if [ "$MODE" = gate ] && [ -n "$base" ]; then
  cov="$RUNNER_TEMP/coverage.json"
  if "$DOC_TOOLS" coverage --range "$base...$head" > "$cov" 2> "$cov.err" \
    && jq --slurpfile c "$cov" '
         if ($c | length) == 1 and ($c[0].uncovered | type) == "array" and ($c[0].unindexed | type) == "array"
         then . + {uncovered: $c[0].uncovered, unindexed: $c[0].unindexed}
         else error("not a coverage result") end' "$report" > "$report.new" 2>/dev/null \
    && mv "$report.new" "$report"; then
    cov_uncovered=$(jq -r '.uncovered | length' "$report")
    cov_unindexed=$(jq -r '.unindexed | length' "$report")
  else
    coverage_err=$(grep -m 1 '^ERROR' "$cov.err" 2>/dev/null || grep -m 1 '[^[:space:]]' "$cov.err" 2>/dev/null || true)
    coverage_err="${coverage_err:-doc-tools.sh coverage gave no list}"
    jq --arg e "$coverage_err" '. + {coverage_error: $e}' "$report" > "$report.new" \
      && mv "$report.new" "$report" \
      || fail "cannot write $report"
  fi
fi

counts=$(jq -r '.summary | "\(.stale) \(.missing) \(.affected)"' "$report") || fail "cannot read $report"
# shellcheck disable=SC2086  # three numbers
set -- $counts
stale="$1" missing="$2" affected="$3"
count=$((stale + missing))
out status ok
out stale "$stale"
out missing "$missing"
out count "$count"
out affected "$affected"
out report "$report"
if [ -n "$cov_uncovered" ]; then
  out uncovered "$cov_uncovered"
  out unindexed "$cov_unindexed"
fi

scope_note="${base:+ for the changes in ${base:0:12}...${head:0:12}}"
case "$MODE" in
  scope)
    if [ "$affected" -eq 0 ]; then
      echo "::notice::doc-superpowers: the change touches no indexed doc${SCOPE_DOCS:+ matching $SCOPE_DOCS} or its code; the agent is skipped."
    else
      echo "$affected indexed doc(s) touched$scope_note ($stale stale, $missing missing)."
    fi
    ;;
  *)
    echo "$stale stale, $missing missing doc(s)$scope_note."
    # Each line starts with its status label; a key's control characters are
    # replaced, so no key line can begin a workflow command.
    jq -r '[.docs | to_entries[] | "  \(.value.status): \(.key | gsub("[\u0000-\u001f\u007f]"; "?"))"] | .[:200][]' "$report"
    if [ -n "$attested_err" ]; then
      # One line, never a workflow command (it holds a revision name).
      echo "Attested stamps: could not run: $(printf '%s' "$attested_err" | LC_ALL=C tr '\000-\037\177' '?')"
    fi
    if [ -n "$coverage_err" ]; then
      echo "Coverage: could not run: $(printf '%s' "$coverage_err" | LC_ALL=C tr '\000-\037\177' '?')"
    fi
    # Paths are untrusted text: control characters print as "?", and each line
    # starts with a fixed label.
    # shellcheck disable=SC2016  # jq program
    jq -r '
      def clean: tostring | gsub("[\u0000-\u001f\u007f]"; "?");
      (.uncovered // []) as $c | (.unindexed // []) as $n
      | (if ($c | length) > 0 then
           ["Uncovered code in this change (no living doc lists it):"]
           + [$c[:200][] | "  - \(clean)"]
         else [] end)
      + (if ($n | length) > 0 then
           ["Docs in this change the index lacks (doc-tools.sh add-entry):"]
           + [$n[:200][] | "  - \(clean)"]
         else [] end)
      | .[]' "$report" || echo "Coverage: cannot be printed from $report."
    # Docs, reasons and refs are untrusted text: every control character
    # (U+0000-U+001F, U+007F; the runner ends a line at \r as at \n) prints
    # as "?", and each line starts with a fixed label, so none can start
    # with "::" (a workflow command). Reasons are JSON-quoted as well.
    # shellcheck disable=SC2016  # jq program
    jq -r '
      def clean: tostring | gsub("[\u0000-\u001f\u007f]"; "?");
      def refs: [.refs[]? | .ref | clean] | join(", ");
      (.attested // []) as $a | (.unexplained // []) as $u
      | (if ($a | length) > 0 then
           ["Attested in this change (a stated reason, not a verification):"]
           + [$a[:200][] | "  - \(.doc | clean): reason \(.reason | clean | tojson); refs \(refs)"]
         else [] end)
      + (if ($u | length) > 0 then
           ["Unexplained stamps (re-stamped with the code moved, the text unchanged and no reason):"]
           + [$u[:200][] | "  - \(.doc | clean): refs \(refs)"]
         else [] end)
      | .[]' "$report" || echo "Attested stamps: cannot be printed from $report."
    if [ "$MODE" = gate ] && [ "$STRICT" = 1 ] && [ "$count" -gt 0 ]; then
      echo "::error::$count doc(s) stale or missing for this change (DOC_SUPERPOWERS_STRICT=1). Update them with /doc-superpowers update, then doc-tools.sh update-index <doc>; a doc you read and found still true: doc-tools.sh update-index <doc> --unchanged-because \"<why>\"."
      exit 1
    fi
    # Coverage strict: judged only where coverage ran (gate with a range).
    if [ "$MODE" = gate ] && [ "$COVERAGE_STRICT" = 1 ] && [ -n "$base" ]; then
      if [ -n "$coverage_err" ]; then
        echo "::error::doc-superpowers: the coverage check could not run (DOC_SUPERPOWERS_COVERAGE_STRICT=1); its message is above."
        exit 1
      fi
      if [ $((cov_uncovered + cov_unindexed)) -gt 0 ]; then
        echo "::error::$cov_uncovered changed path(s) no living doc lists and $cov_unindexed doc(s) the index lacks (DOC_SUPERPOWERS_COVERAGE_STRICT=1). List the code in a doc's code_refs (doc-tools.sh set-code-refs) and add new docs to the index (doc-tools.sh add-entry)."
        exit 1
      fi
    fi
    ;;
esac
