#!/usr/bin/env bash
# check-self-install.sh — this repository's self-installed tiers are exactly
# what the installer writes today (#27: the body of tests.yml's "Self-installed
# CI tier matches its templates" step, moved here so CI and scripts/check-ci.sh
# run the same code). For this repository only: it is not shipped to a
# consuming project's .github/scripts/.
#
# This repository installs its own CI tier (scripts/hooks/install.sh install
# --ci), and nothing else notices those copies going stale: for months its
# freshness workflows called a .github/scripts/doc-tools.sh that was never
# committed. So every self-installed file must be exactly what the installer
# writes today: each workflow that .claude/doc-superpowers/installed.json
# records as installed, rendered from its template with the recorded choices
# (install.sh's render_workflow substitutions), and byte copies of
# doc-tools.sh and of the helpers — with every script a workflow runs present
# and executable. Plus the git tier's one committed piece, the .gitattributes
# merge-driver block. After changing a template, doc-tools.sh or a CI helper
# script, run `bash scripts/hooks/install.sh install --ci` and commit the
# result.
#
# Runs against the checkout it is in (the directory above scripts/), whatever
# the working directory. Each finding is a GitHub "::error file=…::" line;
# exits 1 on any. $BASH_BIN (default: this interpreter) runs doc-tools.sh;
# $RUNNER_TEMP (default: a private temp directory) holds the renders.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
BASH_BIN="${BASH_BIN:-${BASH:-bash}}"
if [ -n "${RUNNER_TEMP:-}" ]; then
  work=$(mktemp -d "$RUNNER_TEMP/self-install.XXXXXX")
else
  work=$(mktemp -d "${TMPDIR:-/tmp}/doc-sp-self-install.XXXXXX")
fi
trap 'rm -rf "$work"' EXIT

state=.claude/doc-superpowers/installed.json
fail=0 git_fail=0
drift() { echo "::error file=$1::$2"; fail=1; }
esc() { printf '%s' "$1" | sed -e 's/[\\|&]/\\&/g'; }
# companion <name>: a script of scripts/ that doc-tools.sh vendors beside the
# step scripts (its _TOOLS_STEP_COMPANIONS, read from the checkout's copy).
companions=$(sed -n 's/^_TOOLS_STEP_COMPANIONS="\(.*\)"$/\1/p' scripts/doc-tools.sh)
companion() {
  case " $companions " in
    *" $1 "*) [ -f "scripts/$1" ] ;;
    *) return 1 ;;
  esac
}
[ -f "$state" ] || { echo "::error::$state is missing"; exit 1; }
base=$(esc "$(jq -r '.tiers.ci.base_branch' "$state")")
cron=$(esc "$(jq -r '.tiers.ci.cron' "$state")")
strict=$(jq -r 'if .tiers.ci.ci_strict == true then 1 else 0 end' "$state")
covstrict=$(jq -r 'if .tiers.ci.coverage_strict == true then 1 else 0 end' "$state")
# The test workflow doc-index-resolve dispatches (none: empty).
rtw=$(esc "$(jq -r '.tiers.ci.resolve_test_workflow // empty' "$state")")
rpi=$(esc "$(jq -r '.tiers.ci.resolve_test_pr_input // empty' "$state")")
rpr=$(esc "$(jq -r '.tiers.ci.resolve_pr_runs // empty' "$state")")
installed=$(jq -r '.tiers.ci.workflows // {} | to_entries[] | select(.value.state == "installed") | .key' "$state")
version="" market="" steps_run=""
[ -n "$installed" ] || drift "$state" "records no installed workflow"
for t in scripts/hooks/ci/*.yml; do
  w=$(basename "$t" .yml)
  f=.github/workflows/$w.yml
  if ! printf '%s\n' "$installed" | grep -qxF "$w"; then
    [ ! -e "$f" ] || drift "$f" "exists but $state does not record $w as installed"
    continue
  fi
  if [ -z "$version" ] && grep -q '__VERSION__' "$t"; then
    version=$(esc "v$("$BASH_BIN" scripts/doc-tools.sh tools version)")
  fi
  # The AI templates' marketplace URL (install.sh plugin_marketplace_url):
  # the recorded --marketplace-url, else plugin.json's repository as .git.
  if [ -z "$market" ] && grep -q '__MARKETPLACE_URL__' "$t"; then
    market=$(jq -r '.tiers.ci.marketplace_url // empty' "$state")
    if [ -z "$market" ]; then
      market=$(jq -r '.repository | if type == "object" then .url else . end // empty' .claude-plugin/plugin.json 2>/dev/null || true)
      market="${market%/}"
      case "$market" in "" | *.git) ;; *) market="$market.git" ;; esac
    fi
    market=$(esc "$market")
  fi
  # The plugin commit is read from the tag when installed: the file's own.
  pin=$(sed -n 's/^ *DOC_SUPERPOWERS_COMMIT: "\([0-9a-f]*\)".*/\1/p' "$f" | head -n 1)
  sed -e "s|__BASE_BRANCH__|$base|g" -e "s|__VERSION__|$version|g" \
    -e "s|__CRON_SCHEDULE__|$cron|g" -e "s|__CI_STRICT__|$strict|g" \
    -e "s|__COVERAGE_STRICT__|$covstrict|g" \
    -e "s|__MARKETPLACE_URL__|$market|g" -e "s|__PLUGIN_COMMIT__|$pin|g" \
    -e "s|__RESOLVE_TEST_WORKFLOW__|$rtw|g" \
    -e "s|__RESOLVE_TEST_PR_INPUT__|$rpi|g" \
    -e "s|__RESOLVE_PR_RUNS__|$rpr|g" \
    "$t" > "$work/$w.rendered.yml"
  diff -u "$work/$w.rendered.yml" "$f" \
    || drift "$f" "differs from $t rendered with the choices in $state"
  for p in $(grep -oE '\.github/scripts/[A-Za-z0-9._/-]+\.sh' "$f" | sort -u || true); do
    [ -x "$p" ] || drift "$f" "runs $p, which is not vendored (or not executable)"
  done
  steps_run="$steps_run $(grep -v '^[[:space:]]*#' "$f" | grep -oE '\.github/scripts/doc-superpowers-steps/[A-Za-z0-9._-]+\.sh' \
    | sed 's|.*/||' | sort -u | tr '\n' ' ' || true)"
  # On a ledger host (docs/ledger/config.json), the claims step's V5 reads
  # ledger trackers through the ledger set beside the vendored doc-tools.sh
  # (install --ci ships it there only).
  if [ -f docs/ledger/config.json ] \
    && grep -qF '.github/scripts/doc-superpowers-steps/claims-check.sh' "$f" \
    && [ ! -f .github/scripts/ledger/lib.sh ]; then
    drift "$f" "runs claims-check.sh without the vendored ledger helper set (.github/scripts/ledger/)"
  fi
done
# A doc-superpowers workflow with no template (a retired one, such as
# doc-index-update) is drift too, on disk or recorded in the state.
for f in .github/workflows/*.yml; do
  [ -f "$f" ] || continue
  w=$(basename "$f" .yml)
  [ ! -f "scripts/hooks/ci/$w.yml" ] || continue
  # (awk, not head | grep -q: pipefail would read a SIGPIPE as no match)
  ! awk 'NR <= 5 && /doc-superpowers workflow v[0-9]/ { m = 1 } END { exit !m }' "$f" \
    || drift "$f" "is a doc-superpowers workflow with no template (retired): install --ci removes it"
done
for w in $installed; do
  [ -f "scripts/hooks/ci/$w.yml" ] || drift "$state" "records $w as installed, but it has no template (retired)"
done
cmp scripts/doc-tools.sh .github/scripts/doc-tools.sh \
  || drift .github/scripts/doc-tools.sh "differs from scripts/doc-tools.sh"
[ -x .github/scripts/doc-tools.sh ] || drift .github/scripts/doc-tools.sh "is not executable"
# Each vendored directory against its source: the CI helpers'
# scripts/hooks/ci/<dir>/*.sh, and the ledger helper set's scripts/ledger/
# (*.sh, *.awk, *.jq) and scripts/adapters/*.sh. Scripts must be executable;
# the awk and jq programs are data.
for d in .github/scripts/*/; do
  [ -d "$d" ] || continue
  d=$(basename "$d")
  case "$d" in
    ledger | adapters) src=scripts/$d ;;
    *) src=scripts/hooks/ci/$d ;;
  esac
  for f in ".github/scripts/$d"/*; do
    p="$src/$(basename "$f")"
    # A step companion (doc-tools.sh's _TOOLS_STEP_COMPANIONS: the index merge
    # driver) is a script of scripts/ vendored beside the step that runs it.
    if [ "$d" = doc-superpowers-steps ] && [ ! -f "$p" ] && companion "$(basename "$f")"; then
      p="scripts/$(basename "$f")"
    fi
    if [ ! -f "$p" ]; then
      drift "$f" "is not a plugin helper (no $p)"
      continue
    fi
    cmp "$p" "$f" || drift "$f" "differs from $p"
    case "$f" in
      *.sh) [ -x "$f" ] || drift "$f" "is not executable" ;;
    esac
  done
  # The step scripts go one by one (below); every other set whole.
  [ "$d" != doc-superpowers-steps ] || continue
  for p in "$src"/*.sh "$src"/*.awk "$src"/*.jq; do
    [ -f "$p" ] || continue
    [ -e ".github/scripts/$d/$(basename "$p")" ] \
      || drift ".github/scripts/$d" "lacks $(basename "$p") (a partial helper install)"
  done
done
# doc-superpowers-steps/ holds exactly the step scripts the installed
# workflows run, with each sibling one of them runs ("$(dirname "$0")/<name>.sh"):
# install --ci vendors no other.
queue=$(printf '%s' "$steps_run" | tr -s ' ' | sed 's/^ //; s/ $//') need=""
while [ -n "$queue" ]; do
  n="${queue%% *}"
  if [ "$n" = "$queue" ]; then queue=""; else queue="${queue#* }"; fi
  case " $need " in *" $n "*) continue ;; esac
  need="$need $n"
  p=scripts/hooks/ci/doc-superpowers-steps/$n
  if [ ! -f "$p" ] && companion "$n"; then
    [ -x ".github/scripts/doc-superpowers-steps/$n" ] \
      || drift ".github/scripts/doc-superpowers-steps" "lacks $n, which an installed workflow's step script runs"
    continue
  fi
  [ -f "$p" ] || continue
  [ -x ".github/scripts/doc-superpowers-steps/$n" ] \
    || drift ".github/scripts/doc-superpowers-steps" "lacks $n, which an installed workflow's step script runs"
  queue=$(printf '%s %s' "$queue" "$(grep -v '^[[:space:]]*#' "$p" | grep -oE '\$\(dirname "\$0"\)/[A-Za-z0-9_.-]+\.sh' \
    | sed 's|.*/||' | tr '\n' ' ' || true)" | tr -s ' ' | sed 's/^ //; s/ $//')
done
for f in .github/scripts/doc-superpowers-steps/*; do
  [ -f "$f" ] || continue
  case " $need " in
    *" $(basename "$f") "*) ;;
    *) drift "$f" "is a step script no installed workflow runs (install --ci removes it)" ;;
  esac
done
# The git tier's one committed piece: the index merge-driver attribute.
if [ "$(git check-attr merge -- docs/.doc-index.json)" != "docs/.doc-index.json: merge: doc-index" ]; then
  echo "::error file=.gitattributes::does not route docs/.doc-index.json to the doc-index merge driver"
  git_fail=1
fi
[ "$fail" = 0 ] \
  || echo "::error::the self-installed CI tier drifted: run bash scripts/hooks/install.sh install --ci and commit the result"
[ "$git_fail" = 0 ] \
  || echo "::error::the .gitattributes merge-driver block is missing: run bash scripts/hooks/install.sh install --git and commit .gitattributes"
[ "$fail" = 0 ] && [ "$git_fail" = 0 ] || exit 1
# shellcheck disable=SC2086  # the workflow names, one word each
echo "Self-installed CI tier matches its templates:" $installed
