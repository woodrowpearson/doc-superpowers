#!/usr/bin/env bash
# The archive step of doc-freshness-schedule.yml: runs the vendored
# `doc-tools.sh archive --json`, keeps its result on disk, writes only
# scalars to $GITHUB_OUTPUT, and lists the candidates in the run's step
# summary. Report only: it never moves a doc (`archive --apply` refuses
# under CI anyway), and it never fails the run. The create and close steps
# after it have no `if: always()`, so a failing step here would stop the
# stale-docs issue from updating.
#
# Usage: archive-report.sh
#
# Env:
#   BASE_REF             the base the quiet rule judges against
#                        (origin/<base branch>); unset or empty: the verb's
#                        own default
#   DOC_TOOLS            default .github/scripts/doc-tools.sh (the vendored copy)
#   RUNNER_TEMP          where the file goes (set by the runner)
#   GITHUB_OUTPUT        step-output file (set by the runner)
#   GITHUB_STEP_SUMMARY  the run's summary file (set by the runner); unset:
#                        the summary goes to stdout
#
# Files, in $RUNNER_TEMP: archive.json (the verb's --json result).
#
# Outputs: status=ok|error. With ok also count (the unblocked status and
# quiet candidates) and, when the verb ran, report (archive.json's path).
# A repository with no docs/.doc-index.json is ok with count 0.
#
# Exit codes: 0, always (bad usage: 2).
set -uo pipefail

if [ "$#" -gt 0 ]; then
  echo "Usage: $0" >&2
  exit 2
fi
if [ -z "${GITHUB_OUTPUT:-}" ]; then
  echo "GITHUB_OUTPUT is not set (this runs as a GitHub Actions step)" >&2
  exit 2
fi

INDEX=docs/.doc-index.json
DOC_TOOLS="${DOC_TOOLS:-.github/scripts/doc-tools.sh}"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
SHOW=200

out() {
  printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"
}

summary() {
  printf '%s\n' "$@" >> "$SUMMARY"
}

# error <why>: the list could not be made. Never a count.
error() {
  echo "::warning::doc-superpowers: could not list archive candidates: $1."
  out status error
  summary "### Archive candidates" "" "could not list archive candidates: $1." ""
  exit 0
}

if [ -z "${RUNNER_TEMP:-}" ] || [ ! -d "$RUNNER_TEMP" ]; then
  error "RUNNER_TEMP is not a directory"
fi
command -v jq >/dev/null 2>&1 || error "jq is not installed"

if [ ! -e "$INDEX" ]; then
  out status ok
  out count 0
  summary "### Archive candidates" "" "No $INDEX here (init has not run), so there is nothing to list." ""
  exit 0
fi
[ -x "$DOC_TOOLS" ] || error "$DOC_TOOLS is missing or not executable (re-run the doc-superpowers installer: install --ci)"

report="$RUNNER_TEMP/archive.json"
args=(archive --json)
[ -n "${BASE_REF:-}" ] && args+=(--base "$BASE_REF")
rc=0
"$DOC_TOOLS" "${args[@]}" > "$report" || rc=$?
# The list exits 0 whether or not there are candidates; 1 is an invalid
# config or index, 2 a usage error.
[ "$rc" -eq 0 ] || error "doc-tools.sh archive exited $rc (its message is above)"

count=$(jq -r '.summary | (.status + .quiet) | tostring' "$report" 2>/dev/null) || count=""
case "$count" in
  '' | *[!0-9]*) error "cannot read the archive result as archive --json output" ;;
esac
out status ok
out count "$count"
out report "$report"

# The section: a note for each rule that could not run, then one row per
# unblocked candidate (up to $SHOW), then the commands to run locally. A
# status text is the doc's own words: each "@" in it is followed by a
# zero-width space (U+200B), so it never mentions anyone (the issue body
# does the same).
# shellcheck disable=SC2016  # jq program
section=$(jq -r --argjson show "$SHOW" '
  def cut($n): if length > $n then .[0:$n - 1] + "…" else . end;
  def row: "- `\(.doc)` — \(.reason): "
    + ([(.detail // empty | tostring | gsub("[\r\n]+"; " ") | cut(120) | gsub("@"; "@\u200b")),
        (.last_change // empty | "last change \(.date), \(.days) days ago")]
       | if length == 0 then "—" else join("; ") end);
  [.candidates[] | select(.blocked == null)] as $c
  | ([.candidates[] | select(.blocked != null)] | length) as $nb
  | ["### Archive candidates", ""]
  + (if .quiet_available == false then ["quiet: unavailable (\(.quiet_unavailable_reason))", ""] else [] end)
  + (if .ledger_available == false then ["ledger items: unavailable (\(.ledger_unavailable_reason))", ""] else [] end)
  + (if ($c | length) == 0
     then ["No archive candidates."]
     else ["**\($c | length) candidate(s)** (\(.summary.status) by status, \(.summary.quiet) quiet), listed only: nothing is moved here.", ""]
          + ($c[0:$show] | map(row))
          + (if ($c | length) > $show then ["", "…and \(($c | length) - $show) more: run the list locally."] else [] end)
     end)
  + (if $nb > 0 then ["", "\($nb) blocked candidate(s): the local list says why."] else [] end)
  + ["", "Run locally: `doc-tools.sh archive`"]
  + (if ($c | length) == 0 then []
     elif .summary.status > 0
     then ["then `doc-tools.sh archive --apply` (the status candidates) or `doc-tools.sh archive --apply <docs>` (the named ones; a quiet candidate moves only by name)."]
     else ["then `doc-tools.sh archive --apply <docs>` (a quiet candidate moves only by name)."] end)
  + [""]
  | .[]' "$report" 2>/dev/null) || error "cannot read the archive result as archive --json output"
summary "$section"
echo "$count archive candidate(s)."
exit 0
