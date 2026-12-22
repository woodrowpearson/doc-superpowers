#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=scripts/test-helpers.sh
source "$SCRIPT_DIR/test-helpers.sh"

# Run doc-tools.sh under the interpreter this suite was launched with,
# not whatever `#!/usr/bin/env bash` resolves to. See bash_bin_shim().
DOC_TOOLS="$(bash_bin_shim "$SCRIPT_DIR/doc-tools.sh")"
MERGE_DRIVER_FOR_AM="$(bash_bin_shim "$SCRIPT_DIR/merge-doc-index.sh")"

# --- Harness self-tests ---

# `echo "$h" | grep -q` under `set -o pipefail` is a race: grep exits on the
# first match, echo then takes SIGPIPE (141), and pipefail reports the pipeline
# as failed. assert_not_contains read that as "needle absent" — a false PASS
# with the forbidden string present — and assert_contains as a false FAIL.
# Once the haystack outgrows the pipe buffer (64 KiB) and the needle is near
# the top, the race is lost almost every time, so a bounded loop is a reliable
# probe. Each probe runs in a command-substitution subshell so its PASS/FAIL
# bookkeeping never reaches the suite's own counters.
test_harness_asserts_are_pipefail_safe() {
  echo "test: harness: assert_contains / assert_not_contains are pipefail-safe on a >=64 KiB haystack"
  local needle='FORBIDDEN-NEEDLE' line hay="" i=0
  line=$(printf '%0120d' 0)
  while [ "$i" -lt 500 ]; do
    hay="${hay}${line} ${needle}"$'\n'
    i=$((i + 1))
  done
  local runs=500 k=0 false_pass=0 false_fail=0 probe
  while [ "$k" -lt "$runs" ]; do
    probe=$(set -o pipefail; FAIL=0; assert_not_contains "$hay" "$needle" "probe" >/dev/null; echo "$FAIL")
    [ "$probe" = "1" ] || false_pass=$((false_pass + 1))
    probe=$(set -o pipefail; FAIL=0; assert_contains "$hay" "$needle" "probe" >/dev/null; echo "$FAIL")
    [ "$probe" = "0" ] || false_fail=$((false_fail + 1))
    k=$((k + 1))
  done
  assert_eq "0" "$false_pass" "assert_not_contains: 0 false PASS in $runs runs (${#hay}-byte haystack, needle x500)"
  assert_eq "0" "$false_fail" "assert_contains: 0 false FAIL in $runs runs (${#hay}-byte haystack, needle x500)"
}

# An interrupted suite must stop, not return from the INT handler into the
# next test with its scratch root already deleted.
test_harness_int_stops_suite_and_cleans_up() {
  echo "test: harness: SIGINT ends the suite (rc 130) and removes its scratch root"
  local probe out rc=0
  # A suite launched with '&' from a non-interactive shell inherits SIGINT
  # ignored (POSIX), and a signal ignored on entry can be neither trapped nor
  # reset: the probe below would survive its own kill -INT and read as a
  # broken harness. Detect that disposition and skip loudly instead.
  if [ "$("$BASH_BIN" -c 'kill -INT $$; echo ALIVE' 2>/dev/null)" = ALIVE ]; then
    record_skip "harness SIGINT self-test: SIGINT is ignored in this run (the suite was started in the background with '&'), so it cannot be delivered — run the suite in the foreground to cover it"
    return 0
  fi
  probe=$(harness_mktemp int-probe)
  cat > "$probe" <<EOF
source "$SCRIPT_DIR/test-helpers.sh"
echo "root=\$_HARNESS_BASE"
kill -INT \$\$
echo "STILL-RUNNING"
EOF
  out=$("$BASH_BIN" "$probe" 2>&1) || rc=$?
  local root
  root=$(sed -n 's/^root=//p' <<<"$out")
  assert_eq "130" "$rc" "suite exits 130 on SIGINT"
  assert_not_contains "$out" "STILL-RUNNING" "no test code runs after SIGINT"
  assert_true "scratch root removed on SIGINT ($root)" test -n "$root" -a ! -e "$root"
}

# --- Tests ---

# Exit 2 is the command-line-error status (sweep 05ea982 I-4): no subcommand
# and an unknown one are both usage errors; --help is a successful request.
test_no_args_prints_usage() {
  echo "test: no args prints usage and exits 2"
  setup
  set +e
  local output
  output=$("$DOC_TOOLS" 2>&1)
  local exit_code=$?
  set -e
  assert_eq "2" "$exit_code" "exits 2 with no args"
  assert_contains "$output" "Usage" "prints usage"
  teardown
}

test_unknown_subcommand_prints_usage() {
  echo "test: unknown subcommand is named, prints usage and exits 2"
  setup
  set +e
  local output
  output=$("$DOC_TOOLS" unknown 2>&1)
  local exit_code=$?
  set -e
  assert_eq "2" "$exit_code" "exits 2 with unknown subcommand"
  assert_contains "$output" "unknown subcommand 'unknown'" "names the unknown subcommand"
  assert_contains "$output" "Usage" "prints usage for unknown subcommand"
  teardown
}

test_help_flag() {
  echo "test: --help prints usage and exits 0"
  setup
  set +e
  local output
  output=$("$DOC_TOOLS" --help 2>&1)
  local exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0 with --help"
  assert_contains "$output" "Usage" "prints usage for --help"
  teardown
}

test_build_index_creates_index() {
  echo "test: build-index creates docs/.doc-index.json"
  setup
  local mapping="docs/architecture.md:src/:architecture"
  echo "$mapping" | "$DOC_TOOLS" build-index
  assert_file_exists "docs/.doc-index.json" "index file created"
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" ".schema_version" "3" "schema_version is 3"
  assert_json_field "$json" ".generated_by" "doc-superpowers" "generated_by is doc-superpowers"
  teardown
}

test_build_index_hashes_doc() {
  echo "test: build-index stores content hash"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local json
  json=$(cat docs/.doc-index.json)
  local stored_hash
  stored_hash=$(echo "$json" | jq -r '.docs["docs/architecture.md"].content_hash')
  local expected_hash
  expected_hash="sha256:$(hash_file docs/architecture.md)"
  assert_eq "$expected_hash" "$stored_hash" "content hash matches"
  teardown
}

# _advice_tools <dir> <jq --version> <git --version> <awk --version>: wrappers
# that print those strings for --version and otherwise run the real tool.
_advice_tools() {
  local d="$1" real
  mkdir -p "$d"
  for t in "jq|--version|$2" "git|--version|$3" "awk|--version|$4"; do
    local name="${t%%|*}" rest="${t#*|}"
    real=$(command -v "$name")
    cat > "$d/$name" <<EOF
#!/bin/sh
if [ "\$1" = "${rest%%|*}" ] || { [ "$name" = git ] && [ "\$1" = version ]; }; then
  printf '%s\n' '${rest#*|}'
  exit 0
fi
exec '$real' "\$@"
EOF
    chmod +x "$d/$name"
  done
}

# _advice <jq> <git> <awk>: runs check-freshness with those versions and a new day's
# stamp; ADVICE_ERR its stderr, ADVICE_RC its exit, ADVICE_OUT its stdout.
_advice() {
  local d
  d=$(harness_mktemp_d advice)
  _advice_tools "$d" "$1" "$2" "$3"
  rm -rf "$XDG_CACHE_HOME/doc-superpowers"
  ADVICE_RC=0
  ADVICE_OUT=$(PATH="$d:$PATH" DOC_SUPERPOWERS_NO_TOOL_ADVICE= "$DOC_TOOLS" check-freshness 2>"$d/err") || ADVICE_RC=$?
  ADVICE_ERR=$(cat "$d/err")
}

test_tool_advice_names_versions_with_known_holes() {
  echo "test: check_deps warns, once a day, about a jq, git or gawk older than the fixes"
  local ok_jq=jq-1.8.2 ok_git="git version 2.56.0" ok_awk="awk version 20200816" saved="${XDG_CACHE_HOME:-}"
  export XDG_CACHE_HOME
  XDG_CACHE_HOME=$(harness_mktemp_d cache)
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index

  _advice "$ok_jq" "$ok_git" "$ok_awk"
  assert_eq "0|" "$ADVICE_RC|$ADVICE_ERR" "current tools: no warning"

  _advice "jq-1.7.1-apple" "$ok_git" "$ok_awk"
  assert_eq "0" "$ADVICE_RC" "an old jq: still exits 0"
  assert_contains "$ADVICE_ERR" "WARN: jq 1.7.1" "…a WARN names it"
  assert_contains "$ADVICE_ERR" "1.8.2" "…and the version with the fixes"
  assert_contains "$ADVICE_ERR" "DOC_SUPERPOWERS_NO_TOOL_ADVICE" "…and how to silence it"
  assert_not_contains "$ADVICE_OUT" "WARN" "…on stderr only"
  _advice "jq-1.6" "$ok_git" "$ok_awk"
  assert_contains "$ADVICE_ERR" "WARN: jq 1.6" "the floor itself still warns"
  _advice "jq-master-abc123" "$ok_git" "$ok_awk"
  assert_eq "" "$ADVICE_ERR" "a jq with no parsable version: nothing to say"

  local v
  for v in "git version 2.39.5 (Apple Git-154)" "git version 2.43.6" "git version 2.47.2" "git version 2.50.0"; do
    _advice "$ok_jq" "$v" "$ok_awk"
    local num="${v#git version }"
    assert_contains "$ADVICE_ERR" "WARN: git ${num%% *}" "$v: warned (each maintained branch has its own fix)"
  done
  for v in "git version 2.43.7" "git version 2.47.3" "git version 2.50.1" "git version 2.51.0"; do
    _advice "$ok_jq" "$v" "$ok_awk"
    assert_eq "" "$ADVICE_ERR" "$v: has the fixes"
  done

  _advice "$ok_jq" "$ok_git" "GNU Awk 5.4.0, API 4.0"
  assert_contains "$ADVICE_ERR" "WARN: gawk 5.4.0" "gawk 5.4.0: warned"
  _advice "$ok_jq" "$ok_git" "GNU Awk 5.4.1, API 4.0"
  assert_eq "" "$ADVICE_ERR" "gawk 5.4.1: has the fixes"
  _advice "$ok_jq" "$ok_git" "mawk 1.3.4 20200120"
  assert_eq "" "$ADVICE_ERR" "mawk: nothing to say"

  # On a ledger host, in-flight fetches read a shared remote.
  _advice "$ok_jq" "git version 2.54.0" "$ok_awk"
  assert_eq "" "$ADVICE_ERR" "git 2.54 without a ledger: nothing to say"
  mkdir -p docs/ledger
  printf '{}\n' > docs/ledger/config.json
  _advice "$ok_jq" "git version 2.54.0" "$ok_awk"
  assert_contains "$ADVICE_ERR" "WARN: git 2.54.0" "git 2.54 on a ledger host: warned"
  assert_contains "$ADVICE_ERR" "2.55.0" "…naming the version that masks a remote's control characters"
  # A ledger host has its own stamp: a run elsewhere that day does not use up
  # the one warning only a ledger host gets.
  local h
  h=$(harness_mktemp_d advice)
  _advice_tools "$h" "$ok_jq" "git version 2.54.0" "$ok_awk"
  rm -rf "$XDG_CACHE_HOME/doc-superpowers" docs/ledger
  PATH="$h:$PATH" DOC_SUPERPOWERS_NO_TOOL_ADVICE= "$DOC_TOOLS" check-freshness > /dev/null 2>&1 || true
  mkdir -p docs/ledger
  printf '{}\n' > docs/ledger/config.json
  assert_contains "$(PATH="$h:$PATH" DOC_SUPERPOWERS_NO_TOOL_ADVICE= "$DOC_TOOLS" check-freshness 2>&1 >/dev/null || true)" "WARN: git 2.54.0" \
    "a ledger host warns after a non-ledger run the same day"
  rm -rf docs/ledger

  # A hook that discards stderr must not spend the day's advice.
  assert_contains "$(grep -F '"$DOC_TOOLS" claims "$@" </dev/null 2>/dev/null' "$SCRIPT_DIR/hooks/git/pre-push")" "DOC_SUPERPOWERS_NO_TOOL_ADVICE=1" "pre-push's silent claims call"
  assert_contains "$(grep -F 'check-freshness --no-commits-behind --tree "$tree" --code-refs-from - 2>"$work/err.scoped"' "$SCRIPT_DIR/hooks/git/pre-commit")" "DOC_SUPERPOWERS_NO_TOOL_ADVICE=1" "pre-commit's captured freshness call"

  # Once a day, and off when asked.
  local d second
  d=$(harness_mktemp_d advice)
  _advice_tools "$d" "jq-1.7.1" "$ok_git" "$ok_awk"
  rm -rf "$XDG_CACHE_HOME/doc-superpowers"
  PATH="$d:$PATH" DOC_SUPERPOWERS_NO_TOOL_ADVICE= "$DOC_TOOLS" check-freshness > /dev/null 2>&1 || true
  second=$(PATH="$d:$PATH" DOC_SUPERPOWERS_NO_TOOL_ADVICE= "$DOC_TOOLS" check-freshness 2>&1 >/dev/null) || true
  assert_eq "" "$second" "the second run of the day says nothing"
  rm -rf "$XDG_CACHE_HOME/doc-superpowers"
  second=$(PATH="$d:$PATH" DOC_SUPERPOWERS_NO_TOOL_ADVICE=1 "$DOC_TOOLS" check-freshness 2>&1 >/dev/null) || true
  assert_eq "" "$second" "DOC_SUPERPOWERS_NO_TOOL_ADVICE=1: nothing, on any day"
  teardown
  XDG_CACHE_HOME="$saved"
}

test_hostile_index_fields_never_reach_arithmetic() {
  echo "test: separators in an index's fields cannot forge a record: a crafted index runs nothing"
  local marker out rc payload
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  # A name relative to the repository: the harness root holds a space.
  marker=injected-ran
  payload="f[\$(touch $marker)]"
  # A legacy entry (no code_oids) passes field 7 to an array slice, which bash
  # evaluates as an expression. The separators shift the attacker's text there.
  jq --arg p "$payload" '.docs["docs/architecture.md"] |= (del(.code_oids) | .code_refs = ["."] | .content_hash = "h\u001fcc\u001flegacy\u001f\($p)\u001fzz")' \
    docs/.doc-index.json > docs/.i.tmp && mv docs/.i.tmp docs/.doc-index.json
  rc=0
  out=$("$DOC_TOOLS" check-freshness 2>/dev/null) || rc=$?
  assert_file_not_exists "$marker" "check-freshness: \\x1f in content_hash runs nothing"
  assert_eq "0" "$rc" "…and exits 0"
  assert_eq "docs/architecture.md" "$(jq -r '.docs | keys | join(",")' <<<"$out")" "…reporting the one doc"
  "$DOC_TOOLS" status docs/architecture.md > /dev/null 2>&1 || true
  assert_file_not_exists "$marker" "status <doc>: the same"
  # A NUL ends a record, so what follows it would be a whole forged record.
  jq --arg p "$payload" '.docs["docs/architecture.md"].content_hash = "h\u0000docs/architecture.md\u001fs\u001ft\u001fv\u001fh\u001fcc\u001flegacy\u001f\($p)\u001f."' \
    docs/.doc-index.json > docs/.i.tmp && mv docs/.i.tmp docs/.doc-index.json
  "$DOC_TOOLS" check-freshness > /dev/null 2>&1 || true
  assert_file_not_exists "$marker" "check-freshness: NUL in content_hash runs nothing"
  # The same through the two other kinds of field: a ref, and the doc's key.
  jq --arg p "$payload" '.docs["docs/architecture.md"] |= (.content_hash = "h" | .code_refs = ["a\u001f\($p)\u001fb"])' \
    docs/.doc-index.json > docs/.i.tmp && mv docs/.i.tmp docs/.doc-index.json
  "$DOC_TOOLS" check-freshness > /dev/null 2>&1 || true
  assert_file_not_exists "$marker" "check-freshness: \\x1f in a code ref runs nothing"
  jq --arg p "$payload" '.docs["k\u001fs\u001ft\u001fv\u001fh\u001fcc\u001flegacy\u001f\($p)\u001fz"] = {code_refs: ["."]}' \
    docs/.doc-index.json > docs/.i.tmp && mv docs/.i.tmp docs/.doc-index.json
  "$DOC_TOOLS" check-freshness > /dev/null 2>&1 || true
  assert_file_not_exists "$marker" "check-freshness: \\x1f in a doc's key runs nothing"
  teardown
}

test_build_index_stores_code_commit() {
  echo "test: build-index stores latest code commit"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local json
  json=$(cat docs/.doc-index.json)
  local stored_commit
  stored_commit=$(echo "$json" | jq -r '.docs["docs/architecture.md"].code_commit')
  local expected_commit
  expected_commit=$(git log -1 --format=%H -- src/)
  assert_eq "$expected_commit" "$stored_commit" "code_commit matches latest commit for src/"
  teardown
}

test_build_index_multiple_code_refs() {
  echo "test: build-index handles multiple comma-separated code_refs"
  setup
  mkdir -p lib
  echo "module" > lib/util.js
  # The doc is written with lib/ (build-index records the code as of the
  # doc's last commit).
  echo "## lib" >> docs/architecture.md
  git add -A && git commit -m "add lib" --quiet
  echo "docs/architecture.md:src/,lib/:architecture" | "$DOC_TOOLS" build-index
  local json
  json=$(cat docs/.doc-index.json)
  local code_refs
  code_refs=$(echo "$json" | jq -r '.docs["docs/architecture.md"].code_refs | length')
  assert_eq "2" "$code_refs" "code_refs has 2 entries"
  local stored_commit
  stored_commit=$(echo "$json" | jq -r '.docs["docs/architecture.md"].code_commit')
  local expected_commit
  expected_commit=$(git log -1 --format=%H -- src/ lib/)
  assert_eq "$expected_commit" "$stored_commit" "code_commit matches latest commit across all refs"
  teardown
}

test_build_index_multiple_docs() {
  echo "test: build-index handles multiple docs"
  setup
  echo "# Workflows" > docs/workflows.md
  git add -A && git commit -m "add workflows" --quiet
  printf "docs/architecture.md:src/:architecture\ndocs/workflows.md:src/:workflows" | "$DOC_TOOLS" build-index
  local json
  json=$(cat docs/.doc-index.json)
  local doc_count
  doc_count=$(echo "$json" | jq '.docs | length')
  assert_eq "2" "$doc_count" "index has 2 doc entries"
  teardown
}

# Sweep 05ea982 I-3: status is stored only as "deprecated" (current / stale
# are computed), and only update-index attests (writes last_verified).
test_build_index_stores_no_status_and_no_verification() {
  echo "test: build-index stores no status and a null last_verified; check-freshness reports current"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/architecture.md"] | has("status")' "false" "no status is stored"
  assert_json_field "$json" '.docs["docs/architecture.md"].last_verified' "null" "last_verified is null (never verified)"
  assert_json_field "$json" '.docs["docs/architecture.md"].replaces' "null" "replaces is null"
  assert_json_field "$json" '.docs["docs/architecture.md"].superseded_by' "null" "superseded_by is null"
  assert_json_field "$("$DOC_TOOLS" check-freshness)" '.docs["docs/architecture.md"].status' "current" \
    "check-freshness computes current"
  teardown
}

test_build_index_null_code_commit_for_untracked() {
  echo "test: build-index sets null code_commit for never-committed paths"
  setup
  local err
  err=$(echo "docs/architecture.md:nonexistent/:architecture" | "$DOC_TOOLS" build-index 2>&1)
  assert_contains "$err" "code ref 'nonexistent/' matches no file tracked by git" \
    "the never-committed ref is warned about (such a doc can never go stale)"
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/architecture.md"].code_commit' "null" "code_commit is null for untracked path"
  assert_json_field "$("$DOC_TOOLS" check-freshness)" '.docs["docs/architecture.md"].status' "current" \
    "status still computes current"
  teardown
}

# --- check-freshness tests ---

test_check_freshness_requires_index() {
  echo "test: check-freshness exits 1 when no index"
  setup
  set +e
  local output
  output=$("$DOC_TOOLS" check-freshness 2>&1)
  local exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits 1 with no index"
  assert_contains "$output" "doc-index.json" "mentions doc-index.json"
  teardown
}

test_check_freshness_current() {
  echo "test: check-freshness reports current when no changes"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local output
  output=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$output" ".summary.current" "1" "summary.current=1"
  assert_json_field "$output" ".summary.stale" "0" "summary.stale=0"
  assert_json_field "$output" '.docs["docs/architecture.md"].status' "current" "doc status=current"
  teardown
}

test_check_freshness_stale_after_code_change() {
  echo "test: check-freshness reports stale after code change"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  echo "console.log('changed')" > src/index.js
  git add -A && git commit -m "change code" --quiet
  local output
  output=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$output" ".summary.stale" "1" "summary.stale=1"
  assert_json_field "$output" '.docs["docs/architecture.md"].status' "stale" "status=stale"
  assert_json_field "$output" '.docs["docs/architecture.md"].reason' "code_changed" "reason=code_changed"
  teardown
}

test_check_freshness_doc_modified() {
  echo "test: check-freshness reports doc_modified when doc changes"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  echo "# Updated Overview" > docs/architecture.md
  local output
  output=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$output" '.docs["docs/architecture.md"].doc_modified' "true" "doc_modified=true"
  assert_json_field "$output" '.docs["docs/architecture.md"].status' "current" "status still current"
  teardown
}

test_check_freshness_missing_doc() {
  echo "test: check-freshness reports missing when doc file removed"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  rm docs/architecture.md
  local output
  output=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$output" ".summary.missing" "1" "summary.missing=1"
  assert_json_field "$output" '.docs["docs/architecture.md"].status' "missing" "status=missing"
  teardown
}

test_check_freshness_deprecated_preserved() {
  echo "test: check-freshness preserves deprecated status"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local index_file="docs/.doc-index.json"
  local updated
  updated=$(jq '.docs["docs/architecture.md"].status = "deprecated"' "$index_file")
  echo "$updated" > "$index_file"
  local output
  output=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$output" ".summary.deprecated" "1" "summary.deprecated=1"
  assert_json_field "$output" '.docs["docs/architecture.md"].status' "deprecated" "status=deprecated"
  teardown
}

test_check_freshness_commits_behind() {
  echo "test: check-freshness reports commits_behind"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  echo "v2" > src/index.js && git add -A && git commit -m "change 1" --quiet
  echo "v3" > src/index.js && git add -A && git commit -m "change 2" --quiet
  echo "v4" > src/index.js && git add -A && git commit -m "change 3" --quiet
  local output
  output=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$output" '.docs["docs/architecture.md"].commits_behind' "3" "commits_behind=3"
  teardown
}

test_check_freshness_no_commits_behind() {
  echo "test: check-freshness --no-commits-behind nulls commits_behind only"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  # A pre-v3 entry (no code_oids) with its own stale baseline.
  mkdir -p lib && echo "l1" > lib/a.js && echo "# Legacy" > docs/legacy.md
  git add -A && git commit -m "add lib" --quiet
  echo "docs/legacy.md:lib/:architecture" | "$DOC_TOOLS" add-entry >/dev/null 2>&1
  local idx
  idx=$(jq '.docs["docs/legacy.md"] |= del(.code_oids)' docs/.doc-index.json)
  echo "$idx" > docs/.doc-index.json
  git add -A && git commit -m "index" --quiet
  echo "v2" > src/index.js && echo "l2" > lib/a.js && git add -A && git commit -m "change 1" --quiet
  echo "v3" > src/index.js && git add -A && git commit -m "change 2" --quiet
  echo "v4" > src/index.js && git add -A && git commit -m "change 3" --quiet
  local with without norm='del(.checked_at) | .docs |= map_values(del(.commits_behind))'
  without=$("$DOC_TOOLS" check-freshness)
  with=$("$DOC_TOOLS" check-freshness --no-commits-behind)
  assert_json_field "$without" '.docs["docs/architecture.md"].commits_behind' "3" "counted without the flag"
  assert_json_field "$with" '.docs["docs/architecture.md"].status' "stale" "v3 doc stale"
  assert_json_field "$with" '.docs["docs/architecture.md"].commits_behind' "null" "v3 commits_behind null"
  assert_json_field "$with" '.docs["docs/legacy.md"].status' "stale" "legacy doc stale"
  assert_json_field "$with" '.docs["docs/legacy.md"].commits_behind' "null" "legacy commits_behind null"
  assert_eq "$(echo "$without" | jq -S "$norm")" "$(echo "$with" | jq -S "$norm")" "everything else identical"
  local rc=0
  "$DOC_TOOLS" check-freshness --no-commits-behind=x >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "--no-commits-behind=x exits 2"
  teardown
}

test_check_freshness_code_refs_filter() {
  echo "test: check-freshness --code-refs filters to matching docs"
  setup
  mkdir -p lib
  echo "module" > lib/util.js
  git add -A && git commit -m "add lib" --quiet
  printf "docs/architecture.md:src/:architecture\ndocs/workflows.md:lib/:workflows" \
    | "$DOC_TOOLS" build-index
  echo "# Workflows" > docs/workflows.md
  echo "console.log('changed')" > src/index.js
  git add -A && git commit -m "change src" --quiet
  local output
  output=$("$DOC_TOOLS" check-freshness --code-refs src/)
  local checked
  checked=$(echo "$output" | jq '.docs | length')
  assert_eq "1" "$checked" "only 1 doc checked"
  assert_json_field "$output" '.docs["docs/architecture.md"].status' "stale" "architecture.md is stale"
  teardown
}

# --- update-index tests ---

test_update_index_refreshes_entry() {
  echo "test: update-index refreshes hash and code_commit; the doc then computes current (no status stored)"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  echo "console.log('changed')" > src/index.js
  git add -A && git commit -m "change code" --quiet
  echo "# Updated Overview" > docs/architecture.md
  "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1
  local json
  json=$(cat docs/.doc-index.json)
  local new_hash
  new_hash="sha256:$(hash_file docs/architecture.md)"
  assert_json_field "$json" '.docs["docs/architecture.md"] | has("status")' "false" "no status stored after update"
  assert_json_field "$("$DOC_TOOLS" check-freshness)" '.docs["docs/architecture.md"].status' "current" \
    "status computes current after update"
  assert_json_field "$json" '.docs["docs/architecture.md"].content_hash' "$new_hash" "content_hash updated"
  teardown
}

test_update_index_preserves_build_commit() {
  echo "test: update-index does not change build_commit"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local orig_build_commit
  orig_build_commit=$(jq -r '.build_commit' docs/.doc-index.json)
  echo "console.log('changed')" > src/index.js
  git add -A && git commit -m "change code" --quiet
  "$DOC_TOOLS" update-index docs/architecture.md --unchanged-because "fixture: read against the change, still true" \
    >/dev/null 2>&1
  local new_build_commit
  new_build_commit=$(jq -r '.build_commit' docs/.doc-index.json)
  assert_eq "$orig_build_commit" "$new_build_commit" "build_commit unchanged"
  teardown
}

test_update_index_preserves_replaces() {
  echo "test: update-index preserves replaces field"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local index_file="docs/.doc-index.json"
  local updated
  updated=$(jq '.docs["docs/architecture.md"].replaces = "docs/old-arch.md"' "$index_file")
  echo "$updated" > "$index_file"
  "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1
  local replaces
  replaces=$(jq -r '.docs["docs/architecture.md"].replaces' docs/.doc-index.json)
  assert_eq "docs/old-arch.md" "$replaces" "replaces preserved"
  teardown
}

test_update_index_unknown_path_errors() {
  echo "test: update-index exits 1 for unknown path"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  set +e
  local output exit_code
  output=$("$DOC_TOOLS" update-index docs/nonexistent.md 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits 1 for unknown path"
  assert_contains "$output" "add-entry" "suggests add-entry"
  teardown
}

test_check_freshness_code_refs_bidirectional_prefix() {
  echo "test: check-freshness --code-refs bidirectional prefix match"
  setup
  mkdir -p src/auth
  echo "login" > src/auth/login.js
  git add -A && git commit -m "add auth" --quiet
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  echo "login_v2" > src/auth/login.js
  git add -A && git commit -m "change auth" --quiet
  local output
  output=$("$DOC_TOOLS" check-freshness --code-refs src/auth/)
  assert_json_field "$output" '.docs["docs/architecture.md"].status' "stale" "architecture.md is stale"
  teardown
}

# The scope test `hit` in _JQ_FRESH_EXTRACT was made cheaper (object lookups
# per listed-path length instead of every ancestor of every ref). This is the
# differential proof: OLD_HIT is the pre-change text, verbatim, with $M built
# the old way; the new text is cut from doc-tools.sh itself (_JQ_SEGS's defs,
# then the extract from its opening line to the `.docs` line), so the shipped program is what is compared. Every
# ref is tested against every filter list of up to 2 paths from the set below
# (and the empty list); a mismatch prints its ref, list, old and new values.
test_check_freshness_scope_equivalence() {
  echo "test: check-freshness: the --code-refs scope test equals the old one on every ref and filter list"
  # shellcheck disable=SC2016  # jq program, not shell expansion
  local OLD_HIT='
  def segs: split("/") | map(select(. != "" and . != "."));
  def normref: segs | if length == 0 then "." else join("/") end;
  def dirs: segs | . as $p | [range(1; ($p | length) + 1) as $i | $p[0:$i] | join("/")];
  (if $flt == null then null
   else ($flt | split("\n")
         | map(if endswith("\r") then .[:-1] else . end | select(. != "") | normref)) as $F
     | { empty: ($F | length == 0),
         root: any($F[]; . == "."),
         exact: (reduce $F[] as $f ({}; .[$f] = true)),
         under: (reduce ($F[] | select(. != ".") | dirs[]) as $d ({}; .[$d] = true)) }
   end) as $M
  | def hit: normref as $n
      | $M.root or $n == "." or ($M.under[$n] // false)
        or any(($n | dirs[]); $M.exact[.] // false);
'
  local new_hit
  # The shared segment defs (_JQ_SEGS, its body), then the extract's own text
  # from its opening line to the `.docs` line.
  new_hit=$(sed -n "/^_JQ_SEGS='\$/,/^  def dirs:/p" "$SCRIPT_DIR/doc-tools.sh" | sed '1d;$s/'"'"'$//'
    sed -n "/^_JQ_FRESH_EXTRACT=\"\\\$_JQ_SEGS\"'\$/,/^  \\.docs\$/p" "$SCRIPT_DIR/doc-tools.sh" | sed '1d;$d')
  assert_contains "$new_hit" "def hit:" "the shipped scope test is cut from doc-tools.sh between its markers"
  # shellcheck disable=SC2016  # jq program, not shell expansion
  local prog='
    def old_hits($flt; $refs): '"$OLD_HIT"' [$refs[] | hit];
    def new_hits($flt; $refs): '"$new_hit"' [$refs[] | hit];
    $paths as $P
    | ([[]] + [$P[] | [.]] + [range(0; $P | length) as $i | range($i + 1; $P | length) as $j | [$P[$i], $P[$j]]]) as $lists
    | $lists[] as $F
    | ($F | join("\n")) as $flt
    | [old_hits($flt; $refs), new_hits($flt; $refs)] as [$o, $w]
    | range(0; $refs | length) as $k
    | select($o[$k] != $w[$k])
    | "ref=\($refs[$k] | tojson) list=\($F | tojson) old=\($o[$k]) new=\($w[$k])"'
  local refs paths out rc=0
  refs='["src/a.js","src","src/","./src/a.js","src//a.js",".","./","src/m1","src/m10/x","a","ab/c","x/./y","deep/er/path/file","dö/ç.txt","x/.","/src","a//"]'
  paths='["src/a.js","src","src/m1/",".","./src//m1","ab","deep/er","zz","dö"]'
  out=$(jq -nr --argjson refs "$refs" --argjson paths "$paths" "$prog" 2>&1) || rc=$?
  assert_eq "0" "$rc" "the differential program runs"
  [ -z "$out" ] || printf '%s\n' "$out" | head -40
  assert_eq "" "$out" "no ref and filter list where the old and the new scope test differ"
}

test_check_freshness_untracked_docs() {
  echo "test: check-freshness detects untracked docs not in the index"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  # Create a doc that is NOT in the index
  echo "# Untracked" > docs/untracked-test.md
  local output
  output=$("$DOC_TOOLS" check-freshness)
  local untracked_count
  untracked_count=$(echo "$output" | jq '.summary.untracked')
  # Should be at least 1 (untracked-test.md)
  if [ "$untracked_count" -ge 1 ]; then
    assert_eq "true" "true" "summary.untracked >= 1"
  else
    assert_eq ">=1" "$untracked_count" "summary.untracked >= 1"
  fi
  local found_untracked
  found_untracked=$(echo "$output" | jq '[.untracked_docs[] | select(. == "docs/untracked-test.md")] | length')
  assert_eq "1" "$found_untracked" "untracked-test.md appears in untracked_docs"
  # Clean up
  rm docs/untracked-test.md
  teardown
}

# --- portability + scale regression guards ---
#
# Both guards below cover bugs that shipped in earlier releases and were only
# caught once .github/workflows/tests.yml started running the suites on
# ubuntu/bash-5.x AND macos/bash-3.2. Neither reproduced on a developer laptop
# running the suites the usual way.

test_build_index_accepts_entry_with_no_code_refs() {
  # bash 3.2 regression: `IFS=',' read -ra refs <<< ""` leaves `refs` empty, and
  # bash 3.2 treats an unguarded "${refs[@]}" on an empty array as an unbound
  # variable under `set -u` — so a single ref-less mapping line aborted the whole
  # of build-index with "refs[@]: unbound variable". bash 4+ expands it to
  # nothing and never noticed.
  echo "test: build-index accepts a mapping line with an empty code_refs field"
  setup
  local err_file
  err_file=$(harness_mktemp norefs-stderr)
  set +e
  echo "docs/architecture.md::architecture" | "$DOC_TOOLS" build-index 2>"$err_file"
  local rc=$?
  set -e
  local err
  err=$(cat "$err_file" 2>/dev/null || true)
  assert_eq "0" "$rc" "build-index exits 0 with no code_refs (stderr: ${err:-none})"
  assert_not_contains "$err" "unbound variable" "no bash 3.2 unbound-array abort"
  assert_file_exists "docs/.doc-index.json" "index still written"
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/architecture.md"].code_commit' "null" "code_commit is null with no refs"
  teardown
}

test_update_index_when_every_target_is_skipped() {
  # bash 3.2 regression, same class: when every named doc is indexed but absent
  # from disk, each is skipped and `refreshed` stays empty — and the unguarded
  # summary loop over "${refreshed[@]}" aborted the command under bash 3.2.
  echo "test: update-index survives every target being skipped"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  rm docs/architecture.md
  set +e
  local err
  err=$("$DOC_TOOLS" update-index docs/architecture.md 2>&1 >/dev/null)
  local rc=$?
  set -e
  assert_eq "0" "$rc" "update-index exits 0 when all targets are skipped"
  assert_not_contains "$err" "unbound variable" "no bash 3.2 unbound-array abort"
  assert_contains "$err" "Refreshed 0 entries" "reports zero refreshed entries"
  teardown
}

# shellcheck as a gate (#31), at warning severity, over every shell script the
# plugin ships and this repository's maintainer scripts. A finding is fixed,
# or disabled on its own line with the reason beside it — never file-wide.
# No shellcheck: a loud SKIP locally, a FAIL under DOC_SP_REQUIRE_SHELLCHECK=1
# (tests.yml, check-ci.sh).
test_shipped_scripts_pass_shellcheck() {
  echo "test: the shipped shell scripts (and the maintainer scripts) pass shellcheck at warning severity"
  if ! command -v shellcheck >/dev/null 2>&1; then
    if [ "${DOC_SP_REQUIRE_SHELLCHECK:-0}" = 1 ]; then
      TESTS_RUN=$((TESTS_RUN + 1))
      FAIL=$((FAIL + 1))
      # shellcheck disable=SC2059
      printf "${RED}  FAIL${NC}: shellcheck gate — shellcheck not found and DOC_SP_REQUIRE_SHELLCHECK=1\n"
    else
      record_skip "shellcheck gate — shellcheck not found (install shellcheck to run it)"
    fi
    return 0
  fi
  local root rc out f n=0 legs=()
  local targets=()
  root="$(cd "$SCRIPT_DIR/.." && pwd)"
  # Paths relative to the root, so `-x` follows the scripts' source
  # directives the way they are written.
  local s="$root/scripts"
  for f in "$s"/doc-tools.sh "$s"/doc-superpowers "$s"/setup/*.sh "$s"/merge-doc-index.sh "$s"/ledger/*.sh "$s"/adapters/*.sh "$s"/search/*.sh \
    "$s"/hooks/*.sh "$s"/hooks/claude/*.sh "$s"/hooks/ci/doc-pr-release/*.sh \
    "$s"/hooks/ci/doc-superpowers-steps/*.sh "$s"/hooks/git/* \
    "$s"/check-ci.sh "$s"/check-self-install.sh "$s"/leak-scan.sh "$s"/install-maintainer-hooks.sh; do
    [ -f "$f" ] || continue
    f="${f#"$root"/}"
    case "$f" in
      # POSIX sh, checked as sh: the ledger legs (no #! line: install.sh
      # wraps them into a hook) and the terminal shim setup renders into
      # ~/.local/bin (a template: @CLONE_ROOT@ is a plain word until then).
      scripts/hooks/git/ledger-* | scripts/setup/shim.sh) legs+=("$f") ;;
      *) targets+=("$f") ;;
    esac
    n=$((n + 1))
  done
  assert_true "the gate covers the shipped scripts ($n found)" test "$n" -ge 40
  assert_true "the terminal shim is checked as POSIX sh" grep -qxF scripts/setup/shim.sh <<<"$(printf '%s\n' ${legs[@]+"${legs[@]}"})"
  rc=0
  out=$(cd "$root" && shellcheck -S warning -x "${targets[@]}" 2>&1) || rc=$?
  assert_eq "0" "$rc" "shellcheck -S warning: no finding in ${#targets[@]} scripts${out:+ —
$(head -n 40 <<<"$out")}"
  rc=0
  out=$(cd "$root" && shellcheck -S warning -s sh ${legs[@]+"${legs[@]}"} 2>&1) || rc=$?
  assert_eq "0" "$rc" "shellcheck -S warning -s sh: no finding in the ${#legs[@]} POSIX sh scripts (the ledger hook legs, the terminal shim)${out:+ —
$(head -n 40 <<<"$out")}"
}

test_scripts_are_free_of_bash4_only_constructs() {
  # `local -A` (bash 4.0+) shipped in cmd_fragments_merge and aborted every
  # doc-tools.sh invocation under macOS's /bin/bash 3.2 with
  # "local: -A: invalid option". A behavioural test cannot catch the class on
  # the Linux leg — there is no bash 3.2 there to run under — so this is a
  # static scan of every shell script the plugin ships, and it runs everywhere.
  #
  # bash 3.2 is a deliberate support target: it is what macOS ships as
  # /bin/bash, so it is the interpreter a consuming project's git hooks run
  # under unless the user has installed a newer bash themselves.
  echo "test: shipped scripts use no bash-4-only constructs (macOS /bin/bash is 3.2)"
  local repo_root
  repo_root="$(cd "$SCRIPT_DIR/.." && pwd)"

  # Explicit ship list rather than a glob-minus-tests: the patterns below appear
  # verbatim in this very file, so any discovery rule loose enough to pick up a
  # stray script in scripts/ will eventually match the test's own pattern
  # strings and report a phantom violation. These are exactly the scripts the
  # plugin installs into a consuming project.
  local targets=()
  local candidate
  for candidate in \
    "$repo_root"/scripts/doc-tools.sh \
    "$repo_root"/scripts/doc-superpowers \
    "$repo_root"/scripts/setup/*.sh \
    "$repo_root"/scripts/merge-doc-index.sh \
    "$repo_root"/scripts/ledger/*.sh \
    "$repo_root"/scripts/adapters/*.sh \
    "$repo_root"/scripts/search/*.sh \
    "$repo_root"/scripts/hooks/*.sh \
    "$repo_root"/scripts/hooks/claude/*.sh \
    "$repo_root"/scripts/hooks/ci/doc-pr-release/*.sh \
    "$repo_root"/scripts/hooks/ci/doc-superpowers-steps/*.sh \
    "$repo_root"/scripts/hooks/git/*
  do
    [ -f "$candidate" ] && targets+=("$candidate")
  done
  # The inline `run: |` bodies of the templates run under bash too (one step
  # stays inline: it runs before the checkout brings the helpers). Each is
  # extracted to a scratch file named after its template and scanned alike.
  local yml runs n=0 runfile
  runs=$(harness_mktemp_d yml-runs)
  for yml in "$repo_root"/scripts/hooks/ci/*.yml; do
    [ -f "$yml" ] || continue
    awk -v dir="$runs" -v base="${yml##*/}" '
      in_run {
        if ($0 ~ /^[[:space:]]*$/) { print "" > f; next }
        match($0, /^[[:space:]]*/)
        if (RLENGTH > ind) { print > f; next }
        in_run = 0; close(f)
      }
      /^[[:space:]]*run:[[:space:]]*[|>][-+]?[[:space:]]*$/ {
        match($0, /^[[:space:]]*/); ind = RLENGTH; in_run = 1; n++
        f = dir "/" base ".run" n ".sh"; printf "" > f
      }' "$yml" || { echo "  cannot extract the run: blocks of $yml" >&2; FAIL=$((FAIL + 1)); }
  done
  n=0
  for runfile in "$runs"/*.sh; do
    [ -f "$runfile" ] || continue
    targets+=("$runfile")
    n=$((n + 1))
  done
  assert_true "the templates' inline run: blocks are scanned too ($n found)" test "$n" -ge 1

  TESTS_RUN=$((TESTS_RUN + 1))
  if [ ${#targets[@]} -eq 0 ]; then
    FAIL=$((FAIL + 1))
    # shellcheck disable=SC2059
    printf "${RED}  FAIL${NC}: no shipped scripts found to scan — the glob is wrong\n"
    return 0
  fi
  PASS=$((PASS + 1))
  # shellcheck disable=SC2059
  printf "${GREEN}  PASS${NC}: found %d shipped script(s) to scan\n" "${#targets[@]}"

  # Each entry: <label>|<ERE> (the label must not contain a pipe: the first
  # one separates the two). Kept as a flat list rather than a map so this
  # test does not itself need an associative array. `samples` is index-aligned:
  # one planted line per pattern that the pattern MUST match. The sweep planted
  # 12 bash-4 forms that the original 7 patterns all missed; a pattern that
  # stops matching its own planted form is reported as a FAIL, never silently.
  # Bracket expressions ([|], [$], [{], [(]) keep each ERE portable across GNU
  # and BSD grep, which disagree on backslash-escaped metacharacters.
  local patterns=(
    'associative array declaration (declare/local/typeset -A) [bash 4.0+]|(declare|local|typeset)[[:space:]]+-[a-zA-Z]*A[a-zA-Z]*[[:space:]]'
    'mapfile/readarray [bash 4.0+]|(^|[^[:alnum:]_-])(mapfile|readarray)[[:space:]]'
    'case-modification expansion ${v^^} / ${v,,} [bash 4.0+]|\$\{[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?(\^\^|,,|\^|,)[^}]*\}'
    'append-and-redirect &>> [bash 4.0+]|&>>'
    'negative array index ${a[-1]} [bash 4.3+]|\$\{[A-Za-z_][A-Za-z0-9_]*\[-[0-9]'
    'coproc [bash 4.0+]|(^|[^[:alnum:]_-])coproc[[:space:]]'
    'wait -n [bash 4.3+]|(^|[^[:alnum:]_-])wait[[:space:]]+-n([[:space:]]|$)'
    'nameref (local/declare -n) [bash 4.3+]|(declare|local|typeset)[[:space:]]+-[a-zA-Z]*n[a-zA-Z]*[[:space:]]'
    'declare -g / -l / -u attributes [bash 4.0-4.2+]|(declare|local|typeset)[[:space:]]+-[a-zA-Z]*[glu][a-zA-Z]*[[:space:]]'
    'variable-set test [[ -v x ]] [bash 4.2+]|(\[\[|\[|(^|[^[:alnum:]_-])test)[[:space:]]+-v[[:space:]]'
    'pipe-stderr shorthand (pipe-ampersand) [bash 4.0+]|(^|[^|])[|]&'
    'negative substring length ${x:0:-1} [bash 4.2+]|[$][{][A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?:[^}:]*:[[:space:]]*-[0-9]'
    'transformation expansion ${x@Q} [bash 4.4+]|[$][{][A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?@[QEPAaKkUuL][}]'
    'named file-descriptor redirection {fd}> [bash 4.1+]|(^|[[:space:]])[{][A-Za-z_][A-Za-z0-9_]*[}](>>|<>|>&|<&|>|<)'
    "printf time format %(...)T [bash 4.2+]|printf[[:space:]].*%[-0-9]*[(]"
    'EPOCHSECONDS / EPOCHREALTIME [bash 5.0+]|EPOCH(SECONDS|REALTIME)'
    'shopt globstar [bash 4.0+]|(^|[^[:alnum:]_])globstar([^[:alnum:]_]|$)'
    'case fall-through ;;& / ;& [bash 4.0+]|;;&|(^|[^;]);&'
    'read -N [bash 4.1+]|(^|[^[:alnum:]_-])read[[:space:]]([^;|&]*[[:space:]])?-[a-zA-Z]*N'
    "ANSI-C \\u / \\U escape \$'\\u…' [bash 4.2+]|[$]'[^']*[\\][uU][0-9A-Fa-f]"
    'shopt lastpipe / inherit_errexit [bash 4.2+ / 4.4+]|(^|[^[:alnum:]_])(lastpipe|inherit_errexit)([^[:alnum:]_]|$)'
    'BASHPID [bash 4.0+]|(^|[^[:alnum:]_])BASHPID([^[:alnum:]_]|$)'
    'SRANDOM [bash 5.1+]|(^|[^[:alnum:]_])SRANDOM([^[:alnum:]_]|$)'
    'fractional read -t timeout [bash 4.0+]|(^|[^[:alnum:]_-])read[[:space:]]([^;|&]*[[:space:]])?-[a-zA-Z]*t[[:space:]]*[0-9]*[.][0-9]'
  )
  local samples=(
    'local -A seen=()'
    'mapfile -t lines < "$f"'
    'echo "${v^^}"'
    'cmd &>> "$log"'
    'last="${a[-1]}"'
    'coproc worker { cat; }'
    'wait -n'
    'local -n ref="$1"'
    'declare -g COUNT=0'
    'if [[ -v CONFIG ]]; then :; fi'
    'make 2>&1 |& tee log'
    'trimmed="${x:0:-1}"'
    'quoted="${x@Q}"'
    'exec {lock_fd}>"$lock"'
    "printf '%(%Y-%m-%d)T' -1"
    'now=$EPOCHSECONDS'
    'shopt -s globstar'
    '  a) echo a ;;&'
    'IFS= read -r -N 4 buf'
    "sep=\$'\\u2014'"
    'shopt -s lastpipe'
    'echo "$BASHPID"'
    'n=$SRANDOM'
    'IFS= read -r -t 0.5 line'
  )

  local idx=0 spec
  TESTS_RUN=$((TESTS_RUN + 1))
  local unmatched="" sample_rc
  while [ "$idx" -lt "${#patterns[@]}" ]; do
    spec="${patterns[$idx]}"
    sample_rc=0
    grep -qE -- "${spec#*|}" <<<"${samples[$idx]}" 2>/dev/null || sample_rc=$?
    [ "$sample_rc" -eq 0 ] || unmatched="${unmatched}    ${spec%%|*}: rc=$sample_rc on planted '${samples[$idx]}'"$'\n'
    idx=$((idx + 1))
  done
  if [ -z "$unmatched" ] && [ "${#patterns[@]}" -eq "${#samples[@]}" ]; then
    PASS=$((PASS + 1))
    # shellcheck disable=SC2059
    printf "${GREEN}  PASS${NC}: every one of %d bash-4 patterns catches its planted form\n" "${#patterns[@]}"
  else
    FAIL=$((FAIL + 1))
    # shellcheck disable=SC2059
    printf "${RED}  FAIL${NC}: bash-4 pattern(s) miss their planted form (%d patterns, %d samples)\n%s" \
      "${#patterns[@]}" "${#samples[@]}" "$unmatched"
  fi

  # Full-line comments are blanked (line numbering preserved) before matching:
  # the fixes for these very bugs are documented in comments that name the
  # offending construct, and a guard that trips on its own rationale is a guard
  # someone disables. Inline code is left untouched, so a real construct is
  # still caught wherever it can actually execute.
  local scrubbed
  scrubbed=$(harness_mktemp bash4scan)

  for spec in "${patterns[@]}"; do
    local label="${spec%%|*}"
    local regex="${spec#*|}"
    local hits=""
    local target
    for target in "${targets[@]}"; do
      awk '{ if ($0 ~ /^[[:space:]]*#/) print ""; else print }' "$target" > "$scrubbed"
      local file_hits grep_rc=0
      file_hits=$(grep -nE -- "$regex" "$scrubbed" 2>&1) || grep_rc=$?
      # rc 1 = no match; rc >= 2 = the ERE itself is broken on this grep. A
      # broken pattern used to be swallowed by `|| true` and read as "clean".
      if [ "$grep_rc" -ge 2 ]; then
        hits="${hits}    ${target#"$repo_root/"}: grep rc=$grep_rc (pattern error): ${file_hits}"$'\n'
      elif [ "$grep_rc" -eq 0 ] && [ -n "$file_hits" ]; then
        hits="${hits}$(printf '%s\n' "$file_hits" | sed "s|^|    ${target#"$repo_root/"}:|")"$'\n'
      fi
    done
    TESTS_RUN=$((TESTS_RUN + 1))
    if [ -z "$hits" ]; then
      PASS=$((PASS + 1))
      # shellcheck disable=SC2059
      printf "${GREEN}  PASS${NC}: no %s\n" "$label"
    else
      FAIL=$((FAIL + 1))
      # shellcheck disable=SC2059
      printf "${RED}  FAIL${NC}: %s\n%s" "$label" "$hits"
    fi
  done

  # GNU-only flags and tools: the BSD userland of macOS (and busybox) lacks
  # them, and this Mac's gnubin PATH would hide the break from a local run.
  # Same scan, same planted-sample self-check. `stat -c` is allowed only on a
  # line that falls back to BSD's `stat -f` (the one sanctioned form).
  local gnu_patterns=(
    'sed -i (GNU and BSD in-place syntax differ)|(^|[^[:alnum:]_-])sed[[:space:]]+(-[a-zA-Z]+[[:space:]]+)*-[a-zA-Z]*i'
    'sort -V (GNU)|(^|[^[:alnum:]_-])sort[[:space:]]([^|;&]*[[:space:]])?-[a-zA-Z]*V'
    'readlink -f (GNU)|(^|[^[:alnum:]_-])readlink[[:space:]]+(-[a-zA-Z]+[[:space:]]+)*-[a-zA-Z]*f'
    'date -d (GNU)|(^|[^[:alnum:]_-])date[[:space:]]+(-[a-zA-Z]+[[:space:]]+)*-d'
    'stat -c without a stat -f fallback (GNU)|(^|[^[:alnum:]_-])stat[[:space:]]+-c'
    'timeout(1) (GNU coreutils; not on macOS)|(^|[;&|({]|then|do)[[:space:]]*timeout[[:space:]]+-?[0-9]'
    'grep -P (GNU)|(^|[^[:alnum:]_-])grep[[:space:]]([^|;&]*[[:space:]])?-[a-zA-Z]*P'
    'find -printf (GNU)|(^|[^[:alnum:]_-])find[[:space:]].*[[:space:]]-printf([[:space:]]|$)'
    'tac (GNU)|(^|[;&|({]|then|do)[[:space:]]*tac([[:space:]]|$)'
  )
  local gnu_samples=(
    'sed -i "s/a/b/" f'
    'ls | sort -V'
    'p=$(readlink -f "$0")'
    'date -d yesterday +%s'
    'm=$(stat -c %a "$f")'
    'timeout 5 git fetch'
    'grep -P "\\d+" f'
    'find . -name x -printf "%p\\n"'
    'git log | tac'
  )
  idx=0
  unmatched=""
  TESTS_RUN=$((TESTS_RUN + 1))
  while [ "$idx" -lt "${#gnu_patterns[@]}" ]; do
    spec="${gnu_patterns[$idx]}"
    sample_rc=0
    grep -qE -- "${spec#*|}" <<<"${gnu_samples[$idx]}" 2>/dev/null || sample_rc=$?
    [ "$sample_rc" -eq 0 ] || unmatched="${unmatched}    ${spec%%|*}: rc=$sample_rc on planted '${gnu_samples[$idx]}'"$'\n'
    idx=$((idx + 1))
  done
  if [ -z "$unmatched" ] && [ "${#gnu_patterns[@]}" -eq "${#gnu_samples[@]}" ]; then
    PASS=$((PASS + 1))
    # shellcheck disable=SC2059
    printf "${GREEN}  PASS${NC}: every one of %d GNU-only patterns catches its planted form\n" "${#gnu_patterns[@]}"
  else
    FAIL=$((FAIL + 1))
    # shellcheck disable=SC2059
    printf "${RED}  FAIL${NC}: GNU-only pattern(s) miss their planted form\n%s" "$unmatched"
  fi
  for spec in "${gnu_patterns[@]}"; do
    local label="${spec%%|*}" regex="${spec#*|}" hits="" target
    for target in "${targets[@]}"; do
      awk '{ if ($0 ~ /^[[:space:]]*#/) print ""; else print }' "$target" > "$scrubbed"
      local file_hits grep_rc=0
      file_hits=$(grep -nE -- "$regex" "$scrubbed" 2>&1) || grep_rc=$?
      if [ "$grep_rc" -eq 0 ]; then
        # The sanctioned fallback: `stat -c … || stat -f …` on one line.
        file_hits=$(printf '%s\n' "$file_hits" | grep -vE 'stat[[:space:]]+-c.*[|][|].*stat[[:space:]]+-f' || true)
      fi
      if [ "$grep_rc" -ge 2 ]; then
        hits="${hits}    ${target#"$repo_root/"}: grep rc=$grep_rc (pattern error): ${file_hits}"$'\n'
      elif [ -n "$file_hits" ]; then
        hits="${hits}$(printf '%s\n' "$file_hits" | sed "s|^|    ${target#"$repo_root/"}:|")"$'\n'
      fi
    done
    TESTS_RUN=$((TESTS_RUN + 1))
    if [ -z "$hits" ]; then
      PASS=$((PASS + 1))
      # shellcheck disable=SC2059
      printf "${GREEN}  PASS${NC}: no %s\n" "$label"
    else
      FAIL=$((FAIL + 1))
      # shellcheck disable=SC2059
      printf "${RED}  FAIL${NC}: %s\n%s" "$label" "$hits"
    fi
  done
  rm -f "$scrubbed"
}

test_shipped_jq_is_free_of_jq17_only_forms() {
  # `$nv.observed_red as $or` shipped in claims promote: jq 1.7+ accepts a
  # keyword as a binding name, jq 1.6 refuses to compile the program
  # ("unexpected or, expecting IDENT"), so every promote died with "jq failed".
  # The jq floor is 1.6, and the suites run under whatever jq the host has, so
  # this is a static scan, like the bash-4 guard above. jq programs are the
  # single-quoted shell strings of the shipped scripts (the '"'"' idiom joined);
  # an extractor lexes each script's shell quoting (comments, double quotes,
  # $(…) inside them, $'…', heredocs) so a shell variable such as "$label" is
  # never read as jq. Checked by hand when this guard was written, with no hit
  # (the scan cannot parse jq): an `if … then … end` with no else (1.7+).
  # The work ledger's code is scanned too: its scripts (scripts/ledger/*.sh,
  # scripts/adapters/*.sh) like any other, and its whole jq programs
  # (scripts/ledger/*.jq) as jq — every line but a comment.
  echo "test: shipped jq programs use no jq-1.7-only forms (the jq floor is 1.6)"
  local repo_root
  repo_root="$(cd "$SCRIPT_DIR/.." && pwd)"
  local targets=() candidate
  for candidate in \
    "$repo_root"/scripts/doc-tools.sh \
    "$repo_root"/scripts/doc-superpowers \
    "$repo_root"/scripts/setup/*.sh \
    "$repo_root"/scripts/merge-doc-index.sh \
    "$repo_root"/scripts/ledger/*.sh \
    "$repo_root"/scripts/adapters/*.sh \
    "$repo_root"/scripts/search/*.sh \
    "$repo_root"/scripts/hooks/*.sh \
    "$repo_root"/scripts/hooks/claude/*.sh \
    "$repo_root"/scripts/hooks/ci/doc-pr-release/*.sh \
    "$repo_root"/scripts/hooks/ci/doc-superpowers-steps/*.sh \
    "$repo_root"/scripts/hooks/git/*
  do
    [ -f "$candidate" ] && targets+=("$candidate")
  done
  assert_true "found shipped scripts to scan (${#targets[@]})" test "${#targets[@]}" -ge 5
  local jqfiles=()
  for candidate in "$repo_root"/scripts/ledger/*.jq; do
    [ -f "$candidate" ] && jqfiles+=("$candidate")
  done
  assert_true "found the ledger's jq programs to scan (${#jqfiles[@]})" test "${#jqfiles[@]}" -ge 3
  local ledger_n=0
  for candidate in ${targets[@]+"${targets[@]}"}; do
    case "$candidate" in
      "$repo_root"/scripts/ledger/*.sh | "$repo_root"/scripts/adapters/*.sh) ledger_n=$((ledger_n + 1)) ;;
    esac
  done
  assert_true "the ledger's scripts and adapters are among them ($ledger_n)" test "$ledger_n" -ge 10

  # Prints, per line, the text of that line inside single-quoted strings
  # ("<line>:<text>"); full-line comments are blanked first by the caller.
  local extract='
    BEGIN { st = 0; depth = 0; sp = 0; hd = "" }
    {
      line = $0
      if (hd != "") { t = line; if (hdtab) sub(/^\t+/, "", t); if (t == hd) hd = ""; next }
      out = ""; n = length(line); i = 1; pend = ""
      while (i <= n) {
        c = substr(line, i, 1)
        if (st == 1) {
          if (c == q) {
            if (substr(line, i, 5) == q dq q dq q) { out = out q; i += 5; continue }
            st = 0; out = out " "; i++; continue
          }
          out = out c; i++; continue
        }
        if (st == 2) {
          if (c == "\\") { i += 2; continue }
          if (c == dq) { st = 0; i++; continue }
          if (substr(line, i, 2) == "$(") { stk[++sp] = depth; depth++; st = 0; i += 2; continue }
          i++; continue
        }
        if (st == 3) {
          if (c == "\\") { i += 2; continue }
          if (c == q) st = 0
          i++; continue
        }
        if (c == "\\") { i += 2; continue }
        if (c == q) { st = 1; i++; continue }
        if (c == dq) { st = 2; i++; continue }
        if (c == "$" && substr(line, i + 1, 1) == q) { st = 3; i += 2; continue }
        if (c == "#" && (i == 1 || substr(line, i - 1, 1) ~ /[ \t;(]/)) break
        if (substr(line, i, 2) == "<<" && substr(line, i, 3) != "<<<") {
          rest = substr(line, i + 2)
          if (match(rest, /^-?[ \t]*[\047"]?[A-Za-z_][A-Za-z0-9_]*/)) {
            w = substr(rest, 1, RLENGTH); hdtab = (substr(w, 1, 1) == "-")
            sub(/^-?[ \t]*[\047"]?/, "", w); pend = w
            i += 2 + RLENGTH; continue
          }
        }
        if (c == "(") depth++
        if (c == ")") { depth--; if (sp > 0 && depth == stk[sp]) { sp--; st = 2 } }
        i++
      }
      if (out ~ /[^ ]/) printf "%d:%s\n", NR, out
      if (pend != "") hd = pend
    }'

  # The same for a whole jq program: "<line>:<text>" with its comments (a "#"
  # outside a string, up to the end of the line) left out. A string's
  # interpolation, "\(…)", is code again, so a "#" in a string inside it is
  # not a comment either.
  local jqextract='
    BEGIN { st = 0; depth = 0; sp = 0 }
    {
      line = $0; out = ""; n = length(line); i = 1
      while (i <= n) {
        c = substr(line, i, 1)
        if (st == 1) {
          if (substr(line, i, 2) == "\\(") { stk[++sp] = depth; depth++; st = 0; out = out "\\("; i += 2; continue }
          if (c == "\\") { out = out substr(line, i, 2); i += 2; continue }
          if (c == dq) st = 0
          out = out c; i++; continue
        }
        if (c == dq) { st = 1; out = out c; i++; continue }
        if (c == "#") break
        if (c == "(") depth++
        if (c == ")") { depth--; if (sp > 0 && depth == stk[sp]) { sp--; st = 1 } }
        out = out c; i++
      }
      if (out ~ /[^ ]/) printf "%d:%s\n", NR, out
    }'

  # <label>|<ERE over the extracted text>, index-aligned with `samples`: one
  # planted shell line per pattern, which the extractor and the pattern
  # together MUST flag.
  local patterns=(
    'a jq keyword as a $binding name (and or not if then elif else end as def reduce foreach try catch label import include) [jq 1.7+]|[$](and|or|not|if|then|elif|else|end|as|def|reduce|foreach|try|catch|label|import|include)([^A-Za-z0-9_]|$)'
    'pick/1 [jq 1.7+]|(^|[^A-Za-z0-9_$.])pick[[:space:]]*[(]'
    'have_literal_numbers / have_decnum [jq 1.7+]|(^|[^A-Za-z0-9_$.])have_(literal_numbers|decnum)([^A-Za-z0-9_]|$)'
    'toarray [jq 1.7.1+]|(^|[^A-Za-z0-9_$.])toarray([^A-Za-z0-9_]|$)'
    'trim / ltrim / rtrim / abs as a jq filter [jq 1.7.1+]|[|][[:space:]]*(trim|ltrim|rtrim|abs)([^A-Za-z0-9_(]|$)'
    'debug/1, scan/2 [jq 1.7+]|(^|[^A-Za-z0-9_$.])(debug|scan)[[:space:]]*[(][^();]*;'
    'add/1 [jq 1.7.1+]|(^|[^A-Za-z0-9_$.])add[[:space:]]*[(]'
    '@urid [jq 1.7.1+]|@urid'
    'limit(0; …) [emits one value before jq 1.7]|(^|[^A-Za-z0-9_$.])limit[(][[:space:]]*0[[:space:]]*;'
    'an operator in an unparenthesised object value ({k: a + b}; write {k: (a + b)}) [jq 1.8+]|[{,][[:space:]]*([$@]?[A-Za-z_][A-Za-z0-9_]*|"[^"]*"|[(][^()]*[)])[[:space:]]*:[[:space:]]*([$.A-Za-z_][$A-Za-z0-9_.]*|[0-9][0-9.]*|"[^"]*")([(][^()]*[)]|[[][^][]*[]])*[[:space:]]+([+*/<>%-]|//|[=!<>]=|and|or)[[:space:]]'
  )
  local samples=(
    "x=\$(jq -c '.a as \$or | \$or' f)"
    "_JQ_X='[.] | pick(.a)'"
    "jq -n 'have_decnum'"
    "jq -c '.a | toarray' f"
    "jq -r '.name | trim' f"
    "jq -r '[scan(\"x\"; \"g\")]' f"
    "jq -r 'add(.[])' f"
    "jq -r '@urid' f"
    "jq -c '[limit(0; .[])]' f"
    "jq -c '{k: .k, c: MSG + \" (why)\"}' f"
  )
  local idx=0 spec sample_rc unmatched="" plant
  plant=$(harness_mktemp jq17plant)
  TESTS_RUN=$((TESTS_RUN + 1))
  while [ "$idx" -lt "${#patterns[@]}" ]; do
    spec="${patterns[$idx]}"
    printf '%s\n' "${samples[$idx]}" > "$plant"
    sample_rc=0
    awk -v q="'" -v dq='"' "$extract" "$plant" | grep -qE -- "${spec#*|}" 2>/dev/null || sample_rc=$?
    [ "$sample_rc" -eq 0 ] || unmatched="${unmatched}    ${spec%%|*}: rc=$sample_rc on planted '${samples[$idx]}'"$'\n'
    idx=$((idx + 1))
  done
  # A shell variable named like a keyword is not jq: it must never be flagged.
  printf '%s\n' 'echo "jq failed ($label)"; x=$end; jq -r ".a" "$or"' > "$plant"
  if awk -v q="'" -v dq='"' "$extract" "$plant" | grep -qE -- "${patterns[0]#*|}"; then
    unmatched="${unmatched}    shell variables \$label / \$end / \$or outside single quotes were read as jq"$'\n'
  fi
  # A jq program: a form in its code is flagged, also after a "#" in a string
  # or in an interpolation's string; a form in a comment is not.
  printf '%s\n' 'def f: .a as $or | $or;' > "$plant"
  awk -v dq='"' "$jqextract" "$plant" | grep -qE -- "${patterns[0]#*|}" \
    || unmatched="${unmatched}    a .jq program: '.a as \$or' in its code was not flagged"$'\n'
  printf '%s\n' '"a # b" as $x | pick(.a)' '"\("#")" | pick(.b)' > "$plant"
  [ "$(awk -v dq='"' "$jqextract" "$plant" | grep -cE -- "${patterns[1]#*|}")" = 2 ] \
    || unmatched="${unmatched}    a .jq program: a \"#\" in a string (or an interpolation's) was read as a comment"$'\n'
  printf '%s\n' '# .a as $or | pick(.a)' '.a # as $or' > "$plant"
  if awk -v dq='"' "$jqextract" "$plant" | grep -qE -- "${patterns[0]#*|}|${patterns[1]#*|}"; then
    unmatched="${unmatched}    a .jq program: a form in a comment was flagged"$'\n'
  fi
  rm -f "$plant"
  if [ -z "$unmatched" ] && [ "${#patterns[@]}" -eq "${#samples[@]}" ]; then
    PASS=$((PASS + 1))
    # shellcheck disable=SC2059
    printf "${GREEN}  PASS${NC}: every one of %d jq-1.7 patterns catches its planted form\n" "${#patterns[@]}"
  else
    FAIL=$((FAIL + 1))
    # shellcheck disable=SC2059
    printf "${RED}  FAIL${NC}: jq-1.7 pattern(s) miss their planted form (%d patterns, %d samples)\n%s" \
      "${#patterns[@]}" "${#samples[@]}" "$unmatched"
  fi

  local scanned label regex hits target file_hits grep_rc k=0
  scanned=$(harness_mktemp_d jq17scan)
  # One scan file per target, by its position (two targets may share a
  # basename).
  for target in "${targets[@]}"; do
    k=$((k + 1))
    awk '{ if ($0 ~ /^[[:space:]]*#/) print ""; else print }' "$target" \
      | awk -v q="'" -v dq='"' "$extract" > "$scanned/$k.sq" \
      || { echo "  cannot extract the quoted strings of $target" >&2; FAIL=$((FAIL + 1)); }
  done
  for target in "${jqfiles[@]}"; do
    targets+=("$target")
    k=$((k + 1))
    awk -v dq='"' "$jqextract" "$target" > "$scanned/$k.sq" \
      || { echo "  cannot extract the jq program $target" >&2; FAIL=$((FAIL + 1)); }
  done
  for spec in "${patterns[@]}"; do
    label="${spec%%|*}"
    regex="${spec#*|}"
    hits=""
    k=0
    for target in "${targets[@]}"; do
      k=$((k + 1))
      grep_rc=0
      file_hits=$(grep -E -- "$regex" "$scanned/$k.sq" 2>&1) || grep_rc=$?
      if [ "$grep_rc" -ge 2 ]; then
        hits="${hits}    ${target#"$repo_root/"}: grep rc=$grep_rc (pattern error): ${file_hits}"$'\n'
      elif [ "$grep_rc" -eq 0 ] && [ -n "$file_hits" ]; then
        hits="${hits}$(printf '%s\n' "$file_hits" | sed "s|^|    ${target#"$repo_root/"}:|")"$'\n'
      fi
    done
    TESTS_RUN=$((TESTS_RUN + 1))
    if [ -z "$hits" ]; then
      PASS=$((PASS + 1))
      # shellcheck disable=SC2059
      printf "${GREEN}  PASS${NC}: no %s\n" "$label"
    else
      FAIL=$((FAIL + 1))
      # shellcheck disable=SC2059
      printf "${RED}  FAIL${NC}: %s\n%s" "$label" "$hits"
    fi
  done
}

test_build_index_and_check_freshness_beyond_argv_limits() {
  # Regression guard for "jq: Argument list too long" (exit 126), which killed
  # build-index on Linux at a few hundred entries.
  #
  # The ceiling is a BYTE size on a single argv string, not a doc count: Linux
  # caps one argument at MAX_ARG_STRLEN (32 pages = 131072 bytes) however large
  # ARG_MAX is, while macOS has no per-argument cap and only the ~1 MB total
  # ARG_MAX — which is exactly why this reproduced on the ubuntu leg, passed on
  # the macOS leg, and never showed up in a local run.
  #
  # Reaching that byte threshold with realistically-sized entries would need
  # ~3400 docs; measured, that is ~6 minutes of per-doc git/jq/hash work per
  # leg, which the suite cannot carry. The failure is about bytes, so this test
  # reaches the same threshold with fewer, larger entries and asserts on the
  # serialized size directly. The target is >1.2 MB — comfortably past BOTH the
  # Linux per-argument cap and the macOS total ARG_MAX, so it is a real guard on
  # both legs rather than a Linux-only one.
  echo "test: build-index + check-freshness handle a docs object larger than ARG_MAX"
  setup
  mkdir -p docs/synthetic

  local doc_count=260
  local pad
  pad=$(printf 'synthetic-%.0s' $(seq 1 500))   # ~5000 chars per entry

  local mapping_tmp
  mapping_tmp=$(harness_mktemp argmax)
  local i=0
  while [ "$i" -lt "$doc_count" ]; do
    printf '# doc %d\n' "$i" > "docs/synthetic/d$i.md"
    # Third field is doc_type; it is stored verbatim in the entry, so it is the
    # cheapest way to inflate the serialized index without 3400 files.
    printf 'docs/synthetic/d%d.md:src/:%s\n' "$i" "$pad" >> "$mapping_tmp"
    i=$((i + 1))
  done
  git add -A && git commit -m "synthetic docs" --quiet

  local err_file
  err_file=$(harness_mktemp argmax-stderr)
  local build_start build_elapsed
  build_start=$(date +%s)
  set +e
  "$DOC_TOOLS" build-index < "$mapping_tmp" 2>"$err_file"
  local build_rc=$?
  set -e
  build_elapsed=$(( $(date +%s) - build_start ))
  rm -f "$mapping_tmp"

  local build_err
  build_err=$(cat "$err_file" 2>/dev/null || true)
  assert_eq "0" "$build_rc" "build-index exits 0 (stderr: ${build_err:-none})"
  # These 5,000-character fields once cost ~8 s EACH under bash 3.2 (a
  # quadratic newline count in _rec_put): this build ran for over half an
  # hour there, and nothing failed — the suite just never finished.
  assert_true "build-index of $doc_count wide entries took ${build_elapsed}s (budget 60s)" \
    test "$build_elapsed" -le 60
  assert_not_contains "$build_err" "Argument list too long" "build-index does not hit the argv ceiling"

  # The premise of the test: if this is not comfortably over the platform caps,
  # the guard has quietly stopped guarding anything.
  local docs_bytes
  docs_bytes=$(jq -c '.docs' docs/.doc-index.json | wc -c | tr -d ' ')
  TESTS_RUN=$((TESTS_RUN + 1))
  if [ "$docs_bytes" -gt 1200000 ]; then
    PASS=$((PASS + 1))
    # shellcheck disable=SC2059
    printf "${GREEN}  PASS${NC}: docs object is %s bytes (>1.2 MB; Linux per-arg cap 131072, macOS ARG_MAX 1048576)\n" "$docs_bytes"
  else
    FAIL=$((FAIL + 1))
    # shellcheck disable=SC2059
    printf "${RED}  FAIL${NC}: docs object only %s bytes — too small to exercise the argv ceiling\n" "$docs_bytes"
  fi

  local entry_count
  entry_count=$(jq '.docs | length' docs/.doc-index.json)
  assert_eq "$doc_count" "$entry_count" "all $doc_count entries survive the merge"

  # check-freshness passes the same oversized object to its final jq; assert it
  # too, since it has its own argv-sized values (docs + untracked_docs).
  echo "v2" > src/index.js
  git add -A && git commit -m "stale all" --quiet

  set +e
  local fresh_out
  fresh_out=$("$DOC_TOOLS" check-freshness 2>"$err_file")
  local fresh_rc=$?
  set -e
  local fresh_err
  fresh_err=$(cat "$err_file" 2>/dev/null || true)
  assert_eq "0" "$fresh_rc" "check-freshness exits 0 (stderr: ${fresh_err:-none})"
  assert_not_contains "$fresh_err" "Argument list too long" "check-freshness does not hit the argv ceiling"
  assert_json_field "$fresh_out" ".summary.stale" "$doc_count" "all $doc_count entries reported stale"
  teardown
}

test_check_freshness_scales_to_large_index() {
  # Regression guard for the 2026-05-26 perf rewrite (issue: per-entry jq
  # spawns made the full walk hit a ~10 min wall-clock ceiling at ~2000
  # entries). With the streaming-extraction + JSON-lines accumulator,
  # 500 entries should complete in well under 60 s on a developer laptop.
  #
  # Wall-clock alone is too blunt: a 4-jq-per-entry regression still finished
  # inside the budget on a fast machine. The primary guard therefore COUNTS jq
  # spawns through a logging shim on PATH. Since I-4 (sweep 05ea982) no jq
  # runs per entry — one pass extracts the entries, the verdicts go back as
  # one record stream — so the budget is a constant, independent of N. (The
  # loop used to spend 1 jq per entry plus 2 per stale entry: 3N here.) The
  # git work per entry is still T4's (I-1: content identity, batch-check).
  #
  # The wall-clock budget is a coarse backstop only; it includes the counting
  # shim's own per-spawn fork+exec, hence 120 s rather than 60 s.
  local doc_count=500 spawn_budget=10
  echo "test: check-freshness scales to ~$doc_count entries (constant jq spawns, within 120s)"
  setup
  # Build a synthetic index with 500 docs pointing at a single tracked
  # code dir, plus a deliberate stale ref to exercise compute_freshness.
  mkdir -p docs/synthetic
  local mapping_tmp
  mapping_tmp=$(harness_mktemp synth)
  local i=0
  while [ "$i" -lt "$doc_count" ]; do
    printf '# doc %d\n' "$i" > "docs/synthetic/d$i.md"
    printf 'docs/synthetic/d%d.md:src/:synthetic\n' "$i" >> "$mapping_tmp"
    i=$((i + 1))
  done
  git add -A && git commit -m "synthetic docs" --quiet
  "$DOC_TOOLS" build-index < "$mapping_tmp"
  rm -f "$mapping_tmp"

  # Touch code to make all 500 stale in one pass.
  echo "v2" > src/index.js
  git add -A && git commit -m "stale all" --quiet

  # Counting jq shim: appends one line per spawn, then execs the real jq.
  local real_jq shim_dir spawn_log
  real_jq=$(command -v jq)
  shim_dir=$(harness_mktemp_d jq-count)
  spawn_log="$shim_dir/spawns"
  : > "$spawn_log"
  printf '#!/bin/sh\necho x >> "%s"\nexec "%s" "$@"\n' "$spawn_log" "$real_jq" > "$shim_dir/jq"
  chmod +x "$shim_dir/jq"

  local start_ts end_ts elapsed output rc=0
  start_ts=$(date +%s)
  output=$(PATH="$shim_dir:$PATH" "$DOC_TOOLS" check-freshness) || rc=$?
  end_ts=$(date +%s)
  elapsed=$((end_ts - start_ts))
  local spawns
  spawns=$(wc -l < "$spawn_log" | tr -d ' ')

  assert_eq "0" "$rc" "check-freshness exits 0 on a $doc_count-entry index"
  assert_json_field "$output" ".summary.stale" "$doc_count" "all $doc_count synthetic docs reported stale"

  assert_true "check-freshness spawned $spawns jq processes for $doc_count stale entries (budget $spawn_budget, independent of N)" \
    test "$spawns" -le "$spawn_budget"

  # Real-world failures hit a ~600 s SIGKILL; 120 s still separates the classes.
  assert_true "check-freshness took ${elapsed}s for $doc_count docs (budget: 120s)" \
    test "$elapsed" -le 120
  teardown
}

# --- status tests ---

test_status_single_doc() {
  echo "test: status returns path, doc_type, status for a single doc"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local output
  output=$("$DOC_TOOLS" status docs/architecture.md)
  assert_json_field "$output" ".path" "docs/architecture.md" "path field"
  assert_json_field "$output" ".doc_type" "architecture" "doc_type field"
  assert_json_field "$output" ".status" "current" "status field"
  teardown
}

test_status_stale_doc() {
  echo "test: status reports stale with reason=code_changed"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  echo "console.log('changed')" > src/index.js
  git add -A && git commit -m "change code" --quiet
  local output
  output=$("$DOC_TOOLS" status docs/architecture.md)
  assert_json_field "$output" ".status" "stale" "status=stale"
  assert_json_field "$output" ".reason" "code_changed" "reason=code_changed"
  teardown
}

test_status_unknown_path() {
  echo "test: status exits 1 for unknown path"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  set +e
  local output exit_code
  output=$("$DOC_TOOLS" status docs/nonexistent.md 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits 1 for unknown path"
  teardown
}

test_status_requires_path_arg() {
  echo "test: status exits 2 (usage error) with no path argument"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  set +e
  local exit_code
  "$DOC_TOOLS" status >/dev/null 2>&1
  exit_code=$?
  set -e
  assert_eq "2" "$exit_code" "exits 2 with no arg"
  teardown
}

test_check_freshness_current_includes_doc_type() {
  echo "test: check-freshness current entry includes doc_type"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local output
  output=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$output" '.docs["docs/architecture.md"].doc_type' "architecture" "doc_type=architecture in current entry"
  teardown
}

test_check_freshness_current_includes_last_verified() {
  echo "test: check-freshness current entry includes last_verified (null until update-index verifies the doc)"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local output
  output=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$output" '.docs["docs/architecture.md"] | has("last_verified")' "true" "the key is present"
  assert_json_field "$output" '.docs["docs/architecture.md"].last_verified' "null" "null: build-index verified nothing"
  "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1
  output=$("$DOC_TOOLS" check-freshness)
  local last_verified
  last_verified=$(echo "$output" | jq -r '.docs["docs/architecture.md"].last_verified')
  assert_eq "false" "$([ "$last_verified" = "null" ] || [ -z "$last_verified" ] && echo true || echo false)" "last_verified present in current entry after update-index"
  teardown
}

test_check_freshness_stale_includes_code_refs_changed() {
  echo "test: check-freshness stale entry includes code_refs_changed array"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  echo "console.log('changed')" > src/index.js
  git add -A && git commit -m "change code" --quiet
  local output
  output=$("$DOC_TOOLS" check-freshness)
  local refs_changed_len
  refs_changed_len=$(echo "$output" | jq '.docs["docs/architecture.md"].code_refs_changed | length')
  assert_eq "1" "$refs_changed_len" "code_refs_changed has 1 entry"
  assert_json_field "$output" '.docs["docs/architecture.md"].code_refs_changed[0]' "src/" "code_refs_changed contains src/"
  teardown
}

test_status_stale_includes_code_refs_changed() {
  echo "test: status stale entry includes code_refs_changed array"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  echo "console.log('changed')" > src/index.js
  git add -A && git commit -m "change code" --quiet
  local output
  output=$("$DOC_TOOLS" status docs/architecture.md)
  local refs_changed_len
  refs_changed_len=$(echo "$output" | jq '.code_refs_changed | length')
  assert_eq "1" "$refs_changed_len" "code_refs_changed has 1 entry"
  assert_json_field "$output" '.code_refs_changed[0]' "src/" "code_refs_changed contains src/"
  teardown
}

# --- attested: the validity rule and its readers --------------------------
# The fixture: docs/architecture.md on refs src/ and lib/, src/ moved and
# committed after build-index, and the entry written by hand as an attested
# stamp would leave it: code_oids the current ids, last_verified and the
# object's at equal, the object's content_hash the entry's, its one ref src/.
# _ATT_SRC / _ATT_LIB hold the ids. Leaves the cwd in the fixture (teardown).
_att_fixture() {
  setup
  mkdir -p lib
  echo "module.exports = 1" > lib/a.js
  git add -A && git commit -m "lib" --quiet
  echo "docs/architecture.md:src/,lib/:architecture" | "$DOC_TOOLS" build-index >/dev/null
  echo "console.log('moved')" > src/index.js
  git add -A && git commit -m "move code" --quiet
  _ATT_SRC=$(git rev-parse HEAD:src/)
  _ATT_LIB=$(git rev-parse HEAD:lib/)
  _att_write '.code_oids = {"src/": $s, "lib/": $l}
    | .last_verified = "2026-12-08T10:00:00Z"
    | .attested = {reason: "r", at: "2026-12-08T10:00:00Z", content_hash: .content_hash,
                   refs: {"src/": {from: "x", to: $s}}}'
}

# _att_write <filter> [jq args…]: apply <filter> to the fixture's entry, with
# $s / $l bound to the current ids of src/ and lib/.
_att_write() {
  local filter="$1" tmp="docs/.doc-index.json.tmp"
  shift
  jq --arg s "$_ATT_SRC" --arg l "$_ATT_LIB" "$@" \
    ".docs[\"docs/architecture.md\"] |= ($filter)" docs/.doc-index.json > "$tmp"
  mv "$tmp" docs/.doc-index.json
}

# _att_assert_inert <label>: check-freshness shows no attested for the doc,
# counts none, and the doc's status is <status> (default current).
_att_assert_inert() {
  local label="$1" status="${2:-current}" out
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" '.docs["docs/architecture.md"].status' "$status" "$label: status $status"
  assert_json_field "$out" '.docs["docs/architecture.md"] | has("attested")' "false" "$label: no attested shown"
  assert_json_field "$out" '.summary.attested' "0" "$label: summary.attested 0"
}

test_check_freshness_attested_in_force() {
  echo "test: check-freshness shows an attested in force on a current doc, counted in summary.attested"
  _att_fixture
  local out k='.docs["docs/architecture.md"]'
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" "$k.status" "current" "status stays current"
  assert_json_field "$out" "$k.attested.reason" "r" "attested.reason"
  assert_json_field "$out" "$k.attested.at" "2026-12-08T10:00:00Z" "attested.at"
  assert_json_field "$out" "$k.attested.refs | tojson" "[{\"ref\":\"src/\",\"from\":\"x\",\"to\":\"$_ATT_SRC\"}]" \
    "attested.refs as [{ref, from, to}]"
  assert_json_field "$out" "$k.attested | keys | tojson" '["at","reason","refs"]' "the view holds reason, at, refs only"
  assert_json_field "$out" '.summary.attested' "1" "summary.attested 1"
  assert_json_field "$out" '.summary.current' "1" "summary.current 1 (the attested doc counted once)"
  assert_json_field "$out" '.summary.stale' "0" "summary.stale 0"

  # Without the object the counts read the same: attested adds no status.
  _att_write 'del(.attested)'
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" '.summary.current' "1" "summary.current unchanged without the object"
  assert_json_field "$out" '.summary.attested' "0" "summary.attested 0 without the object"
  teardown

  # at later than last_verified (doc-index-resolve keeps the older
  # last_verified): still in force.
  _att_fixture
  _att_write '.last_verified = "2026-12-08T09:00:00Z"'
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" "$k.attested.reason" "r" "at later than last_verified: in force"
  assert_json_field "$out" '.summary.attested' "1" "at later than last_verified: counted"
  teardown

  # No last_verified at all: rule 4 holds.
  _att_fixture
  _att_write 'del(.last_verified)'
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" "$k.attested.reason" "r" "no last_verified: in force"
  teardown

  # refs listed by ref, whatever order the object holds them in; a ref no
  # longer in code_oids does not make the object inert while another holds.
  _att_fixture
  _att_write '.attested.refs = {"src/": {from: "x", to: $s}, "lib/": {from: null, to: $l}, "gone/": {from: "a", to: "b"}}'
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" "$k.attested.refs | map(.ref) | join(\",\")" "lib/,src/" \
    "refs sorted by ref; gone/, no longer in code_oids, is not shown"
  assert_json_field "$out" "$k.attested.refs[0].from" "null" "a from of null stays null"
  teardown

  # A reason is never shown for a ref the doc no longer tracks: after
  # set-code-refs drops lib/, the object (attested on src/ and lib/) lists
  # src/ alone.
  _att_fixture
  _att_write '.attested.refs = {"src/": {from: "x", to: $s}, "lib/": {from: null, to: $l}}'
  "$DOC_TOOLS" set-code-refs docs/architecture.md --refs src/ >/dev/null 2>&1
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" "$k.attested.refs | map(.ref) | join(\",\")" "src/" "a dropped ref is not shown"
  out=$("$DOC_TOOLS" status docs/architecture.md)
  assert_json_field "$out" ".attested.refs | map(.ref) | join(\",\")" "src/" "status: a dropped ref is not shown"
  teardown
}

test_check_freshness_attested_on_legacy_entry() {
  echo "test: check-freshness: an attested on a legacy entry (no code_oids) is inert (rule 3 finds no ref)"
  _att_fixture
  _att_write 'del(.code_oids)'
  _att_assert_inert "legacy entry" stale
  teardown
}

test_check_freshness_attested_inert_cases() {
  echo "test: check-freshness ignores an attested that is not in force (rules 1-4), on stale and on record docs"
  local spec label filter
  for spec in \
    'rule 2: content_hash differs|.attested.content_hash = "sha256:0000"' \
    'rule 3: to differs|.attested.refs["src/"].to = "0000000000000000000000000000000000000000"' \
    'rule 3: no ref key in code_oids|.attested.refs = {"gone/": {from: "x", to: $s}}' \
    'rule 4: at before last_verified|.attested.at = "2026-12-08T09:00:00Z"' \
    'rule 4: at not a string|.attested.at = null' \
    'rule 1: empty reason|.attested.reason = ""' \
    'rule 1: reason not a string|.attested.reason = 1' \
    'rule 1: refs not an object|.attested.refs = [{"src/": {from: "x", to: $s}}]' \
    'rule 1: not an object|.attested = "yes"' \
    'rule 3: a ref value not an object|.attested.refs["src/"] = $s'; do
    label="${spec%%|*}" filter="${spec#*|}"
    _att_fixture
    _att_write "$filter"
    _att_assert_inert "$label"
    teardown
  done

  # A stale doc never shows it, even with an object that is in force.
  _att_fixture
  echo "console.log('moved again')" > src/index.js
  git add -A && git commit -m "move again" --quiet
  _att_assert_inert "stale doc" stale
  teardown

  # Nor does a record doc.
  _att_fixture
  _att_write '.doc_type = "plan"'
  local out
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" '.docs["docs/architecture.md"].record' "true" "record doc: reported as a record"
  _att_assert_inert "record doc"
  teardown
}

test_status_attested() {
  echo "test: status shows an attested in force, and not an inert one"
  _att_fixture
  local out
  out=$("$DOC_TOOLS" status docs/architecture.md)
  assert_json_field "$out" '.status' "current" "status current"
  assert_json_field "$out" '.attested.reason' "r" "attested.reason"
  assert_json_field "$out" '.attested.refs[0].to' "$_ATT_SRC" "attested.refs[0].to"
  _att_write '.attested.reason = ""'
  out=$("$DOC_TOOLS" status docs/architecture.md)
  assert_json_field "$out" 'has("attested")' "false" "inert: not shown"
  teardown
}

# --- the attested verb -----------------------------------------------------
# _avb_index <docs program>: write docs/.doc-index.json as {docs: <program>},
# built from invented ids. In the program: e(h; oids; lv) is a plain entry;
# ae(reason; lv) an entry on src/ (id o2, hash sha256:aa) whose attested is in
# force (at = lv, src/ moved from o1 to o2); t1 < t2 are timestamps.
_AVB_DEFS='
  def o1: "1111111111111111111111111111111111111111";
  def o2: "2222222222222222222222222222222222222222";
  def l1: "3333333333333333333333333333333333333333";
  def t1: "2026-12-01T10:00:00Z";
  def t2: "2026-12-05T10:00:00Z";
  def e($h; $o; $lv): {content_hash: $h, code_refs: ($o | keys), code_oids: $o,
                       doc_type: "architecture", last_verified: $lv};
  def ae($r; $lv): e("sha256:aa"; {"src/": o2}; $lv)
    + {attested: {reason: $r, at: $lv, content_hash: "sha256:aa",
                  refs: {"src/": {from: o1, to: o2}}}};'
_avb_index() {
  jq -n "$_AVB_DEFS {version: 3, docs: ($1)}" > docs/.doc-index.json
}

# _avb_range <base docs> <head docs>: commit the base index on main and the
# head index on branch topic (checked out).
_avb_range() {
  _avb_index "$1"
  git add -A && git commit -m "base index" --quiet
  git checkout -q -b topic
  _avb_index "$2"
  git add -A && git commit -m "head index" --quiet
}

# --- doc sources (sources_changed / sources_retired) -------------------------

# _dl_fix <arch refs>: docs/adr/a.md (cites src/) and docs/arch.md (cites
# <arch refs>), both recorded and committed.
_dl_fix() {
  mkdir -p docs/adr
  printf '# A\n' > docs/adr/a.md
  printf '# Arch\n' > docs/arch.md
  printf '%s\n' "docs/adr/a.md:src/:adr" "docs/arch.md:$1:architecture" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  git add -A && git commit -m "docs" --quiet
}

test_doc_links_source_moved() {
  echo "test: a doc whose source doc changed reads reason sources_changed, in check-freshness and status"
  setup
  _dl_fix docs/adr/a.md
  printf '# A edited\n' > docs/adr/a.md
  git add -A && git commit -m "edit source" --quiet
  local out st
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" '.docs["docs/arch.md"].reason' "sources_changed" "reason=sources_changed"
  assert_json_field "$out" '.docs["docs/arch.md"].sources_changed | tojson' '["docs/adr/a.md"]' "sources_changed lists the source"
  assert_json_field "$out" '.docs["docs/arch.md"].code_refs_changed | tojson' '["docs/adr/a.md"]' "code_refs_changed keeps it"
  assert_json_field "$out" '.summary.sources_changed' "1" "summary.sources_changed=1"
  st=$("$DOC_TOOLS" status docs/arch.md)
  assert_json_field "$st" '.reason' "sources_changed" "status: reason"
  assert_json_field "$st" '.sources_changed | tojson' '["docs/adr/a.md"]' "status: sources_changed"
  assert_json_field "$st" '.code_refs_changed | tojson' '["docs/adr/a.md"]' "status: code_refs_changed"
  teardown
}

test_doc_links_mixed_refs() {
  echo "test: a doc citing a doc and code stays code_changed unless only docs moved"
  setup
  _dl_fix docs/adr/a.md,src/
  echo "console.log('changed')" > src/index.js
  git add -A && git commit -m "code only" --quiet
  local out
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" '.docs["docs/arch.md"].reason' "code_changed" "only code moved: code_changed"
  assert_json_field "$out" '.docs["docs/arch.md"] | has("sources_changed")' "false" "no sources_changed key"
  assert_json_field "$out" '.summary.sources_changed' "0" "summary 0"
  printf '# A edited\n' > docs/adr/a.md
  git add -A && git commit -m "source too" --quiet
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" '.docs["docs/arch.md"].reason' "code_changed" "both moved: code_changed"
  assert_json_field "$out" '.docs["docs/arch.md"].sources_changed | tojson' '["docs/adr/a.md"]' "both moved: the source is listed"
  teardown
}

test_doc_links_no_links_unchanged() {
  echo "test: a project with no doc links reads as before"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  echo "console.log('changed')" > src/index.js
  git add -A && git commit -m "change code" --quiet
  local out
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" '.docs["docs/architecture.md"].reason' "code_changed" "code_changed"
  assert_json_field "$out" '.docs["docs/architecture.md"] | [has("sources_changed"), has("sources_retired")] | tojson' \
    '[false,false]' "neither key"
  assert_json_field "$out" '.summary | [.sources_changed, .sources_retired] | tojson' '[0,0]' "summary counts 0"
  teardown
}

test_doc_links_retired() {
  echo "test: a live doc citing a deprecated doc carries sources_retired; a record doc does not"
  setup
  _dl_fix docs/adr/a.md
  mkdir -p docs/plans
  printf '# P\n' > docs/plans/p.md
  echo "docs/plans/p.md:docs/adr/a.md:plan" | "$DOC_TOOLS" add-entry >/dev/null 2>&1
  "$DOC_TOOLS" deprecate-entry docs/adr/a.md >/dev/null 2>&1
  git add -A && git commit -m "deprecate" --quiet
  local out
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" '.docs["docs/arch.md"].status' "current" "arch is current"
  assert_json_field "$out" '.docs["docs/arch.md"].sources_retired | tojson' '["docs/adr/a.md"]' "sources_retired lists it"
  assert_json_field "$out" '.docs["docs/plans/p.md"] | has("sources_retired")' "false" "a record doc has none"
  assert_json_field "$out" '.summary.sources_retired' "1" "summary.sources_retired=1"
  teardown
}

test_doc_links_follow_archive() {
  echo "test: archive --apply repoints a citing doc, which stays current and reads sources_retired"
  setup
  mkdir -p docs/issues
  printf -- '---\nstatus: Resolved\n---\n# I\n' > docs/issues/i.md
  printf '# Arch\n' > docs/arch.md
  printf '%s\n' "docs/issues/i.md::issue" "docs/arch.md:docs/issues/i.md:architecture" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  git add -A && git commit -m "docs" --quiet
  local before
  before=$(jq -r '.docs["docs/arch.md"].code_oids["docs/issues/i.md"]' docs/.doc-index.json)
  _ar_run --apply docs/issues/i.md
  assert_eq "0" "$AR_RC" "archive --apply exits 0"
  git add -A && git commit -m "archive" --quiet
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/arch.md"].code_refs | tojson' '["docs/archive/issues/i.md"]' "code_refs repointed"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/arch.md"].code_oids["docs/archive/issues/i.md"]' "$before" "code_oids holds the pre-move id"
  local out
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" '.docs["docs/arch.md"].status' "current" "arch current"
  assert_json_field "$out" '.docs["docs/arch.md"].sources_retired | tojson' '["docs/archive/issues/i.md"]' "sources_retired names the archived doc"
  teardown
}

test_doc_links_follow_move_stdin() {
  echo "test: move-entry --stdin repoints a citing doc; the target is live, so no sources_retired"
  setup
  _dl_fix docs/adr/a.md
  git mv docs/adr/a.md docs/adr/b.md
  printf 'docs/adr/a.md\tdocs/adr/b.md\n' | "$DOC_TOOLS" move-entry --stdin >/dev/null 2>&1
  git add -A && git commit -m "move" --quiet
  local out
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/arch.md"].code_refs | tojson' '["docs/adr/b.md"]' "code_refs repointed"
  assert_json_field "$out" '.docs["docs/arch.md"].status' "current" "arch current"
  assert_json_field "$out" '.docs["docs/arch.md"] | has("sources_retired")' "false" "no sources_retired"
  teardown
}

test_doc_links_attest_needed() {
  echo "test: re-recording a doc whose source changed needs a reason; the attestation names the source"
  setup
  _dl_fix docs/adr/a.md
  printf '# A edited\n' > docs/adr/a.md
  git add -A && git commit -m "edit source" --quiet
  local out rc=0
  out=$("$DOC_TOOLS" update-index docs/arch.md 2>&1) || rc=$?
  assert_eq "1" "$rc" "no reason: exit 1"
  assert_contains "$out" "docs/adr/a.md" "the skip names the source"
  "$DOC_TOOLS" update-index docs/arch.md --unchanged-because "only wording" >/dev/null 2>&1
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/arch.md"].attested.refs | has("docs/adr/a.md")' "true" "attested.refs has the source"
  teardown
}

test_attested_lists_in_force() {
  echo "test: attested with no option lists the working index's attested entries in force, sorted by doc"
  setup
  _avb_index '{
    "docs/z.md": ae("rz"; t1),
    "docs/a.md": ae("ra"; t1),
    "docs/inert.md": (ae("ri"; t1) | .attested.reason = ""),
    "docs/plan.md": (ae("rp"; t1) | .doc_type = "plan"),
    "docs/archive/old.md": ae("ro"; t1),
    "docs/dep.md": (ae("rd"; t1) | .status = "deprecated"),
    "docs/plain.md": e("sha256:aa"; {"src/": o2}; t1)}'
  local out rc=0 o1=1111111111111111111111111111111111111111 o2=2222222222222222222222222222222222222222
  out=$("$DOC_TOOLS" attested 2>&1) || rc=$?
  assert_eq "0" "$rc" "exit 0"
  assert_json_field "$out" '.range' "null" "range null without --range"
  assert_json_field "$out" '.count' "2" "count 2: inert, record, archived, deprecated and plain entries not listed"
  assert_json_field "$out" '.attested | map(.doc) | join(",")' "docs/a.md,docs/z.md" "sorted by doc"
  assert_json_field "$out" '.attested[0] | tojson' \
    "{\"doc\":\"docs/a.md\",\"doc_type\":\"architecture\",\"reason\":\"ra\",\"at\":\"2026-12-01T10:00:00Z\",\"refs\":[{\"ref\":\"src/\",\"from\":\"$o1\",\"to\":\"$o2\"}]}" \
    "each item: doc, doc_type, reason, at, refs as [{ref, from, to}]"
  assert_json_field "$out" '.unexplained_count' "0" "unexplained_count 0 without --range"
  assert_json_field "$out" '.unexplained | tojson' "[]" "unexplained [] without --range"

  _avb_index '{"docs/plain.md": e("sha256:aa"; {"src/": o2}; t1)}'
  rc=0
  out=$("$DOC_TOOLS" attested 2>&1) || rc=$?
  assert_eq "0" "$rc" "none attested: still exit 0"
  assert_json_field "$out" '.count' "0" "none attested: count 0"

  rc=0
  "$DOC_TOOLS" attested docs/plain.md >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "a positional argument is a usage error"
  teardown
}

test_attested_tree() {
  echo "test: attested --tree reads the tree's index, not the working copy's"
  setup
  _avb_index '{"docs/a.md": ae("ra"; t1)}'
  git add -A && git commit -m "index" --quiet
  _avb_index '{"docs/b.md": ae("rb"; t1)}'
  local out rc=0
  out=$("$DOC_TOOLS" attested --tree HEAD 2>&1) || rc=$?
  assert_eq "0" "$rc" "--tree: exit 0"
  assert_json_field "$out" '.attested | map(.doc) | join(",")' "docs/a.md" "--tree HEAD: the committed index"
  assert_json_field "$out" '.range' "null" "--tree: range null"
  out=$("$DOC_TOOLS" attested 2>&1)
  assert_json_field "$out" '.attested | map(.doc) | join(",")' "docs/b.md" "no option: the working copy's index"
  rc=0
  "$DOC_TOOLS" attested --tree no-such-ref >/dev/null 2>&1 || rc=$?
  assert_eq "1" "$rc" "--tree naming no tree: exit 1"

  # A tree without the index is an error, as a --range head without it is:
  # never the working copy's stamps under the tree's name.
  local empty lines
  empty=$(git hash-object -t tree /dev/null)
  rc=0
  out=$("$DOC_TOOLS" attested --tree "$empty" 2>&1) || rc=$?
  assert_eq "1" "$rc" "--tree without the index: exit 1"
  lines=$(printf '%s\n' "$out" | wc -l | tr -d ' ')
  assert_eq "1" "$lines" "--tree without the index: one line"
  assert_contains "$out" "holds no docs/.doc-index.json" "…saying the tree holds no index"
  assert_not_contains "$out" "docs/b.md" "…and listing nothing from the working copy"
  teardown
}

test_attested_range_edges() {
  echo "test: attested --range: base == head lists nothing; a doc deleted in the range is not listed; a bad merge-base index exits 1"
  setup
  _avb_index '{"docs/a.md": ae("ra"; t1)}'
  git add -A && git commit -m "index" --quiet
  local out rc lines
  rc=0
  out=$("$DOC_TOOLS" attested --range HEAD...HEAD 2>&1) || rc=$?
  assert_eq "0" "$rc" "base == head: exit 0"
  assert_json_field "$out" '.count' "0" "base == head: nothing attested"
  assert_json_field "$out" '.attested | tojson' "[]" "base == head: attested []"
  assert_json_field "$out" '.unexplained | tojson' "[]" "base == head: unexplained []"
  teardown

  setup
  _avb_range '{
    "docs/gone.md": ae("rg"; t1),
    "docs/hand.md": e("sha256:aa"; {"src/": o1}; t1)}' '{
    "docs/hand.md": e("sha256:aa"; {"src/": o1}; t1)}'
  rc=0
  out=$("$DOC_TOOLS" attested --range main...topic 2>&1) || rc=$?
  assert_eq "0" "$rc" "doc deleted in the range: exit 0"
  assert_json_field "$out" '.attested | tojson' "[]" "doc deleted in the range: not attested"
  assert_json_field "$out" '.unexplained | tojson' "[]" "doc deleted in the range: not unexplained"
  teardown

  setup
  printf '{"docs": []}\n' > docs/.doc-index.json
  git add -A && git commit -m "bad base index" --quiet
  git checkout -q -b topic
  _avb_index '{"docs/a.md": ae("ra"; t1)}'
  git add -A && git commit -m "head index" --quiet
  rc=0
  out=$("$DOC_TOOLS" attested --range main...topic 2>&1) || rc=$?
  assert_eq "1" "$rc" "merge-base index of the wrong shape: exit 1"
  lines=$(printf '%s\n' "$out" | wc -l | tr -d ' ')
  assert_eq "1" "$lines" "merge-base index of the wrong shape: one line"
  assert_contains "$out" "not a valid doc-index" "…saying the index is not valid"
  teardown
}

test_attested_range_new_changed_unchanged() {
  echo "test: attested --range lists an attestation new or changed in the range (reason, content_hash, refs; not at)"
  setup
  _avb_range '{
    "docs/new.md": e("sha256:aa"; {"src/": o2}; t1),
    "docs/same.md": ae("rs"; t1),
    "docs/reason.md": ae("old reason"; t1),
    "docs/at.md": ae("ra"; t1),
    "docs/refs.md": ae("rr"; t1),
    "docs/wasinert.md": (ae("rw"; t1) | .code_oids["src/"] = o1)}' '{
    "docs/new.md": ae("rn"; t2),
    "docs/same.md": ae("rs"; t1),
    "docs/reason.md": ae("new reason"; t2),
    "docs/at.md": ae("ra"; t2),
    "docs/refs.md": (ae("rr"; t1) | .attested.refs["src/"].from = l1),
    "docs/wasinert.md": ae("rw"; t1)}'
  local out rc=0
  out=$("$DOC_TOOLS" attested --range main...topic 2>&1) || rc=$?
  assert_eq "0" "$rc" "exit 0"
  assert_json_field "$out" '.range' "main...topic" "range echoed"
  assert_json_field "$out" '.attested | map(.doc) | join(",")' \
    "docs/new.md,docs/reason.md,docs/refs.md,docs/wasinert.md" \
    "new, reason changed, refs changed and inert-at-base listed; same object and at-only change not"
  assert_json_field "$out" '.count' "4" "count 4"
  assert_json_field "$out" '.attested[1].reason' "new reason" "the head's reason"
  assert_json_field "$out" '.unexplained_count' "0" "no unexplained stamp"
  teardown
}

test_attested_range_inert_at_head() {
  echo "test: attested --range never lists an object not in force at the head, nor a record doc's"
  setup
  _avb_range '{
    "docs/x.md": e("sha256:aa"; {"src/": o1}; t1),
    "docs/rec.md": (e("sha256:aa"; {"src/": o1}; t1) | .doc_type = "plan")}' '{
    "docs/x.md": (ae("rx"; t2) | .attested.at = t1),
    "docs/rec.md": (ae("rp"; t2) | .doc_type = "plan")}'
  local out
  out=$("$DOC_TOOLS" attested --range main...topic 2>&1)
  assert_json_field "$out" '.count' "0" "inert (at before last_verified) and record: not listed"
  assert_json_field "$out" '.unexplained | map(.doc) | join(",")' "docs/x.md" \
    "the inert object explains nothing: x is an unexplained stamp; the record is not"
  teardown
}

test_attested_range_renamed_doc() {
  echo "test: attested --range lists a doc renamed in the range as new"
  setup
  _avb_range '{"docs/old.md": ae("rr"; t1)}' '{"docs/new.md": ae("rr"; t1)}'
  local out
  out=$("$DOC_TOOLS" attested --range main...topic 2>&1)
  assert_json_field "$out" '.attested | map(.doc) | join(",")' "docs/new.md" "the new key is listed"
  assert_json_field "$out" '.unexplained_count' "0" "a key not in both is never unexplained"
  teardown
}

test_attested_range_unexplained() {
  echo "test: attested --range lists a hand stamp of a moved, unedited doc as unexplained, with its changed refs"
  setup
  _avb_range '{
    "docs/hand.md": e("sha256:aa"; {"src/": o1, "lib/": l1, "old/": l1}; t1),
    "docs/edited.md": e("sha256:aa"; {"src/": o1}; t1),
    "docs/attested.md": e("sha256:aa"; {"src/": o1}; t1),
    "docs/still.md": e("sha256:aa"; {"src/": o2}; t1),
    "docs/unstamped.md": e("sha256:aa"; {"src/": o1}; t1),
    "docs/rec.md": (e("sha256:aa"; {"src/": o1}; t1) | .doc_type = "plan"),
    "docs/archive/a.md": e("sha256:aa"; {"src/": o1}; t1),
    "docs/dep.md": (e("sha256:aa"; {"src/": o1}; t1) | .status = "deprecated"),
    "docs/kept.md": ae("rk"; t1)}' '{
    "docs/hand.md": e("sha256:aa"; {"src/": o2, "lib/": l1, "new/": o1}; t2),
    "docs/edited.md": e("sha256:bb"; {"src/": o2}; t2),
    "docs/attested.md": ae("ra"; t2),
    "docs/still.md": e("sha256:aa"; {"src/": o2}; t2),
    "docs/unstamped.md": e("sha256:aa"; {"src/": o2}; t1),
    "docs/rec.md": (e("sha256:aa"; {"src/": o2}; t2) | .doc_type = "plan"),
    "docs/archive/a.md": e("sha256:aa"; {"src/": o2}; t2),
    "docs/dep.md": (e("sha256:aa"; {"src/": o2}; t2) | .status = "deprecated"),
    "docs/kept.md": (ae("rk"; t1) | .code_oids["lib/"] = l1 | .last_verified = t2)}'
  local out o1=1111111111111111111111111111111111111111 o2=2222222222222222222222222222222222222222 \
    l1=3333333333333333333333333333333333333333
  out=$("$DOC_TOOLS" attested --range main...topic 2>&1)
  assert_json_field "$out" '.unexplained | map(.doc) | join(",")' "docs/hand.md,docs/kept.md" \
    "hand-stamped and an old attestation that no longer explains: unexplained; edited, attested, nothing moved, not re-stamped, record, archived, deprecated: not"
  assert_json_field "$out" '.unexplained_count' "2" "unexplained_count 2"
  assert_json_field "$out" '.unexplained[0] | tojson' \
    "{\"doc\":\"docs/hand.md\",\"doc_type\":\"architecture\",\"last_verified\":\"2026-12-05T10:00:00Z\",\"refs\":[{\"ref\":\"new/\",\"from\":null,\"to\":\"$o1\"},{\"ref\":\"src/\",\"from\":\"$o1\",\"to\":\"$o2\"}]}" \
    "each item: doc, doc_type, last_verified, the moved refs sorted (an added id no dropped ref had, a changed id; the dropped old/ never)"
  assert_json_field "$out" '.unexplained[1].refs | tojson' "[{\"ref\":\"lib/\",\"from\":null,\"to\":\"$l1\"}]" \
    "kept: only the ref that changed"
  assert_json_field "$out" '.attested | map(.doc) | join(",")' "docs/attested.md" "the attested stamp is listed as attested"
  teardown
}

# A ref renamed (move-entry: key changed, id kept) or dropped (set-code-refs)
# moves no content, so a plain re-verify of the citing doc needs no reason and
# is never an unexplained stamp. A renamed ref whose content also changed is.
test_attested_range_rename_and_drop_not_unexplained() {
  echo "test: attested --range: a plain re-verify after move-entry or set-code-refs dropping a ref is not unexplained; a real move is"
  setup
  mkdir -p lib
  echo "# B" > docs/b.md
  echo "# C" > docs/c.md
  echo "x" > lib/x.js
  git add -A && git commit -m "add docs" --quiet
  printf 'docs/architecture.md:src/:architecture\ndocs/b.md:docs/architecture.md,src/:architecture\ndocs/c.md:src/,lib/:architecture\n' \
    | "$DOC_TOOLS" build-index >/dev/null 2>&1
  # An older last_verified at the base, so the re-verify below changes it.
  jq '.docs |= map_values(.last_verified = "2026-12-01T10:00:00Z")' docs/.doc-index.json \
    > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
  git add -A && git commit -m "base index" --quiet
  git checkout -q -b topic

  # One: rename a cited doc, repoint, re-verify the citing doc plainly.
  git mv docs/architecture.md docs/arch2.md
  "$DOC_TOOLS" move-entry docs/architecture.md docs/arch2.md >/dev/null 2>&1
  local rc=0
  "$DOC_TOOLS" update-index docs/b.md >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "fixture: the plain re-verify after a rename needs no reason"
  # Two: drop a ref, re-verify plainly.
  "$DOC_TOOLS" set-code-refs docs/c.md --refs src/ >/dev/null 2>&1
  rc=0
  "$DOC_TOOLS" update-index docs/c.md >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "fixture: the plain re-verify after a drop needs no reason"
  git add -A && git commit -m "rename, drop, re-verify" --quiet

  local base_json head_json out
  base_json=$(git show main:docs/.doc-index.json)
  head_json=$(cat docs/.doc-index.json)
  assert_eq "false" "$(jq -n --argjson b "$base_json" --argjson h "$head_json" \
    '[$b.docs["docs/b.md"], $h.docs["docs/b.md"], $b.docs["docs/c.md"], $h.docs["docs/c.md"]]
     | (.[0].last_verified == .[1].last_verified) or (.[0].code_oids == .[1].code_oids)
       or (.[2].last_verified == .[3].last_verified) or (.[2].code_oids == .[3].code_oids)')" \
    "fixture: both citing docs' last_verified and code_oids changed, their content_hash did not"
  out=$("$DOC_TOOLS" attested --range main...topic 2>&1)
  assert_json_field "$out" '.unexplained_count' "0" "renamed and dropped refs: no unexplained stamp"
  assert_json_field "$out" '.count' "0" "…and nothing attested"
  teardown

  # Three (positive control): a renamed ref whose content also changed,
  # re-stamped with no reason, is still listed, with that ref alone.
  setup
  _avb_range '{"docs/h.md": e("sha256:aa"; {"old/": o1, "src/": l1}; t1)}' \
    '{"docs/h.md": e("sha256:aa"; {"new/": o2, "src/": l1}; t2)}'
  local o2=2222222222222222222222222222222222222222
  out=$("$DOC_TOOLS" attested --range main...topic 2>&1)
  assert_json_field "$out" '.unexplained | map(.doc) | join(",")' "docs/h.md" "a real move with no reason: listed"
  assert_json_field "$out" '.unexplained[0].refs | tojson' "[{\"ref\":\"new/\",\"from\":null,\"to\":\"$o2\"}]" \
    "…with the moved ref only (not the dropped old/, not the unchanged src/)"
  teardown
}

test_attested_range_errors() {
  echo "test: attested --range: a bad range or a head without the index exits 1 with one line; misuse is a usage error"
  setup
  _avb_index '{"docs/a.md": ae("ra"; t1)}'
  git add -A && git commit -m "index" --quiet
  local out rc lines
  rc=0
  out=$("$DOC_TOOLS" attested --range no-such-ref...HEAD 2>&1) || rc=$?
  assert_eq "1" "$rc" "unresolvable base: exit 1"
  lines=$(printf '%s\n' "$out" | wc -l | tr -d ' ')
  assert_eq "1" "$lines" "unresolvable base: one line"
  assert_contains "$out" "no-such-ref" "…naming the revision"

  rc=0
  out=$("$DOC_TOOLS" attested --range HEAD...HEAD~1 2>&1) || rc=$?
  assert_eq "1" "$rc" "head without the index: exit 1"
  lines=$(printf '%s\n' "$out" | wc -l | tr -d ' ')
  assert_eq "1" "$lines" "head without the index: one line"

  rc=0
  out=$("$DOC_TOOLS" attested --range HEAD~1...HEAD 2>&1) || rc=$?
  assert_eq "0" "$rc" "base without the index: exit 0"
  assert_json_field "$out" '.attested | map(.doc) | join(",")' "docs/a.md" "base without the index: every head attestation is new"

  printf '{"docs": []}\n' > docs/.doc-index.json
  git add -A && git commit -m "bad index" --quiet
  rc=0
  out=$("$DOC_TOOLS" attested --range HEAD~1...HEAD 2>&1) || rc=$?
  assert_eq "1" "$rc" "head index of the wrong shape: exit 1"
  lines=$(printf '%s\n' "$out" | wc -l | tr -d ' ')
  assert_eq "1" "$lines" "head index of the wrong shape: one line"

  local bad
  for bad in "HEAD..HEAD" "...HEAD" "HEAD..." "HEAD"; do
    rc=0
    "$DOC_TOOLS" attested --range "$bad" >/dev/null 2>&1 || rc=$?
    assert_eq "2" "$rc" "--range '$bad' (not <a>...<b>): usage error"
  done
  rc=0
  "$DOC_TOOLS" attested --range HEAD...HEAD --tree HEAD >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "--range with --tree: usage error"
  teardown
}

test_attested_older_writer_paths() {
  echo "test: an older writer's stamps over an entry carrying attested leave it inert; build-index --force drops it"
  local has='.docs["docs/architecture.md"] | has("attested")' h

  # Re-stamp after a real edit: the hash moves (rule 2).
  _att_fixture
  echo "# Architecture, edited" > docs/architecture.md
  h="sha256:$(_i4_sha docs/architecture.md)"
  _att_write '.content_hash = $h | .last_verified = "2026-12-08T11:00:00Z"' --arg h "$h"
  assert_json_field "$(cat docs/.doc-index.json)" "$has" "true" "edit: the older writer kept the field"
  _att_assert_inert "edit re-stamp"
  teardown

  # Re-stamp over newly moved code: the attested ref's id moves (rule 3).
  _att_fixture
  echo "console.log('moved again')" > src/index.js
  git add -A && git commit -m "move again" --quiet
  _ATT_SRC=$(git rev-parse HEAD:src/)
  _att_write '.code_oids["src/"] = $s | .last_verified = "2026-12-08T11:00:00Z"'
  _att_assert_inert "moved-code re-stamp"
  teardown

  # Re-stamp after another ref moved: rules 2 and 3 hold, rule 4 does not.
  _att_fixture
  echo "module.exports = 2" > lib/a.js
  git add -A && git commit -m "move lib" --quiet
  _ATT_LIB=$(git rev-parse HEAD:lib/)
  _att_write '.code_oids["lib/"] = $l | .last_verified = "2026-12-08T11:00:00Z"'
  _att_assert_inert "other-ref re-stamp"
  teardown

  # Re-stamp with nothing moved: last_verified passes at (rule 4).
  _att_fixture
  _att_write '.last_verified = "2026-12-08T11:00:00Z"'
  _att_assert_inert "nothing-moved re-stamp"
  teardown

  # build-index --force re-records the entry without it.
  _att_fixture
  echo "docs/architecture.md:src/,lib/:architecture" | "$DOC_TOOLS" build-index --force >/dev/null 2>&1
  assert_json_field "$(cat docs/.doc-index.json)" "$has" "false" "build-index --force drops the field"
  teardown
}

# --- coverage (uncovered code, unindexed docs) --------------------------------

# _cov_index <docs json>: write docs/.doc-index.json with those entries (only
# code_refs, status, doc_type matter to coverage).
_cov_index() {
  jq -n "{version: 3, docs: ($1)}" > docs/.doc-index.json
}

# _cov_lines <text>: its line count.
_cov_lines() { printf '%s\n' "$1" | wc -l | tr -d ' '; }

test_coverage_range_basics() {
  echo "test: coverage --range lists the added and modified code no living doc covers; a deletion is not counted, a rename counts its new path"
  setup
  mkdir -p src/m1
  printf 'k\n' > src/m1/keep.js
  printf 'o\n' > src/old.js
  printf '# A\n' > docs/a.md
  _cov_index '{"docs/a.md": {code_refs: ["src/m1"], doc_type: "architecture"}}'
  git add -A && git commit -m "base" --quiet
  git checkout -q -b topic
  mkdir -p src/m10 lib
  printf 'x\n' > src/m1/x.js
  printf 'y\n' > src/m10/y.js
  printf 'z\n' > lib/z.js
  git rm -q src/old.js
  git mv src/m1/keep.js lib/keep.js
  git add -A && git commit -m "topic" --quiet
  local out rc=0
  out=$("$DOC_TOOLS" coverage --range main...topic 2>&1) || rc=$?
  assert_eq "0" "$rc" "exit 0"
  assert_json_field "$out" '.range' "main...topic" "range echoed as given"
  assert_json_field "$out" '.tree' "$(git rev-parse 'topic^{tree}')" "tree: the head's tree"
  assert_json_field "$out" '.uncovered | tojson' '["lib/keep.js","lib/z.js","src/m10/y.js"]' \
    "uncovered: the renamed file's new path, lib/z.js, src/m10 (not under src/m1)"
  assert_json_field "$out" '.uncovered_count' "3" "uncovered_count 3"
  assert_json_field "$out" '.changed' "4" "changed 4: the deletion and the rename's old path not counted"
  assert_json_field "$out" '.unindexed | tojson' '[]' "no doc added"
  assert_json_field "$out" '.unindexed_count' "0" "unindexed_count 0"
  assert_json_field "$out" '.excluded' "0" "nothing excluded"
  assert_json_field "$out" 'keys | join(",")' \
    "changed,excluded,range,tree,uncovered,uncovered_count,unindexed,unindexed_count" "exactly the documented keys"
  teardown
}

test_coverage_living_only() {
  echo "test: coverage counts only living entries' refs; a ref with a trailing slash or . covers"
  setup
  mkdir -p src/m1
  printf 'a\n' > src/m1/a.js
  printf '# A\n' > docs/a.md
  git add -A && git commit -m "code" --quiet
  local out spec what
  for spec in \
    'deprecated|{"docs/a.md": {code_refs: ["src/m1"], status: "deprecated"}}' \
    'plan|{"docs/a.md": {code_refs: ["src/m1"], doc_type: "plan"}}' \
    'archived|{"docs/archive/a.md": {code_refs: ["src/m1"], doc_type: "architecture"}}'; do
    what=${spec%%|*}
    _cov_index "${spec#*|}"
    git add -A && git commit -m "$what" --quiet
    out=$("$DOC_TOOLS" coverage 2>&1)
    assert_json_field "$out" '.uncovered | index("src/m1/a.js") != null' "true" \
      "the only covering entry $what: src/m1/a.js uncovered"
  done
  _cov_index '{"docs/a.md": {code_refs: ["src/m1/"], doc_type: "architecture"}}'
  git add -A && git commit -m "slash" --quiet
  out=$("$DOC_TOOLS" coverage 2>&1)
  assert_json_field "$out" '.uncovered | tojson' '["src/index.js"]' "a trailing / on a ref is ignored: src/m1/a.js covered"
  _cov_index '{"docs/a.md": {code_refs: ["."], doc_type: "architecture"}}'
  git add -A && git commit -m "root" --quiet
  out=$("$DOC_TOOLS" coverage 2>&1)
  assert_json_field "$out" '.uncovered | tojson' '[]' "ref . on a living entry: nothing uncovered"
  assert_json_field "$out" '.uncovered_count' "0" "uncovered_count 0"
  teardown
}

test_coverage_docs_and_excludes() {
  echo "test: coverage: unindexed docs, docs/ and the config's exclude kept out of code; an indexed doc is in neither list"
  setup
  mkdir -p docs/coverage
  printf '# A\n' > docs/a.md
  printf '# R\n' > README.md
  printf '{"exclude": ["vendor", "docs/superpowers"]}\n' > docs/coverage/config.json
  _cov_index '{"docs/a.md": {code_refs: ["src"], doc_type: "architecture"},
               "README.md": {code_refs: ["src"], doc_type: "guide"}}'
  git add -A && git commit -m "base" --quiet
  git checkout -q -b topic
  mkdir -p docs/archive docs/img vendor vendor2 docs/superpowers
  printf '# N\n' > docs/new.md
  printf '# O\n' > docs/archive/old.md
  printf 'png\n' > docs/img/x.png
  printf 'v\n' > vendor/a.js
  printf '# S\n' > docs/superpowers/s.md
  printf 'w\n' > vendor2/b.js
  git add -A && git commit -m "topic" --quiet
  local out rc=0
  out=$("$DOC_TOOLS" coverage --range main...topic 2>&1) || rc=$?
  assert_eq "0" "$rc" "exit 0"
  assert_json_field "$out" '.unindexed | tojson' '["docs/new.md"]' \
    "unindexed: docs/new.md (archive and config-excluded docs not listed)"
  assert_json_field "$out" '.unindexed_count' "1" "unindexed_count 1"
  assert_json_field "$out" '.uncovered | tojson' '["vendor2/b.js"]' "uncovered: vendor2 (vendor excluded by segment)"
  assert_json_field "$out" '.changed' "1" "changed 1"
  assert_json_field "$out" '.excluded' "5" "excluded 5: the docs, the PNG, vendor/a.js"

  printf '# A edited\n' > docs/a.md
  printf '# R edited\n' > README.md
  git add -A && git commit -m "edit indexed docs" --quiet
  out=$("$DOC_TOOLS" coverage --range main...topic 2>&1)
  assert_json_field "$out" '.unindexed | tojson' '["docs/new.md"]' "an indexed doc changed: not unindexed"
  assert_json_field "$out" '.uncovered | tojson' '["vendor2/b.js"]' "an indexed doc (README.md, outside docs/) changed: not code"
  assert_json_field "$out" '.excluded' "7" "excluded 7: both indexed docs counted"
  teardown
}

test_coverage_whole_tree() {
  echo "test: coverage without --range judges every tracked path of HEAD (or --tree) against that tree's index"
  setup
  mkdir -p src/m1 lib
  printf 'a\n' > src/m1/a.js
  printf 'b\n' > lib/b.js
  printf '# A\n' > docs/a.md
  _cov_index '{"docs/a.md": {code_refs: ["src/m1"], doc_type: "architecture"}}'
  git add -A && git commit -m "base" --quiet
  local out rc=0
  out=$("$DOC_TOOLS" coverage 2>&1) || rc=$?
  assert_eq "0" "$rc" "exit 0"
  assert_json_field "$out" '.range' "null" "range null"
  assert_json_field "$out" '.tree' "$(git rev-parse 'HEAD^{tree}')" "tree: HEAD's"
  assert_json_field "$out" '.uncovered | tojson' '["lib/b.js","src/index.js"]' "every tracked code path not covered"
  assert_json_field "$out" '.changed' "3" "changed 3: every tracked code path"
  assert_json_field "$out" '.unindexed | tojson' '["docs/architecture.md"]' "the tree's unindexed docs"
  assert_json_field "$out" '.excluded' "3" "excluded 3: the index and the two docs"

  # Working-copy edits are never read: the tree's index is judged.
  _cov_index '{"docs/a.md": {code_refs: ["."], doc_type: "architecture"}}'
  printf 'c\n' > lib/c.js
  out=$("$DOC_TOOLS" coverage --tree HEAD 2>&1)
  assert_json_field "$out" '.uncovered | tojson' '["lib/b.js","src/index.js"]' "--tree HEAD: the working copy's index ignored"
  out=$("$DOC_TOOLS" coverage 2>&1)
  assert_json_field "$out" '.uncovered | tojson' '["lib/b.js","src/index.js"]' "no option: the working copy's index ignored"
  git add -A && git commit -m "root" --quiet
  out=$("$DOC_TOOLS" coverage --tree HEAD~1 2>&1)
  assert_json_field "$out" '.uncovered | tojson' '["lib/b.js","src/index.js"]' "--tree HEAD~1: the older tree"
  assert_json_field "$out" '.tree' "$(git rev-parse 'HEAD~1^{tree}')" "--tree: that tree's id"
  out=$("$DOC_TOOLS" coverage 2>&1)
  assert_json_field "$out" '.uncovered_count' "0" "the committed ref . covers everything"
  teardown
}

test_coverage_odd_paths() {
  echo "test: coverage lists paths holding a tab, a quote, a newline or a leading dash verbatim"
  setup
  printf '# A\n' > docs/a.md
  _cov_index '{"docs/a.md": {code_refs: ["src/m1"], doc_type: "architecture"}}'
  git add -A && git commit -m "base" --quiet
  git checkout -q -b topic
  printf 't\n' > "src/a	b.js"
  printf 'q\n' > 'src/q"x.js'
  printf 'n\n' > "src/n
l.js"
  printf 'd\n' > ./-lead.js
  git add -A && git commit -m "odd" --quiet
  local out rc=0
  out=$("$DOC_TOOLS" coverage --range main...topic 2>&1) || rc=$?
  assert_eq "0" "$rc" "exit 0"
  assert_json_field "$out" '.uncovered | tojson' '["-lead.js","src/a\tb.js","src/n\nl.js","src/q\"x.js"]' \
    "all four listed verbatim, never quoted"
  out=$("$DOC_TOOLS" coverage 2>&1)
  assert_json_field "$out" '.uncovered | tojson' '["-lead.js","src/a\tb.js","src/index.js","src/n\nl.js","src/q\"x.js"]' \
    "whole tree: the same paths verbatim"
  teardown
}

test_coverage_errors() {
  echo "test: coverage: misuse exits 2; a bad range, a head or tree without the index, a malformed config exit 1 with one line"
  setup
  printf '# A\n' > docs/a.md
  _cov_index '{"docs/a.md": {code_refs: ["src"], doc_type: "architecture"}}'
  git add -A && git commit -m "index" --quiet
  local out rc bad
  for bad in "HEAD..HEAD" "...HEAD" "HEAD..." "HEAD"; do
    rc=0
    "$DOC_TOOLS" coverage --range "$bad" >/dev/null 2>&1 || rc=$?
    assert_eq "2" "$rc" "--range '$bad' (not <a>...<b>): usage error"
  done
  rc=0
  "$DOC_TOOLS" coverage --range HEAD~1...HEAD --tree HEAD >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "--range with --tree: usage error"
  rc=0
  "$DOC_TOOLS" coverage src >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "a positional argument: usage error"
  rc=0
  "$DOC_TOOLS" coverage --tree -x >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "--tree starting with -: usage error"

  rc=0
  out=$("$DOC_TOOLS" coverage --range no-such-ref...HEAD 2>&1) || rc=$?
  assert_eq "1" "$rc" "unknown base: exit 1"
  assert_eq "1" "$(_cov_lines "$out")" "unknown base: one line"
  assert_contains "$out" "no-such-ref" "…naming the revision"

  rc=0
  out=$("$DOC_TOOLS" coverage --range HEAD...HEAD~1 2>&1) || rc=$?
  assert_eq "1" "$rc" "head without the index: exit 1"
  assert_eq "ERROR: coverage: --range: 'HEAD~1' holds no docs/.doc-index.json." "$out" "head without the index: the one line"

  rc=0
  out=$("$DOC_TOOLS" coverage --tree HEAD~1 2>&1) || rc=$?
  assert_eq "1" "$rc" "--tree without the index: exit 1"
  assert_eq "1" "$(_cov_lines "$out")" "--tree without the index: one line"

  rc=0
  out=$("$DOC_TOOLS" coverage --range HEAD~1...HEAD 2>&1) || rc=$?
  assert_eq "0" "$rc" "base without the index: exit 0"
  assert_json_field "$out" '.unindexed | tojson' '[]' "base without the index: the head's index is read"

  mkdir -p docs/coverage
  printf '{"exclude": "vendor"}\n' > docs/coverage/config.json
  git add -A && git commit -m "bad config" --quiet
  rc=0
  out=$("$DOC_TOOLS" coverage 2>&1) || rc=$?
  assert_eq "1" "$rc" "malformed config: exit 1"
  assert_eq "1" "$(_cov_lines "$out")" "malformed config: one line"
  assert_contains "$out" "ERROR: coverage: docs/coverage/config.json: " "…naming the config"
  rc=0
  out=$("$DOC_TOOLS" coverage --range HEAD~1...HEAD 2>&1) || rc=$?
  assert_eq "1" "$rc" "malformed config at the range's head: exit 1"
  printf 'not json\n' > docs/coverage/config.json
  git add -A && git commit -m "not json" --quiet
  rc=0
  out=$("$DOC_TOOLS" coverage 2>&1) || rc=$?
  assert_eq "1" "$rc" "config not JSON: exit 1"
  assert_eq "1" "$(_cov_lines "$out")" "config not JSON: one line"

  printf '{"docs": []}\n' > docs/.doc-index.json
  printf '{"exclude": []}\n' > docs/coverage/config.json
  git add -A && git commit -m "bad index" --quiet
  rc=0
  out=$("$DOC_TOOLS" coverage 2>&1) || rc=$?
  assert_eq "1" "$rc" "index of the wrong shape: exit 1"
  assert_eq "1" "$(_cov_lines "$out")" "index of the wrong shape: one line"
  teardown
}

# --- update-index: an unedited doc whose code moved needs a reason ----------
# The fixture: docs/architecture.md on src/, indexed, then src/ moved and
# committed with the doc untouched ("moved, unedited"). _UA_OLD / _UA_NEW hold
# src/'s id before and after. Leaves the cwd in the fixture (teardown).
_ua_fixture() {
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index >/dev/null
  _UA_OLD=$(git rev-parse HEAD:src/)
  echo "console.log('moved')" > src/index.js
  git add -A && git commit -m "move code" --quiet
  _UA_NEW=$(git rev-parse HEAD:src/)
}

# _ua_run <args…>: update-index <args…>; its exit code in _UA_RC, stdout and
# stderr together in _UA_OUT.
_ua_run() {
  _UA_RC=0
  _UA_OUT=$("$DOC_TOOLS" update-index "$@" 2>&1) || _UA_RC=$?
}

# _ua_entry [doc]: the doc's entry (default docs/architecture.md) as JSON.
_ua_entry() {
  jq -c --arg k "${1:-docs/architecture.md}" '.docs[$k]' docs/.doc-index.json
}

# _ua_backdate [doc]: move the entry's last_verified (and its attested.at)
# back a day, so a re-stamp this second is a real write.
_ua_backdate() {
  local tmp="docs/.doc-index.json.tmp"
  jq --arg k "${1:-docs/architecture.md}" '.docs[$k] |= (.last_verified = "2026-01-01T00:00:00Z"
      | if .attested then .attested.at = "2026-01-01T00:00:00Z" else . end)' docs/.doc-index.json > "$tmp"
  mv "$tmp" docs/.doc-index.json
}

test_update_index_moved_unedited_needs_reason() {
  echo "test: update-index skips an unedited doc whose code moved, naming the refs and --unchanged-because (exit 1)"
  _ua_fixture
  local before
  before=$(_ua_entry)
  _ua_run docs/architecture.md
  assert_eq "1" "$_UA_RC" "exits 1"
  assert_contains "$_UA_OUT" "docs/architecture.md" "names the doc"
  assert_contains "$_UA_OUT" "src/" "names the moved ref"
  assert_contains "$_UA_OUT" "--unchanged-because" "names --unchanged-because"
  assert_contains "$_UA_OUT" "edit the doc" "names the other way on: edit the doc"
  assert_eq "$before" "$(_ua_entry)" "the entry is unchanged (last_verified, code_oids)"
  assert_json_field "$(_ua_entry)" '.code_oids["src/"]' "$_UA_OLD" "code_oids still the old id"
  assert_json_field "$("$DOC_TOOLS" check-freshness)" '.docs["docs/architecture.md"].status' "stale" "still stale"
  teardown
}

test_update_index_attests_with_reason() {
  echo "test: update-index --unchanged-because writes attested (normalized reason, at, content_hash, moved refs)"
  _ua_fixture
  _ua_run docs/architecture.md --unchanged-because $'  still\ntrue  '
  assert_eq "0" "$_UA_RC" "exits 0 ($_UA_OUT)"
  local e
  e=$(_ua_entry)
  assert_json_field "$e" '.attested.reason' "still true" "reason trimmed, newline a space"
  assert_json_field "$e" '.attested.at == .last_verified' "true" "at is the stamp's last_verified"
  assert_json_field "$e" '.last_verified != null' "true" "last_verified stamped"
  assert_json_field "$e" '.attested.content_hash == .content_hash' "true" "content_hash the entry's"
  assert_json_field "$e" '.attested.refs["src/"].from' "$_UA_OLD" "refs[src/].from the old id"
  assert_json_field "$e" '.attested.refs["src/"].to' "$_UA_NEW" "refs[src/].to the new id"
  assert_json_field "$e" '.attested.refs | keys | tojson' '["src/"]' "only the moved ref"
  assert_json_field "$e" '.attested | keys | tojson' '["at","content_hash","reason","refs"]' "the object's fields"
  assert_json_field "$e" '.code_oids["src/"]' "$_UA_NEW" "code_oids re-baselined"
  assert_contains "$_UA_OUT" "Attested 1 entry" "reports the Attested group"
  assert_contains "$_UA_OUT" "still true" "the report gives the reason"
  assert_not_contains "$_UA_OUT" "Refreshed 1" "an attested doc is not also listed as Refreshed"
  local out
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" '.docs["docs/architecture.md"].status' "current" "check-freshness: current"
  assert_json_field "$out" '.docs["docs/architecture.md"].attested.reason' "still true" "check-freshness shows it"
  assert_json_field "$out" '.summary.attested' "1" "summary.attested 1"
  # A reason given in --opt=value form is the same option.
  echo "console.log('moved again')" > src/index.js
  git add -A && git commit -m "move again" --quiet
  _ua_run --unchanged-because="second" docs/architecture.md
  assert_eq "0" "$_UA_RC" "--unchanged-because=<reason>: exits 0"
  assert_json_field "$(_ua_entry)" '.attested.reason' "second" "a new attested replaces the earlier one"
  assert_json_field "$(_ua_entry)" '.attested.refs["src/"].from' "$_UA_NEW" "its from is the previous baseline"
  teardown
}

test_update_index_edit_drops_attested() {
  echo "test: update-index after an edit re-baselines with no reason and drops attested"
  _ua_fixture
  _ua_run docs/architecture.md --unchanged-because "still true"
  echo "console.log('moved again')" > src/index.js
  git add -A && git commit -m "move again" --quiet
  echo "# Architecture, rewritten" > docs/architecture.md
  _ua_run docs/architecture.md
  assert_eq "0" "$_UA_RC" "exits 0 ($_UA_OUT)"
  assert_json_field "$(_ua_entry)" 'has("attested")' "false" "attested dropped"
  assert_contains "$_UA_OUT" "Refreshed 1 entry" "reported Refreshed"
  assert_json_field "$("$DOC_TOOLS" check-freshness)" '.docs["docs/architecture.md"].status' "current" "current"
  teardown
}

test_update_index_reverify_keeps_and_refreshes_at() {
  echo "test: update-index with nothing moved keeps an attested in force and moves its at to the new last_verified"
  _ua_fixture
  _ua_run docs/architecture.md --unchanged-because "still true"
  _ua_backdate
  _ua_run docs/architecture.md
  assert_eq "0" "$_UA_RC" "exits 0 ($_UA_OUT)"
  local e
  e=$(_ua_entry)
  assert_json_field "$e" '.attested.reason' "still true" "kept"
  assert_json_field "$e" '.last_verified != "2026-01-01T00:00:00Z"' "true" "last_verified stamped"
  assert_json_field "$e" '.attested.at == .last_verified' "true" "at refreshed to the new last_verified"
  assert_json_field "$e" '.attested.refs["src/"].from' "$_UA_OLD" "refs kept"
  assert_contains "$_UA_OUT" "Re-verified 1 entry" "reported Re-verified (at follows last_verified)"
  assert_json_field "$("$DOC_TOOLS" check-freshness)" '.summary.attested' "1" "still shown"
  teardown
}

test_update_index_same_second_rerun_is_unchanged() {
  echo "test: update-index re-run with a reason in the same second writes nothing and reports Unchanged, not Attested"
  _ua_fixture
  # A `date` that answers iso_now with one fixed second, so both runs share it
  # (any other call goes to the real date).
  local shim real
  shim=$(harness_mktemp_d date-shim)
  real=$(command -v date)
  printf '#!/bin/sh\nif [ "$1" = "-u" ] && [ "$2" = "+%%Y-%%m-%%dT%%H:%%M:%%SZ" ]; then echo 2026-06-01T12:00:00Z; exit 0; fi\nexec "%s" "$@"\n' \
    "$real" > "$shim/date"
  chmod +x "$shim/date"
  _UA_RC=0
  _UA_OUT=$(PATH="$shim:$PATH" "$DOC_TOOLS" update-index docs/architecture.md --unchanged-because "r" 2>&1) || _UA_RC=$?
  assert_eq "0" "$_UA_RC" "first run: exits 0 ($_UA_OUT)"
  assert_contains "$_UA_OUT" "Attested 1 entry" "first run: Attested"
  assert_json_field "$(_ua_entry)" '.attested.at' "2026-06-01T12:00:00Z" "precondition: the shim's second is stamped"
  local before
  before=$(cksum < docs/.doc-index.json)
  _UA_RC=0
  _UA_OUT=$(PATH="$shim:$PATH" "$DOC_TOOLS" update-index docs/architecture.md --unchanged-because "r" 2>&1) || _UA_RC=$?
  assert_eq "0" "$_UA_RC" "re-run: exits 0 ($_UA_OUT)"
  assert_eq "$before" "$(cksum < docs/.doc-index.json)" "re-run: the index is byte-identical"
  assert_not_contains "$_UA_OUT" "Attested" "re-run: not reported as Attested"
  assert_contains "$_UA_OUT" "Unchanged 1 entry" "re-run: reported as Unchanged"
  teardown
}

test_update_index_drops_inert() {
  echo "test: update-index with nothing moved drops an inert attested"
  _ua_fixture
  _ua_run docs/architecture.md --unchanged-because "still true"
  # Inert by rule 4: a later stamp that did not write it.
  local tmp="docs/.doc-index.json.tmp"
  jq '.docs["docs/architecture.md"].attested.at = "2026-01-01T00:00:00Z"' docs/.doc-index.json > "$tmp"
  mv "$tmp" docs/.doc-index.json
  _ua_run docs/architecture.md
  assert_eq "0" "$_UA_RC" "exits 0 ($_UA_OUT)"
  assert_json_field "$(_ua_entry)" 'has("attested")' "false" "the inert object is dropped"
  teardown
}

test_update_index_reason_ignored_when_not_needed() {
  echo "test: update-index ignores a reason for a doc that needs none (edited, or nothing moved)"
  _ua_fixture
  echo "# Architecture, rewritten" > docs/architecture.md
  _ua_run docs/architecture.md --unchanged-because "not needed"
  assert_eq "0" "$_UA_RC" "edited: exits 0 ($_UA_OUT)"
  assert_json_field "$(_ua_entry)" 'has("attested")' "false" "edited: no attested"
  assert_not_contains "$_UA_OUT" "Attested" "edited: no Attested group"
  _ua_backdate
  _ua_run docs/architecture.md --unchanged-because "not needed"
  assert_eq "0" "$_UA_RC" "nothing moved: exits 0 ($_UA_OUT)"
  assert_json_field "$(_ua_entry)" 'has("attested")' "false" "nothing moved: no attested"
  teardown
}

test_update_index_record_and_deprecated_need_no_reason() {
  echo "test: update-index re-baselines a record or deprecated doc whose code moved with no reason, dropping attested"
  local tmp="docs/.doc-index.json.tmp" t
  for t in plan issue audit design-spec; do
    _ua_fixture
    "$DOC_TOOLS" set-doc-type docs/architecture.md "$t" >/dev/null 2>&1
    jq '.docs["docs/architecture.md"].attested = {reason: "r", at: "2026-12-08T10:00:00Z", content_hash: "x", refs: {}}' \
      docs/.doc-index.json > "$tmp"
    mv "$tmp" docs/.doc-index.json
    _ua_run docs/architecture.md
    assert_eq "0" "$_UA_RC" "$t: exits 0 ($_UA_OUT)"
    assert_json_field "$(_ua_entry)" '.code_oids["src/"]' "$_UA_NEW" "$t: re-baselined"
    assert_json_field "$(_ua_entry)" 'has("attested")' "false" "$t: attested dropped"
    teardown
  done

  # A key under docs/archive/ is a record whatever its type.
  setup
  mkdir -p docs/archive
  echo "# Old" > docs/archive/old.md
  git add -A && git commit -m "archive" --quiet
  echo "docs/archive/old.md:src/:architecture" | "$DOC_TOOLS" build-index >/dev/null
  echo "console.log('moved')" > src/index.js
  git add -A && git commit -m "move code" --quiet
  _ua_run docs/archive/old.md --unchanged-because "ignored"
  assert_eq "0" "$_UA_RC" "archive: exits 0 ($_UA_OUT)"
  assert_json_field "$(_ua_entry docs/archive/old.md)" 'has("attested")' "false" "archive: no attested"
  teardown

  _ua_fixture
  "$DOC_TOOLS" deprecate-entry docs/architecture.md >/dev/null 2>&1
  _ua_run docs/architecture.md
  assert_eq "0" "$_UA_RC" "deprecated: exits 0 ($_UA_OUT)"
  assert_json_field "$(_ua_entry)" '.code_oids["src/"]' "$_UA_NEW" "deprecated: re-baselined"
  assert_json_field "$(_ua_entry)" '.status' "deprecated" "deprecated: stays deprecated"
  teardown
}

test_update_index_mixed_batch() {
  echo "test: update-index applies the docs that need no reason and skips the one that does (exit 1)"
  setup
  echo "# Other" > docs/other.md
  git add -A && git commit -m "other" --quiet
  printf '%s\n' "docs/architecture.md:src/:architecture" "docs/other.md:src/:architecture" \
    | "$DOC_TOOLS" build-index >/dev/null
  echo "console.log('moved')" > src/index.js
  git add -A && git commit -m "move code" --quiet
  echo "# Architecture, rewritten" > docs/architecture.md
  _ua_run docs/architecture.md docs/other.md
  assert_eq "1" "$_UA_RC" "exits 1"
  assert_json_field "$(_ua_entry)" '.last_verified != null' "true" "the edited doc is re-baselined"
  assert_json_field "$(_ua_entry docs/other.md)" '.last_verified' "null" "the unedited doc is not"
  assert_contains "$_UA_OUT" "docs/other.md" "the skipped doc is named"
  assert_contains "$_UA_OUT" "Refreshed 1 entry" "the edited doc is reported"
  teardown
}

# _ua_many <n>: setup with docs/d1.md … docs/d<n>.md on src/, src/ moved.
_ua_many() {
  local n="$1" i=1
  setup
  while [ "$i" -le "$n" ]; do
    echo "# Doc $i" > "docs/d$i.md"
    echo "docs/d$i.md:src/:architecture"
    i=$((i + 1))
  done > "$TEST_DIR/.git/map.txt"
  git add -A && git commit -m "docs" --quiet
  "$DOC_TOOLS" build-index < "$TEST_DIR/.git/map.txt" >/dev/null
  echo "console.log('moved')" > src/index.js
  git add -A && git commit -m "move code" --quiet
}

test_update_index_batch_limit() {
  echo "test: update-index attests at most 5 docs a run without --bulk-attest"
  _ua_many 5
  _ua_run docs/d1.md docs/d2.md docs/d3.md docs/d4.md docs/d5.md --unchanged-because "r"
  assert_eq "0" "$_UA_RC" "5: exits 0 ($_UA_OUT)"
  assert_eq "5" "$(jq '[.docs[] | select(.attested)] | length' docs/.doc-index.json)" "5: five objects"
  teardown

  _ua_many 6
  local before
  before=$(cksum < docs/.doc-index.json)
  _ua_run docs/d1.md docs/d2.md docs/d3.md docs/d4.md docs/d5.md docs/d6.md --unchanged-because "r"
  assert_eq "1" "$_UA_RC" "6: exits 1"
  assert_eq "$before" "$(cksum < docs/.doc-index.json)" "6: the index is byte-identical"
  assert_contains "$_UA_OUT" "--bulk-attest" "6: names --bulk-attest"
  assert_contains "$_UA_OUT" "ERROR: update-index: 6 docs would get an attested stamp" "6: names the count"
  _ua_run docs/d1.md docs/d2.md docs/d3.md docs/d4.md docs/d5.md docs/d6.md --unchanged-because "r" --bulk-attest
  assert_eq "0" "$_UA_RC" "6 + --bulk-attest: exits 0 ($_UA_OUT)"
  assert_eq "6" "$(jq '[.docs[] | select(.attested.reason == "r")] | length' docs/.doc-index.json)" \
    "6 + --bulk-attest: six objects, one reason"
  teardown
}

test_update_index_reason_usage_errors() {
  echo "test: update-index: an empty, blank or over-long reason, or --bulk-attest alone, is a usage error; nothing written"
  _ua_fixture
  local before long spec
  before=$(cksum < docs/.doc-index.json)
  long=$(printf '%0501d' 0)
  for spec in "empty|" "blank|   " $'controls|\t\n ' "501 chars|$long"; do
    _ua_run docs/architecture.md --unchanged-because "${spec#*|}"
    assert_eq "2" "$_UA_RC" "${spec%%|*}: usage exit code"
    assert_contains "$_UA_OUT" "unchanged-because" "${spec%%|*}: names the option"
    assert_eq "$before" "$(cksum < docs/.doc-index.json)" "${spec%%|*}: nothing written"
  done
  _ua_run docs/architecture.md --bulk-attest
  assert_eq "2" "$_UA_RC" "--bulk-attest alone: usage exit code"
  assert_contains "$_UA_OUT" "--bulk-attest" "--bulk-attest alone: named"
  assert_eq "$before" "$(cksum < docs/.doc-index.json)" "--bulk-attest alone: nothing written"
  # 500 characters after normalization is within the limit.
  long=$(printf '%0500d' 0)
  _ua_run docs/architecture.md --unchanged-because "   $long   "
  assert_eq "0" "$_UA_RC" "500 chars after trimming: exits 0"
  assert_eq "500" "$(jq '.docs["docs/architecture.md"].attested.reason | length' docs/.doc-index.json)" \
    "500 chars kept"
  teardown

  # Runs of spaces collapse; tabs and other controls become spaces.
  _ua_fixture
  _ua_run docs/architecture.md --unchanged-because $'a  \t b\r\n\n c'
  assert_json_field "$(_ua_entry)" '.attested.reason' "a b c" "controls and runs collapsed"
  teardown
}

test_update_index_ci_gate() {
  echo "test: update-index under CI skips an attested stamp unless DOC_SUPERPOWERS_ALLOW_ATTEST=1"
  local var
  for var in GITHUB_ACTIONS CI; do
    _ua_fixture
    _UA_RC=0
    _UA_OUT=$(env "$var=true" "$DOC_TOOLS" update-index docs/architecture.md --unchanged-because "r" 2>&1) || _UA_RC=$?
    assert_eq "1" "$_UA_RC" "$var=true: exits 1"
    assert_contains "$_UA_OUT" "DOC_SUPERPOWERS_ALLOW_ATTEST" "$var=true: names the gate"
    assert_contains "$_UA_OUT" "docs/architecture.md" "$var=true: names the doc"
    assert_json_field "$(_ua_entry)" 'has("attested")' "false" "$var=true: no attested"
    assert_json_field "$(_ua_entry)" '.last_verified' "null" "$var=true: not stamped"
    _UA_RC=0
    _UA_OUT=$(env "$var=true" DOC_SUPERPOWERS_ALLOW_ATTEST=1 "$DOC_TOOLS" update-index docs/architecture.md \
      --unchanged-because "r" 2>&1) || _UA_RC=$?
    assert_eq "0" "$_UA_RC" "$var=true + ALLOW: exits 0 ($_UA_OUT)"
    assert_json_field "$(_ua_entry)" '.attested.reason' "r" "$var=true + ALLOW: attested"
    teardown
  done

  # A doc that needs no reason is unaffected by the gate.
  _ua_fixture
  echo "# Architecture, rewritten" > docs/architecture.md
  _UA_RC=0
  _UA_OUT=$(env GITHUB_ACTIONS=true CI=true "$DOC_TOOLS" update-index docs/architecture.md 2>&1) || _UA_RC=$?
  assert_eq "0" "$_UA_RC" "edited doc under the gate: exits 0 ($_UA_OUT)"
  assert_json_field "$(_ua_entry)" '.code_oids["src/"]' "$_UA_NEW" "edited doc under the gate: re-baselined"
  teardown
}

test_update_index_uncommitted_code_moves() {
  echo "test: update-index reads code moved in the working tree (not committed) as moved"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index >/dev/null
  git add -A && git commit -m "index" --quiet
  echo "console.log('uncommitted')" > src/index.js
  _ua_run docs/architecture.md
  assert_eq "1" "$_UA_RC" "exits 1"
  assert_contains "$_UA_OUT" "src/" "names the moved ref"
  _ua_run docs/architecture.md --unchanged-because "r"
  assert_eq "0" "$_UA_RC" "with a reason: exits 0"
  assert_json_field "$(_ua_entry)" '.attested.refs["src/"].to == .code_oids["src/"]' "true" "to is the working tree's id"
  teardown
}

# _racy_same_size_edit: make a same-size edit to src/index.js that git can see
# only through its racily-clean recheck. The index entry's cached mtime, the
# edited file's mtime and git's index file's mtime are all one second, set
# with touch -t (no timing). core.checkStat=minimal makes git compare only the
# whole-second mtime and the size, as it does for a file rewritten in the
# second its ctime was cached in — the race's own condition, made
# deterministic. Git re-reads such an entry only while the index it reads is
# no newer than the entry, so a private copy of git's index must keep the
# original's mtime.
_racy_same_size_edit() {
  git config core.checkStat minimal
  touch -t 202601011200.00 src/index.js
  git update-index --refresh >/dev/null
  echo "console.log('HELLO')" > src/index.js
  touch -t 202601011200.00 src/index.js "$(git rev-parse --git-path index)"
}

test_update_index_racy_same_size_edit() {
  echo "test: update-index sees a same-size edit made in the second git's index was written (racy git)"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index >/dev/null
  git add -A && git commit -m "index" --quiet
  local old
  old=$(jq -r '.docs["docs/architecture.md"].code_oids["src/"]' docs/.doc-index.json)
  _racy_same_size_edit
  _ua_run docs/architecture.md
  assert_eq "1" "$_UA_RC" "exits 1: the code moved and the doc was not edited ($_UA_OUT)"
  assert_contains "$_UA_OUT" "--unchanged-because" "asks for a reason"
  assert_json_field "$(_ua_entry)" '.code_oids["src/"]' "$old" "nothing written: code_oids still the committed id"
  # check-freshness judges HEAD, which holds none of the edit: unaffected.
  assert_json_field "$("$DOC_TOOLS" check-freshness)" '.docs["docs/architecture.md"].status' "current" \
    "check-freshness (HEAD) still reads current"
  _ua_run docs/architecture.md --unchanged-because "fixture: still true"
  assert_eq "0" "$_UA_RC" "with a reason: exits 0 ($_UA_OUT)"
  assert_json_field "$(_ua_entry)" '.code_oids["src/"] != "'"$old"'"' "true" "records the edited content's id"
  teardown
}

test_update_index_ref_with_space_and_comma() {
  echo "test: update-index keeps a ref holding a space and a comma verbatim in attested.refs and the skip report"
  setup
  echo "x" > "src/a b,c.js"
  git add -A && git commit -m "odd name" --quiet
  echo "docs/architecture.md::architecture" | "$DOC_TOOLS" build-index >/dev/null
  local old tmp="docs/.doc-index.json.tmp"
  old=$(git rev-parse "HEAD:src/a b,c.js")
  jq --arg o "$old" '.docs["docs/architecture.md"] |= (.code_refs = ["src/a b,c.js"] | .code_oids = {"src/a b,c.js": $o})' \
    docs/.doc-index.json > "$tmp"
  mv "$tmp" docs/.doc-index.json
  echo "y" > "src/a b,c.js"
  git add -A && git commit -m "move" --quiet
  _ua_run docs/architecture.md
  assert_eq "1" "$_UA_RC" "exits 1"
  assert_contains "$_UA_OUT" "src/a b,c.js" "the skip report names the ref verbatim"
  _ua_run docs/architecture.md --unchanged-because "r"
  assert_eq "0" "$_UA_RC" "with a reason: exits 0 ($_UA_OUT)"
  assert_json_field "$(_ua_entry)" '.attested.refs | keys | tojson' '["src/a b,c.js"]' "the key verbatim"
  assert_json_field "$(_ua_entry)" '.attested.refs["src/a b,c.js"].from' "$old" "from the old id"
  teardown
}

test_update_index_legacy_entry() {
  echo "test: update-index on a legacy entry (no code_oids): moved per its refs at code_commit, or every ref with from null"
  local tmp="docs/.doc-index.json.tmp" init
  # code_commit the commit the doc was written at: src/ moved since.
  _ua_fixture
  init=$(git rev-list --max-parents=0 HEAD)
  jq --arg c "$init" '.docs["docs/architecture.md"] |= (del(.code_oids) | .code_commit = $c)' docs/.doc-index.json > "$tmp"
  mv "$tmp" docs/.doc-index.json
  _ua_run docs/architecture.md
  assert_eq "1" "$_UA_RC" "with code_commit, moved: exits 1"
  _ua_run docs/architecture.md --unchanged-because "r"
  assert_eq "0" "$_UA_RC" "with code_commit, moved + reason: exits 0 ($_UA_OUT)"
  assert_json_field "$(_ua_entry)" '.attested.refs["src/"].from' "$_UA_OLD" "from: the id at code_commit"
  assert_json_field "$(_ua_entry)" '.attested.refs["src/"].to' "$_UA_NEW" "to: the new id"
  teardown

  # code_commit HEAD: nothing moved since, no reason needed.
  _ua_fixture
  jq --arg c "$(git rev-parse HEAD)" '.docs["docs/architecture.md"] |= (del(.code_oids) | .code_commit = $c)' \
    docs/.doc-index.json > "$tmp"
  mv "$tmp" docs/.doc-index.json
  _ua_run docs/architecture.md
  assert_eq "0" "$_UA_RC" "with code_commit, nothing moved: exits 0 ($_UA_OUT)"
  assert_json_field "$(_ua_entry)" 'has("attested")' "false" "nothing moved: no attested"
  teardown

  # No usable code_commit: every ref with content is moved, from null.
  local cc
  for cc in null '"not-a-commit"' '"0000000000000000000000000000000000000000"'; do
    _ua_fixture
    jq --argjson c "$cc" '.docs["docs/architecture.md"] |= (del(.code_oids) | .code_commit = $c)' \
      docs/.doc-index.json > "$tmp"
    mv "$tmp" docs/.doc-index.json
    _ua_run docs/architecture.md
    assert_eq "1" "$_UA_RC" "code_commit $cc: exits 1"
    _ua_run docs/architecture.md --unchanged-because "r"
    assert_eq "0" "$_UA_RC" "code_commit $cc + reason: exits 0 ($_UA_OUT)"
    assert_json_field "$(_ua_entry)" '.attested.refs["src/"].from' "null" "code_commit $cc: from null"
    assert_json_field "$(_ua_entry)" '.attested.refs["src/"].to' "$_UA_NEW" "code_commit $cc: to the new id"
    teardown
  done
}

test_update_index_move_entry_rehash_reads_unedited() {
  echo "test: a doc moved and edited, then move-entry'd, reads as unedited: its next update-index needs a reason (strict)"
  _ua_fixture
  git mv docs/architecture.md docs/overview.md
  echo "# Overview, rewritten" > docs/overview.md
  "$DOC_TOOLS" move-entry docs/architecture.md docs/overview.md >/dev/null 2>&1
  _ua_run docs/overview.md
  assert_eq "1" "$_UA_RC" "exits 1: move-entry re-hashed the edited text"
  assert_contains "$_UA_OUT" "--unchanged-because" "asks for a reason"
  teardown
}

test_update_index_concurrent_attest() {
  echo "test: two concurrent update-index runs on different docs, one attesting, both land"
  setup
  echo "# Other" > docs/other.md
  git add -A && git commit -m "other" --quiet
  printf '%s\n' "docs/architecture.md:src/:architecture" "docs/other.md:src/:architecture" \
    | "$DOC_TOOLS" build-index >/dev/null
  echo "console.log('moved')" > src/index.js
  git add -A && git commit -m "move code" --quiet
  echo "# Architecture, rewritten" > docs/architecture.md
  local rc1=0 rc2=0 p1 p2
  "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1 &
  p1=$!
  "$DOC_TOOLS" update-index docs/other.md --unchanged-because "r" >/dev/null 2>&1 &
  p2=$!
  wait "$p1" || rc1=$?
  wait "$p2" || rc2=$?
  assert_eq "0" "$rc1" "the edited doc's run exits 0"
  assert_eq "0" "$rc2" "the attesting run exits 0"
  assert_json_field "$(_ua_entry)" '.last_verified != null' "true" "the edited doc landed"
  assert_json_field "$(_ua_entry)" 'has("attested")' "false" "the edited doc carries no attested"
  assert_json_field "$(_ua_entry docs/other.md)" '.attested.reason' "r" "the attested doc landed"
  teardown
}

test_update_index_init_paths() {
  echo "test: update-index after init: a never-committed doc needs no reason; one at a committed-then-deleted path may"
  # A doc git never committed, indexed after the code moved: its refs are
  # recorded from the working tree, so nothing moved.
  _ua_fixture
  echo "# New" > docs/new.md
  echo "docs/new.md:src/:architecture" | "$DOC_TOOLS" add-entry >/dev/null 2>&1
  _ua_run docs/new.md
  assert_eq "0" "$_UA_RC" "never committed: exits 0 ($_UA_OUT)"
  assert_json_field "$(_ua_entry docs/new.md)" 'has("attested")' "false" "never committed: no attested"
  teardown

  # A doc regenerated at a path committed then deleted: its baseline is the
  # deletion commit, so code that changed since reads moved (the caveat).
  setup
  echo "# Gone" > docs/gone.md
  git add -A && git commit -m "add gone" --quiet
  git rm -q docs/gone.md
  git commit -m "delete gone" --quiet
  echo "console.log('moved')" > src/index.js
  git add -A && git commit -m "move code" --quiet
  echo "# Gone, regenerated" > docs/gone.md
  echo "docs/gone.md:src/:architecture" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ua_run docs/gone.md
  assert_eq "1" "$_UA_RC" "committed then deleted, refs changed since: skipped, exit 1"
  assert_contains "$_UA_OUT" "--unchanged-because" "asks for a reason"
  teardown
}

test_update_index_preserves_superseded_by() {
  echo "test: update-index preserves superseded_by field"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local index_file="docs/.doc-index.json"
  local updated
  updated=$(jq '.docs["docs/architecture.md"].superseded_by = "docs/new-arch.md"' "$index_file")
  echo "$updated" > "$index_file"
  "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1
  local superseded_by
  superseded_by=$(jq -r '.docs["docs/architecture.md"].superseded_by' docs/.doc-index.json)
  assert_eq "docs/new-arch.md" "$superseded_by" "superseded_by preserved"
  teardown
}

test_update_index_updates_generated_at() {
  echo "test: update-index updates generated_at"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local orig_generated_at
  orig_generated_at=$(jq -r '.generated_at' docs/.doc-index.json)
  sleep 1
  "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1
  local new_generated_at
  new_generated_at=$(jq -r '.generated_at' docs/.doc-index.json)
  if [ "$orig_generated_at" != "$new_generated_at" ]; then
    assert_eq "true" "true" "generated_at updated after update-index"
  else
    assert_eq "changed" "unchanged" "generated_at updated after update-index"
  fi
  teardown
}

# An empty stdin is the default in an agent's non-TTY shell, so it used to
# write an EMPTY index with rc 0 (sweep 05ea982 I-4). Zero mapping lines is
# now an error, and nothing is written.
test_build_index_empty_stdin() {
  echo "test: build-index with empty stdin exits non-zero and writes no index"
  setup
  local rc=0 err
  err=$(echo "" | "$DOC_TOOLS" build-index 2>&1) || rc=$?
  assert_true "build-index with empty stdin exits non-zero (rc=$rc)" test "$rc" -ne 0
  assert_contains "$err" "no mapping lines" "says there was nothing to index"
  assert_file_not_exists "docs/.doc-index.json" "no empty index is written"
  teardown
}

test_update_index_multiple_paths() {
  echo "test: update-index refreshes multiple paths at once"
  setup
  echo "# Workflows" > docs/workflows.md
  git add -A && git commit -m "add workflows" --quiet
  printf 'docs/architecture.md:src/:architecture\ndocs/workflows.md:src/:workflows\n' | "$DOC_TOOLS" build-index
  # Modify code to make both stale
  echo "// changed" >> src/index.js
  git add -A && git commit -m "change code" --quiet
  "$DOC_TOOLS" update-index docs/architecture.md docs/workflows.md \
    --unchanged-because "fixture: both read against the change, still true" >/dev/null 2>&1
  local result
  result=$("$DOC_TOOLS" check-freshness)
  local current_count
  current_count=$(echo "$result" | jq '.summary.current')
  assert_eq "2" "$current_count" "both docs current after multi-path update"
  teardown
}

# --- Version management tests ---

# Helper: create minimal version manifest files in test dir — the five
# VERSION_FILES entries (claude-code.json is not one: no client reads it, I-12).
setup_version_files() {
  echo '{"name":"test","version":"1.0.0"}' > package.json
  mkdir -p .claude-plugin .cursor-plugin
  echo '{"name":"test","version":"1.0.0"}' > .claude-plugin/plugin.json
  echo '{"name":"test","metadata":{"version":"1.0.0"},"plugins":[]}' > .claude-plugin/marketplace.json
  echo '{"name":"test","version":"1.0.0"}' > .cursor-plugin/plugin.json
  echo '{"name":"test","version":"1.0.0"}' > gemini-extension.json
  echo -e "# Release Notes\n\n## v1.0.0 (2026-01-01)" > RELEASE-NOTES.md
}

test_bump_version_updates_all_files() {
  echo "test: bump-version updates all 5 manifest files"
  setup
  setup_version_files
  set +e
  output=$("$DOC_TOOLS" bump-version 2.0.0 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_contains "$output" "Updated 5 file(s)" "reports 5 files updated"
  assert_eq "2.0.0" "$(jq -r .version package.json)" "package.json bumped"
  assert_eq "2.0.0" "$(jq -r .version .claude-plugin/plugin.json)" "plugin.json bumped"
  assert_eq "2.0.0" "$(jq -r .metadata.version .claude-plugin/marketplace.json)" "marketplace.json bumped"
  assert_eq "2.0.0" "$(jq -r .version .cursor-plugin/plugin.json)" "cursor plugin.json bumped"
  assert_eq "2.0.0" "$(jq -r .version gemini-extension.json)" "gemini-extension.json bumped"
  teardown
}

test_bump_version_idempotent() {
  echo "test: bump-version is idempotent"
  setup
  setup_version_files
  "$DOC_TOOLS" bump-version 1.0.0 >/dev/null 2>&1
  set +e
  output=$("$DOC_TOOLS" bump-version 1.0.0 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_contains "$output" "Updated 0 file(s)" "no files changed"
  teardown
}

test_bump_version_validates_semver() {
  echo "test: bump-version rejects invalid version format"
  setup
  set +e
  output=$("$DOC_TOOLS" bump-version "abc" 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits 1"
  assert_contains "$output" "invalid version format" "error message"
  teardown
}

test_bump_version_requires_arg() {
  echo "test: bump-version requires a version argument"
  setup
  set +e
  output=$("$DOC_TOOLS" bump-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "2" "$exit_code" "exits 2 (usage error)"
  assert_contains "$output" "requires a version" "error message"
  teardown
}

test_check_version_detects_mismatch() {
  echo "test: check-version detects version mismatch"
  setup
  setup_version_files
  # Desync one file
  echo '{"name":"test","version":"0.9.0"}' > package.json
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits 1 on mismatch"
  assert_contains "$output" "MISMATCH" "reports mismatch"
  assert_contains "$output" "package.json" "names the file"
  teardown
}

test_check_version_passes_when_synced() {
  echo "test: check-version passes when all versions match"
  setup
  setup_version_files
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_contains "$output" "PASS" "reports pass"
  teardown
}

# setup_ds_tree: the files that make the cwd the doc-superpowers tree, where
# the stamps are kept: search/pyproject.toml and scripts/doc-tools.sh.
setup_ds_tree() {
  mkdir -p search scripts
  : > search/pyproject.toml
  [ -f scripts/doc-tools.sh ] || printf '#!/usr/bin/env bash\n' > scripts/doc-tools.sh
}

# setup_launcher_stamp <line 2>: scripts/search/launch.sh (mode 755) with
# <line 2> as its second line, in the doc-superpowers tree. Line 4 is a
# second stamp-shaped line: only the first one in the first 5 lines is the
# stamp.
setup_launcher_stamp() {
  setup_ds_tree
  mkdir -p scripts/search
  printf '#!/bin/sh\n%s\n# the header\n# doc-search launcher v0.0.1\necho launched\n' "$1" > scripts/search/launch.sh
  chmod 755 scripts/search/launch.sh
}

test_bump_version_rewrites_launcher_stamp() {
  echo "test: bump-version also rewrites the launcher stamp (scripts/search/launch.sh, '# doc-search launcher vX.Y.Z'), with sed, all or nothing"
  setup
  setup_version_files
  setup_launcher_stamp "# doc-search launcher v1.0.0"
  local output exit_code expected
  set +e
  output=$("$DOC_TOOLS" bump-version 9.8.7 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_contains "$output" "bump: scripts/search/launch.sh (1.0.0 → 9.8.7)" "reports the stamp bump"
  assert_contains "$output" "Updated 6 file(s) to v9.8.7" "the five manifests and the stamp"
  expected=$(printf '#!/bin/sh\n# doc-search launcher v9.8.7\n# the header\n# doc-search launcher v0.0.1\necho launched')
  assert_eq "$expected" "$(cat scripts/search/launch.sh)" "line 2 is v9.8.7; every other line, the later stamp-shaped one too, is unchanged"
  assert_eq "9.8.7" "$(jq -r .version package.json)" "package.json bumped"
  assert_eq "9.8.7" "$(jq -r .version .claude-plugin/plugin.json)" "plugin.json bumped"
  assert_eq "9.8.7" "$(jq -r .metadata.version .claude-plugin/marketplace.json)" "marketplace.json bumped"
  assert_eq "9.8.7" "$(jq -r .version .cursor-plugin/plugin.json)" "cursor plugin.json bumped"
  assert_eq "9.8.7" "$(jq -r .version gemini-extension.json)" "gemini-extension.json bumped"
  assert_eq "755" "$(_test_file_mode scripts/search/launch.sh)" "the launcher keeps its mode"
  assert_eq "launch.sh" "$(ls -A scripts/search)" "no backup or temp file is left beside it"
  output=$("$DOC_TOOLS" bump-version 9.8.7 2>&1)
  assert_contains "$output" "ok:   scripts/search/launch.sh (already 9.8.7)" "again: the stamp is already current"
  assert_contains "$output" "Updated 0 file(s)" "…and nothing is written"
  # All or nothing: a launcher without a stamp in its first 5 lines writes nothing.
  printf '#!/bin/sh\n#\n#\n#\n#\n# doc-search launcher v9.8.7\n' > scripts/search/launch.sh
  set +e
  output=$("$DOC_TOOLS" bump-version 9.9.9 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "no stamp in the first 5 lines: exits 1"
  assert_contains "$output" "scripts/search/launch.sh" "…naming the launcher"
  assert_contains "$output" "nothing was written" "…and saying nothing was written"
  assert_eq "9.8.7" "$(jq -r .version package.json)" "…package.json is not bumped"
  assert_eq "# doc-search launcher v9.8.7" "$(sed -n 6p scripts/search/launch.sh)" "…nor the launcher"
  # …and a manifest that is not JSON leaves the stamp alone.
  setup_launcher_stamp "# doc-search launcher v9.8.7"
  echo 'not json' > gemini-extension.json
  set +e
  "$DOC_TOOLS" bump-version 9.9.9 >/dev/null 2>&1
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "a manifest that is not JSON: exits 1"
  assert_eq "# doc-search launcher v9.8.7" "$(sed -n 2p scripts/search/launch.sh)" "…and the stamp is not bumped"
  teardown
}

# _test_file_mode <file>: its octal permission bits (GNU or BSD stat).
_test_file_mode() {
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"
}

test_check_version_checks_launcher_stamp() {
  echo "test: check-version also checks the launcher stamp against RELEASE-NOTES.md, naming scripts/search/launch.sh"
  setup
  setup_version_files
  local output exit_code
  setup_launcher_stamp "# doc-search launcher v1.0.0"
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "the stamp matches: exits 0"
  assert_contains "$output" "ok:       scripts/search/launch.sh" "…listing the launcher"
  assert_contains "$output" "PASS: all 6 file(s) match v1.0.0" "…six files checked"
  setup_launcher_stamp "# doc-search launcher v0.9.0"
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "a different stamp: exits 1"
  assert_contains "$output" "MISMATCH: scripts/search/launch.sh has 0.9.0 (expected 1.0.0)" "…naming the launcher and both versions"
  assert_contains "$output" "Run: doc-tools.sh bump-version 1.0.0" "…and the fix"
  setup_launcher_stamp "# doc-search launcher"
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "line 2 is not a stamp: exits 1"
  assert_contains "$output" "MISMATCH: scripts/search/launch.sh has 0.0.1 (expected 1.0.0)" "…the first stamp line within the first 5 (line 4, v0.0.1) is the stamp"
  printf '#!/bin/sh\necho launched\n' > scripts/search/launch.sh
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "a launcher with no stamp at all: exits 1"
  assert_contains "$output" "MISMATCH: scripts/search/launch.sh has no launcher stamp" "…naming the launcher"
  rm -f scripts/search/launch.sh
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "no launcher (a project that vendors doc-tools.sh): not checked, exits 0"
  assert_not_contains "$output" "launch.sh" "…and not mentioned"
  teardown
}

# setup_rule_stamp <marker line>: references/search-rule.md (mode 644): a
# preamble, then <marker line> as the block's opening marker on line 5, its
# body and closing marker, and a later stamp-shaped line: only the first one
# in the file is the stamp.
setup_rule_stamp() {
  setup_ds_tree
  mkdir -p references
  printf '# The rule\n\nCopy the block.\n\n%s\n## Rule\n<!-- /doc-superpowers:search-rule -->\n<!-- doc-superpowers:search-rule v0.0.1 -->\n' "$1" > references/search-rule.md
  chmod 644 references/search-rule.md
}

test_bump_version_rewrites_search_rule_stamp() {
  echo "test: bump-version also rewrites the search-rule stamp (references/search-rule.md, its first '<!-- doc-superpowers:search-rule vX.Y.Z -->' line), with sed, all or nothing"
  setup
  setup_version_files
  setup_launcher_stamp "# doc-search launcher v1.0.0"
  setup_rule_stamp "<!-- doc-superpowers:search-rule v1.0.0 -->"
  local output exit_code expected
  set +e
  output=$("$DOC_TOOLS" bump-version 9.8.7 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_contains "$output" "bump: references/search-rule.md (1.0.0 → 9.8.7)" "reports the stamp bump"
  assert_contains "$output" "Updated 7 file(s) to v9.8.7" "the five manifests and both stamps"
  expected=$(printf '# The rule\n\nCopy the block.\n\n<!-- doc-superpowers:search-rule v9.8.7 -->\n## Rule\n<!-- /doc-superpowers:search-rule -->\n<!-- doc-superpowers:search-rule v0.0.1 -->')
  assert_eq "$expected" "$(cat references/search-rule.md)" "line 5 is v9.8.7; every other line, the later stamp-shaped one too, is unchanged"
  assert_eq "# doc-search launcher v9.8.7" "$(sed -n 2p scripts/search/launch.sh)" "the launcher stamp is bumped with it"
  assert_eq "644" "$(_test_file_mode references/search-rule.md)" "the template keeps its mode"
  assert_eq "search-rule.md" "$(ls -A references)" "no backup or temp file is left beside it"
  output=$("$DOC_TOOLS" bump-version 9.8.7 2>&1)
  assert_contains "$output" "ok:   references/search-rule.md (already 9.8.7)" "again: the stamp is already current"
  assert_contains "$output" "Updated 0 file(s)" "…and nothing is written"
  # All or nothing: a template without a stamp writes nothing, the launcher included.
  printf '# The rule\n<!-- doc-superpowers:search-rule v<NEXT-RELEASE> -->\n' > references/search-rule.md
  set +e
  output=$("$DOC_TOOLS" bump-version 9.9.9 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "no stamp: exits 1"
  assert_contains "$output" "ERROR: references/search-rule.md has no search-rule stamp (a line \"<!-- doc-superpowers:search-rule vX.Y.Z -->\"); nothing was written." "…naming the template and the line it needs"
  assert_eq "9.8.7" "$(jq -r .version package.json)" "…package.json is not bumped"
  assert_eq "# doc-search launcher v9.8.7" "$(sed -n 2p scripts/search/launch.sh)" "…nor the launcher"
  assert_eq "launch.sh" "$(ls -A scripts/search)" "…whose rendered temp file is removed"
  # …and a launcher without a stamp leaves the template's alone.
  setup_rule_stamp "<!-- doc-superpowers:search-rule v9.8.7 -->"
  printf '#!/bin/sh\necho launched\n' > scripts/search/launch.sh
  set +e
  "$DOC_TOOLS" bump-version 9.9.9 >/dev/null 2>&1
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "a launcher without a stamp: exits 1"
  assert_eq "<!-- doc-superpowers:search-rule v9.8.7 -->" "$(sed -n 5p references/search-rule.md)" "…and the search-rule stamp is not bumped"
  # A tree without the template skips it.
  rm -rf references scripts
  output=$("$DOC_TOOLS" bump-version 9.9.9 2>&1)
  assert_contains "$output" "skip: references/search-rule.md (not found)" "no template: skipped"
  teardown
}

test_stamps_only_in_the_doc_superpowers_tree() {
  echo "test: bump-version and check-version keep the launcher and search-rule stamps only in the doc-superpowers tree (search/pyproject.toml and scripts/doc-tools.sh): a project's own scripts/search/launch.sh or references/search-rule.md is neither written nor checked"
  setup
  setup_version_files
  local output exit_code before_l before_r
  mkdir -p scripts/search references
  printf '#!/bin/sh\n# our own search launcher\n' > scripts/search/launch.sh
  printf '# Our search rule\n' > references/search-rule.md
  printf '#!/usr/bin/env bash\n' > scripts/doc-tools.sh
  before_l=$(cat scripts/search/launch.sh)
  before_r=$(cat references/search-rule.md)
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "a project with doc-tools.sh vendored and files of those names: check-version exits 0"
  assert_not_contains "$output" "launch.sh" "…the launcher is not checked"
  assert_not_contains "$output" "search-rule.md" "…nor the rule"
  set +e
  output=$("$DOC_TOOLS" bump-version 2.0.0 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "bump-version exits 0"
  assert_contains "$output" "skip: scripts/search/launch.sh (not the doc-superpowers tree)" "…skipping the launcher"
  assert_contains "$output" "skip: references/search-rule.md (not the doc-superpowers tree)" "…and the rule"
  assert_contains "$output" "Updated 5 file(s) to v2.0.0" "…the manifests only"
  assert_eq "$before_l" "$(cat scripts/search/launch.sh)" "…the launcher unchanged"
  assert_eq "$before_r" "$(cat references/search-rule.md)" "…the rule unchanged"
  # search/pyproject.toml without scripts/doc-tools.sh is not the tree either.
  "$DOC_TOOLS" bump-version 1.0.0 >/dev/null 2>&1
  rm -f scripts/doc-tools.sh
  mkdir -p search
  : > search/pyproject.toml
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "search/pyproject.toml alone: check-version exits 0"
  assert_not_contains "$output" "launch.sh" "…no stamp checked"
  # Both: the doc-superpowers tree, and a launcher without its stamp is a mismatch.
  printf '#!/usr/bin/env bash\n' > scripts/doc-tools.sh
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "both files: the doc-superpowers tree, check-version exits 1"
  assert_contains "$output" "MISMATCH: scripts/search/launch.sh has no launcher stamp" "…the launcher checked"
  teardown
}

test_check_version_checks_search_rule_stamp() {
  echo "test: check-version also checks the search-rule stamp against RELEASE-NOTES.md, naming references/search-rule.md"
  setup
  setup_version_files
  local output exit_code
  setup_rule_stamp "<!-- doc-superpowers:search-rule v1.0.0 -->"
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "the stamp matches: exits 0"
  assert_contains "$output" "ok:       references/search-rule.md" "…listing the template"
  assert_contains "$output" "PASS: all 6 file(s) match v1.0.0" "…six files checked"
  setup_rule_stamp "<!-- doc-superpowers:search-rule v0.9.0 -->"
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "a different stamp: exits 1"
  assert_contains "$output" "MISMATCH: references/search-rule.md has 0.9.0 (expected 1.0.0)" "…naming the template and both versions"
  assert_contains "$output" "Run: doc-tools.sh bump-version 1.0.0" "…and the fix"
  setup_rule_stamp "<!-- doc-superpowers:search-rule v<NEXT-RELEASE> -->"
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "the first marker is not a stamp: exits 1"
  assert_contains "$output" "MISMATCH: references/search-rule.md has 0.0.1 (expected 1.0.0)" "…the first stamp-shaped line in the file is the stamp"
  printf '# The rule\n' > references/search-rule.md
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "a template with no stamp at all: exits 1"
  assert_contains "$output" "MISMATCH: references/search-rule.md has no search-rule stamp (expected \"<!-- doc-superpowers:search-rule v1.0.0 -->\")" "…naming the template and the line it needs"
  rm -f references/search-rule.md
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "no template (a project that vendors doc-tools.sh): not checked, exits 0"
  assert_not_contains "$output" "search-rule.md" "…and not mentioned"
  teardown
}

# setup_writing_stamp <marker line>: references/writing-rule.md (mode 644): a
# preamble, then <marker line> as the block's opening marker on line 5, its
# body and closing marker, and a later stamp-shaped line: only the first one
# in the file is the stamp.
setup_writing_stamp() {
  setup_ds_tree
  mkdir -p references
  printf '# The rule\n\nCopy the block.\n\n%s\n## Writing\n<!-- /doc-superpowers:writing-rule -->\n<!-- doc-superpowers:writing-rule v0.0.1 -->\n' "$1" > references/writing-rule.md
  chmod 644 references/writing-rule.md
}

test_bump_version_rewrites_writing_rule_stamp() {
  echo "test: bump-version also rewrites the writing-rule stamp (references/writing-rule.md, its first '<!-- doc-superpowers:writing-rule vX.Y.Z -->' line), with sed, all or nothing"
  setup
  setup_version_files
  setup_launcher_stamp "# doc-search launcher v1.0.0"
  setup_rule_stamp "<!-- doc-superpowers:search-rule v1.0.0 -->"
  setup_writing_stamp "<!-- doc-superpowers:writing-rule v1.0.0 -->"
  local output exit_code expected
  set +e
  output=$("$DOC_TOOLS" bump-version 9.8.7 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_contains "$output" "bump: references/writing-rule.md (1.0.0 → 9.8.7)" "reports the stamp bump"
  assert_contains "$output" "bump: references/search-rule.md (1.0.0 → 9.8.7)" "…beside the search rule's"
  assert_contains "$output" "Updated 8 file(s) to v9.8.7" "the five manifests and the three stamps"
  expected=$(printf '# The rule\n\nCopy the block.\n\n<!-- doc-superpowers:writing-rule v9.8.7 -->\n## Writing\n<!-- /doc-superpowers:writing-rule -->\n<!-- doc-superpowers:writing-rule v0.0.1 -->')
  assert_eq "$expected" "$(cat references/writing-rule.md)" "line 5 is v9.8.7; every other line, the later stamp-shaped one too, is unchanged"
  assert_eq "<!-- doc-superpowers:search-rule v9.8.7 -->" "$(sed -n 5p references/search-rule.md)" "the search-rule stamp is bumped with it"
  assert_eq "644" "$(_test_file_mode references/writing-rule.md)" "the template keeps its mode"
  assert_eq "search-rule.md writing-rule.md" "$(ls -A references | tr '\n' ' ' | sed 's/ $//')" "no backup or temp file is left beside it"
  output=$("$DOC_TOOLS" bump-version 9.8.7 2>&1)
  assert_contains "$output" "ok:   references/writing-rule.md (already 9.8.7)" "again: the stamp is already current"
  assert_contains "$output" "Updated 0 file(s)" "…and nothing is written"
  # All or nothing: a template without a stamp writes nothing, the other stamps included.
  printf '# The rule\n<!-- doc-superpowers:writing-rule v<NEXT-RELEASE> -->\n' > references/writing-rule.md
  set +e
  output=$("$DOC_TOOLS" bump-version 9.9.9 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "no stamp: exits 1"
  assert_contains "$output" "ERROR: references/writing-rule.md has no writing-rule stamp (a line \"<!-- doc-superpowers:writing-rule vX.Y.Z -->\"); nothing was written." "…naming the template and the line it needs"
  assert_eq "9.8.7" "$(jq -r .version package.json)" "…package.json is not bumped"
  assert_eq "<!-- doc-superpowers:search-rule v9.8.7 -->" "$(sed -n 5p references/search-rule.md)" "…nor the search-rule stamp"
  assert_eq "# doc-search launcher v9.8.7" "$(sed -n 2p scripts/search/launch.sh)" "…nor the launcher"
  # …and a stamp-less launcher leaves the writing rule's alone.
  setup_writing_stamp "<!-- doc-superpowers:writing-rule v9.8.7 -->"
  printf '#!/bin/sh\necho launched\n' > scripts/search/launch.sh
  set +e
  "$DOC_TOOLS" bump-version 9.9.9 >/dev/null 2>&1
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "a launcher without a stamp: exits 1"
  assert_eq "<!-- doc-superpowers:writing-rule v9.8.7 -->" "$(sed -n 5p references/writing-rule.md)" "…and the writing-rule stamp is not bumped"
  # A tree without the template skips it.
  rm -rf references scripts
  output=$("$DOC_TOOLS" bump-version 9.9.9 2>&1)
  assert_contains "$output" "skip: references/writing-rule.md (not found)" "no template: skipped"
  teardown
}

test_check_version_checks_writing_rule_stamp() {
  echo "test: check-version also checks the writing-rule stamp against RELEASE-NOTES.md, naming references/writing-rule.md"
  setup
  setup_version_files
  local output exit_code
  setup_writing_stamp "<!-- doc-superpowers:writing-rule v1.0.0 -->"
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "the stamp matches: exits 0"
  assert_contains "$output" "ok:       references/writing-rule.md" "…listing the template"
  assert_contains "$output" "PASS: all 6 file(s) match v1.0.0" "…six files checked"
  setup_writing_stamp "<!-- doc-superpowers:writing-rule v0.9.0 -->"
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "a different stamp: exits 1"
  assert_contains "$output" "MISMATCH: references/writing-rule.md has 0.9.0 (expected 1.0.0)" "…naming the template and both versions"
  assert_contains "$output" "Run: doc-tools.sh bump-version 1.0.0" "…and the fix"
  setup_writing_stamp "<!-- doc-superpowers:writing-rule v<NEXT-RELEASE> -->"
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "the first marker is not a stamp: exits 1"
  assert_contains "$output" "MISMATCH: references/writing-rule.md has 0.0.1 (expected 1.0.0)" "…the first stamp-shaped line in the file is the stamp"
  printf '# The rule\n' > references/writing-rule.md
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "a template with no stamp at all: exits 1"
  assert_contains "$output" "MISMATCH: references/writing-rule.md has no writing-rule stamp (expected \"<!-- doc-superpowers:writing-rule v1.0.0 -->\")" "…naming the template and the line it needs"
  rm -f references/writing-rule.md
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "no template (a project that vendors doc-tools.sh): not checked, exits 0"
  assert_not_contains "$output" "writing-rule.md" "…and not mentioned"
  # Outside the doc-superpowers tree a project's own file of that name is left alone.
  rm -rf search scripts
  mkdir -p references
  printf '# Our writing rule\n' > references/writing-rule.md
  set +e
  output=$("$DOC_TOOLS" check-version 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "a project's own references/writing-rule.md: check-version exits 0"
  assert_not_contains "$output" "writing-rule.md" "…and does not mention it"
  output=$("$DOC_TOOLS" bump-version 2.0.0 2>&1)
  assert_contains "$output" "skip: references/writing-rule.md (not the doc-superpowers tree)" "bump-version skips it"
  assert_eq "# Our writing rule" "$(cat references/writing-rule.md)" "…leaving the file unchanged"
  teardown
}

# --- fragments subcommand ---

_write_fragment() {
  # _write_fragment <path> <pr_number> <payload>
  # Computes hash from payload bytes and writes a well-formed fragment.
  local path="$1" pr_number="$2" payload="$3"
  local hash
  hash=$(printf '%s' "$payload" | { command -v sha256sum >/dev/null 2>&1 && sha256sum || shasum -a 256; } | awk '{print $1}')
  printf '<!-- doc-superpowers:fragment PR-%s -->\n<!-- doc-superpowers:hash %s -->\n%s' \
    "$pr_number" "$hash" "$payload" > "$path"
}

test_fragments_list_empty() {
  echo "test: fragments list with no RELEASE-NOTES.next dir prints []"
  setup
  local output
  output=$("$DOC_TOOLS" fragments list)
  assert_eq "[]" "$output" "list returns empty JSON array"
  teardown
}

test_fragments_list_valid() {
  echo "test: fragments list with one valid fragment"
  setup
  mkdir -p RELEASE-NOTES.next
  _write_fragment RELEASE-NOTES.next/PR-42.md 42 $'### Added\n- thing\n'
  local count valid
  count=$("$DOC_TOOLS" fragments list | jq 'length')
  assert_eq "1" "$count" "list reports one fragment"
  valid=$("$DOC_TOOLS" fragments list | jq '.[0].hash_valid')
  assert_eq "true" "$valid" "hash_valid is true"
  teardown
}

test_fragments_validate_drifted() {
  echo "test: validate detects drifted hash (exit 1)"
  setup
  mkdir -p RELEASE-NOTES.next
  cat > RELEASE-NOTES.next/PR-42.md <<'EOF'
<!-- doc-superpowers:fragment PR-42 -->
<!-- doc-superpowers:hash 0000000000000000000000000000000000000000000000000000000000000000 -->
### Added
- thing
EOF
  set +e
  "$DOC_TOOLS" fragments validate RELEASE-NOTES.next/PR-42.md >/dev/null 2>&1
  local rc=$?
  set -e
  assert_eq "1" "$rc" "validate exits 1 on drifted hash"
  teardown
}

test_fragments_merge_includes_drifted() {
  echo "test: merge includes drifted fragments (human edits authoritative) with WARN"
  setup
  mkdir -p RELEASE-NOTES.next
  # Write a fragment with a deliberately-wrong stored hash.
  cat > RELEASE-NOTES.next/PR-7.md <<'EOF'
<!-- doc-superpowers:fragment PR-7 -->
<!-- doc-superpowers:hash 0000000000000000000000000000000000000000000000000000000000000000 -->
### Added
- drifted bullet
EOF
  git add RELEASE-NOTES.next/PR-7.md
  git commit -q -m "PR-7 drifted"

  # ROOT: the range start of a first release (no earlier release to exclude).
  local out stderr_out err_file rc=0
  err_file=$(harness_mktemp merge-stderr)
  out=$("$DOC_TOOLS" fragments merge ROOT HEAD 2>"$err_file") || rc=$?
  stderr_out=$(cat "$err_file" 2>/dev/null || true)
  assert_eq "0" "$rc" "merge exits 0 with a drifted fragment (stderr: ${stderr_out:-none})"

  assert_contains "$out" "drifted bullet" "drifted fragment content is merged"
  assert_contains "$stderr_out" "drifted" "WARN about drift on stderr"
  teardown
}

test_fragments_merge_preserves_non_canonical_sections() {
  echo "test: merge preserves non-canonical headings (e.g. ### Notes)"
  setup
  mkdir -p RELEASE-NOTES.next
  _write_fragment RELEASE-NOTES.next/PR-5.md 5 $'### Notes\n- non-canonical note\n### Breaking Changes\n- multi-word heading\n'
  git add RELEASE-NOTES.next/PR-5.md
  git commit -q -m "PR-5"
  local out rc=0
  out=$("$DOC_TOOLS" fragments merge ROOT HEAD) || rc=$?
  assert_eq "0" "$rc" "merge exits 0 on non-canonical headings"
  assert_contains "$out" "non-canonical note" "non-canonical bullet survives merge"
  assert_contains "$out" "multi-word heading" "multi-word heading bullet survives"
  assert_contains "$out" "### Notes" "Notes heading emitted"
  assert_contains "$out" "### Breaking Changes" "multi-word heading emitted verbatim"
  teardown
}

test_fragments_merge_dedupes_bullets() {
  echo "test: merge dedupes identical bullets within a section"
  setup
  mkdir -p RELEASE-NOTES.next
  _write_fragment RELEASE-NOTES.next/PR-1.md 1 $'### Added\n- same bullet\n'
  _write_fragment RELEASE-NOTES.next/PR-2.md 2 $'### Added\n- same bullet\n'
  git add RELEASE-NOTES.next/PR-1.md RELEASE-NOTES.next/PR-2.md
  git commit -q -m "PRs"
  local out count rc=0
  out=$("$DOC_TOOLS" fragments merge ROOT HEAD) || rc=$?
  assert_eq "0" "$rc" "merge exits 0 on duplicate bullets"
  count=$(grep -c -- "- same bullet" <<<"$out" || true)
  assert_eq "1" "$count" "duplicate bullet appears exactly once"
  teardown
}

test_fragments_list_skips_non_numeric() {
  echo "test: list skips non-numeric PR filenames without crashing"
  setup
  mkdir -p RELEASE-NOTES.next
  _write_fragment RELEASE-NOTES.next/PR-9.md 9 $'### Added\n- ok\n'
  # Drop a junk file that matches PR-*.md but isn't numeric.
  cat > RELEASE-NOTES.next/PR-junk.md <<'EOF'
<!-- doc-superpowers:fragment PR-junk -->
<!-- doc-superpowers:hash 0000000000000000000000000000000000000000000000000000000000000000 -->
### Added
- junk
EOF
  local out count
  set +e
  out=$("$DOC_TOOLS" fragments list 2>/dev/null)
  local rc=$?
  set -e
  assert_eq "0" "$rc" "list does not crash on non-numeric filename"
  count=$(printf '%s' "$out" | jq 'length')
  assert_eq "1" "$count" "only the numeric fragment is listed"
  teardown
}

test_fragments_merge_paths_out() {
  # A fragment is unreleased while it is present: the release that consumes it
  # deletes it in the release commit, and the tag carries that commit. (Until
  # I-9 the rule was "introduced before <range-start> = released", which never
  # released a fragment merged after a release branch was cut.)
  echo "test: merge --paths-out writes only the consumed fragment paths"
  setup
  mkdir -p RELEASE-NOTES.next
  _write_fragment RELEASE-NOTES.next/PR-3.md 3 $'### Added\n- released-in-v1\n'
  git add RELEASE-NOTES.next/PR-3.md
  git commit -q -m "PR-3"
  # The v1 release commit consumes PR-3 (deletes it); the tag is on it.
  git rm -q RELEASE-NOTES.next/PR-3.md
  git commit -q -m "release: v1.0.0"
  git tag v1.0.0
  mkdir -p RELEASE-NOTES.next
  _write_fragment RELEASE-NOTES.next/PR-4.md 4 $'### Added\n- after-tag\n'
  git add RELEASE-NOTES.next/PR-4.md
  git commit -q -m "PR-4"

  local out paths_file rc=0
  paths_file=$(harness_mktemp paths-out)
  out=$("$DOC_TOOLS" fragments merge v1.0.0 HEAD --paths-out="$paths_file") || rc=$?
  assert_eq "0" "$rc" "merge exits 0 with --paths-out"
  assert_contains "$out" "after-tag" "PR-4 (after the tag) is merged"
  assert_not_contains "$out" "released-in-v1" "PR-3 (consumed by v1.0.0) is not"
  assert_eq "RELEASE-NOTES.next/PR-4.md" "$(cat "$paths_file")" "paths-out holds exactly PR-4.md"
  teardown
}

test_fragments_merge_errors_outside_git_repo() {
  echo "test: merge errors gracefully outside a git repo"
  local tmp
  tmp=$(harness_mktemp_d not-a-repo)
  local err_file
  err_file=$(harness_mktemp merge-stderr)
  set +e
  ( cd "$tmp" && "$DOC_TOOLS" fragments merge HEAD~1 HEAD >/dev/null 2>"$err_file" )
  local rc=$?
  set -e
  local stderr_out
  stderr_out=$(cat "$err_file" 2>/dev/null || true)
  rm -rf "$tmp"
  assert_eq "2" "$rc" "merge exits 2 outside git repo"
  assert_contains "$stderr_out" "git repo" "stderr explains the problem"
}

test_fragments_merge_orders_by_n() {
  echo "test: merge orders fragments by ascending integer N"
  setup
  mkdir -p RELEASE-NOTES.next

  # PR-101 introduced first.
  _write_fragment RELEASE-NOTES.next/PR-101.md 101 $'### Added\n- larger N\n'
  git add RELEASE-NOTES.next/PR-101.md
  git commit -q -m "PR-101"
  local base
  base=$(git rev-list --max-parents=0 HEAD)

  # PR-99 introduced second.
  _write_fragment RELEASE-NOTES.next/PR-99.md 99 $'### Added\n- smaller N\n'
  git add RELEASE-NOTES.next/PR-99.md
  git commit -q -m "PR-99"

  local out pos_99 pos_101 rc=0
  out=$("$DOC_TOOLS" fragments merge "$base" HEAD) || rc=$?
  assert_eq "0" "$rc" "merge exits 0 on a two-fragment range"
  pos_99=$(grep -n "smaller N" <<<"$out" | sed -n '1s/:.*//p' || true)
  pos_101=$(grep -n "larger N" <<<"$out" | sed -n '1s/:.*//p' || true)

  TESTS_RUN=$((TESTS_RUN + 1))
  if [ -n "$pos_99" ] && [ -n "$pos_101" ] && [ "$pos_99" -lt "$pos_101" ]; then
    PASS=$((PASS + 1))
    printf "${GREEN}  PASS${NC}: PR-99 appears before PR-101 (pos_99=%s pos_101=%s)\n" "$pos_99" "$pos_101"
  else
    FAIL=$((FAIL + 1))
    printf "${RED}  FAIL${NC}: expected PR-99 before PR-101, got pos_99=%s pos_101=%s\n    output: %s\n" "$pos_99" "$pos_101" "$out"
  fi
  teardown
}

# --- I-9: the release-notes fragment consumer --------------------------------

# _frag_sha <payload>: the hash line-2 records for <payload> (bytes from line 3).
_frag_sha() {
  printf '%s' "$1" | { command -v sha256sum >/dev/null 2>&1 && sha256sum || shasum -a 256; } | awk '{print $1}'
}

# _count_lines <needle> <haystack>: how many lines of <haystack> equal <needle>.
_count_lines() {
  { grep -cxF -- "$1" <<<"$2" || true; } | tr -d ' '
}

test_i9_merge_lossless_or_excluded() {
  echo "test: I-9 fragments merge — each fragment is merged losslessly or excluded and listed, never cut"
  setup
  local d=RELEASE-NOTES.next out err paths rc=0 p
  mkdir -p "$d"
  # PR-10: its hash line deleted by hand — merged as written (a hand edit).
  printf '<!-- doc-superpowers:fragment PR-10 -->\n### Fixed\n- fix ten\n' > "$d/PR-10.md"
  # PR-11: no markers at all — line 1 is the consumer's delete key: excluded.
  printf '### Security\n- sec eleven\n' > "$d/PR-11.md"
  # PR-12: text before the first ### heading has no section: excluded.
  _write_fragment "$d/PR-12.md" 12 $'stray intro twelve\n### Added\n- item-twelve\n'
  # PR-13: no trailing newline — the last line is kept.
  _write_fragment "$d/PR-13.md" 13 $'### Added\n- thirteen last'
  # PR-14: CRLF throughout (hash of the CRLF bytes) — CRs dropped, valid.
  p=$'### Changed\r\n- fourteen\r\n'
  printf '<!-- doc-superpowers:fragment PR-14 -->\r\n<!-- doc-superpowers:hash %s -->\r\n%s' "$(_frag_sha "$p")" "$p" > "$d/PR-14.md"
  # PR-15: trailing blanks after a heading — the same section.
  _write_fragment "$d/PR-15.md" 15 $'### Added   \n- fifteen\n\n\n'
  # PR-16/17 share a sub-bullet: both blocks keep it. PR-18 repeats PR-16's
  # whole block: deduped as a unit.
  _write_fragment "$d/PR-16.md" 16 $'### Added\n- a sixteen\n  - shared sub\n'
  _write_fragment "$d/PR-17.md" 17 $'### Added\n- b seventeen\n  - shared sub\n'
  _write_fragment "$d/PR-18.md" 18 $'### Added\n- a sixteen\n  - shared sub\n'
  # PR-19: line 1 names PR-91 — excluded.
  _write_fragment "$d/PR-19.md" 91 $'### Added\n- item-nineteen\n'
  # PR-20: a ## heading would land as a version heading — excluded.
  _write_fragment "$d/PR-20.md" 20 $'### Added\n- item-xx-twenty\n## v9.9.9\n'
  # PR-21: an unclosed code fence would swallow the rest of the notes — excluded.
  _write_fragment "$d/PR-21.md" 21 $'### Added\n- item-xx-twentyone\n  ```\n  code\n'
  # PR-22: the explicit no-notes state — consumed, nothing emitted.
  _write_fragment "$d/PR-22.md" 22 $'<!-- doc-superpowers:no-notes -->\n'
  # PR-23: the markers and nothing else — excluded (not a decision).
  _write_fragment "$d/PR-23.md" 23 $'\n'
  # PR-24: a symbolic link is never read — excluded.
  ln -s ../docs/architecture.md "$d/PR-24.md"
  # PR-25: a "### " line inside a code fence is not a heading.
  _write_fragment "$d/PR-25.md" 25 $'### Fixed\n- item-twenty-five\n  ```md\n  ### not a heading\n  ```\n'
  # Not a PR-<N>.md name — listed, excluded. README.md is not a fragment at all.
  _write_fragment "$d/PR-junk.md" 0 $'### Added\n- junk\n'
  echo "# spec" > "$d/README.md"
  git add -A && git commit -q -m "fragments"

  paths=$(harness_mktemp paths-out)
  err=$(harness_mktemp merge-err)
  out=$("$DOC_TOOLS" fragments merge ROOT HEAD --paths-out "$paths" 2>"$err") || rc=$?
  assert_eq "0" "$rc" "merge exits 0 (stderr: $(head -c 300 "$err"))"
  assert_eq "PR-10 PR-13 PR-14 PR-15 PR-16 PR-17 PR-18 PR-22 PR-25" \
    "$(sed 's|^RELEASE-NOTES.next/||; s|\.md$||' "$paths" | tr '\n' ' ' | sed 's/ $//')" \
    "paths-out = exactly the merged fragments and the no-notes one, in PR order"
  for p in "- fix ten" "- thirteen last" "- fourteen" "- fifteen" "- a sixteen" "- b seventeen" "- item-twenty-five" "  ### not a heading"; do
    assert_eq "1" "$(_count_lines "$p" "$out")" "merged once: '$p'"
  done
  assert_eq "2" "$(_count_lines "  - shared sub" "$out")" "a sub-bullet two blocks share is kept under both"
  for p in "sec eleven" "item-twelve" "stray intro" "item-nineteen" "item-xx-twenty" "item-xx-twentyone" "junk" "## v9.9.9"; do
    assert_not_contains "$out" "$p" "not merged: '$p'"
  done
  assert_not_contains "$out" $'\r' "no carriage return reaches the notes"
  assert_eq "1" "$(_count_lines "### Added" "$out")" "one ### Added section (trailing blanks trimmed)"
  assert_eq "1" "$(_count_lines "### Changed" "$out")" "one ### Changed section (CRLF heading)"
  assert_eq "1" "$(_count_lines "### Fixed" "$out")" "one ### Fixed section"
  assert_eq "0" "$(_count_lines "### not a heading" "$out")" "a fenced ### line never becomes a section"
  for p in PR-11 PR-12 PR-19 PR-20 PR-21 PR-23 PR-24 PR-junk PR-10; do
    assert_contains "$(cat "$err")" "RELEASE-NOTES.next/$p.md" "stderr names $p.md"
  done
  assert_not_contains "$(cat "$err")" "README.md" "README.md is not a fragment (no warning)"
  teardown
}

test_i9_merge_refs_and_paths_out_forms() {
  echo "test: I-9 fragments merge — both refs are validated (ROOT starts a first release); --paths-out F and --paths-out=F"
  setup
  mkdir -p RELEASE-NOTES.next
  _write_fragment RELEASE-NOTES.next/PR-1.md 1 $'### Added\n- one\n'
  git add -A && git commit -q -m "PR-1"
  local rc out f1 f2
  rc=0; out=$("$DOC_TOOLS" fragments merge nosuchref HEAD 2>&1 >/dev/null) || rc=$?
  assert_eq "2" "$rc" "an unknown <range-start> exits 2"
  assert_contains "$out" "nosuchref" "…naming it"
  rc=0; out=$("$DOC_TOOLS" fragments merge ROOT nosuchref 2>&1 >/dev/null) || rc=$?
  assert_eq "2" "$rc" "an unknown <range-end> exits 2"
  rc=0; "$DOC_TOOLS" fragments merge ROOT ROOT >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "ROOT is only a range start"
  rc=0; "$DOC_TOOLS" fragments merge "$(git hash-object -t tree /dev/null)" HEAD >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "a tree is not a commit (use ROOT for a first release)"
  f1=$(harness_mktemp po1)
  f2=$(harness_mktemp po2)
  rc=0; "$DOC_TOOLS" fragments merge ROOT HEAD --paths-out "$f1" >/dev/null 2>&1 || rc=$?
  assert_eq "0|RELEASE-NOTES.next/PR-1.md" "$rc|$(cat "$f1")" "--paths-out F (two words)"
  rc=0; "$DOC_TOOLS" fragments merge --paths-out="$f2" ROOT HEAD >/dev/null 2>&1 || rc=$?
  assert_eq "0|RELEASE-NOTES.next/PR-1.md" "$rc|$(cat "$f2")" "--paths-out=F (anywhere on the line)"
  echo stale > "$f1"
  rc=0; "$DOC_TOOLS" fragments merge nosuchref HEAD --paths-out "$f1" >/dev/null 2>&1 || rc=$?
  assert_eq "2|" "$rc|$(cat "$f1")" "a failed merge leaves --paths-out empty (nothing to delete)"
  # Any failure that is not the refusal is 1, never the refusal's 3.
  mkdir -p "$f1.dir"
  rc=0; out=$("$DOC_TOOLS" fragments merge ROOT HEAD --paths-out "$f1.dir" 2>&1 >/dev/null) || rc=$?
  assert_eq "1" "$rc" "an unwritable --paths-out: exit 1 (a failure, not the exit-3 refusal)"
  assert_not_contains "$out" "refused" "…and not reported as a refusal"
  teardown
}

test_i9_merge_presence_is_unreleased() {
  # Main gets PR-2 after release/1.0 was cut; the release is merged back and
  # tagged on main. PR-2 is still present at the tag: it was never released.
  echo "test: I-9 fragments merge — a fragment merged after the release branch was cut is released next time"
  setup
  mkdir -p RELEASE-NOTES.next
  _write_fragment RELEASE-NOTES.next/PR-1.md 1 $'### Added\n- one\n'
  git add -A && git commit -q -m "PR-1"
  git branch release/1.0
  _write_fragment RELEASE-NOTES.next/PR-2.md 2 $'### Added\n- two, merged after the cut\n'
  git add -A && git commit -q -m "PR-2"
  git checkout -q release/1.0
  git rm -q RELEASE-NOTES.next/PR-1.md
  echo "## v1.0.0" > RELEASE-NOTES.md
  git add RELEASE-NOTES.md && git commit -q -m "release: v1.0.0"
  git checkout -q main
  git merge -q --no-ff --no-edit -m "Merge release/1.0" release/1.0
  git tag v1.0.0
  _write_fragment RELEASE-NOTES.next/PR-3.md 3 $'### Added\n- three\n'
  git add -A && git commit -q -m "PR-3"
  local out paths rc=0
  paths=$(harness_mktemp po)
  out=$("$DOC_TOOLS" fragments merge v1.0.0 HEAD --paths-out "$paths" 2>/dev/null) || rc=$?
  assert_eq "0" "$rc" "merge exits 0"
  assert_eq "RELEASE-NOTES.next/PR-2.md RELEASE-NOTES.next/PR-3.md" "$(tr '\n' ' ' < "$paths" | sed 's/ $//')" \
    "PR-2 (present at the tag, never consumed) and PR-3 are released"
  assert_not_contains "$out" "- one" "PR-1 (consumed by v1.0.0) is not"
  teardown
}

test_i9_merge_one_pass_finds_renamed_and_merge_added() {
  # The one git-log pass over <range-start>..<range-end> must see a fragment
  # renamed in the range (--no-renames) and one added by a merge commit (a
  # merge's diff is taken against its first parent), or it would take them for
  # fragments an earlier release consumed.
  echo "test: I-9 fragments merge — renamed, merge-added, side-branch and squashed fragments are found"
  setup
  git tag v1.0.0
  mkdir -p RELEASE-NOTES.next
  _write_fragment RELEASE-NOTES.next/PR-50.md 51 $'### Added\n- fifty-one (renumbered)\n'
  git add -A && git commit -q -m "PR-50 fragment"
  git mv RELEASE-NOTES.next/PR-50.md RELEASE-NOTES.next/PR-51.md
  git commit -q -m "renumber: PR-51"
  # A fragment added by the merge commit itself.
  git checkout -q -b s1
  echo s1 > s1.txt && git add s1.txt && git commit -q -m "s1"
  git checkout -q main
  git merge -q --no-ff --no-commit s1
  _write_fragment RELEASE-NOTES.next/PR-77.md 77 $'### Added\n- seventy-seven\n'
  git add -A && git commit -q -m "Merge s1 (adds PR-77)"
  # A fragment added on a side branch, merged with a merge commit.
  git checkout -q -b s2
  _write_fragment RELEASE-NOTES.next/PR-78.md 78 $'### Added\n- seventy-eight\n'
  git add -A && git commit -q -m "PR-78"
  git checkout -q main
  git merge -q --no-ff --no-edit -m "Merge s2" s2
  # A squash merge.
  git checkout -q -b s3
  _write_fragment RELEASE-NOTES.next/PR-80.md 80 $'### Added\n- eighty\n'
  echo s3 > s3.txt
  git add -A && git commit -q -m "PR-80"
  git checkout -q main
  git merge -q --squash s3 >/dev/null
  git commit -q -m "PR-80 (squash)"
  local out paths rc=0 err
  paths=$(harness_mktemp po)
  err=$(harness_mktemp err)
  out=$("$DOC_TOOLS" fragments merge v1.0.0 HEAD --paths-out "$paths" 2>"$err") || rc=$?
  assert_eq "0" "$rc" "merge exits 0 (stderr: $(head -c 300 "$err"))"
  local n
  for n in 51 77 78 80; do
    assert_true "PR-$n.md is consumed" grep -qx "RELEASE-NOTES.next/PR-$n.md" "$paths"
  done
  assert_eq "4" "$(grep -c . "$paths" || true)" "…and nothing else"
  teardown
}

test_i9_merge_refuses_a_release_that_never_reached_the_branch() {
  # v1.0.0 was released from release/1.0 (its release commit deleted PR-1),
  # but that commit never reached main: main still has PR-1, and its
  # RELEASE-NOTES.md still ends at v0.9.0.
  echo "test: I-9 fragments merge — refuses (exit 3) to re-consume what an unmerged release consumed (merge or cherry-pick it first)"
  setup
  git tag v0.9.0
  mkdir -p RELEASE-NOTES.next
  _write_fragment RELEASE-NOTES.next/PR-1.md 1 $'### Added\n- one\n'
  git add -A && git commit -q -m "PR-1"
  git checkout -q -b release/1.0
  git rm -q RELEASE-NOTES.next/PR-1.md
  echo "## v1.0.0" > RELEASE-NOTES.md
  git add RELEASE-NOTES.md && git commit -q -m "release: v1.0.0"
  git tag v1.0.0
  git checkout -q main
  _write_fragment RELEASE-NOTES.next/PR-2.md 2 $'### Added\n- two\n'
  git add -A && git commit -q -m "PR-2"
  local out err paths rc start
  paths=$(harness_mktemp po)
  err=$(harness_mktemp err)
  for start in v0.9.0 ROOT v1.0.0; do
    echo stale > "$paths"
    rc=0
    out=$("$DOC_TOOLS" fragments merge "$start" HEAD --paths-out "$paths" 2>"$err") || rc=$?
    assert_eq "3||" "$rc|$out|$(cat "$paths")" "from $start: refused (exit 3), nothing merged, nothing to delete"
    assert_contains "$(cat "$err")" "RELEASE-NOTES.next/PR-1.md" "from $start: names the fragment …"
    assert_contains "$(cat "$err")" "v1.0.0" "…and the release that consumed it"
  done
  # Cherry-picking the release commit carries the deletion: nothing to refuse.
  git cherry-pick release/1.0 >/dev/null
  rc=0
  out=$("$DOC_TOOLS" fragments merge v0.9.0 HEAD --paths-out "$paths" 2>"$err") || rc=$?
  assert_eq "0|RELEASE-NOTES.next/PR-2.md" "$rc|$(cat "$paths")" "after a cherry-pick of the release commit: PR-2 only"
  git reset -q --hard HEAD~1
  git merge -q --no-ff --no-edit -m "Merge release/1.0" release/1.0
  rc=0
  out=$("$DOC_TOOLS" fragments merge v1.0.0 HEAD --paths-out "$paths" 2>"$err") || rc=$?
  assert_eq "0|RELEASE-NOTES.next/PR-2.md" "$rc|$(cat "$paths")" "after merging the release branch: PR-2 only"
  teardown
}

test_i9_merge_ignores_other_release_lines() {
  # A maintenance line forked from v1.2.0 before main released v2.0.0: that
  # release consumed main's PR-5, which the maintenance line never had.
  echo "test: I-9 fragments merge — a release on a line forked before <range-start> is not this branch's"
  setup
  git tag v1.2.0
  mkdir -p RELEASE-NOTES.next
  _write_fragment RELEASE-NOTES.next/PR-5.md 5 $'### Added\n- five\n'
  git add -A && git commit -q -m "PR-5"
  git rm -q RELEASE-NOTES.next/PR-5.md
  git commit -q -m "release: v2.0.0"
  git tag v2.0.0
  git checkout -q -b maint/1.2 v1.2.0
  mkdir -p RELEASE-NOTES.next
  _write_fragment RELEASE-NOTES.next/PR-6.md 6 $'### Fixed\n- six (backport)\n'
  git add -A && git commit -q -m "PR-6"
  local paths rc=0
  paths=$(harness_mktemp po)
  "$DOC_TOOLS" fragments merge v1.2.0 HEAD --paths-out "$paths" >/dev/null 2>&1 || rc=$?
  assert_eq "0|RELEASE-NOTES.next/PR-6.md" "$rc|$(cat "$paths")" "the maintenance release consumes PR-6"
  teardown
}

test_i9_merge_remove() {
  echo "test: I-9 fragments merge --remove — git rm's exactly the consumed fragments"
  setup
  mkdir -p RELEASE-NOTES.next
  _write_fragment RELEASE-NOTES.next/PR-1.md 1 $'### Added\n- one\n'
  _write_fragment RELEASE-NOTES.next/PR-2.md 2 $'<!-- doc-superpowers:no-notes -->\n'
  _write_fragment RELEASE-NOTES.next/PR-3.md 33 $'### Added\n- wrong marker\n'
  git add -A && git commit -q -m "fragments"
  local rc out
  rc=0; "$DOC_TOOLS" fragments merge ROOT HEAD~1 --remove >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "--remove needs <range-end> = HEAD (it edits the checkout)"
  echo "- local edit" >> RELEASE-NOTES.next/PR-1.md
  rc=0; "$DOC_TOOLS" fragments merge ROOT HEAD --remove >/dev/null 2>&1 || rc=$?
  assert_eq "1" "$rc" "a consumed fragment with uncommitted edits: refused (the edit is not in the notes)"
  assert_eq "" "$(git status --porcelain -- RELEASE-NOTES.next | grep -v '^ M' || true)" "…and nothing removed"
  git checkout -q -- RELEASE-NOTES.next/PR-1.md
  rc=0; out=$("$DOC_TOOLS" fragments merge ROOT HEAD --remove 2>/dev/null) || rc=$?
  assert_eq "0" "$rc" "--remove exits 0"
  assert_contains "$out" "- one" "…and still prints the merged notes"
  assert_eq "D  RELEASE-NOTES.next/PR-1.md|D  RELEASE-NOTES.next/PR-2.md" \
    "$(git status --porcelain -- RELEASE-NOTES.next | LC_ALL=C sort | tr '\n' '|' | sed 's/|$//')" \
    "PR-1 and PR-2 (no notes) staged for deletion; PR-3 (excluded) kept"
  assert_file_exists RELEASE-NOTES.next/PR-3.md "the excluded fragment stays for the next release"
  teardown
}

test_i9_merge_keeps_prose_and_wrapped_lines() {
  # Fix round 1: every column-0 line used to start a unit, so a prose line
  # or a wrapped bullet line two fragments shared was deduped out of the
  # second one — and both were consumed.
  echo "test: I-9 fragments merge — prose and wrapped (unindented) lines stay with their note"
  setup
  mkdir -p RELEASE-NOTES.next
  _write_fragment RELEASE-NOTES.next/PR-1.md 1 $'### Changed\nThe config format changed.\nSee the migration guide.\n'
  _write_fragment RELEASE-NOTES.next/PR-2.md 2 $'### Changed\nThe CLI flags changed.\nSee the migration guide.\n'
  _write_fragment RELEASE-NOTES.next/PR-3.md 3 $'### Added\n- a bullet\ncontinued at column 0\n- next bullet\n'
  _write_fragment RELEASE-NOTES.next/PR-4.md 4 $'### Added\n- another bullet\ncontinued at column 0\n'
  _write_fragment RELEASE-NOTES.next/PR-5.md 5 $'### Removed\nThe old flags are gone.\n\n- `--x`: removed\n- `--y`: removed\n'
  git add -A && git commit -q -m "fragments"
  local out rc=0 paths
  paths=$(harness_mktemp po)
  out=$("$DOC_TOOLS" fragments merge ROOT HEAD --paths-out "$paths" 2>/dev/null) || rc=$?
  assert_eq "0" "$rc" "merge exits 0"
  assert_eq $'### Added\n- a bullet\ncontinued at column 0\n- next bullet\n- another bullet\ncontinued at column 0\n\n### Changed\nThe config format changed.\nSee the migration guide.\n\nThe CLI flags changed.\nSee the migration guide.\n\n### Removed\nThe old flags are gone.\n\n- `--x`: removed\n- `--y`: removed' \
    "$out" "every line kept with its own note; paragraphs set off by blank lines, list items tight"
  assert_eq "5" "$(grep -c . "$paths" || true)" "all five consumed — and none lost a line"
  teardown
}

test_i9_merge_folds_the_section_vocabulary() {
  echo "test: I-9 fragments merge — one section vocabulary (aliases fold onto it, case-insensitively)"
  setup
  mkdir -p RELEASE-NOTES.next
  _write_fragment RELEASE-NOTES.next/PR-1.md 1 $'### Features\n- feat one\n'
  _write_fragment RELEASE-NOTES.next/PR-2.md 2 $'### Added\n- added two\n'
  _write_fragment RELEASE-NOTES.next/PR-3.md 3 $'### bug fixes\n- fix three\n'
  _write_fragment RELEASE-NOTES.next/PR-4.md 4 $'### fixed\n- fix four\n### Breaking Changes\n- kept as written\n'
  git add -A && git commit -q -m "fragments"
  local out rc=0
  out=$("$DOC_TOOLS" fragments merge ROOT HEAD 2>/dev/null) || rc=$?
  assert_eq "0" "$rc" "merge exits 0"
  assert_eq $'### Added\n- feat one\n- added two\n\n### Fixed\n- fix three\n- fix four\n\n### Breaking Changes\n- kept as written' \
    "$out" "Features → Added, bug fixes / fixed → Fixed; other headings verbatim, after the vocabulary"
  teardown
}

# A PATH shim that logs every call of <tool> to <log> (one line per call) and
# runs the real one.
_counting_shim() {
  local tool="$1" log="$2" dir real
  real=$(command -v "$tool")
  dir=$(harness_mktemp_d "count-$tool")
  printf '#!/bin/sh\nprintf "%%s" "$*" | tr "\\n" " " >> "%s"\necho >> "%s"\nexec "%s" "$@"\n' "$log" "$log" "$real" > "$dir/$tool"
  chmod +x "$dir/$tool"
  printf '%s' "$dir"
}

test_i9_fragments_list_is_loud_and_linear() {
  echo "test: I-9 fragments list — never aborts silently; one jq call for any number of fragments"
  setup
  local d=RELEASE-NOTES.next out rc=0 err log shim
  mkdir -p "$d"
  _write_fragment "$d/PR-1.md" 1 $'### Added\n- one\n'
  printf '<!-- doc-superpowers:fragment PR-2 -->\n### Fixed\n- no hash line\n' > "$d/PR-2.md"
  _write_fragment "$d/PR-3.md" 3 $'<!-- doc-superpowers:no-notes -->\n'
  _write_fragment "$d/PR-4.md" 44 $'### Added\n- wrong marker\n'
  _write_fragment "$d/PR-5.md" 5 $'### Added\n- five\n'
  _write_fragment "$d/PR-6.md" 6 $'### Added\n- six\n'
  ln -s PR-1.md "$d/PR-7.md"
  err=$(harness_mktemp list-err)
  log=$(harness_mktemp jq-log)
  shim=$(_counting_shim jq "$log")
  out=$(PATH="$shim:$PATH" "$DOC_TOOLS" fragments list 2>"$err") || rc=$?
  assert_eq "0" "$rc" "list exits 0 with a fragment that has no hash line (stderr: $(head -c 200 "$err"))"
  assert_json_field "$out" 'map(.pr_number) | join(",")' "1,2,3,4,5,6" "every regular PR-<N>.md, in order (the symlink skipped)"
  assert_contains "$(cat "$err")" "PR-7.md" "…and the skipped symlink is named"
  assert_json_field "$out" '.[1] | "\(.hash_valid)|\(.hash_stored)"' "false|" "no hash line: hash_valid false, hash_stored empty"
  assert_json_field "$out" '.[0] | "\(.hash_valid)|\(.problem)|\(.no_notes)|\(.sections | join(","))"' "true|null|false|Added" \
    "a sealed fragment: valid, no problem, its sections"
  assert_json_field "$out" '.[2] | "\(.no_notes)|\(.problem)"' "true|null" "the no-notes fragment"
  assert_json_field "$out" '.[3].problem | test("line 1")' "true" "a wrong line-1 marker is the fragment's problem"
  # (check_deps' own `jq --version` aside.)
  assert_eq "1" "$(grep -vc '^--version' "$log" || true)" "one jq call for 6 fragments"
  teardown
}

test_i9_merge_is_one_history_pass() {
  echo "test: I-9 fragments merge — one git log pass, whatever the number of fragments"
  setup
  git tag v1.0.0
  mkdir -p RELEASE-NOTES.next
  local n log shim rc=0
  for n in 1 2 3 4 5 6; do
    _write_fragment "RELEASE-NOTES.next/PR-$n.md" "$n" "$(printf '### Added\n- item %s\n' "$n")"
    git add -A && git commit -q -m "PR-$n"
  done
  log=$(harness_mktemp git-log)
  shim=$(_counting_shim git "$log")
  PATH="$shim:$PATH" "$DOC_TOOLS" fragments merge v1.0.0 HEAD >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "merge exits 0"
  assert_eq "1" "$(grep -cE '(^| )log( |$)' "$log" || true)" "one git log call for 6 fragments"
  teardown
}

test_set_implementation_creates_block() {
  echo "test: set-implementation creates Implementation: block when absent"
  setup
  cat > test-adr.md <<'EOF'
# Test ADR

**Date:** 2026-05-16

## Context
EOF
  "$DOC_TOOLS" set-implementation test-adr.md --ref "PR: #123" --status complete >/dev/null
  assert_contains "$(cat test-adr.md)" "Implementation:" "Implementation: block added"
  assert_contains "$(cat test-adr.md)" "  - PR: #123 — complete" "ref line added"
  teardown
}

test_set_implementation_appends_to_existing() {
  echo "test: set-implementation appends to existing Implementation: block"
  setup
  cat > test-adr.md <<'EOF'
# Test ADR

**Date:** 2026-05-16

Implementation:
  - PR: #100 — complete

## Context
EOF
  "$DOC_TOOLS" set-implementation test-adr.md --ref "PR: #200" --status partial --note "phase 1" >/dev/null
  local content
  content=$(cat test-adr.md)
  assert_contains "$content" "  - PR: #100 — complete" "preserves existing ref"
  assert_contains "$content" "  - PR: #200 — partial — phase 1" "appends new ref with note"
  teardown
}

test_set_implementation_replaces_existing_ref() {
  echo "test: set-implementation replaces line when ref already present"
  setup
  cat > test-adr.md <<'EOF'
# Test ADR

**Date:** 2026-05-16

Implementation:
  - PR: #100 — in-progress
EOF
  "$DOC_TOOLS" set-implementation test-adr.md --ref "PR: #100" --status complete >/dev/null
  local content
  content=$(cat test-adr.md)
  assert_contains "$content" "  - PR: #100 — complete" "ref status updated"
  assert_not_contains "$content" "in-progress" "old status replaced (no stale 'in-progress')"
  teardown
}

test_set_implementation_rejects_invalid_status() {
  echo "test: set-implementation rejects invalid status enum"
  setup
  cat > test-adr.md <<'EOF'
# Test ADR

**Date:** 2026-05-16
EOF
  set +e
  local output
  output=$("$DOC_TOOLS" set-implementation test-adr.md --ref "PR: #1" --status nonsense 2>&1)
  local rc=$?
  set -e
  assert_eq "2" "$rc" "exits 2 on invalid status"
  assert_contains "$output" "invalid status" "error message names the problem"
  teardown
}

test_implementation_status_parses_block() {
  echo "test: implementation-status emits the parsed block"
  setup
  cat > test-adr.md <<'EOF'
# Test ADR

Implementation:
  - PR: #1 — complete
  - PR: #2 — partial

## Body
EOF
  local out
  out=$("$DOC_TOOLS" implementation-status test-adr.md)
  assert_contains "$out" "PR: #1 — complete" "first ref echoed"
  assert_contains "$out" "PR: #2 — partial" "second ref echoed"
  teardown
}

test_implementation_status_no_field() {
  echo "test: implementation-status reports missing field"
  setup
  cat > test-adr.md <<'EOF'
# Test ADR

## Body
EOF
  local out
  out=$("$DOC_TOOLS" implementation-status test-adr.md)
  assert_contains "$out" "no Implementation field" "missing-field message"
  teardown
}

test_update_index_captures_implementation() {
  echo "test: update-index captures Implementation: block into entry"
  setup
  mkdir -p docs/adr
  cat > docs/adr/ADR-X.md <<'EOF'
# ADR X

Implementation:
  - PR: #42 — complete
  - PR: #43 — partial
EOF
  local mapping="docs/adr/ADR-X.md::adr"
  echo "$mapping" | "$DOC_TOOLS" build-index
  "$DOC_TOOLS" update-index docs/adr/ADR-X.md >/dev/null 2>&1
  local impl_count
  impl_count=$(jq '.docs["docs/adr/ADR-X.md"].implementation | length' docs/.doc-index.json)
  assert_eq "2" "$impl_count" "implementation array has 2 entries"
  local first
  first=$(jq -r '.docs["docs/adr/ADR-X.md"].implementation[0]' docs/.doc-index.json)
  assert_eq "PR: #42 — complete" "$first" "first impl entry preserved"
  teardown
}

# --- `tools` subcommand (Feature A: standalone install/uninstall/status) ---

test_tools_install_vendors_doc_tools_default_dest() {
  echo "test: tools install vendors doc-tools.sh into .github/scripts by default"
  setup
  set +e
  local output
  output=$("$DOC_TOOLS" tools install 2>&1)
  local exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_exists ".github/scripts/doc-tools.sh" "doc-tools.sh vendored at default dest"
  assert_true "vendored copy is executable" test -x ".github/scripts/doc-tools.sh"
  assert_contains "$output" "Installed doc-tools.sh" "install message"
  teardown
}

test_tools_install_custom_dest() {
  echo "test: tools install --dest <path> vendors to custom dest"
  setup
  set +e
  local output
  output=$("$DOC_TOOLS" tools install --dest scripts/vendor 2>&1)
  local exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_exists "scripts/vendor/doc-tools.sh" "doc-tools.sh at custom dest"
  assert_file_not_exists ".github/scripts/doc-tools.sh" "default dest NOT used"
  teardown
}

test_tools_install_with_helpers() {
  echo "test: tools install --with-helpers copies doc-pr-release helpers + RELEASE-NOTES.next/README.md"
  setup
  set +e
  local output
  output=$("$DOC_TOOLS" tools install --with-helpers 2>&1)
  local exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_exists ".github/scripts/doc-tools.sh" "doc-tools.sh vendored"
  assert_file_exists ".github/scripts/doc-pr-release/extract-context.sh" "helper installed"
  assert_file_exists ".github/scripts/doc-pr-release/update-pr-body.sh" "helper installed"
  assert_file_exists ".github/scripts/doc-pr-release/commit-and-push.sh" "helper installed"
  assert_file_exists "RELEASE-NOTES.next/README.md" "fragment spec installed"
  teardown
}

test_tools_install_without_helpers_default() {
  echo "test: tools install (default, no --with-helpers) does NOT install helpers"
  setup
  set +e
  "$DOC_TOOLS" tools install >/dev/null 2>&1
  set -e
  assert_file_exists ".github/scripts/doc-tools.sh" "doc-tools.sh vendored"
  assert_true "helpers dir NOT created" test ! -d ".github/scripts/doc-pr-release"
  assert_file_not_exists "RELEASE-NOTES.next/README.md" "fragment spec NOT created"
  teardown
}

test_tools_uninstall_removes_vendored_copy() {
  echo "test: tools uninstall removes vendored doc-tools.sh"
  setup
  "$DOC_TOOLS" tools install >/dev/null 2>&1
  assert_file_exists ".github/scripts/doc-tools.sh" "installed first"
  set +e
  local output
  output=$("$DOC_TOOLS" tools uninstall 2>&1)
  local exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_not_exists ".github/scripts/doc-tools.sh" "doc-tools.sh removed"
  assert_contains "$output" "Removed" "removal message"
  teardown
}

test_tools_uninstall_removes_unmodified_helpers() {
  echo "test: tools uninstall removes helper dir when files match plugin copy"
  setup
  "$DOC_TOOLS" tools install --with-helpers >/dev/null 2>&1
  assert_file_exists ".github/scripts/doc-pr-release/extract-context.sh" "installed"
  set +e
  "$DOC_TOOLS" tools uninstall >/dev/null 2>&1
  set -e
  assert_true "helpers dir removed (no local edits)" test ! -d ".github/scripts/doc-pr-release"
  teardown
}

test_tools_uninstall_keeps_modified_helpers() {
  echo "test: tools uninstall KEEPS helpers if they have local edits"
  setup
  "$DOC_TOOLS" tools install --with-helpers >/dev/null 2>&1
  echo "# locally modified" >> .github/scripts/doc-pr-release/extract-context.sh
  set +e
  local output
  output=$("$DOC_TOOLS" tools uninstall 2>&1)
  set -e
  assert_file_exists ".github/scripts/doc-pr-release/extract-context.sh" "modified helper preserved"
  assert_contains "$output" "Kept" "kept message shown"
  teardown
}

test_tools_uninstall_preserves_release_notes_next_readme() {
  echo "test: tools uninstall keeps an edited RELEASE-NOTES.next/README.md (only the plugin's own, alone, goes)"
  setup
  "$DOC_TOOLS" tools install --with-helpers >/dev/null 2>&1
  assert_file_exists "RELEASE-NOTES.next/README.md" "installed"
  echo "our release conventions" >> RELEASE-NOTES.next/README.md
  set +e
  "$DOC_TOOLS" tools uninstall >/dev/null 2>&1
  set -e
  assert_file_exists "RELEASE-NOTES.next/README.md" "an edited README is preserved on uninstall"
  teardown
}

test_tools_status_not_installed() {
  echo "test: tools status reports not-installed when nothing vendored"
  setup
  set +e
  local output
  output=$("$DOC_TOOLS" tools status 2>&1)
  local exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0 (read-only)"
  assert_contains "$output" "not installed" "reports not installed"
  teardown
}

test_tools_status_installed_matches_plugin() {
  echo "test: tools status reports matches-plugin when installed unmodified"
  setup
  "$DOC_TOOLS" tools install >/dev/null 2>&1
  set +e
  local output
  output=$("$DOC_TOOLS" tools status 2>&1)
  local exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_contains "$output" "matches plugin" "reports matches plugin"
  teardown
}

test_tools_status_reports_drift() {
  echo "test: tools status reports DRIFTED when vendored copy diverges"
  setup
  "$DOC_TOOLS" tools install >/dev/null 2>&1
  echo "# drifted" >> .github/scripts/doc-tools.sh
  set +e
  local output
  output=$("$DOC_TOOLS" tools status 2>&1)
  local exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_contains "$output" "DRIFTED" "reports drift"
  teardown
}

test_tools_helper_selects_directories() {
  # install.sh (install --ci) ships a helper directory only while an installed
  # workflow runs it: --helper <dir> is that selection, for install and uninstall.
  echo "test: tools install/uninstall --helper <dir> act on the named helper directories only"
  setup
  local output exit_code
  exit_code=0
  output=$("$DOC_TOOLS" tools install --helper doc-superpowers-steps 2>&1) || exit_code=$?
  assert_eq "0" "$exit_code" "install --helper doc-superpowers-steps exits 0"
  assert_true "step scripts installed, executable" test -x .github/scripts/doc-superpowers-steps/precheck.sh
  assert_true "producer helpers NOT installed" test ! -d .github/scripts/doc-pr-release
  assert_file_not_exists "RELEASE-NOTES.next/README.md" "no fragment spec without the doc-pr-release helpers"
  exit_code=0
  "$DOC_TOOLS" tools install --helper doc-pr-release --helper doc-superpowers-steps >/dev/null 2>&1 || exit_code=$?
  assert_eq "0" "$exit_code" "install --helper x2 exits 0"
  assert_true "producer helpers installed" test -x .github/scripts/doc-pr-release/extract-context.sh
  assert_file_exists "RELEASE-NOTES.next/README.md" "the fragment spec comes with the doc-pr-release helpers"
  exit_code=0
  "$DOC_TOOLS" tools uninstall --helper doc-pr-release >/dev/null 2>&1 || exit_code=$?
  assert_eq "0" "$exit_code" "uninstall --helper doc-pr-release exits 0"
  assert_true "producer helpers removed" test ! -d .github/scripts/doc-pr-release
  assert_true "step scripts kept" test -x .github/scripts/doc-superpowers-steps/precheck.sh
  assert_file_exists ".github/scripts/doc-tools.sh" "doc-tools.sh kept"
  exit_code=0
  output=$("$DOC_TOOLS" tools install --helper bogus 2>&1) || exit_code=$?
  assert_eq "2" "$exit_code" "an unknown helper directory is a usage error"
  exit_code=0
  output=$("$DOC_TOOLS" tools install --with-helpers --helper doc-pr-release 2>&1) || exit_code=$?
  assert_eq "2" "$exit_code" "--with-helpers and --helper are exclusive"
  teardown
}

test_tools_step_selects_step_scripts() {
  # install.sh (install --ci) vendors only the step scripts its workflows run:
  # --step <script> is that selection inside doc-superpowers-steps, for install
  # and uninstall, exactly as named.
  echo "test: tools install/uninstall --step <script> act on the named step scripts only"
  setup
  local output exit_code steps=.github/scripts/doc-superpowers-steps
  exit_code=0
  output=$("$DOC_TOOLS" tools install --step ledger-publish.sh --step freshness-check.sh 2>&1) || exit_code=$?
  assert_eq "0" "$exit_code" "install --step x2 exits 0"
  assert_eq "freshness-check.sh ledger-publish.sh" "$(cd "$steps" 2>/dev/null && echo *)" "exactly the named step scripts are vendored"
  assert_true "…executable" test -x "$steps/ledger-publish.sh"
  assert_contains "$output" "Installed 2 doc-superpowers-steps helpers → $steps/" "the report counts them"
  assert_file_exists ".github/scripts/doc-tools.sh" "doc-tools.sh is vendored with them"
  exit_code=0
  "$DOC_TOOLS" tools install --step prepare-agent >/dev/null 2>&1 || exit_code=$?
  assert_eq "0" "$exit_code" "a name without .sh is the script of that name"
  assert_true "…prepare-agent.sh is vendored" test -x "$steps/prepare-agent.sh"
  { echo "# a local edit" >> "$steps/freshness-check.sh"; } 2>/dev/null || true
  exit_code=0
  output=$("$DOC_TOOLS" tools uninstall --step prepare-agent.sh --step freshness-check.sh 2>&1) || exit_code=$?
  assert_eq "0" "$exit_code" "uninstall --step x2 exits 0"
  assert_file_not_exists "$steps/prepare-agent.sh" "an unmodified named step script is removed"
  assert_file_exists "$steps/freshness-check.sh" "an edited one is kept"
  assert_contains "$output" "Kept $steps/freshness-check.sh" "…and reported"
  assert_file_exists "$steps/ledger-publish.sh" "a step script not named stays"
  assert_file_exists ".github/scripts/doc-tools.sh" "doc-tools.sh stays"
  exit_code=0
  output=$("$DOC_TOOLS" tools install --step bogus.sh 2>&1) || exit_code=$?
  assert_eq "2" "$exit_code" "a step script the plugin does not ship is a usage error"
  exit_code=0
  output=$("$DOC_TOOLS" tools install --step ../doc-tools.sh 2>&1) || exit_code=$?
  assert_eq "2" "$exit_code" "…and so is a path"
  exit_code=0
  output=$("$DOC_TOOLS" tools install --with-helpers --step prepare-agent.sh 2>&1) || exit_code=$?
  assert_eq "2" "$exit_code" "--with-helpers and --step are exclusive"
  exit_code=0
  output=$("$DOC_TOOLS" tools install --helper doc-superpowers-steps --step prepare-agent.sh 2>&1) || exit_code=$?
  assert_eq "2" "$exit_code" "--helper doc-superpowers-steps (the whole set) and --step are exclusive"
  teardown
}

test_tools_refuses_symlinked_parent() {
  # _tmp_beside refused a symlinked target; a symlinked directory on the way
  # (a committed .github/scripts -> elsewhere) sent the copy, or the removal,
  # through the link.
  echo "test: tools install/uninstall refuse a symlinked directory on the way (nothing written or removed through it)"
  setup
  local outside exit_code output
  outside=$(mktemp -d "$SUITE_TMP/outside.XXXXXX")
  mkdir -p .github
  ln -s "$outside" .github/scripts
  exit_code=0
  output=$("$DOC_TOOLS" tools install --with-helpers 2>&1) || exit_code=$?
  assert_eq "1" "$exit_code" "install exits 1"
  assert_contains "$output" "symbolic link" "says why"
  assert_eq "" "$(ls -A "$outside")" "nothing written through the link"
  cp "$SCRIPT_DIR/doc-tools.sh" "$outside/doc-tools.sh"
  exit_code=0
  output=$("$DOC_TOOLS" tools uninstall 2>&1) || exit_code=$?
  assert_eq "1" "$exit_code" "uninstall exits 1"
  assert_file_exists "$outside/doc-tools.sh" "nothing removed through the link"
  teardown
}

test_tools_install_unknown_flag_errors() {
  echo "test: tools install --bogus errors"
  setup
  set +e
  local output
  output=$("$DOC_TOOLS" tools install --bogus 2>&1)
  local exit_code=$?
  set -e
  assert_eq "2" "$exit_code" "exits 2"
  assert_contains "$output" "Unknown option" "clear error"
  teardown
}

# --- Doc-path key normalization (add-entry and siblings) ---
#
# The doc-index is keyed by working-tree-relative paths; every other consumer
# (update-index, check-freshness, the CI freshness check, the merge driver) looks
# entries up by that key. A non-relative key can be written but never found, so
# these commands must normalize it or refuse it — never write it silently.
#
# `$PWD` is used for the "absolute, inside the repo" cases on purpose: on macOS
# mktemp -d returns a /var/... path that symlinks to /private/var/..., so these
# also cover physical (symlink-resolving) path comparison.

test_add_entry_accepts_relative_path() {
  echo "test: add-entry accepts the documented relative form (control)"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  echo "# design" > docs/design.md
  set +e
  local output
  output=$(echo "docs/design.md:src/:design" | "$DOC_TOOLS" add-entry 2>&1)
  local exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0 for relative path"
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs | has("docs/design.md")' "true" "relative key stored verbatim"
  assert_contains "$output" "Added 1 entry" "reports the add"
  teardown
}

test_add_entry_normalizes_absolute_path_inside_repo() {
  echo "test: add-entry rewrites an absolute in-tree path to a relative key"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  echo "# design" > docs/design.md
  set +e
  local output
  output=$(echo "$PWD/docs/design.md:src/:design" | "$DOC_TOOLS" add-entry 2>&1)
  local exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs | has("docs/design.md")' "true" "stored under the relative key"
  local keys
  keys=$(echo "$json" | jq -r '.docs | keys[]')
  assert_not_contains "$keys" "$PWD" "no absolute key written"
  assert_contains "$output" "docs/design.md" "reports the normalized path"
  teardown
}

test_add_entry_rejects_path_outside_repo() {
  echo "test: add-entry rejects an out-of-tree path loudly and writes nothing"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local before
  before=$(jq -S '.docs' docs/.doc-index.json)
  set +e
  local output
  output=$(echo "/etc/hosts:src/:design" | "$DOC_TOOLS" add-entry 2>&1)
  local exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits non-zero"
  assert_contains "$output" "outside the working directory" "explains why"
  local after
  after=$(jq -S '.docs' docs/.doc-index.json)
  assert_eq "$before" "$after" "index docs unchanged"
  teardown
}

test_add_entry_mixed_batch_applies_valid_and_fails() {
  echo "test: add-entry applies valid lines, rejects invalid, still exits non-zero"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  echo "# design" > docs/design.md
  set +e
  local output
  output=$(printf '%s\n%s\n' "/etc/hosts:src/:design" "docs/design.md:src/:design" \
    | "$DOC_TOOLS" add-entry 2>&1)
  local exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits non-zero because one line was invalid"
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs | has("docs/design.md")' "true" "valid line still applied"
  assert_contains "$output" "Rejected 1 invalid mapping line" "reports the rejection"
  teardown
}

test_add_entry_reports_added_paths() {
  echo "test: add-entry enumerates what it added (no dangling colon)"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  echo "# design" > docs/design.md
  set +e
  local output
  output=$(echo "docs/design.md:src/:design" | "$DOC_TOOLS" add-entry 2>&1)
  set -e
  assert_contains "$output" "  docs/design.md" "lists the added path"
  # Nothing added => no trailing colon promising a list that never comes.
  set +e
  local none
  none=$(echo "/etc/hosts:src/:design" | "$DOC_TOOLS" add-entry 2>&1)
  set -e
  assert_contains "$none" "Added 0 entries" "reports a zero count"
  assert_not_contains "$none" "Added 0 entries:" "no dangling colon when nothing added"
  teardown
}

test_add_entry_normalizes_dot_segments() {
  echo "test: add-entry collapses ./ and ../ segments into the canonical key"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  echo "# design" > docs/design.md
  set +e
  echo "./docs/design.md:src/:design" | "$DOC_TOOLS" add-entry >/dev/null 2>&1
  local exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs | has("docs/design.md")' "true" "./ collapsed to canonical key"
  assert_json_field "$json" '.docs | has("./docs/design.md")' "false" "no ./-prefixed duplicate key"
  teardown
}

test_add_entry_preserves_dots_in_filenames() {
  echo "test: add-entry does not mangle dots that are not path segments"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  mkdir -p docs/v1.2
  echo "# notes" > docs/v1.2/notes.md
  set +e
  echo "docs/v1.2/notes.md:src/:design" | "$DOC_TOOLS" add-entry >/dev/null 2>&1
  local exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs | has("docs/v1.2/notes.md")' "true" "dotted filename preserved"
  teardown
}

test_build_index_rejects_path_outside_repo() {
  echo "test: build-index aborts on an out-of-tree path without writing a partial index"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local before
  before=$(cat docs/.doc-index.json)
  set +e
  local output
  # --force: the index exists, and without it build-index refuses before it
  # ever reads a line; this test is about the invalid line.
  output=$(printf '%s\n%s\n' "docs/architecture.md:src/:architecture" "/etc/hosts:src/:design" \
    | "$DOC_TOOLS" build-index --force 2>&1)
  local exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits non-zero"
  assert_contains "$output" "index NOT written" "says the index was left alone"
  local after
  after=$(cat docs/.doc-index.json)
  assert_eq "$before" "$after" "pre-existing index untouched"
  teardown
}

test_build_index_normalizes_absolute_path_inside_repo() {
  echo "test: build-index rewrites an absolute in-tree path to a relative key"
  setup
  echo "$PWD/docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs | has("docs/architecture.md")' "true" "stored under the relative key"
  local keys
  keys=$(echo "$json" | jq -r '.docs | keys[]')
  assert_not_contains "$keys" "$PWD" "no absolute key written"
  teardown
}

test_update_index_accepts_absolute_path_inside_repo() {
  echo "test: update-index resolves an absolute in-tree path to its entry"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  set +e
  local output
  output=$("$DOC_TOOLS" update-index "$PWD/docs/architecture.md" 2>&1)
  local exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_contains "$output" "Refreshed 1 entry" "refreshed the entry"
  teardown
}

test_remove_entry_accepts_absolute_path_inside_repo() {
  echo "test: remove-entry removes via an absolute in-tree path (was a silent no-op)"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  set +e
  local output
  output=$("$DOC_TOOLS" remove-entry "$PWD/docs/architecture.md" 2>&1)
  local exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_contains "$output" "Removed 1 entry" "actually removed it"
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs | has("docs/architecture.md")' "false" "entry gone"
  teardown
}

test_remove_entry_rejects_path_outside_repo() {
  echo "test: remove-entry rejects an out-of-tree path"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  set +e
  "$DOC_TOOLS" remove-entry /etc/hosts >/dev/null 2>&1
  local exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits non-zero"
  teardown
}

test_remove_entry_missing_relative_path_still_skips() {
  echo "test: remove-entry still SKIPs a valid-but-absent relative path (exit 0)"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  set +e
  local output
  output=$("$DOC_TOOLS" remove-entry docs/nope.md 2>&1)
  local exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0 — unchanged behaviour"
  assert_contains "$output" "SKIP" "reports the skip"
  teardown
}

test_deprecate_entry_normalizes_paths_and_superseded_by() {
  echo "test: deprecate-entry normalizes both the target and --superseded-by"
  setup
  echo "# design" > docs/design.md
  printf '%s\n%s\n' "docs/architecture.md:src/:architecture" "docs/design.md:src/:design" \
    | "$DOC_TOOLS" build-index
  set +e
  local exit_code
  "$DOC_TOOLS" deprecate-entry --superseded-by "$PWD/docs/design.md" \
    "$PWD/docs/architecture.md" >/dev/null 2>&1
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/architecture.md"].status' "deprecated" "target deprecated"
  assert_json_field "$json" '.docs["docs/architecture.md"].superseded_by' "docs/design.md" \
    "superseded_by stored as a relative key"
  teardown
}

test_status_accepts_absolute_path_inside_repo() {
  echo "test: status resolves an absolute in-tree path to its entry"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  set +e
  local output
  output=$("$DOC_TOOLS" status "$PWD/docs/architecture.md" 2>&1)
  local exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_contains "$output" "docs/architecture.md" "reports the relative path"
  teardown
}

# --- move-entry: re-key without metadata loss ---------------------------------
#
# Two harness properties make the obvious assertions here VACUOUS, and both are
# worked around deliberately below:
#
#   1. iso_now() has 1-second resolution, so two writes in the same second
#      produce byte-identical last_verified / generated_at strings. An assertion
#      that a stamp was "preserved" therefore passes against an implementation
#      that re-stamps it, and an assertion that generated_at CHANGED fails
#      spuriously without a sleep. (test_update_index_updates_generated_at
#      already carries a sleep 1 for exactly this reason.)
#   2. A pure `git mv` leaves file content — and so the content hash —
#      unchanged, and a fixture with no second commit leaves code_commit
#      unchanged. So "preserved" passes against re-derivation there too.
#
# Preservation is therefore asserted against injected SENTINEL values that no
# re-deriving implementation could reproduce, and the hash assertion is made
# after mutating the file so a recomputed hash necessarily differs.

# Inject a code_commit / last_verified pair that cannot arise from re-derivation.
# Writes through a temp file inside $TEST_DIR (never /tmp) so the two CI matrix
# legs cannot race on a shared path.
_mv_inject_sentinels() {
  local key="$1"
  jq --arg k "$key" \
    '.docs[$k].code_commit = "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"
    | .docs[$k].last_verified = "2020-01-01T00:00:00Z"' \
    docs/.doc-index.json > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
}

test_move_entry_preserves_all_metadata() {
  echo "test: move-entry re-keys an entry and preserves code_refs/code_commit/last_verified"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  _mv_inject_sentinels "docs/architecture.md"
  local old_hash
  old_hash=$(jq -r '.docs["docs/architecture.md"].content_hash' docs/.doc-index.json)
  # `implementation` is named in the issue's loss table as a field the
  # remove-entry + add-entry path drops, so assert it explicitly rather than
  # leaning on the generic unknown-field test.
  jq '.docs["docs/architecture.md"].implementation = ["ADR-001 (shipped)"]' \
    docs/.doc-index.json > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json

  git mv docs/architecture.md docs/arch-renamed.md
  # Mutate content so a recomputed hash necessarily DIFFERS from the stored one.
  echo "renamed and edited" >> docs/arch-renamed.md

  local report
  report=$("$DOC_TOOLS" move-entry docs/architecture.md docs/arch-renamed.md 2>&1)

  local json
  json=$(cat docs/.doc-index.json)
  # `.docs["absent"]` is null, which is ALSO what a destroyed .docs map yields —
  # so assert has()==false plus the surviving entry count.
  assert_json_field "$json" '.docs | has("docs/architecture.md")' "false" "old key is gone"
  assert_json_field "$json" '.docs | length' "1" "entry count unchanged (nothing else dropped)"
  assert_json_field "$json" '.docs["docs/arch-renamed.md"].code_refs[0]' "src/" "code_refs preserved"
  assert_json_field "$json" '.docs["docs/arch-renamed.md"].code_commit' \
    "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef" "code_commit preserved, not re-queried"
  assert_json_field "$json" '.docs["docs/arch-renamed.md"].last_verified' \
    "2020-01-01T00:00:00Z" "last_verified preserved, not re-stamped"
  assert_json_field "$json" '.docs["docs/arch-renamed.md"].doc_type' "architecture" "doc_type preserved"
  assert_json_field "$json" '.docs["docs/arch-renamed.md"].implementation[0]' "ADR-001 (shipped)" \
    "implementation array preserved (the field add-entry drops entirely)"
  assert_json_field "$json" '.docs["docs/arch-renamed.md"].content_hash' \
    "sha256:$(hash_file docs/arch-renamed.md)" "content_hash recomputed at new path"
  local new_hash
  new_hash=$(echo "$json" | jq -r '.docs["docs/arch-renamed.md"].content_hash')
  if [ "$new_hash" = "$old_hash" ]; then
    assert_eq "differs" "identical" "recomputed hash actually differs from the stored one"
  else
    assert_eq "differs" "differs" "recomputed hash actually differs from the stored one"
  fi
  # The success report was otherwise unasserted — renaming it to anything left the
  # suite green. Includes the `->` arrow, which is deliberately ASCII.
  assert_contains "$report" "docs/architecture.md -> docs/arch-renamed.md" \
    "reports the old -> new rename"
  teardown
}

test_move_entry_preserves_unknown_fields() {
  echo "test: move-entry carries a field the implementation has never heard of"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  jq '.docs["docs/architecture.md"].future_field = "keep-me"' docs/.doc-index.json \
    > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
  git mv docs/architecture.md docs/arch-renamed.md
  "$DOC_TOOLS" move-entry docs/architecture.md docs/arch-renamed.md 2>/dev/null
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/arch-renamed.md"].future_field' "keep-me" \
    "unknown field survives the move (entry carried wholesale, not field-by-field)"
  teardown
}

test_move_entry_preserves_key_position() {
  echo "test: move-entry re-keys in position rather than appending"
  setup
  echo "# W" > docs/workflows.md
  echo "# G" > docs/guide.md
  git add -A && git commit -m "more docs" --quiet
  printf 'docs/architecture.md:src/:architecture\ndocs/workflows.md:src/:workflows\ndocs/guide.md:src/:guide\n' \
    | "$DOC_TOOLS" build-index
  git mv docs/workflows.md docs/flows.md
  "$DOC_TOOLS" move-entry docs/workflows.md docs/flows.md 2>/dev/null
  local second
  second=$(jq -r '.docs | keys_unsorted | .[1]' docs/.doc-index.json)
  assert_eq "docs/flows.md" "$second" "moved entry stays at index 1, not appended last"
  teardown
}

test_move_entry_status_deprecated_survives() {
  echo "test: move-entry preserves a deprecated status and superseded_by"
  setup
  echo "# W" > docs/workflows.md
  git add -A && git commit -m "add workflows" --quiet
  printf 'docs/architecture.md:src/:architecture\ndocs/workflows.md:src/:workflows\n' \
    | "$DOC_TOOLS" build-index
  "$DOC_TOOLS" deprecate-entry --superseded-by docs/workflows.md docs/architecture.md 2>/dev/null
  git mv docs/architecture.md docs/arch-old.md
  "$DOC_TOOLS" move-entry docs/architecture.md docs/arch-old.md 2>/dev/null
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/arch-old.md"].status' "deprecated" \
    "status stays deprecated (not reset to current the way add-entry would)"
  assert_json_field "$json" '.docs["docs/arch-old.md"].superseded_by' "docs/workflows.md" \
    "superseded_by preserved"
  teardown
}

test_move_entry_bumps_generated_at() {
  echo "test: move-entry bumps top-level generated_at"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local before
  before=$(jq -r '.generated_at' docs/.doc-index.json)
  # Required, not defensive: iso_now() is 1-second resolution, so without this
  # the two stamps are identical and the assertion fails spuriously.
  sleep 1
  git mv docs/architecture.md docs/arch-renamed.md
  "$DOC_TOOLS" move-entry docs/architecture.md docs/arch-renamed.md 2>/dev/null
  local after
  after=$(jq -r '.generated_at' docs/.doc-index.json)
  if [ "$before" = "$after" ]; then
    assert_eq "bumped" "unchanged" "generated_at bumped"
  else
    assert_eq "bumped" "bumped" "generated_at bumped"
  fi
  teardown
}

test_move_entry_requires_two_args() {
  echo "test: move-entry requires exactly two arguments"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local output exit_code
  set +e
  output=$("$DOC_TOOLS" move-entry 2>&1)
  exit_code=$?
  set -e
  assert_eq "2" "$exit_code" "exits 2 (usage error) with no arguments"
  assert_contains "$output" "requires exactly two arguments" "stderr explains the arity"
  set +e
  output=$("$DOC_TOOLS" move-entry docs/architecture.md 2>&1)
  exit_code=$?
  set -e
  assert_eq "2" "$exit_code" "exits 2 (usage error) with one argument"
  assert_contains "$output" "two arguments" "stderr explains the arity"
  teardown
}

test_move_entry_unknown_old_path_errors() {
  echo "test: move-entry errors when the old path is not in the index"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  cp docs/.doc-index.json docs/.idx.before
  # Required for the cmp below to mean anything: iso_now() is 1-second
  # resolution, so a verb that writes the index and THEN errors produces a
  # byte-identical file within the same second and cmp passes anyway.
  sleep 1
  echo "# N" > docs/nope.md
  local output exit_code
  set +e
  output=$("$DOC_TOOLS" move-entry docs/absent.md docs/nope.md 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits 1"
  assert_contains "$output" "not found in index" "stderr explains why"
  assert_exit_code 0 "index not mutated" cmp -s docs/.idx.before docs/.doc-index.json
  teardown
}

test_move_entry_refuses_existing_target() {
  echo "test: move-entry refuses to overwrite an existing index entry"
  setup
  echo "# W" > docs/workflows.md
  git add -A && git commit -m "add workflows" --quiet
  printf 'docs/architecture.md:src/:architecture\ndocs/workflows.md:src/:workflows\n' \
    | "$DOC_TOOLS" build-index
  cp docs/.doc-index.json docs/.idx.before
  # Required for the cmp below to mean anything: iso_now() is 1-second
  # resolution, so a verb that writes the index and THEN errors produces a
  # byte-identical file within the same second and cmp passes anyway.
  sleep 1
  local output exit_code
  set +e
  output=$("$DOC_TOOLS" move-entry docs/architecture.md docs/workflows.md 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits 1"
  assert_contains "$output" "already in the index" "stderr explains why"
  assert_exit_code 0 "index not mutated" cmp -s docs/.idx.before docs/.doc-index.json
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs | length' "2" "both entries still present"
  teardown
}

test_move_entry_requires_new_file_on_disk() {
  echo "test: move-entry refuses a new path with no file on disk"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  cp docs/.doc-index.json docs/.idx.before
  # Required for the cmp below to mean anything: iso_now() is 1-second
  # resolution, so a verb that writes the index and THEN errors produces a
  # byte-identical file within the same second and cmp passes anyway.
  sleep 1
  local output exit_code
  set +e
  output=$("$DOC_TOOLS" move-entry docs/architecture.md docs/typo-never-created.md 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits 1"
  assert_contains "$output" "does not exist on disk" "stderr explains why"
  assert_exit_code 0 "index not mutated" cmp -s docs/.idx.before docs/.doc-index.json
  teardown
}

test_move_entry_same_path_is_noop() {
  echo "test: move-entry with identical paths is a no-op and writes nothing"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  cp docs/.doc-index.json docs/.idx.before
  sleep 1
  local output exit_code
  set +e
  output=$("$DOC_TOOLS" move-entry docs/architecture.md docs/architecture.md 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0 (idempotent re-runs must not fail)"
  assert_contains "$output" "SKIP" "reports a skip"
  # Byte-identity is the load-bearing assertion: an implementation that bumps
  # generated_at on a no-op passes the exit-code check and fails this.
  assert_exit_code 0 "index file is byte-identical (not even a generated_at bump)" \
    cmp -s docs/.idx.before docs/.doc-index.json
  teardown
}

test_move_entry_warns_when_old_file_remains() {
  echo "test: move-entry warns but proceeds when the old file is still on disk"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  cp docs/architecture.md docs/arch-copy.md
  local output exit_code
  set +e
  output=$("$DOC_TOOLS" move-entry docs/architecture.md docs/arch-copy.md 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0 — a partially-staged git mv must not be refused"
  assert_contains "$output" "still exists on disk" "warns about the orphaned file"
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs | has("docs/arch-copy.md")' "true" "the move still happened"
  teardown
}

test_move_entry_normalizes_absolute_paths() {
  echo "test: move-entry accepts absolute in-tree paths and rejects out-of-tree ones"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  git mv docs/architecture.md docs/arch-renamed.md
  local exit_code
  set +e
  "$DOC_TOOLS" move-entry "$PWD/docs/architecture.md" "$PWD/docs/arch-renamed.md" >/dev/null 2>&1
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "absolute in-tree paths accepted"
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs | has("docs/arch-renamed.md")' "true" \
    "stored under the relative key, not the absolute one"

  local outside
  outside=$(harness_mktemp_d outside)
  echo "# O" > "$outside/outside.md"
  set +e
  "$DOC_TOOLS" move-entry docs/arch-renamed.md "$outside/outside.md" >/dev/null 2>&1
  exit_code=$?
  set -e
  rm -rf "$outside"
  assert_eq "1" "$exit_code" "out-of-tree new path rejected"
  teardown
}

test_move_entry_repoints_references() {
  echo "test: move-entry repoints other entries' replaces/superseded_by"
  setup
  echo "# W" > docs/workflows.md
  git add -A && git commit -m "add workflows" --quiet
  printf 'docs/architecture.md:src/:architecture\ndocs/workflows.md:src/:workflows\n' \
    | "$DOC_TOOLS" build-index
  # superseded_by via the real verb; replaces has no writing verb, so set it directly.
  "$DOC_TOOLS" deprecate-entry --superseded-by docs/architecture.md docs/workflows.md 2>/dev/null
  jq '.docs["docs/workflows.md"].replaces = "docs/architecture.md"' docs/.doc-index.json \
    > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
  git mv docs/architecture.md docs/arch-renamed.md
  "$DOC_TOOLS" move-entry docs/architecture.md docs/arch-renamed.md 2>/dev/null
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/workflows.md"].superseded_by' "docs/arch-renamed.md" \
    "sibling superseded_by repointed (no dangling key)"
  assert_json_field "$json" '.docs["docs/workflows.md"].replaces' "docs/arch-renamed.md" \
    "sibling replaces repointed"
  teardown
}

# GH #22: a rename must also repoint every OTHER entry's code_refs that named the
# moved doc, carrying its code_oids key (a rename keeps the blob), so the citing
# doc neither dangles nor changes verdict.
test_move_entry_repoints_code_refs() {
  echo "test: move-entry repoints other entries' code_refs + code_oids and keeps their verdict (GH #22)"
  setup
  echo "# W" > docs/workflows.md
  git add -A && git commit -m "add workflows" --quiet
  printf 'docs/architecture.md:src/:architecture\ndocs/workflows.md:docs/architecture.md,src/:workflows\n' \
    | "$DOC_TOOLS" build-index 2>/dev/null
  "$DOC_TOOLS" update-index docs/workflows.md >/dev/null 2>&1
  local oid before
  oid=$(jq -r '.docs["docs/workflows.md"].code_oids["docs/architecture.md"]' docs/.doc-index.json)
  before=$("$DOC_TOOLS" status docs/workflows.md 2>/dev/null | jq -r '.status')
  git mv docs/architecture.md docs/arch-renamed.md
  git commit -m "rename" --quiet
  local report
  report=$("$DOC_TOOLS" move-entry docs/architecture.md docs/arch-renamed.md 2>&1)
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/workflows.md"].code_refs | join(",")' \
    "docs/arch-renamed.md,src/" "code_refs repointed in place (order kept)"
  assert_json_field "$json" '.docs["docs/workflows.md"].code_oids | has("docs/architecture.md")' \
    "false" "the old code_oids key is gone"
  assert_json_field "$json" '.docs["docs/workflows.md"].code_oids["docs/arch-renamed.md"]' \
    "$oid" "the moved ref keeps its recorded object id"
  assert_contains "$report" "code_refs/code_oids now name the new path" "reports the code_refs repoint"
  assert_contains "$report" "docs/workflows.md" "names the repointed entry"
  assert_eq "current" "$before" "fixture: the citing doc read current before the move"
  assert_json_field "$("$DOC_TOOLS" status docs/workflows.md 2>/dev/null)" '.status' "current" \
    "the citing doc still reads current after a pure rename (no dangling, missing ref)"
  teardown
}

test_move_entry_code_refs_no_duplicate() {
  echo "test: move-entry does not duplicate a code_ref already naming the new path; that ref's own id wins (GH #22)"
  setup
  echo "# W" > docs/workflows.md
  echo "# N" > docs/arch-renamed.md
  git add -A && git commit -m "add" --quiet
  printf 'docs/architecture.md:src/:architecture\ndocs/workflows.md:docs/architecture.md,src/,docs/arch-renamed.md:workflows\n' \
    | "$DOC_TOOLS" build-index 2>/dev/null
  jq '.docs["docs/workflows.md"].code_oids["docs/architecture.md"] = "1111111111111111111111111111111111111111"
      | .docs["docs/workflows.md"].code_oids["docs/arch-renamed.md"] = "2222222222222222222222222222222222222222"' \
    docs/.doc-index.json > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
  rm docs/arch-renamed.md
  git mv docs/architecture.md docs/arch-renamed.md
  "$DOC_TOOLS" move-entry docs/architecture.md docs/arch-renamed.md >/dev/null 2>&1
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/workflows.md"].code_refs | join(",")' \
    "src/,docs/arch-renamed.md" "the moved ref collapses into the list's own copy of the new path"
  assert_json_field "$json" '.docs["docs/workflows.md"].code_oids["docs/arch-renamed.md"]' \
    "2222222222222222222222222222222222222222" "the entry's own id for the new path wins"
  assert_json_field "$json" '.docs["docs/workflows.md"].code_oids | keys | length' "2" \
    "code_oids holds exactly the two remaining refs"
  teardown
}

test_move_entry_code_oids_own_id_wins_in_either_order() {
  echo "test: move-entry keeps the entry's own id for the new path whichever code_oids key comes first (GH #22)"
  setup
  echo "# W" > docs/workflows.md
  echo "# N" > docs/arch-renamed.md
  git add -A && git commit -m "add" --quiet
  printf 'docs/architecture.md:src/:architecture\ndocs/workflows.md:docs/arch-renamed.md,docs/architecture.md:workflows\n' \
    | "$DOC_TOOLS" build-index 2>/dev/null
  # The new path's own key first, the moved one second: the reverse of the
  # order test_move_entry_code_refs_no_duplicate builds.
  jq '.docs["docs/workflows.md"].code_oids = {"docs/arch-renamed.md": "2222222222222222222222222222222222222222",
                                              "docs/architecture.md": "1111111111111111111111111111111111111111"}' \
    docs/.doc-index.json > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
  rm docs/arch-renamed.md
  git mv docs/architecture.md docs/arch-renamed.md
  "$DOC_TOOLS" move-entry docs/architecture.md docs/arch-renamed.md >/dev/null 2>&1
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/workflows.md"].code_refs | join(",")' \
    "docs/arch-renamed.md" "one copy of the new path"
  assert_json_field "$json" '.docs["docs/workflows.md"].code_oids | to_entries | map("\(.key)=\(.value)") | join(",")' \
    "docs/arch-renamed.md=2222222222222222222222222222222222222222" "the own id wins, no stray key"
  teardown
}

test_move_entry_code_refs_keeps_an_existing_duplicate() {
  echo "test: move-entry leaves a duplicate of a ref it did not move alone (GH #22)"
  setup
  echo "# W" > docs/workflows.md
  git add -A && git commit -m "add" --quiet
  printf 'docs/architecture.md:src/:architecture\ndocs/workflows.md:docs/architecture.md:workflows\n' \
    | "$DOC_TOOLS" build-index 2>/dev/null
  jq '.docs["docs/workflows.md"].code_refs = ["src/", "src/", "docs/architecture.md"]' \
    docs/.doc-index.json > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
  git mv docs/architecture.md docs/arch-renamed.md
  "$DOC_TOOLS" move-entry docs/architecture.md docs/arch-renamed.md >/dev/null 2>&1
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/workflows.md"].code_refs | join(",")' \
    "src/,src/,docs/arch-renamed.md" "only the moved ref changes"
  teardown
}

test_move_entry_stdin_reports_code_refs_repoint() {
  echo "test: move-entry --stdin reports each entry whose code_refs or code_oids it repointed (GH #22)"
  setup
  echo "# W" > docs/workflows.md
  echo "# G" > docs/guide.md
  git add -A && git commit -m "add" --quiet
  printf 'docs/architecture.md:src/:architecture\ndocs/workflows.md:docs/architecture.md:workflows\ndocs/guide.md:src/:guide\n' \
    | "$DOC_TOOLS" build-index 2>/dev/null
  # guide.md holds a code_oids key for the moved path without citing it: the
  # key still moves, and the entry is still reported.
  jq '.docs["docs/guide.md"].code_oids["docs/architecture.md"] = "3333333333333333333333333333333333333333"' \
    docs/.doc-index.json > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
  git mv docs/architecture.md docs/arch-renamed.md
  local report
  report=$(printf 'docs/architecture.md\tdocs/arch-renamed.md\n' | "$DOC_TOOLS" move-entry --stdin 2>&1)
  assert_contains "$report" "code_refs/code_oids now name the new path" "reports the repoint"
  assert_contains "$report" "docs/workflows.md" "names the entry citing the moved path"
  assert_contains "$report" "docs/guide.md" "names the entry holding only a code_oids key for it"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/guide.md"].code_oids | has("docs/arch-renamed.md")' \
    "true" "that key moved"
  teardown
}

test_move_entry_stdin_chain_repoints_code_refs_once() {
  echo "test: move-entry --stdin chain a->b, b->c maps each cited path once (GH #22)"
  setup
  echo "# B" > docs/b.md
  echo "# W" > docs/workflows.md
  git add -A && git commit -m "add" --quiet
  printf 'docs/architecture.md:src/:architecture\ndocs/b.md:src/:guide\ndocs/workflows.md:docs/architecture.md,docs/b.md:workflows\n' \
    | "$DOC_TOOLS" build-index 2>/dev/null
  jq '.docs["docs/workflows.md"].code_oids["docs/architecture.md"] = "aaaa000000000000000000000000000000000000"
      | .docs["docs/workflows.md"].code_oids["docs/b.md"] = "bbbb000000000000000000000000000000000000"' \
    docs/.doc-index.json > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
  git mv docs/b.md docs/c.md
  git mv docs/architecture.md docs/b.md
  printf 'docs/architecture.md\tdocs/b.md\ndocs/b.md\tdocs/c.md\n' | "$DOC_TOOLS" move-entry --stdin >/dev/null 2>&1
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/workflows.md"].code_refs | join(",")' "docs/b.md,docs/c.md" \
    "a -> b and b -> c, each once"
  assert_json_field "$json" '.docs["docs/workflows.md"].code_oids["docs/b.md"]' \
    "aaaa000000000000000000000000000000000000" "a's id travels to b"
  assert_json_field "$json" '.docs["docs/workflows.md"].code_oids["docs/c.md"]' \
    "bbbb000000000000000000000000000000000000" "b's id travels to c"
  teardown
}

test_move_entry_repoints_legacy_code_refs() {
  echo "test: move-entry repoints a pre-v3 entry's code_refs without inventing code_oids (GH #22)"
  setup
  echo "# W" > docs/workflows.md
  git add -A && git commit -m "add" --quiet
  printf 'docs/architecture.md:src/:architecture\ndocs/workflows.md:docs/architecture.md:workflows\n' \
    | "$DOC_TOOLS" build-index 2>/dev/null
  jq 'del(.docs["docs/workflows.md"].code_oids)' docs/.doc-index.json > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
  git mv docs/architecture.md docs/arch-renamed.md
  "$DOC_TOOLS" move-entry docs/architecture.md docs/arch-renamed.md >/dev/null 2>&1
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/workflows.md"].code_refs | join(",")' "docs/arch-renamed.md" "legacy code_refs repointed"
  assert_json_field "$json" '.docs["docs/workflows.md"] | has("code_oids")' "false" "no code_oids invented"
  teardown
}

# _mv_att_fixture: docs/workflows.md cites docs/architecture.md and src/, is
# re-baselined, and then written by hand as attested on the doc it cites;
# docs/guide.md cites src/ only, with no attested. Leaves the cwd in the fixture.
_mv_att_fixture() {
  setup
  echo "# W" > docs/workflows.md
  echo "# G" > docs/guide.md
  git add -A && git commit -m "add" --quiet
  printf 'docs/architecture.md:src/:architecture\ndocs/workflows.md:docs/architecture.md,src/:workflows\ndocs/guide.md:src/:guide\n' \
    | "$DOC_TOOLS" build-index 2>/dev/null
  "$DOC_TOOLS" update-index docs/workflows.md >/dev/null 2>&1
  jq '.docs["docs/workflows.md"] |= (.attested = {reason: "a cited page was renamed", at: .last_verified,
        content_hash: .content_hash,
        refs: {"docs/architecture.md": {from: "1111111111111111111111111111111111111111",
                                        to: .code_oids["docs/architecture.md"]}}})' \
    docs/.doc-index.json > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
}

# _mv_att_check <label> <before-json>: after the move of docs/architecture.md
# to docs/arch-renamed.md, workflows.md's attested.refs key followed the
# code_oids key with the same {from, to}, the object is still in force, and no
# entry gained an attested it did not have.
_mv_att_check() {
  local label="$1" before="$2" json out want
  json=$(cat docs/.doc-index.json)
  want=$(printf '%s' "$before" | jq -c '.docs["docs/workflows.md"].attested.refs["docs/architecture.md"]')
  assert_json_field "$json" '.docs["docs/workflows.md"].attested.refs | keys | join(",")' \
    "docs/arch-renamed.md" "$label: the attested ref key names the new path, the old one is gone"
  assert_json_field "$json" '.docs["docs/workflows.md"].attested.refs["docs/arch-renamed.md"] | tojson' \
    "$want" "$label: the moved ref keeps its {from, to}"
  assert_json_field "$json" '.docs["docs/workflows.md"].attested.refs["docs/arch-renamed.md"].to == .docs["docs/workflows.md"].code_oids["docs/arch-renamed.md"]' \
    "true" "$label: to still equals the repointed code_oids id"
  assert_json_field "$json" '[.docs[] | select(has("attested"))] | length' "1" \
    "$label: no entry without attested gained one"
  assert_eq "$(printf '%s' "$before" | jq -c '.docs["docs/guide.md"]')" \
    "$(printf '%s' "$json" | jq -c '.docs["docs/guide.md"]')" "$label: an entry with no attested is unchanged"
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" '.docs["docs/workflows.md"].attested.reason' "a cited page was renamed" \
    "$label: check-freshness still reports the attested in force"
  assert_json_field "$out" '.docs["docs/workflows.md"].attested.refs | map(.ref) | join(",")' \
    "docs/arch-renamed.md" "$label: under the new ref path"
}

test_move_entry_repoints_attested_refs() {
  echo "test: move-entry repoints attested.refs keys as it repoints code_oids keys, in both forms"
  local before
  _mv_att_fixture
  before=$(cat docs/.doc-index.json)
  git mv docs/architecture.md docs/arch-renamed.md
  git commit -m "rename" --quiet
  "$DOC_TOOLS" move-entry docs/architecture.md docs/arch-renamed.md >/dev/null 2>&1
  _mv_att_check "positional" "$before"
  teardown

  _mv_att_fixture
  before=$(cat docs/.doc-index.json)
  git mv docs/architecture.md docs/arch-renamed.md
  git commit -m "rename" --quiet
  printf 'docs/architecture.md\tdocs/arch-renamed.md\n' | "$DOC_TOOLS" move-entry --stdin >/dev/null 2>&1
  _mv_att_check "--stdin" "$before"
  teardown
}

test_move_entry_attested_refs_own_key_wins() {
  echo "test: move-entry keeps an attested ref the entry already records under the new path, as code_oids does"
  _mv_att_fixture
  jq '.docs["docs/workflows.md"].attested.refs["docs/arch-renamed.md"] = {from: null, to: "2222222222222222222222222222222222222222"}' \
    docs/.doc-index.json > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
  git mv docs/architecture.md docs/arch-renamed.md
  git commit -m "rename" --quiet
  "$DOC_TOOLS" move-entry docs/architecture.md docs/arch-renamed.md >/dev/null 2>&1
  assert_json_field "$(cat docs/.doc-index.json)" \
    '.docs["docs/workflows.md"].attested.refs | to_entries | map("\(.key)=\(.value.to)") | join(",")' \
    "docs/arch-renamed.md=2222222222222222222222222222222222222222" "the own key wins, no stray key"
  teardown
}

test_move_entry_stdin_batch_repoints_attested_refs() {
  echo "test: move-entry --stdin, two moves in one batch: an attested entry's refs key and a plain entry's code_oids key both follow"
  setup
  echo "# W" > docs/workflows.md
  echo "# G" > docs/guide.md
  echo "# N" > docs/notes.md
  git add -A && git commit -m "add" --quiet
  printf 'docs/architecture.md:src/:architecture\ndocs/notes.md:src/:notes\ndocs/workflows.md:docs/architecture.md,src/:workflows\ndocs/guide.md:docs/notes.md,src/:guide\n' \
    | "$DOC_TOOLS" build-index 2>/dev/null
  "$DOC_TOOLS" update-index docs/workflows.md docs/guide.md >/dev/null 2>&1
  jq '.docs["docs/workflows.md"] |= (.attested = {reason: "a cited page was renamed", at: .last_verified,
        content_hash: .content_hash,
        refs: {"docs/architecture.md": {from: "1111111111111111111111111111111111111111",
                                        to: .code_oids["docs/architecture.md"]}}})' \
    docs/.doc-index.json > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
  local before json out want_att want_oid
  before=$(cat docs/.doc-index.json)
  want_att=$(printf '%s' "$before" | jq -c '.docs["docs/workflows.md"].attested.refs["docs/architecture.md"]')
  want_oid=$(printf '%s' "$before" | jq -r '.docs["docs/guide.md"].code_oids["docs/notes.md"]')
  git mv docs/architecture.md docs/arch-renamed.md
  git mv docs/notes.md docs/notes-renamed.md
  git commit -m "rename" --quiet
  printf 'docs/architecture.md\tdocs/arch-renamed.md\ndocs/notes.md\tdocs/notes-renamed.md\n' \
    | "$DOC_TOOLS" move-entry --stdin >/dev/null 2>&1
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/workflows.md"].attested.refs | keys | join(",")' \
    "docs/arch-renamed.md" "attested entry: the refs key names the new path, the old one is gone"
  assert_json_field "$json" '.docs["docs/workflows.md"].attested.refs["docs/arch-renamed.md"] | tojson' \
    "$want_att" "attested entry: the moved ref keeps its {from, to}"
  assert_json_field "$json" '.docs["docs/guide.md"].code_oids | has("docs/notes.md")' "false" \
    "plain entry: the old code_oids key is gone"
  assert_json_field "$json" '.docs["docs/guide.md"].code_oids["docs/notes-renamed.md"]' "$want_oid" \
    "plain entry: its id moved to the new key"
  assert_json_field "$json" '.docs["docs/guide.md"] | has("attested")' "false" "plain entry: gains no attested"
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" '.docs["docs/workflows.md"].attested.refs | map(.ref) | join(",")' \
    "docs/arch-renamed.md" "check-freshness still reports the entry attested, under the new ref"
  assert_json_field "$out" '.summary.attested' "1" "summary.attested 1"
  teardown
}

# The merge driver carries its own copy of attested_in_force (it runs alone,
# without doc-tools.sh), between marker lines. The copy must equal the def in
# _JQ_ATTESTED: the text from its `def attested_in_force` line up to the next
# def, byte for byte.
test_attested_def_matches_merge_driver() {
  echo "test: the merge driver's attested_in_force is a verbatim copy of doc-tools.sh _JQ_ATTESTED's"
  local src copy
  src=$(awk '/^_JQ_ATTESTED=/{on=1; next} on && /^  def attested_in_force\(/{p=1} on && p && /^  def / && !/attested_in_force/{exit} p{print}' \
    "$SCRIPT_DIR/doc-tools.sh")
  copy=$(awk '/^# END attested_in_force$/{p=0} p{print} /^# BEGIN attested_in_force \(copy of doc-tools.sh _JQ_ATTESTED\)$/{p=1}' \
    "$SCRIPT_DIR/merge-doc-index.sh")
  assert_contains "$src" "def attested_in_force(\$e):" "the def is found in doc-tools.sh"
  assert_contains "$copy" "def attested_in_force(\$e):" "the copy is found between the driver's markers"
  assert_eq "$src" "$copy" "the driver's copy equals doc-tools.sh's def"
}

test_move_entry_stdin_chain_repoints_attested_refs_once() {
  echo "test: move-entry --stdin chain a->b, b->c maps each attested ref key once, as for code_oids"
  setup
  echo "# B" > docs/b.md
  echo "# W" > docs/workflows.md
  git add -A && git commit -m "add" --quiet
  printf 'docs/architecture.md:src/:architecture\ndocs/b.md:src/:guide\ndocs/workflows.md:docs/architecture.md,docs/b.md:workflows\n' \
    | "$DOC_TOOLS" build-index 2>/dev/null
  jq '.docs["docs/workflows.md"] |= (
        .code_oids["docs/architecture.md"] = "aaaa000000000000000000000000000000000000"
        | .code_oids["docs/b.md"] = "bbbb000000000000000000000000000000000000"
        | .attested = {reason: "two cited pages were renamed", at: "2026-12-08T10:00:00Z",
                       content_hash: .content_hash,
                       refs: {"docs/architecture.md": {from: "1111111111111111111111111111111111111111",
                                                       to: "aaaa000000000000000000000000000000000000"},
                              "docs/b.md": {from: "2222222222222222222222222222222222222222",
                                            to: "bbbb000000000000000000000000000000000000"}}})' \
    docs/.doc-index.json > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
  git mv docs/b.md docs/c.md
  git mv docs/architecture.md docs/b.md
  git commit -m "rename" --quiet
  printf 'docs/architecture.md\tdocs/b.md\ndocs/b.md\tdocs/c.md\n' | "$DOC_TOOLS" move-entry --stdin >/dev/null 2>&1
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/workflows.md"].attested.refs | keys | join(",")' "docs/b.md,docs/c.md" \
    "a -> b and b -> c, each once"
  assert_json_field "$json" '.docs["docs/workflows.md"].attested.refs["docs/b.md"] | "\(.from) \(.to)"' \
    "1111111111111111111111111111111111111111 aaaa000000000000000000000000000000000000" "a's {from, to} travels to b"
  assert_json_field "$json" '.docs["docs/workflows.md"].attested.refs["docs/c.md"] | "\(.from) \(.to)"' \
    "2222222222222222222222222222222222222222 bbbb000000000000000000000000000000000000" "b's {from, to} travels to c"
  teardown
}

test_move_entry_keeps_a_moved_entrys_attested_in_force() {
  echo "test: an attested entry that is itself moved (unedited) keeps an attested in force"
  _att_fixture
  local before out
  before=$(jq -c '.docs["docs/architecture.md"].attested' docs/.doc-index.json)
  git mv docs/architecture.md docs/arch-renamed.md
  git commit -m "rename" --quiet
  "$DOC_TOOLS" move-entry docs/architecture.md docs/arch-renamed.md >/dev/null 2>&1
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/arch-renamed.md"].attested | tojson' \
    "$before" "the object travels with the entry unchanged"
  assert_json_field "$(cat docs/.doc-index.json)" \
    '.docs["docs/arch-renamed.md"] | .attested.content_hash == .content_hash' "true" \
    "the re-hash of an unedited doc still equals the object's content_hash (rule 2)"
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" '.docs["docs/arch-renamed.md"].attested.reason' "r" "check-freshness reports it attested"
  assert_json_field "$out" '.summary.attested' "1" "summary.attested 1"
  teardown
}

# --- audit-merges: replay index merges through the driver as an oracle ---------

# A fixture with two indexed docs, the index merge attribute, and a side branch
# that retyped workflows.md while main deprecated architecture.md: two
# independent, last_verified-neutral changes a base-aware merge keeps both of.
_am_fixture() {
  echo "# W" > docs/workflows.md
  git add -A && git commit -m "add workflows" --quiet
  printf 'docs/architecture.md:src/:architecture\ndocs/workflows.md:src/:workflows\n' \
    | "$DOC_TOOLS" build-index 2>/dev/null
  printf 'docs/.doc-index.json merge=doc-index\n' > .gitattributes
  git add -A && git commit -m "index" --quiet
  AM_SINCE=$(git rev-parse HEAD)
  git checkout -q -b side
  "$DOC_TOOLS" set-doc-type docs/workflows.md guide >/dev/null 2>&1
  git commit -qam "side: retype workflows"
  git checkout -q main
  "$DOC_TOOLS" deprecate-entry docs/architecture.md >/dev/null 2>&1
  git commit -qam "main: deprecate architecture"
  git checkout -q side
}

test_audit_merges_finds_a_silent_revert() {
  echo "test: audit-merges reports a merge that kept one parent's entry where the three-way merge keeps the other's"
  setup
  _am_fixture
  # A driver that keeps ours (`true` leaves %A as it is): the shape of a
  # non-base-aware driver losing a last_verified tie.
  git -c merge.doc-index.driver=true merge -q --no-edit main 2>/dev/null
  local bad out rc=0
  bad=$(git rev-parse HEAD)
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/architecture.md"].status // "none"' "none" \
    "fixture: the keep-ours merge reverted main's deprecation"
  out=$("$DOC_TOOLS" audit-merges "$AM_SINCE" 2>/dev/null) || rc=$?
  assert_eq "1" "$rc" "exits 1 on a finding"
  assert_json_field "$out" '.merges_checked' "1" "one merge replayed"
  assert_json_field "$out" '.findings | length' "1" "exactly one finding (the branch's own retype is not one)"
  assert_json_field "$out" '.findings[0].merge' "$bad" "names the merge"
  assert_json_field "$out" '.findings[0].key' "docs/architecture.md" "names the reverted entry"
  assert_json_field "$out" '.findings[0].kept' "parent 1" "says which parent's entry the merge kept"
  teardown
}

test_audit_merges_clean_through_the_driver() {
  echo "test: audit-merges finds nothing in a merge the driver made"
  setup
  _am_fixture
  git -c merge.doc-index.driver="'$MERGE_DRIVER_FOR_AM' %O %A %B" merge -q --no-edit main 2>/dev/null
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/architecture.md"].status' "deprecated" \
    "fixture: the driver kept main's deprecation"
  local out rc=0
  out=$("$DOC_TOOLS" audit-merges "$AM_SINCE" 2>/dev/null) || rc=$?
  assert_eq "0" "$rc" "exits 0 with no finding"
  assert_json_field "$out" '.merges_checked' "1" "the merge was replayed"
  assert_json_field "$out" '.findings | length' "0" "no finding"
  teardown
}

test_audit_merges_reports_a_refusal() {
  echo "test: audit-merges reports a merge the driver would refuse"
  setup
  _am_fixture
  "$DOC_TOOLS" set-code-refs docs/architecture.md --refs src/,docs/ >/dev/null 2>&1
  git commit -qam "side: refs"
  git checkout -q main
  "$DOC_TOOLS" set-code-refs docs/architecture.md --refs docs/workflows.md >/dev/null 2>&1
  git commit -qam "main: refs"
  git checkout -q side
  git -c merge.doc-index.driver=true merge -q --no-edit main 2>/dev/null
  local out rc=0
  out=$("$DOC_TOOLS" audit-merges "$AM_SINCE" 2>/dev/null) || rc=$?
  assert_eq "1" "$rc" "exits 1"
  assert_json_field "$out" '[.findings[] | select(.refused == true)] | length' "1" "the merge is reported refused"
  teardown
}

test_audit_merges_arguments() {
  echo "test: audit-merges requires <since> and rejects a non-commit"
  setup
  local rc=0
  local err
  err=$("$DOC_TOOLS" audit-merges 2>&1 >/dev/null) || rc=$?
  assert_eq "2" "$rc" "no argument is a usage error (exit 2)"
  assert_contains "$err" "requires <since>" "the usage error names <since>"
  rc=0
  "$DOC_TOOLS" audit-merges no-such-rev >/dev/null 2>&1 || rc=$?
  assert_eq "1" "$rc" "a revision that is not a commit exits 1"
  teardown
}

# A merge whose recorded index is rewritten after the fact: amend the merge
# commit with <jq filter> applied to its index.
_am_amend_merge() {
  jq "$1" docs/.doc-index.json > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
  git commit -q --amend --no-edit -a
}

test_audit_merges_classifies_parent_2_and_neither() {
  echo "test: audit-merges says 'parent 2' for a keep-theirs merge and 'neither' for a hand edit"
  setup
  _am_fixture
  # Keep theirs: the side's own retype is lost to main's copy of the entry.
  git -c merge.doc-index.driver='cp %B %A' merge -q --no-edit main 2>/dev/null
  local out rc=0
  out=$("$DOC_TOOLS" audit-merges "$AM_SINCE" 2>/dev/null) || rc=$?
  assert_eq "1" "$rc" "keep-theirs: exits 1"
  assert_json_field "$out" '[.findings[] | select(.key == "docs/workflows.md")][0].kept' "parent 2" \
    "keep-theirs: the lost retype reads as parent 2's entry kept"
  teardown

  setup
  _am_fixture
  git -c merge.doc-index.driver="'$MERGE_DRIVER_FOR_AM' %O %A %B" merge -q --no-edit main 2>/dev/null
  _am_amend_merge '.docs["docs/workflows.md"].doc_type = "hand-edited"'
  rc=0
  out=$("$DOC_TOOLS" audit-merges "$AM_SINCE" 2>/dev/null) || rc=$?
  assert_eq "1" "$rc" "hand edit: exits 1"
  assert_json_field "$out" '.findings[0].key + " " + .findings[0].kept' "docs/workflows.md neither" \
    "hand edit: the rewritten entry reads as neither parent's"
  teardown
}

test_audit_merges_unreadable_and_derived_status() {
  echo "test: audit-merges reports an unreadable recorded index, and ignores a current/stale-only difference"
  setup
  _am_fixture
  git -c merge.doc-index.driver="'$MERGE_DRIVER_FOR_AM' %O %A %B" merge -q --no-edit main 2>/dev/null
  _am_amend_merge '(.docs["docs/workflows.md"].status = (if .docs["docs/workflows.md"].status == "stale" then "current" else "stale" end))'
  local out rc=0
  out=$("$DOC_TOOLS" audit-merges "$AM_SINCE" 2>/dev/null) || rc=$?
  assert_eq "0" "$rc" "a stored current/stale difference is no finding"
  assert_json_field "$out" '.findings | length' "0" "no finding for derived freshness"
  printf '{"version": 1, "docs": {}}\n{"version": 1, "docs": {}}\n' > docs/.doc-index.json
  git commit -q --amend --no-edit -a
  rc=0
  out=$("$DOC_TOOLS" audit-merges "$AM_SINCE" 2>/dev/null) || rc=$?
  assert_eq "1" "$rc" "two documents: exits 1"
  assert_json_field "$out" '[.findings[] | select(.unreadable == "recorded")] | length' "1" "reported unreadable (the recorded index)"
  teardown
}

test_audit_merges_range_and_parent_filter() {
  echo "test: audit-merges honours <until>, and skips a merge whose parents' indexes agree"
  setup
  _am_fixture
  git -c merge.doc-index.driver=true merge -q --no-edit main 2>/dev/null
  local bad out rc=0
  bad=$(git rev-parse HEAD)
  out=$("$DOC_TOOLS" audit-merges "$AM_SINCE" "$bad^1" 2>/dev/null) || rc=$?
  assert_eq "0" "$rc" "<until> before the merge: exits 0"
  assert_json_field "$out" '.merges_checked' "0" "<until> before the merge: nothing replayed"
  rc=0
  out=$("$DOC_TOOLS" audit-merges "$AM_SINCE" "$bad" 2>/dev/null) || rc=$?
  assert_eq "1" "$rc" "<until> at the merge: exits 1"
  # A later merge that touches no index: both parents carry the same index.
  git checkout -q -b plain
  echo "x" > src/other.js && git add -A && git commit -qm "plain: code only"
  git checkout -q side
  git merge -q --no-edit plain 2>/dev/null
  rc=0
  out=$("$DOC_TOOLS" audit-merges "$bad" 2>/dev/null) || rc=$?
  assert_eq "0" "$rc" "an index-neutral merge: exits 0"
  assert_json_field "$out" '.merges_checked' "0" "an index-neutral merge is not replayed"
  teardown
}

test_audit_merges_one_sided_index() {
  echo "test: audit-merges applies git's file-level rule when only one side has the index"
  setup
  printf 'docs/.doc-index.json merge=doc-index\n' > .gitattributes
  git add -A && git commit -m "attrs" --quiet
  local since
  since=$(git rev-parse HEAD)
  git checkout -q -b early
  echo "e" > src/early.js && git add -A && git commit -qm "early: code only"
  git checkout -q main
  printf 'docs/architecture.md:src/:architecture\n' | "$DOC_TOOLS" build-index 2>/dev/null
  git add -A && git commit -qm "main: index"
  git checkout -q -b m-into-early early
  git -c merge.doc-index.driver="'$MERGE_DRIVER_FOR_AM' %O %A %B" merge -q --no-edit main 2>/dev/null
  git checkout -q main
  git -c merge.doc-index.driver="'$MERGE_DRIVER_FOR_AM' %O %A %B" merge -q --no-edit early 2>/dev/null
  git merge -q --no-edit m-into-early 2>/dev/null
  local out rc=0
  out=$("$DOC_TOOLS" audit-merges "$since" 2>/dev/null) || rc=$?
  assert_eq "0" "$rc" "both directions: exits 0"
  assert_json_field "$out" '.findings | length' "0" "no false 'refused' or 'unreadable' when one side lacks the index"
  teardown
}

test_audit_merges_unreadable_parent_index() {
  echo "test: audit-merges survives an unreadable parent index, and reports a changed side it cannot read"
  setup
  printf 'docs/.doc-index.json merge=doc-index\n' > .gitattributes
  printf 'docs/architecture.md:src/:architecture\n' | "$DOC_TOOLS" build-index 2>/dev/null
  git add -A && git commit -qm "index"
  local since good
  since=$(git rev-parse HEAD)
  good=$(cat docs/.doc-index.json)
  # Conflict markers committed on main, repaired on a branch cut from there,
  # and the repair merged while main moved on in code only.
  { echo "<<<<<<< ours"; echo "$good"; echo "======="; echo "$good"; echo ">>>>>>> theirs"; } > docs/.doc-index.json
  git commit -qam "oops: markers committed"
  git checkout -q -b fix
  printf '%s\n' "$good" > docs/.doc-index.json && git commit -qam "fix the index"
  git checkout -q main
  echo "x" > src/other.js && git add -A && git commit -qm "main: code only"
  git -c merge.doc-index.driver="'$MERGE_DRIVER_FOR_AM' %O %A %B" merge -q --no-ff --no-edit fix 2>/dev/null
  local out rc=0
  out=$("$DOC_TOOLS" audit-merges "$since" 2>/dev/null) || rc=$?
  assert_eq "0" "$rc" "a merge that took the repair: exits 0"
  assert_json_field "$out" '.merges_checked' "1" "the merge was checked (JSON rendered, not aborted)"
  assert_json_field "$out" '.merges_replayed' "0" "one side changed the index, so no driver ran"
  # The same merge dropping the entry: the unreadable parent 1 is not credited
  # with the drop (an emptied index would match a missing entry).
  _am_amend_merge 'del(.docs["docs/architecture.md"])'
  rc=0
  out=$("$DOC_TOOLS" audit-merges "$since" 2>/dev/null) || rc=$?
  assert_eq "1" "$rc" "a merge that dropped an entry: exits 1"
  assert_json_field "$out" '.findings[0].key + " " + .findings[0].kept' "docs/architecture.md neither" \
    "the drop reads as neither parent's, not the unreadable parent 1's"
  git reset -q --hard 'HEAD@{1}'
  # Now the reverse: the side that changed the index broke it, and the merge
  # recorded a hand repair: nothing can say what the merge should have kept.
  local mark
  mark=$(git rev-parse HEAD)
  git checkout -q -b broken
  { echo "<<<<<<< ours"; echo "$good"; echo "======="; echo "$good"; echo ">>>>>>> theirs"; } > docs/.doc-index.json
  git commit -qam "broken: markers"
  git checkout -q main
  git -c merge.doc-index.driver="'$MERGE_DRIVER_FOR_AM' %O %A %B" merge -q --no-ff --no-edit broken 2>/dev/null
  printf '%s\n' "$good" > docs/.doc-index.json && git commit -q --amend --no-edit -a
  rc=0
  out=$("$DOC_TOOLS" audit-merges "$mark" 2>/dev/null) || rc=$?
  assert_eq "1" "$rc" "an unreadable changed side: exits 1"
  assert_json_field "$out" '[.findings[] | select(.unreadable == "parent 2")] | length' "1" "reported as the unreadable parent 2"
  teardown
}

test_audit_merges_skips_an_octopus() {
  echo "test: audit-merges lists an octopus merge under skipped, not as a finding"
  setup
  _am_fixture
  # Two code-only branches off the fork point (git's octopus strategy only
  # makes merges needing no file-level resolution).
  local b
  for b in t1 t2; do
    git checkout -q -b "$b" "$AM_SINCE"
    echo "$b" > "src/$b.js" && git add -A && git commit -qm "$b: code only"
  done
  git checkout -q side
  git merge -q --no-edit t1 t2 >/dev/null 2>&1
  local oct out rc=0
  oct=$(git rev-parse HEAD)
  assert_eq "4" "$(git rev-list --parents -n 1 HEAD | wc -w | tr -d ' ')" "fixture: a three-parent merge (the commit + 3 parents)"
  out=$("$DOC_TOOLS" audit-merges "$AM_SINCE" 2>/dev/null) || rc=$?
  assert_eq "0" "$rc" "exits 0"
  assert_json_field "$out" '.skipped[0].merge' "$oct" "names the octopus merge"
  assert_json_field "$out" '.skipped[0].octopus' "true" "marks it octopus"
  assert_json_field "$out" '.merges_checked' "0" "not replayed"
  teardown
}

test_audit_merges_needs_the_plugin_driver() {
  echo "test: audit-merges from a vendored doc-tools.sh (no merge driver beside it) exits 1 and says why"
  setup
  _am_fixture
  mkdir -p vendor && cp "$SCRIPT_DIR/doc-tools.sh" vendor/doc-tools.sh
  local err rc=0
  err=$("$BASH_BIN" vendor/doc-tools.sh audit-merges "$AM_SINCE" 2>&1 >/dev/null) || rc=$?
  assert_eq "1" "$rc" "exits 1"
  assert_contains "$err" "merge driver beside doc-tools.sh" "names the missing driver"
  teardown
}

test_move_entry_usage_lists_move_entry() {
  echo "test: usage text names move-entry"
  setup
  local output
  set +e
  output=$("$DOC_TOOLS" --help 2>&1)
  set -e
  # NOT a bare `assert_contains "$output" "move-entry"` — `remove-entry` contains
  # "move-entry" as a substring, so that assertion passes even with the
  # move-entry line deleted entirely (verified: it stayed green against a
  # usage() with the verb renamed away). Anchor on the unambiguous strings.
  assert_contains "$output" "  move-entry <old_doc_path> <new_doc_path>" \
    "usage documents the move-entry signature"
  assert_contains "$output" "Re-key an entry after a doc moves" \
    "usage heredoc describes what move-entry does"
  teardown
}

test_empty_code_refs_field_yields_empty_array() {
  # `[""]` is a phantom ref that is not a path. Behaviourally it matches [] —
  # compute_freshness() filters empty strings — but it is a state no caller
  # intended to write, and a consuming project had to normalize 1691 of them
  # away. This asserts neither verb mints new ones.
  echo "test: an omitted code_refs field yields [] not [\"\"]"
  setup
  echo "docs/architecture.md::architecture" | "$DOC_TOOLS" build-index
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/architecture.md"].code_refs | length' "0" \
    "build-index writes no phantom empty ref"
  echo "# W" > docs/workflows.md
  echo "docs/workflows.md::workflows" | "$DOC_TOOLS" add-entry 2>/dev/null
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/workflows.md"].code_refs | length' "0" \
    "add-entry writes no phantom empty ref"
  teardown
}

# --- Index persistence: one locked atomic writer (sweep 05ea982 I-2) ----------
#
# docs/.doc-index.json has exactly one write path in doc-tools.sh: mkdir lock →
# shape-validated snapshot → one jq pass → tmp file beside the target → chmod
# to the prior mode → mv. Signals terminate (INT 130, TERM 143) instead of
# cleaning up and resuming. These tests pin the failures the sweep measured:
# a resumed trap installing a truncated or empty index with rc 0, lost updates
# from parallel writers, readers catching a half-written file, a 0-byte index
# read as a valid empty one, and the index installed 0600.

# Leftover in-flight files next to the index: "" when clean.
_i2_residue() {
  (cd docs && ls -a) | grep -E '^\.doc-index\.json\.' | tr '\n' ' ' || true
}

# Permission string of a file via `ls -l` (stat -c / stat -f differ GNU vs BSD).
_i2_mode() {
  ls -l "$1" | cut -c1-10
}

# Write an N-entry index directly (no per-entry cost): keys
# docs/synthetic/dI.md, refs ["src/"], code_commit HEAD. The docs need not exist.
_i2_synthetic_index() {
  local n="$1" head
  head=$(git rev-parse HEAD)
  jq -n --argjson n "$n" --arg c "$head" '{
    schema_version: 2, generated_by: "doc-superpowers",
    generated_at: "2020-01-01T00:00:00Z", build_commit: $c,
    docs: ([range(0; $n) | {key: "docs/synthetic/d\(.).md", value: {
      content_hash: null, code_refs: ["src/"], code_commit: $c,
      doc_type: "synthetic", status: "current", replaces: null,
      superseded_by: null, last_verified: "2020-01-01T00:00:00Z"}}] | from_entries)
  }' > docs/.doc-index.json
}

# (a) The old INT/TERM trap deleted its accumulators and RESUMED: the verb ran
# on and installed a truncated index with rc 0.
test_index_term_mid_build_index_keeps_previous_index() {
  echo "test: I-2: SIGTERM mid-build-index leaves the previous index byte-identical, rc != 0"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local before mapping i=0 rc=0
  before=$(hash_file docs/.doc-index.json)
  mapping=$(harness_mktemp i2-map)
  while [ "$i" -lt 400 ]; do
    printf 'docs/gen/d%d.md:src/:gen\n' "$i"
    i=$((i + 1))
  done > "$mapping"
  # Held mid-build by a slow git, not by machine speed: since I-1 the run is a
  # handful of batched git calls, cheap enough to finish before the kill. The
  # shim sleeps after each call whose last argument is the ref's path "src"
  # (the batch's `git rev-list -1 … -- src` for code_commit and its `git add
  # -A -- src` for code_oids), so the TERM lands while the entries' facts are
  # gathered (stdin read, nothing written) and the precondition holds on any
  # machine.
  local shim
  shim=$(_i2_slow_shim git 'src')
  PATH="$shim:$PATH" "$DOC_TOOLS" build-index --force < "$mapping" >/dev/null 2>&1 &
  harness_kill_after 1 TERM "$!" || rc=$?
  assert_eq "1" "$HARNESS_KILL_ALIVE" "precondition: build-index still running when signalled"
  assert_eq "143" "$rc" "build-index exits 143 on SIGTERM"
  assert_eq "$before" "$(hash_file docs/.doc-index.json)" "previous index byte-identical"
  assert_eq "" "$(_i2_residue)" "no tmp file or lock left beside the index"
  teardown
}

# (b) Blocked on stdin, the old trap swallowed TERM, ran to EOF and installed an
# EMPTY index. `{ sleep 3; } | timeout 1 build-index`, without `timeout`.
test_index_term_while_build_index_blocked_on_stdin() {
  echo "test: I-2: SIGTERM while build-index waits on stdin leaves the index unchanged"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local before rc=0
  before=$(hash_file docs/.doc-index.json)
  { sleep 3; } | "$DOC_TOOLS" build-index --force >/dev/null 2>&1 &
  harness_kill_after 1 TERM "$!" || rc=$?
  assert_eq "1" "$HARNESS_KILL_ALIVE" "precondition: build-index still waiting when signalled"
  assert_true "build-index exits non-zero (rc=$rc)" test "$rc" -ne 0
  assert_eq "$before" "$(hash_file docs/.doc-index.json)" "index unchanged"
  assert_eq "" "$(_i2_residue)" "no tmp file or lock left beside the index"
  teardown
}

# check-freshness after TERM used to resume and print a summary that
# disagreed with its own .docs. It must stop and print nothing. The walk over
# these 400 (missing) docs takes milliseconds since I-4, so a slow `find` (the
# untracked-docs scan, which runs before the report is printed) holds it
# mid-run long enough to be signalled.
test_index_term_mid_check_freshness_prints_nothing() {
  echo "test: I-2: SIGTERM mid-check-freshness exits 143 with no report"
  setup
  _i2_synthetic_index 400
  local out rc=0 shim
  out=$(harness_mktemp i2-cf)
  shim=$(_i2_slow_shim find '*')
  PATH="$shim:$PATH" "$DOC_TOOLS" check-freshness > "$out" 2>/dev/null &
  harness_kill_after 0.5 TERM "$!" || rc=$?
  assert_eq "1" "$HARNESS_KILL_ALIVE" "precondition: check-freshness still running when signalled"
  assert_eq "143" "$rc" "check-freshness exits 143 on SIGTERM"
  assert_eq "0" "$(wc -c < "$out" | tr -d ' ')" "no (partial) report on stdout"
  teardown
}

# (c) Ten concurrent writers each did an unlocked read-modify-write: 9 of 10
# updates were lost, all with rc 0. The skill's `update` action dispatches
# exactly this — one agent per stale doc, each calling update-index.
test_index_parallel_update_index_loses_nothing() {
  echo "test: I-2: 10 parallel update-index runs on 10 stale docs leave 0 stale"
  setup
  local i=0 mapping="" pids="" pid fails=0
  while [ "$i" -lt 10 ]; do
    echo "# doc $i" > "docs/p$i.md"
    mapping="${mapping}docs/p$i.md:src/:guide"$'\n'
    i=$((i + 1))
  done
  git add -A && git commit -m "docs" --quiet
  printf '%s' "$mapping" | "$DOC_TOOLS" build-index
  echo "// v2" >> src/index.js
  git add -A && git commit -m "code change" --quiet
  assert_json_field "$("$DOC_TOOLS" check-freshness)" ".summary.stale" "10" "precondition: 10 stale"
  i=0
  while [ "$i" -lt 10 ]; do
    "$DOC_TOOLS" update-index "docs/p$i.md" --unchanged-because "fixture: lock contention, text read and still true" >/dev/null 2>&1 &
    pids="$pids $!"
    i=$((i + 1))
  done
  for pid in $pids; do
    wait "$pid" || fails=$((fails + 1))
  done
  assert_eq "0" "$fails" "every parallel update-index exits 0"
  local result
  result=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$result" ".summary.stale" "0" "0 stale after the parallel run"
  assert_json_field "$result" ".summary.current" "10" "all 10 current"
  assert_eq "" "$(_i2_residue)" "no tmp file or lock left beside the index"
  teardown
}

# (d) `echo "$index" > "$index_file"` truncates before writing: a reader in that
# window sees an empty or half-written file. Writer + reader race, bounded.
test_index_reader_never_sees_a_partial_write() {
  local secs=6
  echo "test: I-2: a reader racing a writer for ${secs}s always parses the index"
  setup
  _i2_synthetic_index 3000
  echo "# race" > docs/race.md
  git add -A && git commit -m "race doc" --quiet
  echo "docs/race.md:src/:guide" | "$DOC_TOOLS" add-entry 2>/dev/null
  local wlog wcount
  wlog=$(harness_mktemp i2-wlog)
  wcount=$(harness_mktemp i2-wcount)
  (
    end=$((SECONDS + secs)); n=0
    while [ "$SECONDS" -lt "$end" ]; do
      echo "$n" >> docs/race.md
      "$DOC_TOOLS" update-index docs/race.md >/dev/null 2>&1 || echo "rc=$?" >> "$wlog"
      n=$((n + 1))
    done
    echo "$n" > "$wcount"
  ) &
  local wpid=$! reads=0 bad=0
  while kill -0 "$wpid" 2>/dev/null; do
    jq -e '(.docs | type) == "object"' docs/.doc-index.json >/dev/null 2>&1 || bad=$((bad + 1))
    reads=$((reads + 1))
  done
  wait "$wpid" || true
  assert_true "precondition: the writer made several writes ($(cat "$wcount") in ${secs}s)" \
    test "$(cat "$wcount")" -ge 2
  assert_true "precondition: the reader read repeatedly ($reads reads)" test "$reads" -ge 10
  assert_eq "0" "$bad" "0 of $reads reads saw an unparsable index"
  assert_eq "" "$(cat "$wlog")" "every write exited 0"
  teardown
}

# (e) A 0-byte index read as a valid EMPTY one: check-freshness rc 0 with every
# doc untracked, add-entry "Added 1 entry" into a 1-byte file.
test_index_zero_byte_index_rejected_by_every_verb() {
  echo "test: I-2: a 0-byte index makes every index verb exit non-zero with a clear message"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  echo "# new" > docs/new.md
  : > docs/.doc-index.json
  local verb out rc
  for verb in check-freshness status update-index add-entry remove-entry move-entry deprecate-entry undeprecate-entry; do
    rc=0
    case "$verb" in
      check-freshness) out=$("$DOC_TOOLS" check-freshness 2>&1 >/dev/null) || rc=$? ;;
      add-entry) out=$(echo "docs/new.md:src/:guide" | "$DOC_TOOLS" add-entry 2>&1 >/dev/null) || rc=$? ;;
      move-entry) out=$("$DOC_TOOLS" move-entry docs/architecture.md docs/new.md 2>&1 >/dev/null) || rc=$? ;;
      *) out=$("$DOC_TOOLS" "$verb" docs/architecture.md 2>&1 >/dev/null) || rc=$? ;;
    esac
    assert_true "$verb exits non-zero on a 0-byte index (rc=$rc)" test "$rc" -ne 0
    assert_contains "$out" "not a valid doc-index" "$verb says why"
    assert_eq "0" "$(wc -c < docs/.doc-index.json | tr -d ' ')" "$verb left the 0-byte file alone"
  done
  teardown
}

test_index_malformed_shapes_rejected() {
  echo "test: I-2: non-object / non-object .docs / concatenated / truncated indexes are rejected"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local shape out rc
  for shape in '[]' 'null' '{}' '{"docs":[]}' '{"docs":{}}{"docs":{}}' '{"docs": {'; do
    printf '%s\n' "$shape" > docs/.doc-index.json
    rc=0
    out=$("$DOC_TOOLS" check-freshness 2>&1 >/dev/null) || rc=$?
    assert_true "check-freshness rejects $shape (rc=$rc)" test "$rc" -ne 0
    assert_contains "$out" "not a valid doc-index" "check-freshness explains $shape"
    rc=0
    out=$("$DOC_TOOLS" remove-entry docs/architecture.md 2>&1 >/dev/null) || rc=$?
    assert_true "remove-entry rejects $shape (rc=$rc)" test "$rc" -ne 0
    assert_eq "$shape" "$(cat docs/.doc-index.json)" "remove-entry left $shape untouched"
  done
  teardown
}

# build-index is the recovery path, so it must NOT refuse a broken index.
test_index_build_index_recovers_a_zero_byte_index() {
  echo "test: I-2: build-index rebuilds over a 0-byte index"
  setup
  : > docs/.doc-index.json
  local rc=0
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index 2>/dev/null || rc=$?
  assert_eq "0" "$rc" "build-index exits 0"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs | has("docs/architecture.md")' "true" "rebuilt index has the entry"
  teardown
}

# (f) mktemp + mv installed the index 0600.
test_index_mode_is_0644_and_prior_mode_is_kept() {
  echo "test: I-2: index is written 0644 under umask 022, and a writer keeps the prior mode"
  setup
  (umask 022 && echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index)
  assert_eq "-rw-r--r--" "$(_i2_mode docs/.doc-index.json)" "build-index writes 0644"
  echo "more" >> docs/architecture.md
  (umask 022 && "$DOC_TOOLS" update-index docs/architecture.md 2>/dev/null)
  assert_eq "-rw-r--r--" "$(_i2_mode docs/.doc-index.json)" "update-index keeps 0644"
  chmod 664 docs/.doc-index.json
  echo "again" >> docs/architecture.md
  (umask 077 && "$DOC_TOOLS" update-index docs/architecture.md 2>/dev/null)
  assert_eq "-rw-rw-r--" "$(_i2_mode docs/.doc-index.json)" "update-index keeps a prior 0664 (umask ignored)"
  teardown
}

# A no-op run writes nothing: not even a generated_at bump.
test_index_noop_writers_leave_the_file_byte_identical() {
  echo "test: I-2: no-op remove/add/deprecate/update runs leave the index byte-identical"
  setup
  echo "# design" > docs/design.md
  printf '%s\n%s\n' "docs/architecture.md:src/:architecture" "docs/design.md:src/:design" \
    | "$DOC_TOOLS" build-index
  cp docs/.doc-index.json docs/.idx.before
  # Any generated_at / last_verified re-stamp would now differ.
  sleep 1
  "$DOC_TOOLS" remove-entry docs/nope.md >/dev/null 2>&1
  assert_exit_code 0 "remove-entry of an absent key writes nothing" cmp -s docs/.idx.before docs/.doc-index.json
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" add-entry >/dev/null 2>&1
  assert_exit_code 0 "add-entry of an existing key writes nothing" cmp -s docs/.idx.before docs/.doc-index.json
  local rc=0
  "$DOC_TOOLS" deprecate-entry docs/nope.md >/dev/null 2>&1 || rc=$?
  assert_eq "1" "$rc" "deprecate-entry of an absent key exits 1 (final review F5)"
  assert_exit_code 0 "deprecate-entry of an absent key writes nothing" cmp -s docs/.idx.before docs/.doc-index.json
  rm docs/design.md
  "$DOC_TOOLS" update-index docs/design.md >/dev/null 2>&1
  assert_exit_code 0 "update-index with every target skipped writes nothing" cmp -s docs/.idx.before docs/.doc-index.json
  rm -f docs/.idx.before
  teardown
}

# remove-entry / deprecate-entry listed every REQUESTED path as removed or
# deprecated, including ones they had just reported as SKIP.
test_index_writers_report_only_changed_keys() {
  echo "test: I-2: remove-entry / deprecate-entry report only the keys they changed"
  setup
  echo "# design" > docs/design.md
  printf '%s\n%s\n' "docs/architecture.md:src/:architecture" "docs/design.md:src/:design" \
    | "$DOC_TOOLS" build-index
  local out
  out=$("$DOC_TOOLS" deprecate-entry docs/design.md docs/nope.md 2>&1) || true
  assert_contains "$out" "Deprecated 1 entry:" "deprecate-entry counts only the changed key"
  assert_contains "$out" "  docs/design.md" "lists the deprecated key"
  assert_not_contains "$out" "  docs/nope.md" "does not list the skipped key"
  out=$("$DOC_TOOLS" remove-entry docs/architecture.md docs/nope.md 2>&1)
  assert_contains "$out" "Removed 1 entry:" "remove-entry counts only the removed key"
  assert_contains "$out" "  docs/architecture.md" "lists the removed key"
  assert_not_contains "$out" "  docs/nope.md" "does not list the skipped key"
  teardown
}

# The skill dispatches parallel writers, so a crashed one must not wedge the
# rest: a lock whose recorded owner is dead is broken.
test_index_stale_lock_from_dead_owner_is_broken() {
  echo "test: I-2: a lock left by a dead process does not wedge the next writer"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local dead rc=0 err
  sh -c 'exit 0' &
  dead=$!
  wait "$dead" || true
  mkdir docs/.doc-index.json.lock
  echo "$dead" > docs/.doc-index.json.lock/pid
  echo "more" >> docs/architecture.md
  err=$(DOC_TOOLS_LOCK_TIMEOUT=5 "$DOC_TOOLS" update-index docs/architecture.md 2>&1 >/dev/null) || rc=$?
  assert_eq "0" "$rc" "update-index succeeds past a dead owner's lock (stderr: $err)"
  assert_contains "$err" "stale lock" "says it broke a stale lock"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/architecture.md"].content_hash' \
    "sha256:$(hash_file docs/architecture.md)" "the write landed"
  assert_eq "" "$(_i2_residue)" "no lock left behind"
  teardown
}

test_index_live_lock_times_out_with_clear_error() {
  echo "test: I-2: a lock held by a live process times out with a clear error, index untouched"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local holder rc=0 err before
  sleep 30 &
  holder=$!
  mkdir docs/.doc-index.json.lock
  echo "$holder" > docs/.doc-index.json.lock/pid
  before=$(hash_file docs/.doc-index.json)
  echo "more" >> docs/architecture.md
  err=$(DOC_TOOLS_LOCK_TIMEOUT=1 "$DOC_TOOLS" update-index docs/architecture.md 2>&1 >/dev/null) || rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  assert_true "update-index exits non-zero (rc=$rc)" test "$rc" -ne 0
  assert_contains "$err" "docs/.doc-index.json.lock" "names the lock"
  assert_contains "$err" "pid $holder" "names the owner"
  assert_eq "$before" "$(hash_file docs/.doc-index.json)" "index untouched"
  assert_true "the live owner's lock was not removed" test -d docs/.doc-index.json.lock
  rm -rf docs/.doc-index.json.lock
  teardown
}

# Poll (<= 10 s) until a path exists; the signal tests below use it to hit a
# writer inside a window a shim holds open.
_i2_wait_for() {
  local n=0
  while [ ! -e "$1" ] && [ "$n" -lt 100 ]; do
    sleep 0.1
    n=$((n + 1))
  done
  [ -e "$1" ]
}

# A shim for $1 (mkdir/git/…) that runs the real command, then sleeps 2 s when
# the LAST argument matches the glob $2 — holding a window open so a signal
# lands inside it. Prints the shim directory (prepend it to PATH).
_i2_slow_shim() {
  local cmd="$1" glob="$2" real dir
  real=$(command -v "$cmd")
  dir=$(harness_mktemp_d "slow-$cmd")
  cat > "$dir/$cmd" <<EOF
#!/bin/sh
last=""
for a; do last=\$a; done
"$real" "\$@" || exit \$?
case "\$last" in $glob) sleep 2 ;; esac
EOF
  chmod +x "$dir/$cmd"
  printf '%s' "$dir"
}

# bash runs a trap only once the foreground child exits. A TERM that lands
# while the lock's `mkdir` is running used to exit (143) right after it
# SUCCEEDED but before the shell recorded holding the lock, so cleanup left
# docs/.doc-index.json.lock behind with no pid — wedging every later writer.
test_index_term_during_lock_acquire_leaves_no_lock() {
  echo "test: I-2: SIGTERM while a writer acquires the lock leaves no lock behind"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local shim before pid rc=0 err
  shim=$(_i2_slow_shim mkdir '*.doc-index.json.lock')
  before=$(hash_file docs/.doc-index.json)
  echo "more" >> docs/architecture.md
  PATH="$shim:$PATH" "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1 &
  pid=$!
  assert_true "precondition: the writer reached the lock's mkdir" _i2_wait_for docs/.doc-index.json.lock
  kill -TERM "$pid" 2>/dev/null || true
  wait "$pid" || rc=$?
  assert_eq "143" "$rc" "writer exits 143"
  assert_eq "" "$(_i2_residue)" "no lock (or tmp) left behind"
  assert_eq "$before" "$(hash_file docs/.doc-index.json)" "index unchanged"
  rc=0
  err=$(DOC_TOOLS_LOCK_TIMEOUT=2 "$DOC_TOOLS" update-index docs/architecture.md 2>&1 >/dev/null) || rc=$?
  assert_eq "0" "$rc" "the next writer is not wedged (stderr: $err)"
  teardown
}

# Same window on the stale-lock breaker's mutex (docs/.doc-index.json.lock.break).
test_index_term_while_breaking_a_stale_lock_leaves_no_mutex() {
  echo "test: I-2: SIGTERM while breaking a stale lock leaves neither the lock nor its mutex"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local shim dead pid rc=0
  sh -c 'exit 0' &
  dead=$!
  wait "$dead" || true
  mkdir docs/.doc-index.json.lock
  echo "$dead" > docs/.doc-index.json.lock/pid
  shim=$(_i2_slow_shim mkdir '*.doc-index.json.lock.break')
  PATH="$shim:$PATH" "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1 &
  pid=$!
  assert_true "precondition: the writer reached the breaker's mkdir" _i2_wait_for docs/.doc-index.json.lock.break
  kill -TERM "$pid" 2>/dev/null || true
  wait "$pid" || rc=$?
  assert_eq "143" "$rc" "writer exits 143"
  assert_eq "" "$(_i2_residue)" "no lock, mutex or tmp left behind"
  teardown
}

# TERM while the writer HOLDS the lock (mid-work: its git log is held open).
# Neither build-index (locks only at the end) nor check-freshness (never
# locks) covers this.
test_index_term_while_holding_the_lock() {
  echo "test: I-2: SIGTERM while a writer holds the lock releases it and leaves the index intact"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local shim before pid rc=0
  shim=$(_i2_slow_shim git '*')
  before=$(hash_file docs/.doc-index.json)
  echo "more" >> docs/architecture.md
  PATH="$shim:$PATH" "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1 &
  pid=$!
  assert_true "precondition: the writer holds the lock" _i2_wait_for docs/.doc-index.json.lock/pid
  kill -TERM "$pid" 2>/dev/null || true
  wait "$pid" || rc=$?
  assert_eq "143" "$rc" "writer exits 143"
  assert_eq "" "$(_i2_residue)" "lock released, no tmp left"
  assert_eq "$before" "$(hash_file docs/.doc-index.json)" "index unchanged"
  teardown
}

# jq >= 1.6 is required (--args / $ARGS.positional). An older jq must fail
# fast with a clear message, not deep inside a writer with a jq usage error.
test_jq_version_gate() {
  echo "test: I-2: doc-tools.sh refuses a jq older than 1.6, accepts 1.6+ and unrecognised builds"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local real_jq shim_dir v out rc
  real_jq=$(command -v jq)
  shim_dir=$(harness_mktemp_d jq-old)
  printf '#!/bin/sh\nif [ "$1" = "--version" ]; then echo "$FAKE_JQ_VERSION"; exit 0; fi\nexec "%s" "$@"\n' \
    "$real_jq" > "$shim_dir/jq"
  chmod +x "$shim_dir/jq"
  for v in "jq-1.5" "jq-1.5-1-a5b5cbe" "jq version 1.3"; do
    rc=0
    out=$(FAKE_JQ_VERSION="$v" PATH="$shim_dir:$PATH" "$DOC_TOOLS" status docs/architecture.md 2>&1 >/dev/null) || rc=$?
    assert_true "'$v' is refused (rc=$rc)" test "$rc" -ne 0
    assert_contains "$out" "jq >= 1.6" "'$v': message names the floor"
    assert_contains "$out" "$v" "'$v': message names the version found"
  done
  for v in "jq-1.6" "jq-1.7.1-apple" "jq-1.8.1" "jq-master-1a2b3c"; do
    rc=0
    out=$(FAKE_JQ_VERSION="$v" PATH="$shim_dir:$PATH" "$DOC_TOOLS" status docs/architecture.md 2>&1 >/dev/null) || rc=$?
    assert_eq "0" "$rc" "'$v' is accepted (stderr: $out)"
  done
  teardown
}

# Each writer was a per-path loop re-parsing the whole index (O(k·N)): 5 jq
# spawns per doc for update-index. A batch run is a constant number of index
# passes, whatever k is.
test_update_index_is_one_batch_pass() {
  local k=20 budget=10
  echo "test: I-2: update-index of $k docs spawns a constant number of jq processes (<= $budget)"
  setup
  _i2_synthetic_index 1000
  mkdir -p docs/real
  local i=0 mapping="" paths=""
  while [ "$i" -lt "$k" ]; do
    echo "# real $i" > "docs/real/r$i.md"
    mapping="${mapping}docs/real/r$i.md:src/:guide"$'\n'
    paths="$paths docs/real/r$i.md"
    i=$((i + 1))
  done
  git add -A && git commit -m "real docs" --quiet
  printf '%s' "$mapping" | "$DOC_TOOLS" add-entry 2>/dev/null
  echo "// v2" >> src/index.js
  git add -A && git commit -m "code change" --quiet
  local real_jq shim_dir spawn_log rc=0
  real_jq=$(command -v jq)
  shim_dir=$(harness_mktemp_d jq-count)
  spawn_log="$shim_dir/spawns"
  : > "$spawn_log"
  printf '#!/bin/sh\necho x >> "%s"\nexec "%s" "$@"\n' "$spawn_log" "$real_jq" > "$shim_dir/jq"
  chmod +x "$shim_dir/jq"
  # shellcheck disable=SC2086  # $paths is a space-separated list of fixed names
  PATH="$shim_dir:$PATH" "$DOC_TOOLS" update-index $paths \
    --unchanged-because "fixture: a batch read against the change, still true" --bulk-attest >/dev/null 2>&1 || rc=$?
  local spawns
  spawns=$(wc -l < "$spawn_log" | tr -d ' ')
  assert_eq "0" "$rc" "update-index exits 0"
  assert_true "update-index of $k docs spawned $spawns jq processes (budget $budget, independent of k)" \
    test "$spawns" -le "$budget"
  local head_src
  head_src=$(git log -1 --format=%H -- src/)
  assert_json_field "$(cat docs/.doc-index.json)" \
    "[.docs | to_entries[] | select(.key | startswith(\"docs/real/\")) | .value.code_commit == \"$head_src\"] | unique | map(tostring) | join(\",\")" \
    "true" "all $k refreshed entries carry the new code_commit"
  teardown
}

# Structural guard, cheaper and more durable than racing: the index has one
# write path, and no trap resumes after INT/TERM.
# _ar_section_offenders <file>: each line between "archive-critical-section:
# begin" and "end" markers whose command is not a builtin, an allowed
# function (each itself builtin-only or proofed) or a _run_signal_proof
# call, or that holds a $(…) command substitution; printed as
# "<line>: <command>". Simple commands are found by joining continuation
# lines, blanking quoted strings and case labels, and splitting on ; && ||
# and |; leading keywords and assignments are skipped.
# shellcheck disable=SC2016  # awk program, not shell expansion
_AR_SECTION_AWK='
BEGIN {
  n = split(": [ echo printf read local return exit trap continue break true shift case esac" \
            " _archive_undo _archive_finish _archive_deprecate_line _ar_print_file" \
            " _signals_defer _run_signal_proof", w, " ")
  for (i = 1; i <= n; i++) ok[w[i]] = 1
  kw["if"] = kw["then"] = kw["elif"] = kw["else"] = kw["fi"] = kw["while"] = kw["do"] = 1
  kw["done"] = kw["!"] = kw["{"] = kw["}"] = 1
}
/archive-critical-section: begin/ { on = 1; next }
/archive-critical-section: end/ { on = 0; next }
!on { next }
{
  line = $0
  if (cont != "") { line = cont " " line; ln = cl } else ln = NR
  if (line ~ /\\$/) { cont = substr(line, 1, length(line) - 1); cl = ln; next }
  cont = ""
  sub(/^[ \t]+/, "", line)
  if (line == "" || line ~ /^#/) next
  if (line ~ /^[A-Za-z_][A-Za-z0-9_]*\(\) \{$/ || line == "}") next
  if (line ~ /\$\([^(]/ || line ~ /`/) { print ln ": command substitution"; next }
  gsub(/"[^"]*"/, "\"\"", line)
  gsub(/\047[^\047]*\047/, "\047\047", line)
  if (line ~ /^[^ ()]+\)( |$)/) sub(/^[^ ()]+\)/, "", line)
  gsub(/;;|&&|\|\||;|\|/, "\n", line)
  m = split(line, f, "\n")
  for (j = 1; j <= m; j++) {
    k = split(f[j], t, /[ \t]+/)
    for (x = 1; x <= k; x++) {
      tok = t[x]
      if (tok == "" || (tok in kw)) continue
      if (tok ~ /^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?=/) {
        # An array or an arithmetic value: the rest is no command.
        if (tok ~ /=\(/ || tok ~ /=\$\(\(/) break
        continue
      }
      if (tok ~ /^[0-9]*[<>]/) break
      if (!(tok in ok)) print ln ": " tok
      break
    }
  }
}'
_ar_section_offenders() {
  awk "$_AR_SECTION_AWK" "$1"
}

test_archive_critical_section_static() {
  echo "test: archive --apply's critical section runs only builtins, its own builtin-only functions and _run_signal_proof calls"
  local src="$SCRIPT_DIR/doc-tools.sh" probe
  assert_eq "2|2" "$(grep -c 'archive-critical-section: begin' "$src")|$(grep -c 'archive-critical-section: end' "$src")" \
    "two marked regions (the helpers and _archive_apply's section)"
  assert_eq "" "$(_ar_section_offenders "$src")" "no external command and no command substitution between the markers"
  probe=$(harness_mktemp section-probe)
  printf '%s\n' '# archive-critical-section: begin' '  local x="a; b" y=1' '  if [ -n "$x" ]; then' \
    '    _run_signal_proof mv -- a b || echo "no | way" >&2' '    cat "$err" >&2' '    z=$(printf x)' \
    '    IFS= read -r v < "$f" || sed 1d "$f"' '  fi' '# archive-critical-section: end' '  cat outside' > "$probe"
  assert_eq "5: cat
6: command substitution
7: sed" "$(_ar_section_offenders "$probe")" "control: the check finds a plain cat, a \$(…) and a sed, and nothing else"
}

test_index_single_write_path_static() {
  echo "test: I-2: doc-tools.sh has one index write path and terminating traps"
  local src scrubbed hits
  src="$SCRIPT_DIR/doc-tools.sh"
  scrubbed=$(harness_mktemp i2-scan)
  awk '{ if ($0 ~ /^[[:space:]]*#/) print ""; else print }' "$src" > "$scrubbed"
  hits=$(grep -nE '>[[:space:]]*"?[$][{]?(index_file|INDEX_FILE)' "$scrubbed" || true)
  assert_eq "" "$hits" "no redirection straight into the index file"
  hits=$(grep -cE '(^|[^[:alnum:]_])mv[[:space:]].*"[$][{]?INDEX_FILE[}]?"' "$scrubbed" || true)
  assert_eq "1" "$hits" "exactly one mv installs the index"
  hits=$(grep -nE '(^|[[:space:]])trap[[:space:]].*RETURN' "$scrubbed" || true)
  assert_eq "" "$hits" "no RETURN trap"
  # The only non-exiting form allowed is the critical-section deferral pair,
  # which records the signal and is always followed by _signals_restore —
  # itself required to re-arm the exiting traps and exit with the recorded
  # status.
  # The one other form is _run_signal_proof's: a subshell that ignores INT
  # and TERM only to exec a child (archive --apply's index writers), so no
  # trap of this run ever resumes.
  hits=$(grep -nE '(^|[[:space:]])trap[[:space:]].*(INT|TERM)' "$scrubbed" \
    | grep -vE "trap 'exit 1(30|43)' (INT|TERM)" \
    | grep -vE "trap '_INDEX_SIG=1(30|43)' (INT|TERM)" \
    | grep -vxE "[0-9]+:  \( trap '' INT TERM; exec \"[$]@\" \)" || true)
  assert_eq "" "$hits" "every INT/TERM trap terminates (exit 130 / 143), is the deferral pair, or execs a child"
  local proof
  proof=$(sed -n '/^_run_signal_proof() {/,/^}/p' "$scrubbed")
  assert_eq "_run_signal_proof() {
  ( trap '' INT TERM; exec \"\$@\" )
}" "$proof" "_run_signal_proof ignores INT/TERM only in a subshell that execs its child"
  hits=$(grep -cF "( trap '' INT TERM; exec \"\$@\" )" "$scrubbed" || true)
  assert_eq "1" "$hits" "and that line appears once"
  local restore
  restore=$(sed -n '/^_signals_restore() {/,/^}/p' "$scrubbed")
  assert_contains "$restore" "trap 'exit 130' INT" "_signals_restore re-arms the INT exit trap"
  assert_contains "$restore" "trap 'exit 143' TERM" "_signals_restore re-arms the TERM exit trap"
  assert_contains "$restore" 'exit "$_INDEX_SIG"' "_signals_restore exits with a deferred signal's status"
}

# --- CLI and input robustness (sweep 05ea982 I-4) ------------------------------
#
# Most callers are LLM agents, so doc-tools.sh cannot trust its command line or
# its stdin. These pin: flags anywhere in either spelling (--flag X, --flag=X);
# unknown options refused with exit 2 before anything is read or written; one
# validated mapping-line parser; one freshness path shared by check-freshness
# and status; path-segment --code-refs matching; and no git failure read as
# "no history".

# The rows (verb|handler|needs|options) of doc-tools.sh's verb table, read from
# the source. The dispatcher and usage() are both generated from this table.
_i4_table_rows() {
  grep -E '^[a-z][a-z-]*( [a-z][a-z-]*)?[|]cmd_[a-z_]+[|](repo|deps|none)[|]' \
    "$SCRIPT_DIR/doc-tools.sh" || true
}

# SHA-256 of a file's bytes, read from stdin: the harness hash_file passes the
# name as an argument, so a backslash in it prefixes the digest with "\".
_i4_sha() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum < "$1" | awk '{print $1}'
  else
    shasum -a 256 < "$1" | awk '{print $1}'
  fi
}

# A 40- or 64-hex object id and nothing else (a newline is not hex).
_i4_is_sha() {
  case "$1" in
    ''|*[!0-9a-f]*) return 1 ;;
  esac
  [ "${#1}" -eq 40 ] || [ "${#1}" -eq 64 ]
}

# Sorted, comma-joined .docs keys of a check-freshness report.
_i4_keys() {
  jq -r '.docs | keys | join(",")' <<<"$1"
}

test_i4_help_lists_every_dispatchable_verb() {
  echo "test: I-4: --help exits 0 (anywhere, without jq or git) and lists every dispatchable verb"
  local nogit bare out rc arg
  nogit=$(harness_mktemp_d i4-nogit)
  bare=$(harness_mktemp_d i4-path)
  ln -s "$(command -v dirname)" "$bare/dirname"
  for arg in --help -h help; do
    rc=0
    out=$(cd "$nogit" && GIT_CEILING_DIRECTORIES="$SUITE_TMP" PATH="$bare" "$DOC_TOOLS" "$arg" 2>&1) || rc=$?
    assert_eq "0" "$rc" "'$arg' exits 0 outside a git repo with neither jq nor git on PATH"
    assert_contains "$out" "Usage: doc-tools.sh" "'$arg' prints the usage"
  done

  local help rows row verb count=0 unlisted="" undispatched=""
  help=$("$DOC_TOOLS" --help 2>&1) || true
  rows=$(_i4_table_rows)
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    count=$((count + 1))
    verb="${row%%|*}"
    grep -qE "^  ${verb}( |\$)" <<<"$help" || unlisted="$unlisted '$verb'"
    rc=0
    # shellcheck disable=SC2086  # a two-word verb ("fragments merge") is two arguments
    out=$(cd "$nogit" && GIT_CEILING_DIRECTORIES="$SUITE_TMP" "$DOC_TOOLS" $verb --help 2>&1) || rc=$?
    { [ "$rc" = 0 ] && grep -qF "doc-tools.sh $verb" <<<"$out"; } || undispatched="$undispatched '$verb'(rc=$rc)"
  done <<<"$rows"
  assert_true "the verb table has a row per subcommand ($count found)" test "$count" -ge 19
  assert_eq "" "$unlisted" "--help lists every verb in the table"
  assert_eq "" "$undispatched" "every table verb dispatches: '<verb> --help' exits 0 anywhere"

  # No second dispatch list: every cmd_* handler is reached through the table.
  local handler orphans=""
  while IFS= read -r handler; do
    [ -n "$handler" ] || continue
    grep -qE "[|]${handler}[|]" <<<"$rows" || orphans="$orphans $handler"
  done < <(grep -oE '^cmd_[a-z_]+\(\)' "$SCRIPT_DIR/doc-tools.sh" | sed 's/()$//' | sort -u)
  assert_eq "" "$orphans" "every cmd_* handler has a table row (no dispatch path outside the table)"

  # Independent of the table: every verb SKILL.md's tooling table names.
  local missing_skill=""
  while IFS= read -r verb; do
    [ -n "$verb" ] || continue
    grep -qE "^  ${verb}( |\$)" <<<"$help" || missing_skill="$missing_skill $verb"
  done < <(grep -oE '^[|] `doc-tools\.sh [a-z-]+`' "$SCRIPT_DIR/../skills/doc-superpowers/SKILL.md" \
             | sed -E 's/.*doc-tools\.sh ([a-z-]+)`$/\1/' | sort -u)
  assert_eq "" "$missing_skill" "--help lists every verb in SKILL.md's tooling table"

  # bump-version's help names exactly the files it writes (VERSION_FILES).
  local bump f wrong=""
  bump=$("$DOC_TOOLS" bump-version --help 2>&1) || true
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    grep -qF -- "$f" <<<"$bump" || wrong="$wrong $f"
  done < <(sed -n '/^VERSION_FILES=(/,/^)/p' "$SCRIPT_DIR/doc-tools.sh" | sed -n 's/^ *"\([^:]*\):.*/\1/p')
  assert_eq "" "$wrong" "bump-version --help names every VERSION_FILES entry"
  assert_contains "$bump" "never written" "bump-version --help says RELEASE-NOTES.md is never written"
  assert_contains "$bump" "scripts/search/launch.sh" "bump-version --help names the launcher stamp it also writes"
  assert_contains "$bump" "references/search-rule.md" "bump-version --help names the search-rule stamp it also writes"
  assert_contains "$bump" "references/writing-rule.md" "bump-version --help names the writing-rule stamp it also writes"
}

test_i4_flags_anywhere_and_unknown_flags_exit_2() {
  echo "test: I-4: --flag X / --flag=X anywhere; unknown options exit 2 and touch nothing"
  setup
  echo "# design" > docs/design.md
  echo "# old" > docs/old.md
  git add -A && git commit -m docs --quiet
  printf '%s\n' "docs/architecture.md:src/:architecture" "docs/design.md:src/:design" \
    "docs/old.md:src/:design" | "$DOC_TOOLS" build-index
  local rc json
  # The flag AFTER the path used to deprecate the successor, rc 0.
  rc=0
  "$DOC_TOOLS" deprecate-entry docs/architecture.md --superseded-by docs/design.md >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "deprecate-entry <old> --superseded-by <new> exits 0"
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/architecture.md"].status' "deprecated" "<old> is deprecated"
  assert_json_field "$json" '.docs["docs/architecture.md"].superseded_by' "docs/design.md" "<old>.superseded_by is <new>"
  assert_json_field "$json" '.docs["docs/design.md"].status // "absent"' "absent" "<new>, the successor, is NOT deprecated"
  rc=0
  "$DOC_TOOLS" deprecate-entry --superseded-by=docs/design.md docs/old.md >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "--superseded-by=<path> exits 0"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/old.md"].superseded_by' "docs/design.md" \
    "--superseded-by=<path> is honoured"

  local before cmd out
  before=$(hash_file docs/.doc-index.json)
  for cmd in "check-freshness --bogus" "check-freshness --code-refs" "check-freshness docs/design.md" \
      "build-index --bogus" "add-entry --bogus" "add-entry docs/design.md" \
      "update-index --bogus docs/design.md" "update-index docs/design.md -x" \
      "remove-entry --bogus docs/design.md" "deprecate-entry docs/design.md --bogus" \
      "deprecate-entry docs/design.md --superseded-by" "move-entry --bogus docs/design.md docs/x.md" \
      "undeprecate-entry docs/design.md --bogus" "undeprecate-entry docs/design.md --clear-superseded-by=x" \
      "status docs/design.md --bogus" "check-version --bogus" "fragments list --bogus"; do
    rc=0
    # shellcheck disable=SC2086  # $cmd is a fixed word list
    out=$(echo "docs/design.md:src/:design" | "$DOC_TOOLS" $cmd 2>&1 >/dev/null) || rc=$?
    assert_eq "2" "$rc" "'$cmd' exits 2 (stderr: $out)"
    assert_eq "$before" "$(hash_file docs/.doc-index.json)" "'$cmd' leaves the index byte-identical"
  done

  # --help on a writer prints its usage; it used to run remove-entry on "--help".
  rc=0
  out=$("$DOC_TOOLS" remove-entry --help 2>&1) || rc=$?
  assert_eq "0" "$rc" "remove-entry --help exits 0"
  assert_contains "$out" "doc-tools.sh remove-entry" "remove-entry --help prints remove-entry's usage"
  assert_eq "$before" "$(hash_file docs/.doc-index.json)" "remove-entry --help writes nothing"

  # --code-refs=<path> used to be ignored (a full report came back).
  echo "// v2" >> src/index.js
  git add -A && git commit -m code --quiet
  out=$("$DOC_TOOLS" check-freshness --code-refs=lib/) || true
  assert_json_field "$out" '.docs | length' "0" "--code-refs=<path> is honoured (no doc covers lib/)"
  teardown
}

test_i4_build_index_refuses_empty_input_and_existing_index() {
  echo "test: I-4: build-index refuses empty stdin, and a non-empty index without --force"
  setup
  local rc before
  rc=0
  "$DOC_TOOLS" build-index </dev/null >/dev/null 2>&1 || rc=$?
  assert_true "build-index </dev/null with no index exits non-zero (rc=$rc)" test "$rc" -ne 0
  assert_file_not_exists docs/.doc-index.json "no empty index is created"
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  jq '.docs["docs/architecture.md"].status = "deprecated"' docs/.doc-index.json > docs/.i4.tmp
  mv docs/.i4.tmp docs/.doc-index.json
  before=$(hash_file docs/.doc-index.json)
  rc=0
  "$DOC_TOOLS" build-index </dev/null >/dev/null 2>&1 || rc=$?
  assert_true "build-index </dev/null over an existing index exits non-zero (rc=$rc)" test "$rc" -ne 0
  assert_eq "$before" "$(hash_file docs/.doc-index.json)" "…and leaves it byte-identical"
  echo "# w" > docs/workflows.md
  local err
  rc=0
  err=$(echo "docs/workflows.md:src/:workflows" | "$DOC_TOOLS" build-index 2>&1 >/dev/null) || rc=$?
  assert_true "build-index over a non-empty index without --force exits non-zero (rc=$rc)" test "$rc" -ne 0
  assert_contains "$err" "--force" "…and says --force is how to rebuild"
  # P-M5: one description of --force everywhere (SKILL.md, --help, this refusal).
  assert_contains "$err" "build-index --force to rebuild from scratch (every entry is re-recorded unverified; only each re-indexed key's deprecation is kept)." \
    "…saying what --force keeps: only each re-indexed key's deprecation (P-M5)"
  assert_eq "$before" "$(hash_file docs/.doc-index.json)" "…and leaves it byte-identical (the deprecation survives)"
  rc=0
  "$DOC_TOOLS" build-index --help </dev/null >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "build-index --help </dev/null exits 0"
  assert_eq "$before" "$(hash_file docs/.doc-index.json)" "…and writes nothing"
  rc=0
  echo "docs/workflows.md:src/:workflows" | "$DOC_TOOLS" build-index --force >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "build-index --force rebuilds a non-empty index"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs | keys | join(",")' "docs/workflows.md" "--force replaced the index"
  rc=0
  "$DOC_TOOLS" build-index --force </dev/null >/dev/null 2>&1 || rc=$?
  assert_true "build-index --force with empty stdin still exits non-zero (rc=$rc)" test "$rc" -ne 0
  assert_json_field "$(cat docs/.doc-index.json)" '.docs | length' "1" "…and does not empty the index"
  teardown
}

test_i4_mapping_line_parser() {
  echo "test: I-4: mapping lines — bare path, CRLF, 'a, b', ':' in a path, a typo'd ref"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local d
  for d in bare crlf spaced typo; do echo "# $d" > "docs/$d.md"; done
  echo "# ab" > "docs/a:b.md"
  git add -A && git commit -m docs --quiet
  local out rc=0 json
  out=$(printf '%s\n' "docs/bare.md" "docs/crlf.md:src/:guide"$'\r' "docs/spaced.md:src/index.js, src/ :guide" \
          "docs/a:b.md:src/:guide" "docs/typo.md:srcc/:guide" | "$DOC_TOOLS" add-entry 2>&1) || rc=$?
  json=$(cat docs/.doc-index.json)
  assert_true "add-entry exits non-zero when a line is rejected (rc=$rc)" test "$rc" -ne 0
  assert_json_field "$json" '.docs | has("docs/bare.md")' "false" \
    "a bare path is rejected, not split into refs + doc_type"
  assert_contains "$out" "docs/bare.md" "the rejection names the bare-path line"
  assert_json_field "$json" '.docs["docs/crlf.md"].doc_type' "guide" "CRLF: doc_type has no trailing CR"
  assert_json_field "$json" '.docs["docs/spaced.md"].code_refs | join("|")' "src/index.js|src/" \
    "'a, b' refs are trimmed"
  assert_json_field "$json" '.docs["docs/spaced.md"].code_commit | type' "string" \
    "…and the same trimmed refs reach git (code_commit is set)"
  assert_json_field "$json" '[.docs | keys[] | select(startswith("docs/a"))] | join(",")' "docs/architecture.md" \
    "a path containing ':' is rejected, never re-keyed as docs/a"
  assert_contains "$out" "srcc/" "a ref that matches no tracked path is warned about"
  assert_json_field "$json" '.docs["docs/typo.md"].code_refs | join(",")' "srcc/" "…but the entry is still added"
  # The short forms: one ':' in the path and no doc_type, or no doc_type field
  # at all. Both used to key the entry docs/a with ref b.md, rc 0.
  local form
  for form in "docs/a:b.md" "docs/a:b.md:src/"; do
    rc=0
    out=$(printf '%s\n' "$form" | "$DOC_TOOLS" add-entry 2>&1) || rc=$?
    json=$(cat docs/.doc-index.json)
    assert_true "add-entry '$form' exits non-zero (rc=$rc)" test "$rc" -ne 0
    assert_json_field "$json" '.docs | has("docs/a")' "false" "'$form' is not keyed as docs/a"
    assert_contains "$out" "ambiguous" "'$form' is rejected as ambiguous"
  done
  # build-index replaces the whole index, so one bad line aborts all of it.
  rc=0
  printf '%s\n' "docs/crlf.md:src/:guide" "docs/bare.md" | "$DOC_TOOLS" build-index --force >/dev/null 2>&1 || rc=$?
  assert_true "build-index --force refuses input with a bare-path line (rc=$rc)" test "$rc" -ne 0
  assert_json_field "$(cat docs/.doc-index.json)" '.docs | has("docs/spaced.md")' "true" "…and leaves the index as it was"
  rc=0
  printf '%s\n' "docs/crlf.md:src/:guide" "docs/a:b.md:src/" | "$DOC_TOOLS" build-index --force >/dev/null 2>&1 || rc=$?
  assert_true "build-index --force refuses an ambiguous ':' path line (rc=$rc)" test "$rc" -ne 0
  assert_json_field "$(cat docs/.doc-index.json)" '.docs | has("docs/spaced.md")' "true" "…and leaves the index as it was"
  teardown
}

test_i4_check_freshness_and_status_agree() {
  echo "test: I-4: check-freshness and status agree (null code_commit/content_hash, empty doc_type, ',,' and ',' refs, globs, TAB key)"
  setup
  printf 'c\n' > src/c.txt
  printf 'd\n' > src/d.txt
  printf 'ab\n' > 'src/a,b.txt'
  printf 'x\n' > src/x.js
  local tabkey="docs/tab"$'\t'"key.md" k
  for k in null-commit null-hash empty-type phantom glob comma dep; do echo "# $k" > "docs/$k.md"; done
  echo "# tab" > "$tabkey"
  git add -A && git commit -m "docs + code" --quiet
  local old head_src
  old=$(git rev-parse HEAD)
  printf 'c2\n' > src/c.txt
  printf 'ab2\n' > 'src/a,b.txt'
  git rm -q src/x.js
  echo "// v2" >> src/index.js
  git add -A && git commit -m "code change" --quiet
  head_src=$(git rev-list -1 HEAD -- src/)
  # shellcheck disable=SC2016  # jq program
  jq -n --arg old "$old" --arg head "$head_src" --arg tab "$tabkey" \
    --arg h_nc "sha256:$(_i4_sha docs/null-commit.md)" --arg h_et "sha256:$(_i4_sha docs/empty-type.md)" \
    --arg h_ph "sha256:$(_i4_sha docs/phantom.md)" --arg h_gl "sha256:$(_i4_sha docs/glob.md)" \
    --arg h_co "sha256:$(_i4_sha docs/comma.md)" --arg h_tb "sha256:$(_i4_sha "$tabkey")" \
    'def e($h; $refs; $c; $t): {content_hash: $h, code_refs: $refs, code_commit: $c, doc_type: $t,
       status: "current", replaces: null, superseded_by: null, last_verified: "2026-01-01T00:00:00Z"};
    {schema_version: 2, generated_by: "doc-superpowers", generated_at: "2026-01-01T00:00:00Z", build_commit: $old,
     docs: {
       "docs/null-commit.md": e($h_nc; ["src/"]; null; "guide"),
       "docs/null-hash.md": e(null; ["src/"]; $head; "guide"),
       "docs/empty-type.md": (e($h_et; ["src/"]; $old; "") | del(.last_verified)),
       "docs/phantom.md": e($h_ph; ["src/c.txt", "", "src/d.txt"]; $old; "guide"),
       "docs/glob.md": e($h_gl; ["src/*.js"]; $old; "guide"),
       "docs/comma.md": e($h_co; ["src/a,b.txt"]; $old; "guide"),
       "docs/dep.md": (e(null; ["src/"]; $old; "guide") | .status = "deprecated"),
       "docs/gone.md": e(null; ["src/"]; $old; "guide"),
       ($tab): e($h_tb; ["src/"]; $head; "guide")
     }}' > docs/.doc-index.json
  local cf rc=0
  cf=$("$DOC_TOOLS" check-freshness) || rc=$?
  assert_eq "0" "$rc" "check-freshness exits 0"
  local key st a b mismatches=""
  while IFS= read -r key; do
    st=$("$DOC_TOOLS" status "$key" 2>&1) || true
    a=$(jq -S -c 'del(.path)' <<<"$st" 2>/dev/null || printf 'invalid: %s' "$st")
    b=$(jq -S -c --arg k "$key" '.docs[$k]' <<<"$cf")
    [ "$a" = "$b" ] || mismatches="${mismatches}  ${key}: status=${a} check-freshness=${b}"$'\n'
  done < <(jq -r '.docs | keys[]' docs/.doc-index.json)
  assert_eq "" "$mismatches" "status and check-freshness report the same object for every entry"
  assert_json_field "$cf" '.docs["docs/null-commit.md"].status' "stale" "a null code_commit with code present is stale"
  assert_json_field "$cf" '.docs["docs/null-hash.md"].status' "current" "a null content_hash does not shift the columns"
  assert_json_field "$cf" '.docs["docs/null-hash.md"].doc_modified' "true" "…and reads as doc_modified"
  assert_json_field "$cf" '.docs["docs/empty-type.md"].status' "stale" "an empty doc_type / no last_verified: stale code still stale"
  assert_json_field "$cf" '.docs["docs/phantom.md"].status' "stale" "a phantom '' ref (',,') does not hide the change"
  assert_json_field "$cf" '.docs["docs/phantom.md"].code_refs_changed | join(",")' "src/c.txt" "…and only the changed ref is listed"
  assert_json_field "$cf" '.docs["docs/comma.md"].status' "stale" "a ref containing ',' is one ref"
  assert_json_field "$cf" '.docs["docs/glob.md"].code_refs_changed | join(",")' "src/*.js" \
    "a glob ref reaches git verbatim, never shell-expanded"
  assert_json_field "$cf" '.docs["docs/tab\tkey.md"].status' "current" "a TAB in a key is not @tsv-escaped into a missing doc"
  assert_json_field "$cf" '.docs["docs/dep.md"].status' "deprecated" "deprecated is preserved"
  assert_json_field "$cf" '.docs["docs/gone.md"].status' "missing" "a doc not on disk is missing"
  assert_json_field "$cf" '.summary | "\(.current) \(.stale) \(.missing) \(.deprecated)"' "2 5 1 1" \
    "summary counts match the entries"
  teardown
}

test_i4_code_refs_match_by_path_segment() {
  echo "test: I-4: --code-refs matches by path segment; --code-refs-from <file|-> takes the same list"
  setup
  mkdir -p src/m1 src/m10
  echo a > src/m1/a.js
  echo x > src/m10/x.js
  local d
  for d in m1 m10 src; do echo "# $d" > "docs/$d.md"; done
  git add -A && git commit -m tree --quiet
  printf '%s\n' "docs/m1.md:src/m1:guide" "docs/m10.md:src/m10/x.js:guide" "docs/src.md:src/:guide" \
    | "$DOC_TOOLS" build-index 2>/dev/null
  local out list
  out=$("$DOC_TOOLS" check-freshness --code-refs src/m1) || true
  assert_eq "docs/m1.md,docs/src.md" "$(_i4_keys "$out")" "src/m1 matches src/m1 and its parent src/, never src/m10/x.js"
  out=$("$DOC_TOOLS" check-freshness --code-refs src/m1/a.js) || true
  assert_eq "docs/m1.md,docs/src.md" "$(_i4_keys "$out")" "a file under a ref matches that ref"
  out=$("$DOC_TOOLS" check-freshness --code-refs=src/m10/) || true
  assert_eq "docs/m10.md,docs/src.md" "$(_i4_keys "$out")" "--code-refs=<dir>/ matches the refs below it"
  out=$("$DOC_TOOLS" check-freshness --code-refs src/m1/a.js src/m10/x.js) || true
  assert_eq "docs/m1.md,docs/m10.md,docs/src.md" "$(_i4_keys "$out")" "--code-refs takes several paths (the hooks' form)"
  out=$("$DOC_TOOLS" check-freshness --code-refs '') || true
  assert_eq "" "$(_i4_keys "$out")" "an empty --code-refs value matches nothing (it used to match everything)"
  list=$(harness_mktemp i4-list)
  printf 'src/m1/a.js\r\n\nsrc/m10/x.js\r\n' > "$list"
  out=$("$DOC_TOOLS" check-freshness --code-refs-from "$list") || true
  assert_eq "docs/m1.md,docs/m10.md,docs/src.md" "$(_i4_keys "$out")" "--code-refs-from <file> (CRLF, blank line) scopes like --code-refs"
  out=$(printf 'src/m10/x.js\n' | "$DOC_TOOLS" check-freshness --code-refs-from -) || true
  assert_eq "docs/m10.md,docs/src.md" "$(_i4_keys "$out")" "--code-refs-from - reads the list from stdin"
  out=$(: | "$DOC_TOOLS" check-freshness --code-refs-from -) || true
  assert_eq "" "$(_i4_keys "$out")" "an empty list scopes to no docs"
  teardown
}

test_i4_doc_paths_normalized_and_targets_deduped() {
  echo "test: I-4: docs//x.md is docs/x.md; a repeated target counts once; a '-' path is refused"
  setup
  echo "# x" > docs/x.md
  echo "# y" > docs/y.md
  git add -A && git commit -m docs --quiet
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  printf '%s\n' "docs//x.md:src/:guide" "docs/y.md:src/:guide" | "$DOC_TOOLS" add-entry 2>/dev/null
  local json out rc
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs | has("docs/x.md")' "true" "docs//x.md is stored as docs/x.md"
  assert_json_field "$json" '.docs | has("docs//x.md")' "false" "…not as a separate docs//x.md key"
  echo "more" >> docs/x.md
  out=$("$DOC_TOOLS" update-index docs/x.md docs//x.md 2>&1) || true
  assert_contains "$out" "Refreshed 1 entry:" "update-index docs/x.md docs//x.md refreshes one entry"
  out=$("$DOC_TOOLS" deprecate-entry docs/y.md docs/y.md 2>&1) || true
  assert_contains "$out" "Deprecated 1 entry:" "deprecate-entry counts a repeated target once"
  assert_eq "1" "$(grep -c '^  docs/y.md$' <<<"$out")" "…and lists it once"
  out=$("$DOC_TOOLS" remove-entry docs/x.md docs//x.md docs/x.md 2>&1) || true
  assert_contains "$out" "Removed 1 entry:" "remove-entry counts a repeated target once"
  assert_eq "1" "$(grep -c '^  docs/x.md$' <<<"$out")" "…and lists it once"
  assert_not_contains "$out" "SKIP" "…and does not report the repeat as not found"
  rc=0
  out=$("$DOC_TOOLS" update-index -- -x.md 2>&1) || rc=$?
  assert_true "a doc path starting with '-' is refused (rc=$rc)" test "$rc" -ne 0
  assert_contains "$out" "'-x.md'" "…naming the path"
  teardown
}

test_i4_outside_a_git_repo() {
  echo "test: I-4: outside a git repo every index/git verb exits non-zero; help still exits 0"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local nogit cmd rc out before
  nogit=$(harness_mktemp_d i4-nogit)
  mkdir -p "$nogit/docs"
  cp docs/.doc-index.json docs/architecture.md "$nogit/docs/"
  cd "$nogit"
  before=$(hash_file docs/.doc-index.json)
  for cmd in "check-freshness" "status docs/architecture.md" "update-index docs/architecture.md" \
      "remove-entry docs/architecture.md" "deprecate-entry docs/architecture.md" \
      "undeprecate-entry docs/architecture.md" \
      "move-entry docs/architecture.md docs/b.md" "add-entry" "build-index --force" \
      "fragments merge HEAD~1 HEAD"; do
    rc=0
    # shellcheck disable=SC2086  # $cmd is a fixed word list
    out=$(echo "docs/architecture.md:src/:architecture" \
            | GIT_CEILING_DIRECTORIES="$SUITE_TMP" "$DOC_TOOLS" $cmd 2>&1 >/dev/null) || rc=$?
    assert_true "'$cmd' exits non-zero outside a git repo (rc=$rc)" test "$rc" -ne 0
    assert_contains "$out" "git repository" "'$cmd' says it needs a git repository"
  done
  assert_eq "$before" "$(hash_file docs/.doc-index.json)" "no verb touched the index"
  for cmd in "--help" "help" "status --help" "help status"; do
    rc=0
    # shellcheck disable=SC2086
    GIT_CEILING_DIRECTORIES="$SUITE_TMP" "$DOC_TOOLS" $cmd >/dev/null 2>&1 || rc=$?
    assert_eq "0" "$rc" "'$cmd' exits 0 outside a git repo"
  done
  cd "$TEST_DIR"
  teardown
}

test_i4_show_signature_does_not_leak_into_code_commit() {
  echo "test: I-4: with log.showSignature=true on a signed history, code_commit is a bare SHA"
  setup
  if ! command -v ssh-keygen >/dev/null 2>&1; then
    record_skip "I-4 log.showSignature: ssh-keygen not available to sign a fixture commit"
    teardown
    return 0
  fi
  ssh-keygen -q -t ed25519 -N '' -f "$HOME/sign" -C test
  git config gpg.format ssh
  git config user.signingkey "$HOME/sign.pub"
  echo "// signed" >> src/index.js
  git add -A && git commit -S -m signed --quiet
  git config log.showSignature true
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index 2>/dev/null
  local cc rc
  cc=$(jq -r '.docs["docs/architecture.md"].code_commit' docs/.doc-index.json)
  assert_true "build-index writes a bare SHA (got: $cc)" _i4_is_sha "$cc"
  echo "# w" > docs/workflows.md
  echo "docs/workflows.md:src/:workflows" | "$DOC_TOOLS" add-entry 2>/dev/null
  cc=$(jq -r '.docs["docs/workflows.md"].code_commit' docs/.doc-index.json)
  assert_true "add-entry writes a bare SHA (got: $cc)" _i4_is_sha "$cc"
  echo "more" >> docs/architecture.md
  rc=0
  "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "update-index exits 0"
  cc=$(jq -r '.docs["docs/architecture.md"].code_commit' docs/.doc-index.json)
  assert_true "update-index writes a bare SHA (got: $cc)" _i4_is_sha "$cc"
  assert_json_field "$("$DOC_TOOLS" check-freshness)" '.summary.stale' "0" "…and nothing reads as stale"
  teardown
}

test_i4_unborn_head() {
  echo "test: I-4: on an unborn HEAD build_commit and repo_head are null (not \"HEAD\\nunknown\")"
  setup
  local unborn rc out
  unborn=$(harness_mktemp_d i4-unborn)
  cd "$unborn"
  git init -q -b main 2>/dev/null || { git init -q && git symbolic-ref HEAD refs/heads/main; }
  mkdir docs
  echo "# a" > docs/a.md
  rc=0
  echo "docs/a.md:src/:guide" | "$DOC_TOOLS" build-index 2>/dev/null || rc=$?
  assert_eq "0" "$rc" "build-index exits 0 on an unborn HEAD"
  assert_json_field "$(cat docs/.doc-index.json)" '.build_commit' "null" "build_commit is null"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/a.md"].code_commit' "null" "code_commit is null"
  rc=0
  out=$("$DOC_TOOLS" check-freshness 2>/dev/null) || rc=$?
  assert_eq "0" "$rc" "check-freshness exits 0 on an unborn HEAD"
  assert_json_field "$out" '.repo_head' "null" "repo_head is null"
  assert_json_field "$out" '.docs["docs/a.md"].status' "current" "the doc reads as current"
  cd "$TEST_DIR"
  teardown
}

test_i4_update_index_unknown_key_applies_the_rest() {
  echo "test: I-4: update-index with an unknown key refreshes the known ones, then exits 1"
  setup
  echo "# w" > docs/workflows.md
  git add -A && git commit -m w --quiet
  printf '%s\n' "docs/architecture.md:src/:architecture" "docs/workflows.md:src/:workflows" \
    | "$DOC_TOOLS" build-index
  echo "// v2" >> src/index.js
  git add -A && git commit -m code --quiet
  echo "# Architecture v2" > docs/architecture.md
  echo "# w v2" > docs/workflows.md
  local out rc=0
  out=$("$DOC_TOOLS" update-index docs/architecture.md docs/nope.md docs/workflows.md 2>&1) || rc=$?
  assert_eq "1" "$rc" "exits 1 because one key is not indexed"
  assert_contains "$out" "docs/nope.md" "names the unknown key"
  assert_contains "$out" "add-entry" "points at add-entry"
  assert_contains "$out" "Refreshed 2 entries:" "the indexed keys are still refreshed"
  assert_json_field "$("$DOC_TOOLS" check-freshness)" '.summary.stale' "0" "…so neither is stale"
  teardown
}

test_i4_hostile_names_and_stored_values() {
  echo "test: I-4: '\\' and '-' doc names hash their own bytes; a stored code_commit never reaches git as an option"
  setup
  printf '# back\n' > 'docs/back\slash.md'
  printf '# dash\n' > ./-
  git add -A && git commit -m names --quiet
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  printf '%s\n' 'docs/back\slash.md:src/:guide' | "$DOC_TOOLS" add-entry 2>/dev/null
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/back\\slash.md"].content_hash' \
    "sha256:$(_i4_sha 'docs/back\slash.md')" "a '\\' in the name: content_hash is the file's own hash"
  # An index key "-" (hand-edited: writers refuse it) must hash the FILE "-",
  # not drain stdin — in the old loop, stdin was the record stream itself.
  local head
  head=$(git rev-list -1 HEAD -- src/)
  # shellcheck disable=SC2016  # jq program
  jq --arg h "sha256:$(_i4_sha ./-)" --arg c "$head" \
    '.docs = ({"-": {content_hash: $h, code_refs: ["src/"], code_commit: $c, doc_type: "guide",
        status: "current", replaces: null, superseded_by: null, last_verified: "2026-01-01T00:00:00Z"}} + .docs)' \
    docs/.doc-index.json > docs/.i4.tmp
  mv docs/.i4.tmp docs/.doc-index.json
  local out rc=0
  out=$(printf 'stdin bytes\n' | "$DOC_TOOLS" check-freshness) || rc=$?
  assert_eq "0" "$rc" "check-freshness exits 0 with a '-' key"
  assert_json_field "$out" '.docs | length' "3" "every entry is reported (the '-' key did not drain the record stream)"
  assert_json_field "$out" '.docs["-"].doc_modified' "false" "the '-' key hashes the file named '-', not stdin"
  # A code_commit shaped like an option reached `git rev-list` as one (the old
  # script wrote a file "pwned..HEAD"). The "-" key goes first: in the old loop
  # it drained the records before this entry was ever evaluated. Checked on a
  # legacy entry (no code_oids: the commit logic, where it is the baseline)
  # and on a stale v3 entry (where it only feeds commits_behind).
  jq 'del(.docs["-"]) | .docs["docs/architecture.md"] |= (.code_commit = "--output=pwned" | del(.code_oids))' \
    docs/.doc-index.json > docs/.i4.tmp
  mv docs/.i4.tmp docs/.doc-index.json
  rc=0
  out=$("$DOC_TOOLS" check-freshness) || rc=$?
  assert_eq "0" "$rc" "check-freshness exits 0 with an option-shaped code_commit"
  assert_eq "" "$(ls -a | grep '^pwned' || true)" "a code_commit of '--output=pwned' created no file"
  assert_json_field "$out" '.docs["docs/architecture.md"].status' "stale" \
    "legacy entry: a stored code_commit that is not an object id reads as no baseline (stale)"
  echo "// v2" >> src/index.js
  git add -A && git commit -m v2 --quiet
  jq '.docs["docs/back\\slash.md"].code_commit = "--output=pwned"' docs/.doc-index.json > docs/.i4.tmp
  mv docs/.i4.tmp docs/.doc-index.json
  rc=0
  out=$("$DOC_TOOLS" check-freshness) || rc=$?
  assert_eq "0" "$rc" "check-freshness exits 0 with an option-shaped code_commit on a stale v3 entry"
  assert_eq "" "$(ls -a | grep '^pwned' || true)" "…which created no file either"
  assert_json_field "$out" '.docs["docs/back\\slash.md"] | "\(.status) \(.commits_behind)"' "stale null" \
    "v3 entry: stale by content; commits_behind is null (no usable baseline commit)"
  teardown
}

# The option specs in the verb table contain "*" (code-refs-from=*). Split
# unquoted, a spec underwent pathname expansion: a file named
# "code-refs-from=zz" in the working directory made --code-refs-from unknown.
test_i4_option_spec_is_not_glob_expanded() {
  echo "test: I-4: a file named like an option spec does not change which options a verb takes"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  : > "code-refs-from=zz"
  local out rc=0
  out=$(printf 'src/index.js\n' | "$DOC_TOOLS" check-freshness --code-refs-from - 2>&1) || rc=$?
  assert_eq "0" "$rc" "--code-refs-from - still works with 'code-refs-from=zz' in the cwd (output: ${out:0:200})"
  assert_json_field "$out" '.docs | keys | join(",")' "docs/architecture.md" "…and still scopes the report"
  rm -f "code-refs-from=zz"
  teardown
}

# Every wrong-number-of-arguments error is a usage error: exit 2, index
# untouched (status used to exit 1 for two paths, bump-version 2 for two
# versions; missing paths exited 1 everywhere).
test_i4_arity_errors_exit_2() {
  echo "test: I-4: every wrong-number-of-arguments error exits 2 and writes nothing"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local before cmd rc out
  before=$(hash_file docs/.doc-index.json)
  for cmd in "status" "status docs/architecture.md docs/x.md" "update-index" "remove-entry" \
      "deprecate-entry" "deprecate-entry --superseded-by docs/architecture.md" "move-entry" \
      "undeprecate-entry" "undeprecate-entry --clear-superseded-by" \
      "move-entry docs/architecture.md" "move-entry docs/a.md docs/b.md docs/c.md" \
      "bump-version" "bump-version 1.0.0 2.0.0" "fragments validate" "fragments validate a.md b.md" \
      "fragments merge HEAD" "fragments merge HEAD~1 HEAD extra" "implementation-status" \
      "set-implementation" "set-implementation docs/architecture.md" \
      "set-implementation docs/architecture.md docs/x.md --ref PR:1 --status complete" \
      "set-code-refs" "set-code-refs docs/architecture.md" "set-code-refs --refs src/" \
      "set-code-refs docs/architecture.md docs/x.md --refs src/" "move-entry --stdin docs/architecture.md" \
      "set-code-refs --stdin docs/architecture.md" "set-doc-type --stdin docs/architecture.md" \
      "upgrade-entries" "upgrade-entries --all docs/architecture.md" \
      "check-version extra" "fragments list extra" "tools status extra" "help status extra"; do
    rc=0
    # shellcheck disable=SC2086  # $cmd is a fixed word list
    out=$("$DOC_TOOLS" $cmd </dev/null 2>&1 >/dev/null) || rc=$?
    assert_eq "2" "$rc" "'$cmd' exits 2 (stderr: ${out:0:160})"
  done
  assert_eq "$before" "$(hash_file docs/.doc-index.json)" "no arity error touched the index"
  teardown
}

# --- Content identity: code_oids and --tree (sweep 05ea982 I-1) ----------------
#
# A doc is stale when the CONTENT of one of its code refs differs from what was
# verified — not when the commit that last touched the refs has a different id.
# Writers store each ref's blob/tree object id (code_oids), captured from the
# working tree the verifier read; readers look the same refs up in HEAD, or in
# any tree given with --tree (pre-commit: the staged tree from git write-tree),
# in one `git cat-file --batch-check` pass. The fixtures below are the history
# shapes that mint new commit ids for identical bytes, plus a shallow clone,
# verifying in the same commit as the code, and a staged change.

# "status|commits_behind|code_refs_changed" of doc $2 in a check-freshness
# report (or of a status object, which has no .docs).
_i1_verdict() {
  jq -r --arg k "$2" '(if has("docs") then .docs[$k] else . end)
    | "\(.status)|\(.commits_behind)|\(.code_refs_changed // [] | join(","))"' <<<"$1"
}

_i1_commit() {
  git add -A && git commit -m "$1" --quiet
}

# The last commit touching $@ (what the pre-v3 model compared code_commit with).
_i1_last() {
  git rev-list -1 HEAD -- "$@"
}

# Counting shims for each named command: every spawn appends the command's name
# to <dir>/spawns. Prints <dir>; prepend it to PATH.
_i1_count_shims() {
  local dir cmd real
  dir=$(harness_mktemp_d spawn-count)
  : > "$dir/spawns"
  for cmd in "$@"; do
    real=$(command -v "$cmd")
    printf '#!/bin/sh\necho %s >> "%s"\nexec "%s" "$@"\n' "$cmd" "$dir/spawns" "$real" > "$dir/$cmd"
    chmod +x "$dir/$cmd"
  done
  printf '%s' "$dir"
}

test_i1_writers_record_code_oids() {
  echo "test: I-1: update-index (and a never-committed doc's build-index / add-entry) record code_oids from the working tree, never touching git's index"
  setup
  printf 'a\n' > src/a.js
  printf '*.log\n' > .gitignore
  printf 'log\n' > src/x.log
  mkdir -p src/empty
  _i1_commit files
  # Uncommitted: the verifier reads the working tree, so THIS is what is verified.
  printf 'a-worktree\n' > src/a.js
  local staged_before err json exp_src t
  staged_before=$(git diff --cached --name-only)
  # A doc git has never committed is baselined to the working tree it is
  # written in (sweep 05ea982 I-3); a committed one to its last commit.
  echo "# wt" > docs/wt.md
  err=$(echo "docs/wt.md:src/,src/a.js,src/x.log,src/empty,src/nope.js:architecture" \
          | "$DOC_TOOLS" build-index 2>&1) || true
  json=$(cat docs/.doc-index.json)
  t=$(harness_mktemp i1-idx)
  rm -f "$t"
  cp .git/index "$t"
  GIT_INDEX_FILE="$t" git add -A src
  exp_src=$(git rev-parse "$(GIT_INDEX_FILE="$t" git write-tree):src")
  assert_json_field "$json" '.schema_version' "3" "build-index writes schema_version 3"
  assert_json_field "$json" '.docs["docs/wt.md"].code_oids["src/a.js"]' "$(git hash-object src/a.js)" \
    "a file ref's OID is its working-tree blob, not HEAD's"
  assert_json_field "$json" '.docs["docs/wt.md"].code_oids["src/"]' "$exp_src" \
    "a directory ref's OID is the tree of its working-tree content (key as stored, 'src/')"
  assert_json_field "$json" '.docs["docs/wt.md"].code_oids["src/x.log"]' "missing" "an ignored file is recorded as missing"
  assert_json_field "$json" '.docs["docs/wt.md"].code_oids["src/empty"]' "missing" "an empty directory is recorded as missing"
  assert_json_field "$json" '.docs["docs/wt.md"].code_oids["src/nope.js"]' "missing" "an absent path is recorded as missing"
  assert_json_field "$json" '.docs["docs/wt.md"].code_oids | keys | length' "5" "one code_oids key per ref"
  assert_contains "$err" "src/nope.js" "the unmatched ref is still warned about"
  assert_eq "$staged_before" "$(git diff --cached --name-only)" "build-index staged nothing in git's own index"
  echo "# w" > docs/workflows.md
  echo "docs/workflows.md:src/a.js:workflows" | "$DOC_TOOLS" add-entry 2>/dev/null
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/workflows.md"].code_oids["src/a.js"]' \
    "$(git hash-object src/a.js)" "add-entry records code_oids"
  rm src/a.js
  "$DOC_TOOLS" update-index docs/wt.md --unchanged-because "fixture: re-captured after a deletion" >/dev/null 2>&1
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/wt.md"].code_oids["src/a.js"]' "missing" \
    "update-index re-captures: a file deleted from the working tree is missing"
  assert_eq "$staged_before" "$(git diff --cached --name-only)" "update-index staged nothing in git's own index"
  teardown
}

test_i1_squash_merge_is_current() {
  echo "test: I-1: squash-merge of verified code is current (also in a fresh clone after the branch is deleted)"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  _i1_commit index
  git checkout -q -b feat
  echo "// feat" >> src/index.js
  _i1_commit "feat code"
  echo "more" >> docs/architecture.md
  "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1
  _i1_commit verify
  git checkout -q main
  git merge -q --squash feat
  git commit -m squash --quiet
  assert_true "precondition: the stored code_commit is not HEAD's last src/ commit (the old model's stale)" \
    test "$(jq -r '.docs["docs/architecture.md"].code_commit' docs/.doc-index.json)" != "$(_i1_last src/)"
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" "squash-merged: current"
  git branch -q -D feat
  local clone
  clone=$(harness_mktemp_d i1-clone)
  git clone -q "file://$TEST_DIR" "$clone/r"
  cd "$clone/r"
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" \
    "fresh clone, feat branch gone (its commits absent): still current"
  echo "// later" >> src/index.js
  _i1_commit later
  assert_eq "stale|null|src/" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" \
    "a later change is stale; commits_behind is null (the verified commit is not in this clone), never 0"
  cd "$TEST_DIR"
  teardown
}

test_i1_rebase_merge_is_current() {
  echo "test: I-1: a GitHub-style rebase-merge of verified code is current"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  _i1_commit index
  git checkout -q -b feat
  echo "// feat" >> src/index.js
  _i1_commit "feat code"
  "$DOC_TOOLS" update-index docs/architecture.md --unchanged-because "fixture: read against feat code, still true" \
    >/dev/null 2>&1
  _i1_commit verify
  git checkout -q main
  echo "other" > other.txt
  _i1_commit "unrelated main work"
  git checkout -q feat
  git rebase -q main
  git checkout -q main
  git merge -q --ff-only feat
  assert_true "precondition: rebase re-minted the code commit" \
    test "$(jq -r '.docs["docs/architecture.md"].code_commit' docs/.doc-index.json)" != "$(_i1_last src/)"
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" "rebase-merged: current"
  teardown
}

test_i1_cherry_pick_is_current() {
  echo "test: I-1: cherry-picked code + verification is current"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  _i1_commit index
  git checkout -q -b feat
  echo "// feat" >> src/index.js
  _i1_commit "feat code"
  "$DOC_TOOLS" update-index docs/architecture.md --unchanged-because "fixture: read against feat code, still true" \
    >/dev/null 2>&1
  _i1_commit verify
  local code verify
  code=$(git rev-parse HEAD~1)
  verify=$(git rev-parse HEAD)
  git checkout -q main
  # Diverge first: picked onto its own parent within the same second, a
  # commit can come out byte-identical, with the same id.
  echo "other" > other.txt
  _i1_commit "unrelated main work"
  git cherry-pick "$code" "$verify" >/dev/null
  assert_true "precondition: cherry-pick re-minted the code commit" \
    test "$(jq -r '.docs["docs/architecture.md"].code_commit' docs/.doc-index.json)" != "$(_i1_last src/)"
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" "cherry-picked: current"
  teardown
}

test_i1_revert_to_verified_bytes_is_current() {
  echo "test: I-1: reverting code back to the verified bytes makes the doc current again"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  _i1_commit index
  echo "v2" > src/index.js
  _i1_commit v2
  assert_eq "stale|1|src/" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" "changed: stale, 1 commit behind"
  git revert --no-edit HEAD >/dev/null
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" \
    "reverted to the verified bytes: current"
  teardown
}

test_i1_code_doc_and_update_index_in_one_commit() {
  echo "test: I-1: code + doc + update-index committed together is current"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  _i1_commit index
  echo "v2" > src/index.js
  echo "## v2" >> docs/architecture.md
  "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1
  _i1_commit "code + doc + index"
  local cf
  cf=$("$DOC_TOOLS" check-freshness)
  assert_eq "current|0|" "$(_i1_verdict "$cf" docs/architecture.md)" "verified in the same commit as the code: current"
  assert_json_field "$cf" '.docs["docs/architecture.md"].doc_modified' "false" "…and the doc is unmodified"
  teardown
}

test_i1_staged_change_seen_via_tree() {
  echo "test: I-1: a staged invalidating change is stale under --tree \$(git write-tree), current at HEAD"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  _i1_commit index
  echo "v2" > src/index.js
  git add src/index.js
  local staged rc out
  staged=$(git write-tree)
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" "at HEAD: current"
  assert_eq "stale|0|src/" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness --tree "$staged")" docs/architecture.md)" \
    "--tree <staged tree>: stale (no commit yet, so 0 commits behind)"
  assert_eq "stale|0|src/" "$(_i1_verdict "$("$DOC_TOOLS" status docs/architecture.md --tree="$staged")" docs/architecture.md)" \
    "status --tree=<staged tree> agrees"
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness --tree HEAD)" docs/architecture.md)" \
    "--tree HEAD is the default"
  rc=0
  out=$("$DOC_TOOLS" check-freshness --tree no-such-rev 2>&1 >/dev/null) || rc=$?
  assert_eq "1" "$rc" "an unresolvable --tree exits 1"
  assert_contains "$out" "no-such-rev" "…naming it"
  rc=0
  "$DOC_TOOLS" check-freshness --tree=-x >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "a --tree value starting with '-' is a usage error (exit 2)"
  teardown
}

# --- --tree reads ONE snapshot (sweep 05ea982 I-6, fix round 1) ---------------
#
# With --tree T, the index and the docs come from T as well as the code refs:
# a pre-commit check then judges exactly the commit being made. Reading the
# working copy's index against the staged refs let `update-index` without
# `git add docs/.doc-index.json` pass a STRICT commit whose HEAD reads stale.

test_i6_tree_reads_the_index_from_the_tree() {
  echo "test: I-6: --tree judges the index the tree holds, not the working copy's (reviewer's repro)"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _i1_commit index
  echo "v2" > src/index.js
  git add src/index.js
  "$DOC_TOOLS" update-index docs/architecture.md --unchanged-because "fixture: read against v2, still true" \
    >/dev/null 2>&1   # the working copy's index only
  local staged err
  staged=$(git write-tree)
  err=$(harness_mktemp err)
  assert_eq "stale|0|src/" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness --tree "$staged" 2>"$err")" docs/architecture.md)" \
    "--tree <staged>: the staged index still records v1, so the commit leaves the doc stale"
  assert_eq "" "$(cat "$err")" "…with no note (the tree holds the index)"
  assert_eq "stale|0|src/" "$(_i1_verdict "$("$DOC_TOOLS" status docs/architecture.md --tree "$staged")" docs/architecture.md)" \
    "status --tree agrees"
  git add docs/.doc-index.json
  staged=$(git write-tree)
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness --tree "$staged")" docs/architecture.md)" \
    "once the re-verified index is staged: current"
  git commit -qm "code + index"
  "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1
  echo "v3" > src/index.js
  git add src/index.js
  git commit -qm "code only"
  # HEAD's index verified v2 with code_commit = init (2 src/ commits since);
  # the working copy's re-verification moved code_commit to "code + index" (1).
  assert_eq "stale|2|src/" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness --tree HEAD)" docs/architecture.md)" \
    "--tree HEAD judges HEAD's index"
  assert_eq "stale|1|src/" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" \
    "without --tree: the working copy's index against HEAD (unchanged; CI's use)"
  teardown
}

test_i6_tree_reads_the_docs_from_the_tree() {
  echo "test: I-6: --tree judges a doc's presence and content as the tree holds them"
  setup
  echo "# Guide" > docs/guide.md
  git add docs/guide.md && git commit -qm guide
  printf 'docs/architecture.md:src/:architecture\ndocs/guide.md:src/:guide\n' | "$DOC_TOOLS" build-index >/dev/null 2>&1
  "$DOC_TOOLS" update-index docs/architecture.md docs/guide.md >/dev/null 2>&1
  _i1_commit index
  echo "## unstaged edit" >> docs/architecture.md
  rm docs/guide.md
  local cf
  cf=$("$DOC_TOOLS" check-freshness --tree HEAD)
  assert_json_field "$cf" '.docs["docs/architecture.md"].doc_modified' "false" "a doc edited only in the working copy is unmodified in the tree"
  assert_json_field "$cf" '.docs["docs/guide.md"].status' "current" "a doc deleted only in the working copy is present in the tree"
  cf=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$cf" '.docs["docs/architecture.md"].doc_modified' "true" "without --tree: the working copy's edit shows"
  assert_json_field "$cf" '.docs["docs/guide.md"].status' "missing" "without --tree: the working copy's deletion shows"
  git checkout -q -- docs/
  # A doc indexed and staged in the index, but not itself staged: the commit
  # would carry an entry for a doc it does not hold.
  echo "# New" > docs/new.md
  echo "docs/new.md:src/:guide" | "$DOC_TOOLS" add-entry >/dev/null 2>&1
  git add docs/.doc-index.json
  echo "# Orphan" > docs/orphan.md
  cf=$("$DOC_TOOLS" check-freshness --tree "$(git write-tree)")
  assert_json_field "$cf" '.docs["docs/new.md"].status' "missing" "--tree <staged>: an unstaged doc is missing from the commit"
  assert_json_field "$cf" '.untracked_docs | length' "0" "--tree: untracked docs are the tree's (docs/orphan.md is not in it)"
  assert_json_field "$("$DOC_TOOLS" check-freshness)" '.untracked_docs | join(",")' "docs/orphan.md" "without --tree: the working copy's"
  teardown
}

test_i6_tree_without_the_index_falls_back() {
  echo "test: I-6: a --tree that holds no index falls back to the working copy, with one note"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index >/dev/null 2>&1   # never committed
  echo "v2" > src/index.js
  git add src/index.js
  local err out
  err=$(harness_mktemp err)
  out=$("$DOC_TOOLS" check-freshness --tree "$(git write-tree)" 2>"$err")
  assert_eq "stale|0|src/" "$(_i1_verdict "$out" docs/architecture.md)" "the working copy's index against the staged refs"
  assert_eq "1" "$(awk 'NF { n++ } END { print n + 0 }' "$err")" "one stderr note"
  assert_contains "$(cat "$err")" "docs/.doc-index.json" "…naming the index"
  teardown
}

test_i6_tree_with_an_invalid_index() {
  echo "test: I-6: an invalid index in the --tree is an error (exit 1), never the working copy's"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _i1_commit index
  cp docs/.doc-index.json "$TEST_DIR/good.json"
  echo "NOT JSON{{" > docs/.doc-index.json
  git add docs/.doc-index.json
  local staged rc=0 err
  staged=$(git write-tree)
  cp "$TEST_DIR/good.json" docs/.doc-index.json
  err=$("$DOC_TOOLS" check-freshness --tree "$staged" 2>&1 >/dev/null) || rc=$?
  assert_eq "1" "$rc" "exit 1"
  assert_contains "$err" "not a valid doc-index" "…saying why"
  teardown
}

test_i1_shallow_clone() {
  echo "test: I-1: a --depth 1 clone reads current; writers there record OIDs but no code_commit; commits_behind null"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  _i1_commit index
  local i=0
  while [ "$i" -lt 3 ]; do
    echo "$i" >> other.txt
    _i1_commit "other $i"
    i=$((i + 1))
  done
  local clone err json
  clone=$(harness_mktemp_d i1-shallow)
  git clone -q --depth 1 "file://$TEST_DIR" "$clone/r"
  cd "$clone/r"
  assert_eq "true" "$(git rev-parse --is-shallow-repository)" "precondition: the clone is shallow"
  assert_true "precondition: the shallow graft is src/'s last commit here (the old model's stale)" \
    test "$(jq -r '.docs["docs/architecture.md"].code_commit' docs/.doc-index.json)" != "$(_i1_last src/)"
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" "depth-1 clone: current"
  echo "// shallow change" >> src/index.js
  _i1_commit "shallow change"
  assert_eq "stale|null|src/" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" \
    "stale; the verified commit is beyond the graft, so commits_behind is null, not 0"
  err=$("$DOC_TOOLS" update-index docs/architecture.md \
    --unchanged-because "fixture: read against the shallow change, still true" 2>&1 >/dev/null) || true
  json=$(cat docs/.doc-index.json)
  assert_contains "$err" "shallow" "update-index in a shallow clone warns"
  assert_json_field "$json" '.docs["docs/architecture.md"].code_commit' "null" "…and records no code_commit"
  assert_json_field "$json" '.docs["docs/architecture.md"].code_oids["src/"]' "$(git rev-parse HEAD:src)" "…but does record code_oids"
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" "re-verified: current"
  echo "// again" >> src/index.js
  _i1_commit again
  assert_eq "stale|null|src/" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" \
    "no code_commit recorded: commits_behind is null"
  cd "$TEST_DIR"
  teardown
}

test_i1_code_refs_changed_is_exact() {
  echo "test: I-1: code_refs_changed lists exactly the refs whose content changed"
  setup
  echo a > src/a.js
  _i1_commit a
  echo b > src/b.js
  echo "## a and b" >> docs/architecture.md
  _i1_commit "b, and the doc"
  echo "docs/architecture.md:src/a.js,src/b.js:architecture" | "$DOC_TOOLS" build-index
  _i1_commit index
  echo b2 > src/b.js
  _i1_commit b2
  assert_eq "stale|1|src/b.js" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" \
    "only src/b.js is listed (the commit model also listed the untouched src/a.js)"
  echo b3 > src/b.js
  _i1_commit b3
  echo b4 > src/b.js
  _i1_commit b4
  assert_eq "stale|3|src/b.js" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" \
    "commits_behind counts the commits touching the refs since code_commit"
  teardown
}

test_i1_commits_behind_null_when_unreachable() {
  echo "test: I-1: commits_behind is null (never a masked 0) when the verified commit is unknown"
  setup
  echo "# w" > docs/workflows.md
  _i1_commit w
  printf '%s\n' "docs/architecture.md:src/:architecture" "docs/workflows.md:src/:workflows" | "$DOC_TOOLS" build-index
  # v3 entry whose commit object does not exist; legacy (v2) entry with none.
  jq '.docs["docs/architecture.md"].code_commit = "0123456789abcdef0123456789abcdef01234567"
      | .docs["docs/workflows.md"] |= (del(.code_oids) | .code_commit = null)' \
    docs/.doc-index.json > docs/.i1.tmp
  mv docs/.i1.tmp docs/.doc-index.json
  _i1_commit index
  echo v2 > src/index.js
  _i1_commit v2
  local cf
  cf=$("$DOC_TOOLS" check-freshness)
  assert_eq "stale|null|src/" "$(_i1_verdict "$cf" docs/architecture.md)" "v3 entry, absent commit: commits_behind null"
  assert_eq "stale|null|src/" "$(_i1_verdict "$cf" docs/workflows.md)" \
    "legacy entry, null code_commit: commits_behind null, and the refs with history are listed"
  teardown
}

test_i1_mixed_v2_v3_index() {
  echo "test: I-1: a mixed v2/v3 index: legacy entries keep the commit logic; the first write bumps schema_version to 3"
  setup
  echo "# w" > docs/workflows.md
  _i1_commit w
  printf '%s\n' "docs/architecture.md:src/:architecture" "docs/workflows.md:src/:workflows" | "$DOC_TOOLS" build-index
  # architecture.md becomes a legacy entry in a v2 index.
  jq '.schema_version = 2 | .docs["docs/architecture.md"] |= del(.code_oids)' docs/.doc-index.json > docs/.i1.tmp
  mv docs/.i1.tmp docs/.doc-index.json
  _i1_commit "v2 index"
  echo v2 > src/index.js
  _i1_commit v2
  git revert --no-edit HEAD >/dev/null
  local cf before wf
  cf=$("$DOC_TOOLS" check-freshness)
  assert_eq "stale|2|src/" "$(_i1_verdict "$cf" docs/architecture.md)" \
    "legacy entry (no code_oids): the commit logic still applies (stale after a revert; 2 commits behind)"
  assert_eq "current|0|" "$(_i1_verdict "$cf" docs/workflows.md)" "v3 entry in the same index: content logic (current)"
  cp docs/.doc-index.json docs/.i1.before
  "$DOC_TOOLS" remove-entry docs/nope.md >/dev/null 2>&1
  assert_exit_code 0 "a no-op write leaves the v2 index byte-identical" cmp -s docs/.i1.before docs/.doc-index.json
  wf=$(jq -c '.docs["docs/workflows.md"]' docs/.doc-index.json)
  "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.schema_version' "3" "the first write bumps schema_version to 3"
  assert_json_field "$json" '.docs["docs/architecture.md"].code_oids["src/"]' "$(git rev-parse HEAD:src)" \
    "the re-verified legacy entry now has code_oids"
  assert_eq "$wf" "$(jq -c '.docs["docs/workflows.md"]' docs/.doc-index.json)" "the other entry is untouched"
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" "re-verified: current"
  # A pre-v2 header ("version": 1) is replaced by schema_version on the first write.
  jq '{version: 1} + del(.schema_version)' docs/.doc-index.json > docs/.i1.tmp
  mv docs/.i1.tmp docs/.doc-index.json
  echo "more" >> docs/workflows.md
  "$DOC_TOOLS" update-index docs/workflows.md >/dev/null 2>&1
  assert_json_field "$(cat docs/.doc-index.json)" 'keys_unsorted | .[0]' "schema_version" "a version-1 header gets schema_version first"
  assert_json_field "$(cat docs/.doc-index.json)" 'has("version")' "false" "…and loses the legacy version key"
  rm -f docs/.i1.before
  teardown
}

test_i1_glob_looking_refs_are_literal() {
  echo "test: I-1: code refs are literal paths: glob characters warn at write time and never glob in git"
  setup
  printf 'lit\n' > 'src/a*.js'
  echo abc > src/abc.js
  echo "## a*.js" >> docs/architecture.md
  _i1_commit files
  local lit_commit
  lit_commit=$(git rev-parse HEAD)
  echo "abc2" >> src/abc.js
  _i1_commit "abc only"
  local err json
  err=$(echo "docs/architecture.md:src/a*.js:architecture" | "$DOC_TOOLS" build-index 2>&1) || true
  json=$(cat docs/.doc-index.json)
  assert_contains "$err" "glob" "build-index warns about a glob-looking ref"
  assert_json_field "$json" '.docs["docs/architecture.md"].code_commit' "$lit_commit" \
    "code_commit is the literal file's last commit (a glob would have matched src/abc.js)"
  assert_json_field "$json" '.docs["docs/architecture.md"].code_oids["src/a*.js"]' "$(git rev-parse 'HEAD:src/a*.js')" \
    "code_oids holds the literal file's blob"
  _i1_commit index
  echo "abc3" >> src/abc.js
  _i1_commit "abc again"
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" \
    "a change to src/abc.js does not touch the literal ref"
  echo "lit2" >> 'src/a*.js'
  _i1_commit "lit change"
  assert_eq "stale|1|src/a*.js" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" \
    "a change to the literal file is stale"
  echo "# w" > docs/workflows.md
  err=$(echo "docs/workflows.md:src/?.js:workflows" | "$DOC_TOOLS" add-entry 2>&1) || true
  assert_contains "$err" "glob" "add-entry warns about a glob-looking ref"
  err=$("$DOC_TOOLS" update-index docs/architecture.md 2>&1) || true
  assert_contains "$err" "glob" "update-index warns about a glob-looking ref"
  teardown
}

test_i1_index_file_is_not_part_of_a_ref() {
  echo "test: I-1: refs covering docs/ or the repo root ignore the doc-index itself"
  setup
  echo "# w" > docs/workflows.md
  echo "## w" >> docs/architecture.md
  _i1_commit w
  printf '%s\n' "docs/architecture.md:.:architecture" "docs/workflows.md:docs/:workflows" | "$DOC_TOOLS" build-index
  _i1_commit index
  local cf
  cf=$("$DOC_TOOLS" check-freshness)
  assert_eq "current|0|" "$(_i1_verdict "$cf" docs/architecture.md)" "ref '.': current after committing the index"
  assert_eq "current|0|" "$(_i1_verdict "$cf" docs/workflows.md)" "ref 'docs/': current after committing the index"
  echo "## more" >> docs/architecture.md
  "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1
  _i1_commit "doc + index"
  cf=$("$DOC_TOOLS" check-freshness)
  assert_eq "current|0|" "$(_i1_verdict "$cf" docs/architecture.md)" "ref '.': re-verified under the lock, committed: current"
  assert_eq "stale" "$(_i1_verdict "$cf" docs/workflows.md | cut -d'|' -f1)" \
    "ref 'docs/': another doc in docs/ changed, so stale"
  teardown
}

test_i1_ref_without_code_oids_is_unverified() {
  echo "test: I-1: a ref that code_oids does not cover (added to code_refs by hand) is unverified: stale"
  setup
  echo a > src/a.js
  _i1_commit a
  echo "docs/architecture.md:src/index.js:architecture" | "$DOC_TOOLS" build-index
  # Last in code_refs, so its (empty) stored id is the record's final field.
  jq '.docs["docs/architecture.md"].code_refs += ["src/a.js"]' docs/.doc-index.json > docs/.i1.tmp
  mv docs/.i1.tmp docs/.doc-index.json
  _i1_commit index
  local rc=0 out
  out=$("$DOC_TOOLS" check-freshness 2>&1) || rc=$?
  assert_eq "0" "$rc" "check-freshness exits 0 (stderr/stdout: ${out:0:200})"
  assert_eq "stale|1|src/a.js" "$(_i1_verdict "$out" docs/architecture.md)" "only the unverified ref is listed"
  # A ref with no recorded id counts as moved: the stamp needs a reason.
  "$DOC_TOOLS" update-index docs/architecture.md --unchanged-because "fixture: read against src/a.js, still true" \
    >/dev/null 2>&1
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" \
    "update-index records it: current"
  teardown
}

# git add -A stages untracked (not ignored) files under a ref, so their content
# is part of what is verified: HEAD lacks them, and the doc reads stale until
# they are committed or ignored. Writers must say so, naming them — and not
# claim the content is "recorded as missing".
test_i1_untracked_files_under_a_ref_are_warned_about() {
  echo "test: I-1: untracked files under a ref are named at write time (the doc reads stale until committed or ignored)"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  _i1_commit index
  echo "// v2" >> src/index.js
  echo "stray" > src/notes.tmp
  echo "## v2" >> docs/architecture.md
  local err
  err=$("$DOC_TOOLS" update-index docs/architecture.md 2>&1 >/dev/null) || true
  assert_contains "$err" "src/notes.tmp" "update-index names the untracked file under the ref"
  assert_contains "$err" "committed or ignored" "…and says the doc reads stale until it is committed or ignored"
  assert_not_contains "$err" "recorded as missing" "…and does not claim its content is recorded as missing"
  git add src/index.js docs/
  git commit -m "code + doc + index, not the stray file" --quiet
  assert_eq "stale|1|src/" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" \
    "the verified content included the untracked file, which HEAD lacks: stale, as warned"
  echo '*.tmp' > .gitignore
  _i1_commit "ignore *.tmp"
  err=$("$DOC_TOOLS" update-index docs/architecture.md \
    --unchanged-because "fixture: the stray file ignored, the text still true" 2>&1 >/dev/null) || true
  assert_not_contains "$err" "notes.tmp" "once ignored, the file is neither staged nor warned about"
  _i1_commit reverify
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" "re-verified: current"
  # A ref that names an untracked file draws the untracked warning; an absent
  # ref draws the missing one.
  echo "new" > src/new.js
  echo "# w" > docs/workflows.md
  err=$(echo "docs/workflows.md:src/new.js,src/gone.js:workflows" | "$DOC_TOOLS" add-entry 2>&1 >/dev/null) || true
  assert_contains "$err" "src/new.js" "a ref naming an untracked file is named"
  assert_not_contains "$err" "code ref 'src/new.js' matches no file" "…and not reported as matching nothing"
  assert_contains "$err" "code ref 'src/gone.js' matches no file tracked by git" "an absent ref draws the missing warning"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/workflows.md"].code_oids | "\(.["src/new.js"] != "missing") \(.["src/gone.js"])"' \
    "true missing" "the untracked file's content is recorded; the absent ref is missing"
  teardown
}

# A path that exists but from which git would stage nothing — an empty
# directory, or one holding only ignored files — is recorded as missing, so
# the doc cannot go stale: it must draw the missing warning, never the
# untracked one ("reads stale until committed"), whether it is the ref itself
# or nested under a wider ref. (`ls-files -o --directory` lists both as dir/
# unless --no-empty-directory is given.)
test_i1_empty_or_all_ignored_dirs_are_not_untracked() {
  echo "test: I-1: an empty or all-ignored directory is recorded missing and warned as such, not as untracked"
  setup
  echo '*.log' > .gitignore
  _i1_commit ignore
  mkdir -p src/empty src/out
  echo "log" > src/out/a.log
  local err d
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index 2>/dev/null
  _i1_commit index
  for d in empty out; do
    echo "# $d" > "docs/$d.md"
    err=$(echo "docs/$d.md:src/$d:guide" | "$DOC_TOOLS" add-entry 2>&1 >/dev/null) || true
    assert_contains "$err" "code ref 'src/$d' matches no file tracked by git" "ref src/$d itself: the missing warning"
    assert_not_contains "$err" "committed or ignored" "ref src/$d itself: no untracked warning"
    assert_json_field "$(cat docs/.doc-index.json)" ".docs[\"docs/$d.md\"].code_oids[\"src/$d\"]" "missing" \
      "ref src/$d itself: recorded as missing"
  done
  echo "## more" >> docs/architecture.md
  err=$("$DOC_TOOLS" update-index docs/architecture.md 2>&1 >/dev/null) || true
  assert_not_contains "$err" "committed or ignored" "nested under ref src/: no untracked warning for src/empty/ or src/out/"
  _i1_commit "doc + index"
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" \
    "…and after the commit the doc is current, as the (absent) warning implied"
  teardown
}

# A submodule ref resolves to its gitlink (the submodule's commit), which is
# not in the superproject's object store: batch-check alone answers "missing"
# (or "submodule" on newer git) on both sides, and a bump went unnoticed.
test_i1_submodule_ref_goes_stale_on_a_bump() {
  echo "test: I-1: a ref naming a submodule records its commit, and a submodule bump reads stale"
  setup
  local sub
  sub=$(harness_mktemp_d i1-sub)
  git -C "$sub" init -q -b main 2>/dev/null || { git -C "$sub" init -q && git -C "$sub" symbolic-ref HEAD refs/heads/main; }
  echo "s1" > "$sub/s.txt"
  git -C "$sub" add -A && git -C "$sub" commit -m s1 --quiet
  git -c protocol.file.allow=always submodule add -q "file://$sub" libs/sub >/dev/null 2>&1
  echo "## sub" >> docs/architecture.md
  _i1_commit "add submodule"
  echo "docs/architecture.md:libs/sub:architecture" | "$DOC_TOOLS" build-index 2>/dev/null
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/architecture.md"].code_oids["libs/sub"]' \
    "$(git rev-parse HEAD:libs/sub)" "code_oids holds the submodule's commit (the gitlink), not missing"
  _i1_commit index
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" "verified: current"
  echo "s2" >> libs/sub/s.txt
  git -C libs/sub commit -am s2 --quiet
  git add libs/sub && git commit -m "bump submodule" --quiet
  assert_eq "stale|1|libs/sub" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" \
    "a submodule bump is stale"
  teardown
}

# code_commit exists here but is not an ancestor of HEAD (only the verify
# commit was cherry-picked, not the code): `rev-list --count <c>..HEAD` would
# count 0 for a stale doc — a masked 0.
test_i1_commits_behind_null_when_not_an_ancestor() {
  echo "test: I-1: commits_behind is null when code_commit is not an ancestor of HEAD"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  _i1_commit index
  git checkout -q -b feat
  echo "// feat" >> src/index.js
  _i1_commit "feat code"
  "$DOC_TOOLS" update-index docs/architecture.md --unchanged-because "fixture: read against feat code, still true" \
    >/dev/null 2>&1
  _i1_commit verify
  local verify cc
  verify=$(git rev-parse HEAD)
  git checkout -q main
  git cherry-pick "$verify" >/dev/null
  cc=$(jq -r '.docs["docs/architecture.md"].code_commit' docs/.doc-index.json)
  assert_true "precondition: code_commit ($cc) exists here" git cat-file -e "$cc^{commit}"
  assert_exit_code 1 "precondition: …but is not an ancestor of HEAD" git merge-base --is-ancestor "$cc" HEAD
  assert_eq "stale|null|src/" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/architecture.md)" \
    "stale (the code was never picked), and commits_behind is null, not 0"
  teardown
}

test_i1_move_entry_preserves_code_oids() {
  echo "test: I-1: move-entry carries code_oids over unchanged"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local oids
  oids=$(jq -c '.docs["docs/architecture.md"].code_oids' docs/.doc-index.json)
  git mv docs/architecture.md docs/arch.md 2>/dev/null || mv docs/architecture.md docs/arch.md
  "$DOC_TOOLS" move-entry docs/architecture.md docs/arch.md >/dev/null 2>&1
  assert_eq "$oids" "$(jq -c '.docs["docs/arch.md"].code_oids' docs/.doc-index.json)" "code_oids preserved"
  assert_true "precondition: code_oids is a non-empty object" test "$oids" != "null"
  teardown
}

# The sweep measured 117 s at N=4,000 / H=3,000: every doc paid its own
# `git rev-list` walks. Content identity is one batch-check for the whole index,
# plus one `git rev-list --count` per stale (code_commit, refs) group.
# At this test's size (N=2,000, H=500) the per-doc code took 43 s (bash 5) /
# 61 s (bash 3.2) and content identity takes 1-2 s. The spawn counts below are
# the exact guard (independent of load); the wall-clock bound is a backstop
# for a per-doc cost that spawns nothing, set at 20 s: under half the per-doc
# time, and far enough above 1-2 s that a loaded machine does not trip it
# (a 5 s bound did, under parallel suites).
test_i1_check_freshness_scale() {
  local n=2000 h=500 k=3 dirs=100
  echo "test: I-1: check-freshness over $n docs and $h commits: git/jq spawns independent of N, <= 20 s"
  setup
  # One fast-import: $dirs x 20 files, then $h commits touching one file each.
  {
    printf 'commit refs/heads/main\ncommitter T <t@t> 1600000000 +0000\ndata <<EOT\nfiles\nEOT\nfrom refs/heads/main^0\n'
    local m=0 f c
    while [ "$m" -lt "$dirs" ]; do
      f=0
      while [ "$f" -lt 20 ]; do
        printf 'M 100644 inline src/m%d/f%d.js\ndata <<EOT\nv0\nEOT\n' "$m" "$f"
        f=$((f + 1))
      done
      m=$((m + 1))
    done
    c=1
    while [ "$c" -lt "$h" ]; do
      printf 'commit refs/heads/main\ncommitter T <t@t> %d +0000\ndata <<EOT\nc%d\nEOT\n' $((1600000000 + c)) "$c"
      printf 'M 100644 inline src/m%d/f%d.js\ndata <<EOT\nv%d\nEOT\n' $((c % dirs)) $((c % 20)) "$c"
      c=$((c + 1))
    done
  } | git fast-import --quiet
  git reset -q --hard
  mkdir -p docs/s
  local i=0 map
  map=$(harness_mktemp i1-scale-map)
  while [ "$i" -lt "$n" ]; do
    printf '# d%d\n' "$i" > "docs/s/d$i.md"
    printf 'docs/s/d%d.md:src/m%d/:guide\n' "$i" $((i % dirs))
    i=$((i + 1))
  done > "$map"
  _i1_commit docs
  local t0 build_s
  t0=$(date +%s)
  "$DOC_TOOLS" build-index < "$map" 2>/dev/null
  build_s=$(( $(date +%s) - t0 ))
  _i1_commit index
  i=0
  while [ "$i" -lt "$k" ]; do
    echo "changed" >> "src/m$i/f0.js"
    i=$((i + 1))
  done
  _i1_commit change
  assert_true "precondition: history has >= $h commits ($(git rev-list --count HEAD))" \
    test "$(git rev-list --count HEAD)" -ge "$h"
  local shims out rc=0 elapsed git_n jq_n
  shims=$(_i1_count_shims git jq)
  t0=$(date +%s)
  out=$(PATH="$shims:$PATH" "$DOC_TOOLS" check-freshness) || rc=$?
  elapsed=$(( $(date +%s) - t0 ))
  git_n=$(grep -c '^git$' "$shims/spawns" || true)
  jq_n=$(grep -c '^jq$' "$shims/spawns" || true)
  assert_eq "0" "$rc" "check-freshness exits 0"
  assert_json_field "$out" '.summary | "\(.current) \(.stale)"' "$((n - k * n / dirs)) $((k * n / dirs))" \
    "exactly the docs covering the $k changed directories are stale"
  assert_true "check-freshness took ${elapsed}s for $n docs x $h commits (budget 20 s; build-index took ${build_s}s)" \
    test "$elapsed" -le 20
  # Fixed git calls (repository check, HEAD, tree, one batch-check) plus, per
  # stale (code_commit, refs) group — $k here, each with its own code_commit —
  # one merge-base --is-ancestor and one rev-list --count; none per current doc.
  assert_true "check-freshness spawned $git_n git processes (budget 6 + 2 x $k stale groups)" \
    test "$git_n" -le $((6 + 2 * k))
  assert_true "check-freshness spawned $jq_n jq processes (budget 10)" test "$jq_n" -le 10
  teardown
}

# The writers' per-key work was quadratic in the number of keys: a
# newline-framed `case` lookup per key in every report, and — under bash 3.2,
# which copies the caller's "$@" on every function call — any loop calling a
# function while "$@" held the paths. Every writer now reports from one
# classification its own jq pass makes, and clears "$@" once it has the paths.
# Measured at 4,000 keys under bash 3.2 (M-series laptop), before → after:
# update-index 20 s → 4.4 s, deprecate-entry / remove-entry 14-15 s → 1.3 s,
# add-entry (one git walk and one hash per key) 63 s → 6.2 s. The budgets sit
# below the quadratic times on bash 3.2 (the interpreter where the quadratic
# cost bites; under bash 5 the old code took 6 / 4 / 4 / 52 s, so there only
# the add-entry budget discriminates) and as far above the linear ones as
# that allows: deprecate-entry / remove-entry 7 s (5x the linear 1.3 s, and
# 2x below the quadratic 14-15 s — at 10 s the margin below quadratic was only
# 1.4x; a 5 s budget left a loaded machine too little room), update-index 14 s
# (3x: the quadratic 20 s allows no more), add-entry 20 s (3x).
test_i1_writer_reports_are_linear() {
  local k=4000
  echo "test: I-1: add-entry / update-index / deprecate-entry / remove-entry of $k keys stay linear"
  setup
  mkdir -p docs/k
  local i=0 map paths=()
  map=$(harness_mktemp i1-wr-map)
  while [ "$i" -lt "$k" ]; do
    printf '# k%d\n' "$i" > "docs/k/k$i.md"
    printf 'docs/k/k%d.md:src/:guide\n' "$i"
    paths+=("docs/k/k$i.md")
    i=$((i + 1))
  done > "$map"
  _i1_commit docs
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
  local t0 s_add s_upd s_dep s_rem out
  t0=$(date +%s)
  out=$("$DOC_TOOLS" add-entry < "$map" 2>&1) || true
  s_add=$(( $(date +%s) - t0 ))
  assert_contains "$out" "Added $k entries:" "add-entry reports $k added"
  echo "v2" >> src/index.js
  _i1_commit v2
  # Each doc edited to match its code, so each re-baseline needs no reason.
  i=0
  while [ "$i" -lt "$k" ]; do
    printf '# k%d v2\n' "$i" > "docs/k/k$i.md"
    i=$((i + 1))
  done
  t0=$(date +%s)
  out=$("$DOC_TOOLS" update-index "${paths[@]}" 2>&1) || true
  s_upd=$(( $(date +%s) - t0 ))
  assert_contains "$out" "Refreshed $k entries:" "update-index reports $k refreshed"
  t0=$(date +%s)
  out=$("$DOC_TOOLS" deprecate-entry "${paths[@]}" docs/nope.md 2>&1) || true
  s_dep=$(( $(date +%s) - t0 ))
  assert_contains "$out" "Deprecated $k entries:" "deprecate-entry reports $k deprecated"
  assert_contains "$out" "'docs/nope.md' not found in index; skipped" "…and the absent key as not found"
  t0=$(date +%s)
  out=$("$DOC_TOOLS" remove-entry "${paths[@]}" 2>&1) || true
  s_rem=$(( $(date +%s) - t0 ))
  assert_contains "$out" "Removed $k entries:" "remove-entry reports $k removed"
  assert_true "add-entry of $k keys took ${s_add}s (budget 20 s)" test "$s_add" -le 20
  assert_true "update-index of $k keys took ${s_upd}s (budget 14 s)" test "$s_upd" -le 14
  assert_true "deprecate-entry of $k keys took ${s_dep}s (budget 7 s)" test "$s_dep" -le 7
  assert_true "remove-entry of $k keys took ${s_rem}s (budget 7 s)" test "$s_rem" -le 7
  teardown
}

# --- Honest stored state: what is stored, who may attest (sweep 05ea982 I-3) ---
#
# Writing an entry is not verifying its doc. update-index is the one verb that
# attests (writes last_verified). The stored status is "deprecated" or absent:
# current / stale are computed, a legacy stored current / stale reads as absent,
# and the first real write drops it. build-index and add-entry record a new
# entry's code as of the DOC'S OWN LAST COMMIT (a doc git has never committed:
# the working tree it is being written in), never HEAD, and claim no
# verification. deprecate-entry sets the successor's replaces. set-code-refs
# edits code_refs in place (GH #18); move-entry --stdin re-keys a batch (PR #16
# Option A). Record docs (doc_type plan / issue / audit / design-spec, or any
# key under docs/archive/) are never reported stale.

# Rewrite the index through jq ([options] program) — a fixture edit, never a tool path.
_i3_edit() {
  jq "$@" docs/.doc-index.json > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
}

test_i3_update_index_keeps_deprecation() {
  echo "test: I-3: update-index re-verifies a deprecated entry without undeprecating it"
  setup
  echo "# new" > docs/new.md
  _i1_commit new
  printf '%s\n' "docs/architecture.md:src/:architecture" "docs/new.md:src/:architecture" \
    | "$DOC_TOOLS" build-index 2>/dev/null
  "$DOC_TOOLS" deprecate-entry docs/architecture.md --superseded-by docs/new.md >/dev/null 2>&1
  echo "// v2" >> src/index.js
  _i1_commit v2
  echo "# new, for v2" > docs/new.md   # the live doc edited to match its code
  local rc=0 json
  "$DOC_TOOLS" update-index docs/architecture.md docs/new.md >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "update-index exits 0"
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/architecture.md"].status' "deprecated" \
    "the deprecated entry stays deprecated (update-index used to write status current)"
  assert_json_field "$json" '.docs["docs/architecture.md"].superseded_by' "docs/new.md" "…and keeps superseded_by"
  assert_json_field "$json" '.docs["docs/new.md"] | has("status")' "false" "a live entry stores no status"
  assert_json_field "$("$DOC_TOOLS" check-freshness)" '.docs["docs/architecture.md"].status' "deprecated" \
    "check-freshness reports it deprecated"
  teardown
}

test_i3_build_index_force_preserves_deprecations() {
  echo "test: I-3: build-index --force keeps deprecations (status, superseded_by, the successor's replaces)"
  setup
  echo "# new" > docs/new.md
  _i1_commit new
  local map rc=0 json
  map=$(harness_mktemp i3-map)
  printf '%s\n' "docs/architecture.md:src/:architecture" "docs/new.md:src/:architecture" > "$map"
  "$DOC_TOOLS" build-index < "$map" 2>/dev/null
  "$DOC_TOOLS" deprecate-entry docs/architecture.md --superseded-by docs/new.md >/dev/null 2>&1
  "$DOC_TOOLS" build-index --force < "$map" >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "build-index --force exits 0"
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/architecture.md"].status' "deprecated" "the deprecation survives the rebuild"
  assert_json_field "$json" '.docs["docs/architecture.md"].superseded_by' "docs/new.md" "…with superseded_by"
  assert_json_field "$json" '.docs["docs/new.md"].replaces' "docs/architecture.md" "…and the successor's replaces"
  assert_json_field "$json" '.docs["docs/new.md"] | has("status")' "false" "a live entry stores no status"
  teardown
}

test_i3_add_entry_baselines_to_the_docs_last_commit() {
  echo "test: I-3: add-entry / build-index record the code as of the doc's last commit and claim no verification"
  setup
  printf 'v1\n' > src/a.js
  echo "# old doc" > docs/old.md
  _i1_commit "doc written against v1"
  local c1 v1
  c1=$(git rev-parse HEAD)
  v1=$(git rev-parse HEAD:src/a.js)
  printf 'v2\n' > src/a.js
  _i1_commit "code moves on"
  printf 'v3-uncommitted\n' > src/a.js
  echo "docs/architecture.md:src/index.js:architecture" | "$DOC_TOOLS" build-index 2>/dev/null
  echo "docs/old.md:src/a.js:guide" | "$DOC_TOOLS" add-entry >/dev/null 2>&1
  local json cf
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/old.md"].last_verified' "null" "add-entry claims no verification"
  assert_json_field "$json" '.docs["docs/architecture.md"].last_verified' "null" "build-index claims none either"
  assert_json_field "$json" '.docs["docs/old.md"].code_oids["src/a.js"]' "$v1" \
    "the baseline is the ref's content in the doc's last commit (not HEAD, not the working tree)"
  assert_json_field "$json" '.docs["docs/old.md"].code_commit' "$c1" \
    "code_commit is the newest commit touching the refs as of the doc's last commit"
  assert_json_field "$json" '[.docs[] | has("status")] | any' "false" "neither writer stores a status"
  cf=$("$DOC_TOOLS" check-freshness)
  assert_eq "stale|1|src/a.js" "$(_i1_verdict "$cf" docs/old.md)" \
    "code that changed after the doc was written reads stale (commits_behind 1)"
  assert_json_field "$cf" '.docs["docs/old.md"].last_verified' "null" "check-freshness reports last_verified null"
  # A doc git has never committed is baselined to the working tree it is written in.
  echo "# brand new" > docs/fresh.md
  echo "docs/fresh.md:src/a.js:guide" | "$DOC_TOOLS" add-entry >/dev/null 2>&1
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/fresh.md"].code_oids["src/a.js"]' "$(git hash-object src/a.js)" \
    "a never-committed doc's baseline is the working tree"
  assert_json_field "$json" '.docs["docs/fresh.md"].last_verified' "null" "…and it is still unverified"
  # update-index is the attestation.
  git checkout -q -- src/a.js
  "$DOC_TOOLS" update-index docs/old.md --unchanged-because "fixture: read against v2, still true" >/dev/null 2>&1
  assert_true "update-index stamps last_verified" \
    test "$(jq -r '.docs["docs/old.md"].last_verified' docs/.doc-index.json)" != "null"
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/old.md)" \
    "the verified doc reads current"
  teardown
}

test_i3_deprecate_entry_sets_replaces_not_last_verified() {
  echo "test: I-3: deprecate-entry sets the successor's replaces and never touches last_verified"
  setup
  local k out rc json
  for k in new other; do echo "# $k" > "docs/$k.md"; done
  _i1_commit docs
  printf '%s\n' docs/architecture.md:src/:architecture docs/new.md:src/:architecture docs/other.md:src/:guide \
    | "$DOC_TOOLS" build-index 2>/dev/null
  _mv_inject_sentinels docs/architecture.md
  _mv_inject_sentinels docs/new.md
  out=$("$DOC_TOOLS" deprecate-entry docs/architecture.md --superseded-by docs/new.md 2>&1) || true
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/architecture.md"].status' "deprecated" "the doc is deprecated"
  assert_json_field "$json" '.docs["docs/architecture.md"].last_verified' "2020-01-01T00:00:00Z" \
    "deprecating is not verifying: last_verified untouched"
  assert_json_field "$json" '.docs["docs/new.md"].replaces' "docs/architecture.md" \
    "the successor's replaces names the deprecated doc"
  assert_json_field "$json" '.docs["docs/new.md"].last_verified' "2020-01-01T00:00:00Z" \
    "…and the successor's last_verified is untouched too"
  assert_contains "$out" "docs/new.md" "the report names the successor it changed"
  # replaces holds one path: an existing one is kept, and that is said.
  out=$("$DOC_TOOLS" deprecate-entry docs/other.md --superseded-by docs/new.md 2>&1) || true
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/other.md"].status' "deprecated" "a second doc is deprecated"
  assert_json_field "$json" '.docs["docs/new.md"].replaces' "docs/architecture.md" \
    "an existing replaces is not overwritten"
  assert_contains "$out" "already replaces" "…and the kept replaces is reported"
  # An unindexed successor is named, never invented.
  out=$("$DOC_TOOLS" deprecate-entry docs/new.md --superseded-by docs/nope.md 2>&1) || true
  assert_contains "$out" "'docs/nope.md' is not in the index" "an unindexed successor is named in a warning"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs | has("docs/nope.md")' "false" "…and no entry is made for it"
  # A doc cannot supersede itself.
  cp docs/.doc-index.json docs/.idx.before
  rc=0
  out=$("$DOC_TOOLS" deprecate-entry docs/other.md --superseded-by docs/other.md 2>&1) || rc=$?
  assert_eq "1" "$rc" "deprecate-entry X --superseded-by X exits 1"
  assert_exit_code 0 "…and writes nothing" cmp -s docs/.idx.before docs/.doc-index.json
  rm -f docs/.idx.before
  teardown
}

# The archive recipe is git mv, move-entry, then deprecate-entry <new>
# without --superseded-by. For a doc that was already superseded (spec-generate
# step 5), deprecate-entry used to write superseded_by: null, so archiving it
# erased the link its successor's replaces still names (P1-1). An existing
# superseded_by is kept unless --superseded-by is given, which replaces it.
test_deprecate_entry_keeps_an_existing_superseded_by() {
  echo "test: deprecate-entry without --superseded-by keeps an existing superseded_by (the archive recipe); with it, replaces it"
  setup
  local json out rc k
  for k in new newer; do echo "# $k" > "docs/$k.md"; done
  _i1_commit docs
  printf '%s\n' docs/architecture.md:src/:architecture docs/new.md:src/:architecture docs/newer.md:src/:architecture \
    | "$DOC_TOOLS" build-index 2>/dev/null
  "$DOC_TOOLS" deprecate-entry docs/architecture.md --superseded-by docs/new.md >/dev/null 2>&1
  # The archive recipe: git mv, move-entry, deprecate-entry on the new path.
  mkdir -p docs/archive/architecture
  git mv docs/architecture.md docs/archive/architecture/architecture.md
  "$DOC_TOOLS" move-entry docs/architecture.md docs/archive/architecture/architecture.md >/dev/null 2>&1
  rc=0
  out=$("$DOC_TOOLS" deprecate-entry docs/archive/architecture/architecture.md 2>&1) || rc=$?
  json=$(cat docs/.doc-index.json)
  assert_eq "0" "$rc" "deprecate-entry <archived> exits 0"
  assert_json_field "$json" '.docs["docs/archive/architecture/architecture.md"].status' "deprecated" "the archived doc is deprecated"
  assert_json_field "$json" '.docs["docs/archive/architecture/architecture.md"].superseded_by' "docs/new.md" \
    "…and keeps its superseded_by (no --superseded-by given)"
  assert_json_field "$json" '.docs["docs/new.md"].replaces' "docs/archive/architecture/architecture.md" \
    "…which its successor's replaces still names (move-entry repointed it)"
  assert_contains "$out" "already deprecated" "an entry already deprecated with its link kept is unchanged"
  # A doc never superseded keeps superseded_by null.
  "$DOC_TOOLS" deprecate-entry docs/newer.md >/dev/null 2>&1
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/newer.md"].status' "deprecated" "a doc with no successor is deprecated"
  assert_json_field "$json" '.docs["docs/newer.md"].superseded_by' "null" "…its superseded_by stays null"
  # --superseded-by replaces an existing one (and the new successor's empty
  # replaces names it).
  "$DOC_TOOLS" deprecate-entry docs/archive/architecture/architecture.md --superseded-by docs/newer.md >/dev/null 2>&1
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/archive/architecture/architecture.md"].superseded_by' "docs/newer.md" \
    "--superseded-by replaces an existing superseded_by"
  assert_json_field "$json" '.docs["docs/newer.md"].replaces' "docs/archive/architecture/architecture.md" \
    "…and sets the new successor's empty replaces"
  teardown
}

# GH #98: deprecate-entry had no inverse. A doc that came back into use (an
# issue reopened after a retention job deprecated it) could leave "deprecated"
# only through remove-entry + add-entry, which drops its baseline and links,
# or a hand edit of the index. undeprecate-entry drops the stored status and
# keeps every other field; check-freshness judges the entry again.
_undep_fixture() {
  local k
  for k in new other; do echo "# $k" > "docs/$k.md"; done
  _i1_commit docs
  printf '%s\n' docs/architecture.md:src/:architecture docs/new.md:src/:architecture docs/other.md:src/:guide \
    | "$DOC_TOOLS" build-index 2>/dev/null
  _mv_inject_sentinels docs/architecture.md
  _mv_inject_sentinels docs/new.md
  "$DOC_TOOLS" deprecate-entry docs/architecture.md --superseded-by docs/new.md >/dev/null 2>&1
}

test_undeprecate_entry_lifts_a_deprecation() {
  echo "test: GH #98: undeprecate-entry drops the stored status and keeps last_verified and the links"
  setup
  _undep_fixture
  local out rc json
  rc=0
  out=$("$DOC_TOOLS" undeprecate-entry docs/architecture.md 2>&1) || rc=$?
  json=$(cat docs/.doc-index.json)
  assert_eq "0" "$rc" "undeprecate-entry exits 0"
  assert_json_field "$json" '.docs["docs/architecture.md"] | has("status")' "false" "the stored status is gone"
  assert_json_field "$json" '.docs["docs/architecture.md"].last_verified' "2020-01-01T00:00:00Z" \
    "undeprecating is not a baseline reset: last_verified untouched"
  assert_json_field "$json" '.docs["docs/architecture.md"].code_commit' "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef" \
    "…and the recorded baseline is kept"
  assert_json_field "$json" '.docs["docs/architecture.md"].superseded_by' "docs/new.md" \
    "without --clear-superseded-by the link is kept"
  assert_json_field "$json" '.docs["docs/new.md"].replaces' "docs/architecture.md" "…and so is the successor's replaces"
  assert_contains "$out" "Undeprecated 1 entry:" "the report counts the undeprecated entry"
  assert_contains "$out" "still names superseded_by 'docs/new.md'" "a kept link is said, with the way to drop it"
  local fresh
  fresh=$("$DOC_TOOLS" check-freshness 2>/dev/null) || true
  assert_json_field "$fresh" '.docs["docs/architecture.md"].status == "deprecated"' "false" \
    "check-freshness no longer reports it deprecated"
  # Again: nothing to do, nothing written.
  cp docs/.doc-index.json docs/.idx.before
  rc=0
  out=$("$DOC_TOOLS" undeprecate-entry docs/architecture.md 2>&1) || rc=$?
  assert_eq "0" "$rc" "undeprecating a live entry exits 0"
  assert_contains "$out" "(not deprecated)" "…and reports it unchanged"
  assert_exit_code 0 "…and writes nothing" cmp -s docs/.idx.before docs/.doc-index.json
  rm -f docs/.idx.before
  teardown
}

test_undeprecate_entry_clear_superseded_by() {
  echo "test: GH #98: undeprecate-entry --clear-superseded-by clears the link and a successor's replaces that names the doc"
  setup
  _undep_fixture
  "$DOC_TOOLS" deprecate-entry docs/other.md --superseded-by docs/new.md >/dev/null 2>&1
  local out rc json
  # other's successor replaces another doc: it is left as it is.
  out=$("$DOC_TOOLS" undeprecate-entry --clear-superseded-by docs/other.md 2>&1) || true
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/other.md"] | has("status")' "false" "other is undeprecated"
  assert_json_field "$json" '.docs["docs/other.md"].superseded_by' "null" "…and its superseded_by cleared"
  assert_json_field "$json" '.docs["docs/new.md"].replaces' "docs/architecture.md" \
    "a successor whose replaces names another doc is left as it is"
  assert_not_contains "$out" "Unlinked" "…and nothing is reported unlinked"
  rc=0
  out=$("$DOC_TOOLS" undeprecate-entry docs/architecture.md --clear-superseded-by 2>&1) || rc=$?
  json=$(cat docs/.doc-index.json)
  assert_eq "0" "$rc" "undeprecate-entry <doc> --clear-superseded-by exits 0"
  assert_json_field "$json" '.docs["docs/architecture.md"] | has("status")' "false" "architecture is undeprecated"
  assert_json_field "$json" '.docs["docs/architecture.md"].superseded_by' "null" "…its superseded_by cleared"
  assert_json_field "$json" '.docs["docs/new.md"].replaces' "null" "…and its successor no longer replaces it"
  assert_json_field "$json" '.docs["docs/new.md"].last_verified' "2020-01-01T00:00:00Z" \
    "…the successor's last_verified untouched"
  assert_contains "$out" "Unlinked: 'docs/new.md' no longer replaces 'docs/architecture.md'." "the unlink is reported"
  assert_not_contains "$out" "still names superseded_by" "no kept-link note once it is cleared"
  # A successor that is not indexed: the link is cleared, nothing invented.
  "$DOC_TOOLS" deprecate-entry docs/other.md --superseded-by docs/nope.md >/dev/null 2>&1
  rc=0
  "$DOC_TOOLS" undeprecate-entry --clear-superseded-by docs/other.md >/dev/null 2>&1 || rc=$?
  json=$(cat docs/.doc-index.json)
  assert_eq "0" "$rc" "an unindexed successor is no error"
  assert_json_field "$json" '.docs["docs/other.md"].superseded_by' "null" "…the link is cleared"
  assert_json_field "$json" '.docs | has("docs/nope.md")' "false" "…and no entry is made for it"
  teardown
}

test_undeprecate_entry_reports_unknown_and_missing() {
  echo "test: GH #98: undeprecate-entry skips a path not indexed (exit 1) and undeprecates a doc whose file is gone"
  setup
  _undep_fixture
  local out rc json
  rc=0
  out=$("$DOC_TOOLS" undeprecate-entry docs/architecture.md docs/nope.md 2>&1) || rc=$?
  json=$(cat docs/.doc-index.json)
  assert_eq "1" "$rc" "a path not in the index makes the run exit 1"
  assert_contains "$out" "'docs/nope.md' not found in index" "…and is named"
  assert_json_field "$json" '.docs["docs/architecture.md"] | has("status")' "false" "the indexed path is still undeprecated"
  "$DOC_TOOLS" deprecate-entry docs/other.md >/dev/null 2>&1
  git rm -q docs/other.md
  rc=0
  "$DOC_TOOLS" undeprecate-entry docs/other.md >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "a deprecated entry whose file is gone is undeprecated (no file read)"
  local fresh
  fresh=$("$DOC_TOOLS" check-freshness 2>/dev/null) || true
  assert_json_field "$fresh" '.docs["docs/other.md"].status' "missing" "…and check-freshness then reports it missing"
  teardown
}

test_i3_set_code_refs_edits_in_place() {
  echo "test: I-3: set-code-refs replaces code_refs in place (GH #18): position and every other field kept, code_oids re-derived, code_commit null (kept and new refs, unusable stored one)"
  setup
  local k files_commit sentinel=1111111111111111111111111111111111111111
  mkdir -p lib
  printf 'a\n' > src/a.js
  printf 'l\n' > lib/l.js
  for k in first mid last; do echo "# $k" > "docs/$k.md"; done
  _i1_commit files
  files_commit=$(git rev-parse HEAD)
  printf '%s\n' docs/first.md:src/:guide docs/mid.md:src/,src/a.js:guide docs/last.md:src/:guide \
    | "$DOC_TOOLS" build-index 2>/dev/null
  "$DOC_TOOLS" update-index docs/first.md docs/mid.md docs/last.md >/dev/null 2>&1
  # Values no re-derivation could produce, and a field this code never heard of.
  # shellcheck disable=SC2016  # jq program
  _i3_edit --arg s "$sentinel" '.docs["docs/mid.md"] += {code_commit: "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef",
      last_verified: "2020-01-01T00:00:00Z", implementation: ["ADR-1 (shipped)"], replaces: "docs/older.md",
      future_field: "keep-me"}
    | .docs["docs/mid.md"].code_oids["src/a.js"] = $s'
  printf 'l2\n' > lib/l.js
  _i1_commit "lib moves on after the doc was written"
  local before keys_before fields_before first_before out rc json
  before=$(jq -c '.docs["docs/mid.md"]' docs/.doc-index.json)
  keys_before=$(jq -c '.docs | keys_unsorted' docs/.doc-index.json)
  fields_before=$(jq -c '.docs["docs/mid.md"] | keys_unsorted' docs/.doc-index.json)
  first_before=$(jq -c '.docs["docs/first.md"], .docs["docs/last.md"]' docs/.doc-index.json)
  rc=0
  out=$("$DOC_TOOLS" set-code-refs docs/mid.md --refs "src/a.js, lib/" 2>&1) || rc=$?
  assert_eq "0" "$rc" "set-code-refs exits 0 (output: ${out:0:300})"
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/mid.md"].code_refs | join(",")' "src/a.js,lib/" \
    "code_refs replaced (parsed like a mapping line: trimmed)"
  assert_json_field "$json" '.docs["docs/mid.md"].code_oids["src/a.js"]' "$sentinel" \
    "a ref the entry already had keeps its recorded content"
  assert_json_field "$json" '.docs["docs/mid.md"].code_oids["lib/"]' "$(git rev-parse "$files_commit:lib")" \
    "a new ref is recorded as of the doc's last commit, as add-entry records one"
  assert_json_field "$json" '.docs["docs/mid.md"].code_oids | keys | length' "2" "a dropped ref leaves code_oids"
  assert_eq "$keys_before" "$(jq -c '.docs | keys_unsorted' <<<"$json")" "the entry keeps its key position"
  assert_eq "$fields_before" "$(jq -c '.docs["docs/mid.md"] | keys_unsorted' <<<"$json")" "…and its field order"
  assert_eq "$(jq -c 'del(.code_refs, .code_oids, .code_commit)' <<<"$before")" \
    "$(jq -c '.docs["docs/mid.md"] | del(.code_refs, .code_oids, .code_commit)' <<<"$json")" \
    "every other field is preserved (content_hash, last_verified, implementation, replaces, unknown)"
  assert_json_field "$json" '.docs["docs/mid.md"].code_commit' "null" \
    "a ref was added beside a kept one, and the stored code_commit (a sentinel) is unusable: null, not a guess"
  assert_eq "$first_before" "$(jq -c '.docs["docs/first.md"], .docs["docs/last.md"]' <<<"$json")" \
    "the other entries are untouched"
  assert_eq "stale|null|src/a.js,lib/" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/mid.md)" \
    "the refs nobody verified the doc against read stale until update-index (commits_behind null, never a masked 0)"
  # A no-op writes nothing.
  cp docs/.doc-index.json docs/.idx.before
  out=$("$DOC_TOOLS" set-code-refs docs/mid.md --refs=src/a.js,lib/ 2>&1) || true
  assert_exit_code 0 "setting the same refs again writes nothing" cmp -s docs/.idx.before docs/.doc-index.json
  # --refs '' clears them (a record doc covers no code).
  "$DOC_TOOLS" set-code-refs docs/last.md --refs '' >/dev/null 2>&1 || true
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/last.md"] | "\(.code_refs | length) \(.code_oids | length)"' "0 0" \
    "--refs '' leaves empty code_refs and code_oids"
  # A path that is not indexed is refused, and nothing is written.
  cp docs/.doc-index.json docs/.idx.before
  rc=0
  out=$("$DOC_TOOLS" set-code-refs docs/nope.md --refs src/ 2>&1) || rc=$?
  assert_eq "1" "$rc" "an unindexed path exits 1"
  assert_contains "$out" "not found in index" "…and says why"
  assert_exit_code 0 "…and writes nothing" cmp -s docs/.idx.before docs/.doc-index.json
  rm -f docs/.idx.before
  teardown
}

# A pre-v3 entry records its content only as code_commit, the newest commit
# touching its refs when it was verified. set-code-refs used to re-baseline
# every ref of such an entry to the doc's last commit: the same refs wrote
# the index, and a doc verified since read stale.
test_i3_set_code_refs_on_a_legacy_entry() {
  echo "test: I-3: set-code-refs on a pre-v3 entry: the same refs write nothing; a kept ref keeps what code_commit recorded"
  setup
  local k docs_commit out json
  printf 'a1\n' > src/a.js
  printf 'b1\n' > src/b.js
  for k in d e f g; do echo "# $k" > "docs/$k.md"; done
  _i1_commit "docs written"
  docs_commit=$(git rev-parse HEAD)
  printf 'b2\n' > src/b.js
  _i1_commit b2
  printf 'a2\n' > src/a.js
  _i1_commit a2
  printf '%s\n' docs/d.md:src/a.js:guide docs/e.md:src/a.js,src/b.js:guide docs/f.md:src/:guide \
    docs/g.md:src/a.js:guide | "$DOC_TOOLS" build-index 2>/dev/null
  # Schema-2 entries verified at HEAD: code_commit, no code_oids (g has none).
  # shellcheck disable=SC2016  # jq program
  _i3_edit --arg a "$(git rev-list -1 HEAD -- src/a.js)" --arg ab "$(git rev-list -1 HEAD -- src/a.js src/b.js)" \
    --arg s "$(git rev-list -1 HEAD -- src/)" '.schema_version = 2
    | .docs |= map_values(del(.code_oids) | .last_verified = "2026-01-01T00:00:00Z")
    | .docs["docs/d.md"].code_commit = $a | .docs["docs/e.md"].code_commit = $ab
    | .docs["docs/f.md"].code_commit = $s | .docs["docs/g.md"].code_commit = null'
  _i1_commit "legacy index"
  local cf
  cf=$("$DOC_TOOLS" check-freshness)
  assert_eq "current current current" \
    "$(jq -r '[.docs["docs/d.md"], .docs["docs/e.md"], .docs["docs/f.md"]] | map(.status) | join(" ")' <<<"$cf")" \
    "precondition: the legacy entries read current"
  # (a) The same refs, however spelled, write nothing.
  cp docs/.doc-index.json docs/.idx.before
  out=$("$DOC_TOOLS" set-code-refs docs/d.md --refs src/a.js 2>&1) || true
  assert_exit_code 0 "the same refs on a legacy entry write nothing" cmp -s docs/.idx.before docs/.doc-index.json
  assert_contains "$out" "Unchanged" "…and say so"
  "$DOC_TOOLS" set-code-refs docs/f.md --refs ./src >/dev/null 2>&1 || true
  assert_exit_code 0 "a re-spelled ref ('./src' for a stored 'src/') writes nothing" \
    cmp -s docs/.idx.before docs/.doc-index.json
  # (b) A kept ref keeps the content its code_commit recorded.
  "$DOC_TOOLS" set-code-refs docs/d.md --refs src/a.js,src/b.js >/dev/null 2>&1 || true
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/d.md"].code_oids["src/a.js"]' "$(git rev-parse HEAD:src/a.js)" \
    "a kept ref's id is its content in code_commit's tree, not the doc's last commit"
  assert_eq "stale|2|src/b.js" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/d.md)" \
    "only the added ref reads changed (commits_behind counted from the doc's last commit)"
  "$DOC_TOOLS" set-code-refs docs/e.md --refs src/a.js >/dev/null 2>&1 || true
  json=$(cat docs/.doc-index.json)
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/e.md)" \
    "a ref removed from a verified legacy entry leaves it current"
  assert_json_field "$json" '.docs["docs/e.md"].code_commit' "$(git rev-list -1 HEAD -- src/a.js src/b.js)" \
    "…and its code_commit is kept"
  # Without a usable code_commit a kept ref is recorded like a new one.
  "$DOC_TOOLS" set-code-refs docs/g.md --refs src/a.js,src/index.js >/dev/null 2>&1 || true
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/g.md"].code_oids["src/a.js"]' "$(git rev-parse "$docs_commit:src/a.js")" \
    "no code_commit: the kept ref is recorded as of the doc's last commit"
  assert_json_field "$json" '.docs["docs/g.md"].code_commit' "$docs_commit" \
    "…and code_commit is derived from there"
  rm -f docs/.idx.before
  teardown
}

# Keeping code_commit when a ref is added could mask commits_behind: the
# stored commit can be newer than the new ref's baseline (the doc's last
# commit), so the commits between were not counted.
test_i3_set_code_refs_added_ref_never_masks_commits_behind() {
  echo "test: I-3: set-code-refs re-derives code_commit when it adds a ref (never a masked 0), keeps it when refs only go"
  setup
  local doc_commit cc
  printf 'a1\n' > src/a.js
  printf 'b1\n' > src/b.js
  echo "# d" > docs/d.md
  _i1_commit "doc written"
  doc_commit=$(git rev-parse HEAD)
  printf 'b2\n' > src/b.js
  _i1_commit b2
  printf 'a2\n' > src/a.js
  _i1_commit a2
  echo "docs/d.md:src/a.js:guide" | "$DOC_TOOLS" build-index 2>/dev/null
  "$DOC_TOOLS" update-index docs/d.md --unchanged-because "fixture: read against a2, still true" >/dev/null 2>&1
  _i1_commit index
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/d.md)" "precondition: verified at a2"
  "$DOC_TOOLS" set-code-refs docs/d.md --refs src/a.js,src/b.js >/dev/null 2>&1 || true
  assert_eq "stale|2|src/b.js" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/d.md)" \
    "an added ref that changed after the doc was written: stale, commits_behind 2 (it was a masked 0)"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/d.md"].code_commit' "$doc_commit" \
    "code_commit is the older baseline: merge-base(stored a2 commit, derived doc commit) = the doc commit"
  "$DOC_TOOLS" update-index docs/d.md --unchanged-because "fixture: read against b2, still true" >/dev/null 2>&1
  cc=$(jq -r '.docs["docs/d.md"].code_commit' docs/.doc-index.json)
  "$DOC_TOOLS" set-code-refs docs/d.md --refs src/b.js >/dev/null 2>&1 || true
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/d.md"].code_commit' "$cc" \
    "refs only removed: code_commit is kept"
  assert_eq "current|0|" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/d.md)" "…and the doc stays current"
  teardown
}

# Round 2 of the same finding: code_commit re-derived from the doc's last
# commit can be NEWER than the stored one, and a kept ref's recorded content
# dates from the stored one — so a change to it in between went uncounted.
# With refs on mixed baselines the OLDER one is recorded (their merge-base).
test_i3_set_code_refs_mixed_baselines_record_the_older_commit() {
  echo "test: I-3: set-code-refs with kept and new refs records the older baseline (merge-base), never a masked 0"
  setup
  local c1 json
  # v3: verified at C1; a changes at C2; the doc is edited at C3 without update-index.
  printf 'a1\n' > src/a.js
  printf 'b1\n' > src/b.js
  echo "# d" > docs/d.md
  _i1_commit C1
  c1=$(git rev-parse HEAD)
  echo "docs/d.md:src/a.js:guide" | "$DOC_TOOLS" build-index 2>/dev/null
  "$DOC_TOOLS" update-index docs/d.md >/dev/null 2>&1
  _i1_commit index
  printf 'a2\n' > src/a.js
  _i1_commit C2
  assert_eq "stale|1|src/a.js" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/d.md)" "precondition: stale by one commit"
  echo "edited, not re-verified" >> docs/d.md
  _i1_commit C3
  "$DOC_TOOLS" set-code-refs docs/d.md --refs src/a.js,src/b.js >/dev/null 2>&1 || true
  assert_eq "stale|1|src/a.js" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/d.md)" \
    "v3: adding a ref keeps commits_behind 1 (the re-derived commit alone read a masked 0)"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/d.md"].code_commit' "$c1" \
    "…code_commit is the older baseline: merge-base(stored, re-derived) = C1"
  # A usable stored code_commit is needed for that: without one, and a kept
  # ref still on its recorded content, code_commit is null (commits_behind
  # null), never a guess.
  _i3_edit '.docs["docs/d.md"].code_commit = null'
  "$DOC_TOOLS" set-code-refs docs/d.md --refs src/a.js,src/b.js,src/index.js >/dev/null 2>&1 || true
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/d.md"].code_commit' "null" \
    "an unusable stored code_commit with kept refs records null"
  assert_eq "stale|null|src/a.js" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/d.md)" \
    "…so commits_behind reads null, not 0"
  teardown
}

test_i3_set_code_refs_mixed_baselines_legacy_entry() {
  echo "test: I-3: set-code-refs on a pre-v3 entry with kept and new refs records the older baseline"
  setup
  local c1
  printf 'a1\n' > src/a.js
  printf 'b1\n' > src/b.js
  echo "# d" > docs/d.md
  _i1_commit C1
  c1=$(git rev-parse HEAD)
  echo "docs/d.md:src/a.js:guide" | "$DOC_TOOLS" build-index 2>/dev/null
  # shellcheck disable=SC2016  # jq program
  _i3_edit --arg c "$c1" '.schema_version = 2 | .docs["docs/d.md"] |= (del(.code_oids) | .code_commit = $c)'
  _i1_commit "legacy index"
  printf 'a2\n' > src/a.js
  echo "edited with the code" >> docs/d.md
  _i1_commit "C2: code and doc together"
  assert_eq "stale|1|src/a.js" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/d.md)" \
    "precondition: the legacy entry is stale by one commit"
  "$DOC_TOOLS" set-code-refs docs/d.md --refs src/a.js,src/b.js >/dev/null 2>&1 || true
  assert_eq "stale|1|src/a.js" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/d.md)" \
    "legacy: adding a ref keeps commits_behind 1, not a masked 0"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/d.md"].code_commit' "$c1" \
    "…code_commit is merge-base(C1, C2) = C1"
  teardown
}

# Round 3: a stored code_commit that exists here but is not an ancestor of
# HEAD — only the verify commit was cherry-picked — makes readers answer
# commits_behind null. merge-base with it turned that null into a number,
# and the number could be a masked 0. It is only usable on HEAD's line.
test_i3_set_code_refs_off_line_code_commit_is_not_usable() {
  echo "test: I-3: set-code-refs with mixed refs and a stored code_commit off HEAD's line (cherry-picked verify) records null"
  setup
  printf 'a1\n' > src/a.js
  printf 'b1\n' > src/b.js
  echo "# d" > docs/d.md
  _i1_commit C0
  echo "docs/d.md:src/a.js:guide" | "$DOC_TOOLS" build-index 2>/dev/null
  _i1_commit index
  # Verified on feat, where a changed; only the index commit reaches main.
  git checkout -q -b feat
  printf 'a2\n' > src/a.js
  _i1_commit F1
  "$DOC_TOOLS" update-index docs/d.md --unchanged-because "fixture: read against F1, still true" >/dev/null 2>&1
  _i1_commit verify
  local verify
  verify=$(git rev-parse HEAD)
  git checkout -q main
  git cherry-pick "$verify" >/dev/null 2>&1
  assert_eq "stale|null|src/a.js" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/d.md)" \
    "precondition: main has a1, and code_commit F1 is not on its line (null)"
  echo "edited on main" >> docs/d.md
  _i1_commit C3
  "$DOC_TOOLS" set-code-refs docs/d.md --refs src/a.js,src/b.js >/dev/null 2>&1 || true
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/d.md"].code_commit' "null" \
    "v3: a stored code_commit off HEAD's line is not usable: null"
  assert_eq "stale|null|src/a.js" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/d.md)" \
    "…so commits_behind stays null (merge-base(F1, C0) read a masked 0)"
  teardown
}

test_i3_set_code_refs_off_line_code_commit_legacy_entry() {
  echo "test: I-3: the same for a pre-v3 entry: a stored code_commit off HEAD's line records null"
  setup
  local c0 f1 verify
  printf 'a1\n' > src/a.js
  printf 'b1\n' > src/b.js
  echo "# d" > docs/d.md
  _i1_commit C0
  c0=$(git rev-parse HEAD)
  echo "docs/d.md:src/a.js:guide" | "$DOC_TOOLS" build-index 2>/dev/null
  # shellcheck disable=SC2016  # jq program
  _i3_edit --arg c "$c0" '.schema_version = 2 | .docs["docs/d.md"] |= (del(.code_oids) | .code_commit = $c)'
  _i1_commit "legacy index"
  git checkout -q -b feat
  printf 'a2\n' > src/a.js
  _i1_commit F1
  f1=$(git rev-parse HEAD)
  # shellcheck disable=SC2016  # jq program
  _i3_edit --arg c "$f1" '.docs["docs/d.md"].code_commit = $c'
  _i1_commit "legacy verify"
  verify=$(git rev-parse HEAD)
  git checkout -q main
  git cherry-pick "$verify" >/dev/null 2>&1
  assert_eq "stale|null|src/a.js" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/d.md)" \
    "precondition: the legacy entry reads stale, commits_behind null"
  echo "edited on main" >> docs/d.md
  _i1_commit C3
  "$DOC_TOOLS" set-code-refs docs/d.md --refs src/a.js,src/b.js >/dev/null 2>&1 || true
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/d.md"].code_commit' "null" \
    "legacy: a stored code_commit off HEAD's line is not usable: null"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/d.md"].code_oids["src/a.js"]' "$(git rev-parse "$f1:src/a.js")" \
    "…while the kept ref still keeps the content that commit recorded"
  assert_eq "stale|null|src/a.js" "$(_i1_verdict "$("$DOC_TOOLS" check-freshness)" docs/d.md)" \
    "…so commits_behind stays null, not a masked 0"
  teardown
}

test_i3_advice_names_set_code_refs() {
  echo "test: I-3: the lossy remove-entry + add-entry advice names set-code-refs (GH #18)"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index 2>/dev/null
  local out
  out=$(echo "docs/architecture.md:lib/:architecture" | "$DOC_TOOLS" add-entry 2>&1) || true
  assert_contains "$out" "set-code-refs" "add-entry's SKIP of an indexed doc names set-code-refs"
  rm docs/architecture.md
  out=$("$DOC_TOOLS" update-index docs/architecture.md 2>&1) || true
  assert_contains "$out" "set-code-refs" "update-index's missing-file advice names set-code-refs"
  assert_not_contains "$out" "remove-entry + add-entry would drop its code_refs, leaving" \
    "…instead of the dead-end warning"
  teardown
}

test_i3_move_entry_batch() {
  echo "test: I-3: move-entry --stdin re-keys a batch (PR #16 Option A): all-or-nothing, same metadata as the single form"
  setup
  local k
  for k in a b c keep; do echo "# $k" > "docs/$k.md"; done
  _i1_commit docs
  printf '%s\n' docs/architecture.md:src/:architecture docs/a.md:src/:plan docs/b.md:src/:guide \
    docs/c.md:src/:guide docs/keep.md:src/:guide | "$DOC_TOOLS" build-index 2>/dev/null
  "$DOC_TOOLS" update-index docs/a.md >/dev/null 2>&1
  "$DOC_TOOLS" deprecate-entry docs/b.md --superseded-by docs/c.md >/dev/null 2>&1
  _i3_edit '.docs["docs/a.md"] += {implementation: ["x"], future_field: "keep-me"}
    | .docs["docs/keep.md"].superseded_by = "docs/a.md"'
  _i1_commit index
  # The same moves, once one at a time and once as a batch, from one fixture.
  local single
  single=$(harness_mktemp_d i3-single)
  cp -R . "$single/repo"
  mkdir -p docs/archive/plans "$single/repo/docs/archive/plans"
  git mv docs/a.md docs/archive/plans/a.md
  git mv docs/b.md docs/archive/b.md
  echo "edited on the way" >> docs/archive/b.md
  (
    cd "$single/repo" || exit 1
    git mv docs/a.md docs/archive/plans/a.md
    git mv docs/b.md docs/archive/b.md
    echo "edited on the way" >> docs/archive/b.md
    "$DOC_TOOLS" move-entry docs/a.md docs/archive/plans/a.md >/dev/null 2>&1
    "$DOC_TOOLS" move-entry docs/b.md docs/archive/b.md >/dev/null 2>&1
  )
  local out rc=0 json
  out=$(printf 'docs/a.md\tdocs/archive/plans/a.md\r\n\ndocs/b.md\tdocs/archive/b.md\n' \
          | "$DOC_TOOLS" move-entry --stdin 2>&1) || rc=$?
  assert_eq "0" "$rc" "move-entry --stdin exits 0 (output: ${out:0:300})"
  assert_contains "$out" "Moved 2 entries:" "reports the batch"
  assert_contains "$out" "  docs/b.md -> docs/archive/b.md" "…pair by pair"
  json=$(cat docs/.doc-index.json)
  assert_eq "$(jq -c '.docs' "$single/repo/docs/.doc-index.json")" "$(jq -c '.docs' <<<"$json")" \
    "the batch leaves exactly the index the single form leaves (keys, positions, every field, repointing)"
  assert_json_field "$json" '.docs["docs/c.md"].replaces' "docs/archive/b.md" "a successor's replaces is repointed"
  assert_json_field "$json" '.docs["docs/keep.md"].superseded_by' "docs/archive/plans/a.md" "superseded_by is repointed"
  assert_json_field "$json" '.docs["docs/archive/plans/a.md"].future_field' "keep-me" "an unknown field is carried"
  # All or nothing: every bad pair is reported, and nothing is written.
  cp docs/.doc-index.json docs/.idx.before
  echo "# d" > docs/d.md
  rc=0
  out=$(printf 'docs/c.md\tdocs/d.md\ndocs/absent.md\tdocs/x.md\ndocs/keep.md\tdocs/typo.md\n%s\ndocs/archive/b.md\tdocs/architecture.md\n' \
          "docs/architecture.md docs/no-tab.md" \
          | "$DOC_TOOLS" move-entry --stdin 2>&1) || rc=$?
  assert_eq "1" "$rc" "a batch with bad pairs exits 1"
  assert_exit_code 0 "…and writes nothing, not even its good pair" cmp -s docs/.idx.before docs/.doc-index.json
  assert_contains "$out" "'docs/absent.md' not found in index" "an unindexed source is reported"
  assert_contains "$out" "'docs/typo.md' does not exist on disk" "a target with no file is reported"
  assert_contains "$out" "line 4" "a line without a TAB is reported by number"
  assert_contains "$out" "'docs/architecture.md' is already in the index" "a target that stays indexed is reported"
  # A target vacated by another pair of the same batch is free: one simultaneous rename.
  git mv docs/c.md docs/e.md
  git mv docs/keep.md docs/c.md
  local c_before keep_before
  c_before=$(jq -c '.docs["docs/c.md"] | del(.content_hash)' docs/.doc-index.json)
  keep_before=$(jq -c '.docs["docs/keep.md"] | del(.content_hash)' docs/.doc-index.json)
  rc=0
  out=$(printf 'docs/c.md\tdocs/e.md\ndocs/keep.md\tdocs/c.md\n' | "$DOC_TOOLS" move-entry --stdin 2>&1) || rc=$?
  assert_eq "0" "$rc" "a chain within one batch exits 0 (output: ${out:0:300})"
  json=$(cat docs/.doc-index.json)
  assert_eq "$c_before" "$(jq -c '.docs["docs/e.md"] | del(.content_hash)' <<<"$json")" "c's entry moved to e"
  assert_eq "$keep_before" "$(jq -c '.docs["docs/c.md"] | del(.content_hash)' <<<"$json")" "keep's entry moved into c's vacated key"
  # An empty batch is a no-op, and --stdin takes no paths.
  cp docs/.doc-index.json docs/.idx.before
  rc=0
  out=$("$DOC_TOOLS" move-entry --stdin </dev/null 2>&1) || rc=$?
  assert_eq "0" "$rc" "an empty batch exits 0"
  assert_exit_code 0 "…and writes nothing" cmp -s docs/.idx.before docs/.doc-index.json
  rc=0
  "$DOC_TOOLS" move-entry --stdin docs/a.md </dev/null >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "--stdin with a path argument is a usage error"
  rm -f docs/.idx.before
  teardown
}

test_i3_record_docs_are_never_stale() {
  echo "test: I-3: record docs (plan/issue/audit/design-spec, docs/archive/) are never stale; status agrees"
  setup
  local k cf st a b mismatches=""
  mkdir -p docs/archive/specs
  for k in plan issue audit design living spec dep gone; do echo "# $k" > "docs/$k.md"; done
  echo "# archived" > docs/archive/specs/old.md
  _i1_commit docs
  printf '%s\n' docs/plan.md:src/:plan docs/issue.md:src/:issue docs/audit.md:src/:audit \
    docs/design.md:src/:design-spec docs/archive/specs/old.md:src/:spec docs/living.md:src/:guide \
    docs/spec.md:src/:spec docs/dep.md:src/:plan docs/gone.md:src/:issue | "$DOC_TOOLS" build-index 2>/dev/null
  "$DOC_TOOLS" deprecate-entry docs/dep.md >/dev/null 2>&1
  rm docs/gone.md
  echo "edited record" >> docs/plan.md
  echo "// v2" >> src/index.js
  _i1_commit v2
  cf=$("$DOC_TOOLS" check-freshness)
  for k in docs/plan.md docs/issue.md docs/audit.md docs/design.md docs/archive/specs/old.md; do
    assert_json_field "$cf" ".docs[\"$k\"] | \"\(.status) \(.record) \(.commits_behind)\"" "current true null" \
      "$k is a record: current, marked record, commits_behind not evaluated"
  done
  assert_json_field "$cf" '.docs["docs/plan.md"].doc_modified' "true" "a record still reports doc_modified"
  assert_json_field "$cf" '.docs["docs/living.md"] | "\(.status) \(has("record"))"' "stale false" "a living doc goes stale"
  assert_json_field "$cf" '.docs["docs/spec.md"].status' "stale" "a spec is a living doc"
  assert_json_field "$cf" '.docs["docs/dep.md"].status' "deprecated" "a deprecated record is deprecated"
  assert_json_field "$cf" '.docs["docs/gone.md"].status' "missing" "a record whose file is gone is missing"
  assert_json_field "$cf" '.summary | "\(.current) \(.stale) \(.missing) \(.deprecated)"' "5 2 1 1" \
    "summary: records count as current"
  while IFS= read -r k; do
    st=$("$DOC_TOOLS" status "$k" 2>&1) || true
    a=$(jq -S -c 'del(.path)' <<<"$st" 2>/dev/null || printf 'invalid: %s' "$st")
    b=$(jq -S -c --arg k "$k" '.docs[$k]' <<<"$cf")
    [ "$a" = "$b" ] || mismatches="${mismatches}  ${k}: status=${a} check-freshness=${b}"$'\n'
  done < <(jq -r '.docs | keys[]' docs/.doc-index.json)
  assert_eq "" "$mismatches" "status and check-freshness report the same object for every entry"
  teardown
}

test_i3_stored_status_is_deprecated_or_absent() {
  echo "test: I-3: a legacy stored current/stale reads as absent, the first write drops it, and no writer stores current"
  setup
  local k cf json
  for k in s d n; do echo "# $k" > "docs/$k.md"; done
  _i1_commit docs
  printf '%s\n' docs/architecture.md:src/:architecture docs/s.md:src/:guide docs/d.md:src/:guide docs/n.md:src/:guide \
    | "$DOC_TOOLS" build-index 2>/dev/null
  "$DOC_TOOLS" update-index docs/architecture.md docs/s.md docs/d.md docs/n.md >/dev/null 2>&1
  _i3_edit '.docs["docs/architecture.md"].status = "current" | .docs["docs/s.md"].status = "stale"
    | .docs["docs/d.md"].status = "deprecated" | .docs["docs/n.md"] |= del(.status)'
  cp docs/.doc-index.json docs/.idx.legacy
  cf=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$cf" '.docs["docs/s.md"].status' "current" "a stored 'stale' on an unchanged doc reads current"
  assert_json_field "$cf" '.docs["docs/architecture.md"].status' "current" "a stored 'current' is read as absent"
  assert_json_field "$cf" '.docs["docs/d.md"].status' "deprecated" "a stored 'deprecated' is kept"
  "$DOC_TOOLS" remove-entry docs/nope.md >/dev/null 2>&1
  assert_exit_code 0 "a no-op write leaves the legacy index byte-identical" cmp -s docs/.idx.legacy docs/.doc-index.json
  echo "more" >> docs/n.md
  "$DOC_TOOLS" update-index docs/n.md >/dev/null 2>&1
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '[.docs[] | .status // "absent"] | join(",")' "absent,absent,deprecated,absent" \
    "the first real write drops every legacy current/stale, and keeps deprecated"
  echo "// v2" >> src/index.js
  _i1_commit v2
  "$DOC_TOOLS" update-index docs/d.md docs/s.md --unchanged-because "fixture: s read against v2, still true" \
    >/dev/null 2>&1
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '[.docs[] | .status // "absent"] | join(",")' "absent,absent,deprecated,absent" \
    "update-index writes no status (deprecated stays, live stays absent)"
  rm -f docs/.idx.legacy
  teardown
}

test_i3_update_index_report_is_honest() {
  echo "test: I-3: update-index reports a re-attestation as Re-verified (a real write), not Unchanged"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index 2>/dev/null
  "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1
  local lv1 lv2 out
  lv1=$(jq -r '.docs["docs/architecture.md"].last_verified' docs/.doc-index.json)
  sleep 1
  out=$("$DOC_TOOLS" update-index docs/architecture.md 2>&1) || true
  lv2=$(jq -r '.docs["docs/architecture.md"].last_verified' docs/.doc-index.json)
  assert_true "the re-run stamped a new last_verified ($lv1 -> $lv2)" test "$lv1" != "$lv2"
  assert_contains "$out" "Re-verified 1 entry" "re-attesting an unchanged doc is reported as Re-verified"
  assert_contains "$out" "Refreshed 0 entries" "…and nothing as refreshed"
  assert_not_contains "$out" "Unchanged" "…never as Unchanged: last_verified was written"
  echo "// v2" >> src/index.js
  _i1_commit v2
  echo "# Architecture for v2" > docs/architecture.md   # edited to match its code
  sleep 1
  out=$("$DOC_TOOLS" update-index docs/architecture.md 2>&1) || true
  assert_contains "$out" "Refreshed 1 entry:" "a doc whose recorded content changed is Refreshed"
  assert_not_contains "$out" "Re-verified" "…and not also Re-verified"
  teardown
}

# A copy of doc-tools.sh with `: "$<never set>"` inserted after the first line
# equal to $2 that follows a line equal to $1 — a fatal `set -u` error at a
# real point of a real verb. $3 names the copy (the shim is named after it).
_i3_inject_unbound() {
  local after_fn="$1" after_line="$2" name="$3" dir
  dir=$(harness_mktemp_d i3-inject)
  awk -v fn="$after_fn" -v ln="$after_line" '
    { print }
    $0 == fn { in_fn = 1; next }
    in_fn && !done && $0 == ln { print "  : \"$_I3_NEVER_SET_PROBE\""; done = 1 }
  ' "$SCRIPT_DIR/doc-tools.sh" > "$dir/$name"
  bash_bin_shim "$dir/$name"
}

# bash 3.2 exits 0 from a fatal `set -u` error when an EXIT trap is set (the
# trap sees $? = 0), so a crash read as success on the primary macOS target.
test_i3_fatal_error_exits_nonzero() {
  echo "test: I-3: a fatal set -u error exits non-zero (bash 3.2 too) and cleanup still runs"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index 2>/dev/null
  local writer reader tmp rc out before
  writer=$(_i3_inject_unbound "_index_apply() {" "  _index_lock" dt-unbound-writer.sh)
  reader=$(_i3_inject_unbound "cmd_status() {" '  [ $# -gt 0 ] || _usage_error status "requires a doc path argument"' \
             dt-unbound-reader.sh)
  assert_true "precondition: the probe was injected into the writer" grep -q _I3_NEVER_SET_PROBE "$(sed -n 's/^exec "[^"]*" "\([^"]*\)".*/\1/p' "$writer")"
  before=$(hash_file docs/.doc-index.json)
  tmp=$(harness_mktemp_d i3-tmpdir)
  rc=0
  out=$(TMPDIR="$tmp" "$writer" update-index docs/architecture.md 2>&1) || rc=$?
  assert_true "a writer's fatal error exits non-zero (rc=$rc)" test "$rc" -ne 0
  assert_contains "$out" "unbound variable" "precondition: the abort was the injected unbound variable"
  assert_true "…the lock is released" test ! -e docs/.doc-index.json.lock
  assert_eq "$before" "$(hash_file docs/.doc-index.json)" "…the index is untouched"
  assert_eq "" "$(ls -A "$tmp")" "…and the scratch dir is removed"
  rc=0
  out=$(TMPDIR="$tmp" "$reader" status docs/architecture.md 2>/dev/null) || rc=$?
  assert_true "a reader's fatal error exits non-zero (rc=$rc)" test "$rc" -ne 0
  assert_eq "" "$out" "…and prints no report"
  rc=0
  "$writer" --help >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "an intended exit 0 (--help) still exits 0"
  rc=0
  "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "a successful run still exits 0"
  teardown
}

# --- Implementation / version / vendoring verbs (sweep 05ea982 I-10) ---------
#
# set-implementation, implementation-status and update-index read and write ONE
# grammar for a doc's Implementation: (ADR) / Realized-by: (SPEC) block; the
# version verbs read ONE canonical heading and write all-or-nothing; the tools
# verbs never delete a file they did not install unchanged.

# The items implementation-status reports for a doc, one per line.
_i10_status_items() {
  "$DOC_TOOLS" implementation-status "$1" 2>/dev/null | sed -n 's/^    - //p'
}

# The items update-index records for a doc, one per line (indexes it first).
_i10_index_items() {
  local doc="$1"
  if [ ! -f docs/.doc-index.json ]; then
    printf '%s::adr\n' "$doc" | "$DOC_TOOLS" build-index >/dev/null 2>&1 || true
  elif ! jq -e --arg k "$doc" '.docs | has($k)' docs/.doc-index.json >/dev/null 2>&1; then
    printf '%s::adr\n' "$doc" | "$DOC_TOOLS" add-entry >/dev/null 2>&1 || true
  fi
  "$DOC_TOOLS" update-index "$doc" >/dev/null 2>&1 || true
  jq -r --arg k "$doc" '.docs[$k].implementation // [] | .[]' docs/.doc-index.json 2>&1
}

# Both readers must report exactly <expected> (items joined by newlines).
_i10_readers_agree() {
  local doc="$1" expected="$2" label="$3"
  assert_eq "$expected" "$(_i10_status_items "$doc")" "$label: implementation-status reads the block"
  assert_eq "$expected" "$(_i10_index_items "$doc")" "$label: update-index records the same items"
}

test_i10_set_implementation_writes_values_literally() {
  echo "test: set-implementation writes --ref/--note literally, only inside the block, executing nothing"
  setup
  mkdir -p docs/adr
  cat > docs/adr/ADR-001.md <<'EOF'
# ADR-001: Test

**Status**: Active
**Date**: 2026-05-16

Implementation:
  - PR: #1 — in-progress

## Rollout log

  - PR: #1 — in-progress
EOF
  local ref note rc out n
  note='x & y | z \1 \\ \n (grp) $HOME `id`'
  for ref in 'R&D' 'a|b' '(squash)' 'C:\temp\new' 'PR: #2' 'commit: abc1234' '.*'; do
    rc=0
    "$DOC_TOOLS" set-implementation docs/adr/ADR-001.md --ref "$ref" --status complete --note "$note" >/dev/null 2>&1 || rc=$?
    assert_eq "0" "$rc" "'$ref': exits 0"
    n=$(grep -cxF -- "  - $ref — complete — $note" docs/adr/ADR-001.md || true)
    assert_eq "1" "$n" "'$ref': the entry is written literally, once"
    rc=0
    "$DOC_TOOLS" set-implementation docs/adr/ADR-001.md --ref "$ref" --status partial >/dev/null 2>&1 || rc=$?
    assert_eq "0" "$rc" "'$ref': re-setting exits 0"
    n=$(grep -cxF -- "  - $ref — partial" docs/adr/ADR-001.md || true)
    assert_eq "1" "$n" "'$ref': re-setting replaces the entry in place"
    n=$(grep -cF -- "  - $ref — complete" docs/adr/ADR-001.md || true)
    assert_eq "0" "$n" "'$ref': the old entry is gone"
  done
  n=$(grep -cxF -- "  - PR: #1 — in-progress" docs/adr/ADR-001.md || true)
  assert_eq "2" "$n" "PR: #1 survives every other ref's write (in the block and in the log)"
  "$DOC_TOOLS" set-implementation docs/adr/ADR-001.md --ref 'PR: #1' --status complete >/dev/null 2>&1 || true
  assert_eq "  - PR: #1 — in-progress" "$(tail -n 1 docs/adr/ADR-001.md)" \
    "a same-looking bullet outside the block is never rewritten (replacement is block-local)"
  assert_contains "$(_i10_status_items docs/adr/ADR-001.md)" "PR: #1 — complete" "…the block's own entry is"

  # A line break cannot be part of one bullet: refused, nothing written, and
  # nothing a sed script could have run (e = execute, w = write a file).
  cp docs/adr/ADR-001.md "$TEST_DIR/before.md"
  for note in $'first\ne touch pwned-e' $'first\nw pwned-w' $'first\r'; do
    rc=0
    out=$("$DOC_TOOLS" set-implementation docs/adr/ADR-001.md --ref 'PR: #9' --status complete --note "$note" 2>&1) || rc=$?
    assert_eq "2" "$rc" "a --note with a line break is refused (exit 2)"
    assert_contains "$out" "one line" "…saying why"
    assert_true "…and the doc is byte-identical" cmp -s "$TEST_DIR/before.md" docs/adr/ADR-001.md
  done
  rc=0
  "$DOC_TOOLS" set-implementation docs/adr/ADR-001.md --ref $'PR: #9\ne touch pwned-r' --status complete >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "a --ref with a line break is refused (exit 2)"
  assert_true "no command ran" test ! -e pwned-e
  assert_true "no command ran from --ref" test ! -e pwned-r
  assert_true "no file was written by a w command" test ! -e pwned-w
  assert_true "the doc is still byte-identical" cmp -s "$TEST_DIR/before.md" docs/adr/ADR-001.md

  # --status is an enum, matched whole: not a regex, not a list.
  for note in '.*' 'complete partial' 'complet'; do
    rc=0
    "$DOC_TOOLS" set-implementation docs/adr/ADR-001.md --ref 'PR: #9' --status "$note" >/dev/null 2>&1 || rc=$?
    assert_eq "2" "$rc" "--status '$note' is refused"
  done

  # GNU sed is not a dependency: a PATH on which sed, and Homebrew's name for
  # GNU sed, both fail still works.
  local fake
  fake=$(harness_mktemp_d fakesed)
  printf '#!/bin/sh\nexit 99\n' > "$fake/sed"
  cp "$fake/sed" "$fake/g""sed"
  chmod +x "$fake"/*
  rc=0
  PATH="$fake:$PATH" "$DOC_TOOLS" set-implementation docs/adr/ADR-001.md --ref 'PR: #10' --status blocked >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "set-implementation needs no sed (every sed on PATH fails)"
  assert_contains "$(_i10_status_items docs/adr/ADR-001.md)" "PR: #10 — blocked" "…and still writes the entry"
  teardown
}

test_i10_set_implementation_create_anchors() {
  echo "test: set-implementation creates the block after the **Date**: / **Date:** / **Created**: paragraph, or fails"
  setup
  mkdir -p docs/adr docs/specs
  local rc out
  # The shipped ADR template's header style.
  cat > docs/adr/ADR-002.md <<'EOF'
# ADR-002: T

**Status**: Proposed
**Date**: 2026-05-16
**Supersedes**: none
**Superseded by**: none

## Context
EOF
  rc=0
  "$DOC_TOOLS" set-implementation docs/adr/ADR-002.md --ref 'PR: #5' --status complete >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "**Date**: (the ADR template): exits 0"
  assert_eq "$(printf '%s\n' '# ADR-002: T' '' '**Status**: Proposed' '**Date**: 2026-05-16' \
    '**Supersedes**: none' '**Superseded by**: none' '' 'Implementation:' '  - PR: #5 — complete' '' '## Context')" \
    "$(cat docs/adr/ADR-002.md)" "**Date**: — an Implementation: block after the header paragraph"

  printf '%s\n' '# ADR-003: T' '' '**Date:** 2026-05-16' > docs/adr/ADR-003.md
  rc=0
  "$DOC_TOOLS" set-implementation docs/adr/ADR-003.md --ref 'PR: #6' --status partial >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "**Date:** (bold colon) at end of file: exits 0"
  assert_eq "$(printf '%s\n' '# ADR-003: T' '' '**Date:** 2026-05-16' '' 'Implementation:' '  - PR: #6 — partial')" \
    "$(cat docs/adr/ADR-003.md)" "**Date:** — the block is appended"

  # The shipped SPEC template's header style; a SPEC's block is Realized-by:.
  cat > docs/specs/SPEC-API-001-x.md <<'EOF'
# SPEC-API-001: X

**Status**: Draft
**Category**: API
**Created**: 2026-05-16
**Author**: me

## Summary
EOF
  rc=0
  "$DOC_TOOLS" set-implementation docs/specs/SPEC-API-001-x.md --ref 'PR: #7' --status not-started >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "**Created**: (the SPEC template): exits 0"
  assert_eq "$(printf '%s\n' '# SPEC-API-001: X' '' '**Status**: Draft' '**Category**: API' '**Created**: 2026-05-16' \
    '**Author**: me' '' 'Realized-by:' '  - PR: #7 — not-started' '' '## Summary')" \
    "$(cat docs/specs/SPEC-API-001-x.md)" "**Created**: — a Realized-by: block after the header paragraph"
  _i10_readers_agree docs/specs/SPEC-API-001-x.md "PR: #7 — not-started" "created Realized-by:"

  # Two date lines: one block.
  printf '%s\n' '**Date:** 2026-01-01' '' 'text' '' '**Date:** 2026-02-02' > docs/adr/ADR-004.md
  "$DOC_TOOLS" set-implementation docs/adr/ADR-004.md --ref 'PR: #8' --status complete >/dev/null 2>&1 || true
  assert_eq "1" "$(grep -c '^Implementation:' docs/adr/ADR-004.md || true)" "two **Date:** lines: exactly one block is created"

  # No anchor (and one that exists only inside a code fence): refused, unchanged.
  printf '%s\n' '# Note' '' 'Date: 2026-05-16' '' '```md' '**Date**: 2026-05-16' '```' > docs/adr/ADR-005.md
  cp docs/adr/ADR-005.md "$TEST_DIR/before.md"
  rc=0
  out=$("$DOC_TOOLS" set-implementation docs/adr/ADR-005.md --ref 'PR: #9' --status complete 2>&1) || rc=$?
  assert_eq "1" "$rc" "no anchor outside a fence: exits 1"
  assert_contains "$out" "**Date**:" "…naming the anchors it looks for"
  assert_true "…and the doc is byte-identical" cmp -s "$TEST_DIR/before.md" docs/adr/ADR-005.md
  teardown
}

test_i10_set_implementation_replaces_the_doc_atomically() {
  echo "test: set-implementation replaces the doc through a tmp beside it: mode kept, nothing left, a symlink refused"
  setup
  mkdir -p docs/adr
  printf '%s\n' '# ADR' '' 'Implementation:' '  - PR: #1 — partial' > docs/adr/h.md
  chmod 664 docs/adr/h.md
  local rc out
  rc=0
  "$DOC_TOOLS" set-implementation docs/adr/h.md --ref 'PR: #1' --status complete >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "exits 0"
  assert_eq "664" "$(_file_mode_of docs/adr/h.md)" "the doc keeps its mode (mktemp alone would make it 0600)"
  assert_eq "" "$(ls -A docs/adr | grep -v '^h\.md$' || true)" "no temp file is left beside it"
  # Nothing to change: nothing is written (the mtime-free check: same inode).
  local ino_before ino_after
  ino_before=$(ls -i docs/adr/h.md | awk '{print $1}')
  "$DOC_TOOLS" set-implementation docs/adr/h.md --ref 'PR: #1' --status complete >/dev/null 2>&1 || true
  ino_after=$(ls -i docs/adr/h.md | awk '{print $1}')
  assert_eq "$ino_before" "$ino_after" "an unchanged result leaves the doc in place"
  # A symlinked doc: refused, the link and its target untouched.
  cp docs/adr/h.md "$TEST_DIR/target-before.md"
  ln -s h.md docs/adr/link.md
  rc=0
  out=$("$DOC_TOOLS" set-implementation docs/adr/link.md --ref 'PR: #2' --status complete 2>&1) || rc=$?
  assert_eq "1" "$rc" "a symlinked doc is refused (exit 1)"
  assert_contains "$out" "symbolic link" "…saying why"
  assert_true "…the link is still a link" test -L docs/adr/link.md
  assert_true "…and its target is byte-identical" cmp -s "$TEST_DIR/target-before.md" docs/adr/h.md
  teardown
}

test_i10_one_block_grammar_in_all_three_verbs() {
  echo "test: Realized-by:, Implementation: [], fences, 4-space bullets and wrapped entries: one grammar in all three verbs"
  setup
  mkdir -p docs/adr
  local d

  # (a) A SPEC's Realized-by: block is read by both readers and written in place.
  d=docs/adr/a.md
  printf '%s\n' '# SPEC' '' '**Created**: 2026-05-16' '' 'Realized-by:' '  - PR: #1 — complete' '  - PR: #2 — partial' '' '## Body' > "$d"
  _i10_readers_agree "$d" "$(printf '%s\n' 'PR: #1 — complete' 'PR: #2 — partial')" "(a) Realized-by:"
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #3' --status blocked >/dev/null 2>&1 || true
  assert_eq "0" "$(grep -c '^Implementation:' "$d" || true)" "(a) the append goes into Realized-by:, no second block"
  _i10_readers_agree "$d" "$(printf '%s\n' 'PR: #1 — complete' 'PR: #2 — partial' 'PR: #3 — blocked')" "(a) after append"

  # (b) Implementation: [] is explicitly empty; the first entry replaces the [].
  d=docs/adr/b.md
  printf '%s\n' '# ADR' '' '**Date**: 2026-05-16' '' 'Implementation: []' '' '## Body' > "$d"
  assert_contains "$("$DOC_TOOLS" implementation-status "$d")" "Implementation: [] (intentionally empty)" "(b) [] is reported as intentionally empty"
  _i10_readers_agree "$d" "" "(b) Implementation: []"
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #4' --status complete >/dev/null 2>&1 || true
  assert_eq "0" "$(grep -cF 'Implementation: []' "$d" || true)" "(b) the [] marker is replaced"
  _i10_readers_agree "$d" "PR: #4 — complete" "(b) after the first entry"

  # (c) Fenced examples are not blocks: not before the real one, not after it.
  d=docs/adr/c.md
  cat > "$d" <<'EOF'
# ADR

**Date**: 2026-05-16

Example:

```yaml
Implementation:
  - PR: #90 — complete
```

Implementation:
  - PR: #1 — complete

~~~~md
Implementation:
  - PR: #91 — complete
~~~~
EOF
  _i10_readers_agree "$d" "PR: #1 — complete" "(c) fenced examples"
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #90' --status reverted >/dev/null 2>&1 || true
  _i10_readers_agree "$d" "$(printf '%s\n' 'PR: #1 — complete' 'PR: #90 — reverted')" "(c) after appending a ref the fence also names"
  assert_eq "1" "$(grep -cxF '  - PR: #90 — complete' "$d" || true)" "(c) the fenced example is untouched"
  assert_eq "  - PR: #90 — reverted" "$(sed -n '/^  - PR: #1 — complete$/{n;p;}' "$d")" "(c) the entry is appended to the real block"
  # Only a fenced example and a date: the block is created, not appended in the fence.
  d=docs/adr/c2.md
  printf '%s\n' '# ADR' '' '**Date**: 2026-05-16' '' '```yaml' 'Implementation:' '  - PR: #90 — complete' '```' > "$d"
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #2' --status complete >/dev/null 2>&1 || true
  _i10_readers_agree "$d" "PR: #2 — complete" "(c2) only a fenced example: a real block is created"
  assert_eq "$(printf '%s\n' '```yaml' 'Implementation:' '  - PR: #90 — complete' '```')" "$(tail -n 4 "$d")" "(c2) the fence is untouched"

  # (d) 4-space bullets: replaced in place, appended at the same indent.
  d=docs/adr/d.md
  printf '%s\n' '# ADR' '' 'Implementation:' '    - PR: #1 — in-progress' '    - PR: #2 — complete' '' '## Body' > "$d"
  _i10_readers_agree "$d" "$(printf '%s\n' 'PR: #1 — in-progress' 'PR: #2 — complete')" "(d) 4-space bullets"
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #1' --status complete >/dev/null 2>&1 || true
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #3' --status partial >/dev/null 2>&1 || true
  assert_eq "$(printf '%s\n' '# ADR' '' 'Implementation:' '    - PR: #1 — complete' '    - PR: #2 — complete' '    - PR: #3 — partial' '' '## Body')" \
    "$(cat "$d")" "(d) replaced in place, no duplicate, appended at the block's indent"

  # (e) A wrapped entry is one entry; replacing it replaces all of its lines.
  d=docs/adr/e.md
  printf '%s\n' '---' 'Implementation:' '  - PR: #1 — partial — phase 1 landed;' '    phase 2 pending' '  - PR: #2 — complete' '---' '# ADR' > "$d"
  _i10_readers_agree "$d" "$(printf '%s\n' 'PR: #1 — partial — phase 1 landed; phase 2 pending' 'PR: #2 — complete')" "(e) a wrapped entry in front matter"
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #1' --status complete >/dev/null 2>&1 || true
  assert_eq "$(printf '%s\n' '---' 'Implementation:' '  - PR: #1 — complete' '  - PR: #2 — complete' '---' '# ADR')" \
    "$(cat "$d")" "(e) the wrapped entry's continuation line goes with it"

  # (f) The first block counts; a later one is prose to every verb.
  d=docs/adr/f.md
  printf '%s\n' 'Implementation:' '  - PR: #1 — complete' '' 'Implementation:' '  - PR: #2 — complete' > "$d"
  _i10_readers_agree "$d" "PR: #1 — complete" "(f) the first block wins"
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #2' --status reverted >/dev/null 2>&1 || true
  assert_eq "  - PR: #2 — complete" "$(tail -n 1 "$d")" "(f) the second block is not written"

  # No block at all.
  d=docs/adr/g.md
  printf '%s\n' '# ADR' '' '## Body' > "$d"
  assert_contains "$("$DOC_TOOLS" implementation-status "$d")" "no Implementation field" "(g) no block is reported as such"
  _i10_readers_agree "$d" "" "(g) no block"

  # (h) "[ ]" — whitespace inside the brackets — is the same explicitly empty
  # block as "[]": reported as such, and the first entry replaces it (never a
  # second block).
  d=docs/adr/h.md
  printf '%s\n' '# ADR' '' '**Date**: 2026-05-16' '' 'Implementation: [ ]' '' '## Body' > "$d"
  assert_contains "$("$DOC_TOOLS" implementation-status "$d")" "Implementation: [] (intentionally empty)" "(h) '[ ]' is reported as intentionally empty"
  _i10_readers_agree "$d" "" "(h) Implementation: [ ]"
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #4' --status complete >/dev/null 2>&1 || true
  assert_eq "$(printf '%s\n' '# ADR' '' '**Date**: 2026-05-16' '' 'Implementation:' '  - PR: #4 — complete' '' '## Body')" \
    "$(cat "$d")" "(h) the '[ ]' marker is replaced by the first entry, no second block"
  d=docs/adr/h2.md
  printf '%s\n' '# SPEC' '' '**Created**: 2026-05-16' '' "Realized-by:  [ $(printf '\t') ]  " > "$d"
  assert_contains "$("$DOC_TOOLS" implementation-status "$d")" "Realized-by: [] (intentionally empty)" "(h2) '[ <tab> ]' with trailing blanks is intentionally empty"
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #5' --status partial >/dev/null 2>&1 || true
  assert_eq "$(printf '%s\n' '# SPEC' '' '**Created**: 2026-05-16' '' 'Realized-by:' '  - PR: #5 — partial')" \
    "$(cat "$d")" "(h2) replaced by the first entry, no second block"

  # (i) The documented end rule: a column-0 "- " bullet is an entry; the
  # first unindented line that is not one ends the block.
  d=docs/adr/i.md
  printf '%s\n' 'Implementation:' '- PR: #1 — complete' '- PR: #2 — partial' 'Prose right after.' '- PR: #3 — complete' > "$d"
  _i10_readers_agree "$d" "$(printf '%s\n' 'PR: #1 — complete' 'PR: #2 — partial')" "(i) column-0 bullets, ended by an unindented line"
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #4' --status blocked >/dev/null 2>&1 || true
  assert_eq "$(printf '%s\n' 'Implementation:' '- PR: #1 — complete' '- PR: #2 — partial' '- PR: #4 — blocked' 'Prose right after.' '- PR: #3 — complete')" \
    "$(cat "$d")" "(i) appended at column 0, before the line that ended the block"
  teardown
}

test_i10_set_implementation_replaces_one_entry_per_ref() {
  echo "test: set-implementation leaves one entry per ref (duplicates dropped) and matches a ref exactly, never as a prefix"
  setup
  mkdir -p docs/adr
  local d=docs/adr/dup.md
  # PR: #1 twice (the second one wrapped); PR: #10 first, so a prefix match
  # of "PR: #1" would hit it before the real entry.
  printf '%s\n' '# ADR' '' 'Implementation:' '  - PR: #10 — partial' '  - PR: #1 — partial' '  - PR: #2 — complete' \
    '  - PR: #1 — in-progress — a second copy,' '    wrapped' '' '## Body' > "$d"
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #1' --status complete >/dev/null 2>&1 || true
  assert_eq "$(printf '%s\n' '# ADR' '' 'Implementation:' '  - PR: #10 — partial' '  - PR: #1 — complete' '  - PR: #2 — complete' '' '## Body')" \
    "$(cat "$d")" "the first PR: #1 entry is replaced in place, the later copy (and its wrapped line) dropped; PR: #10 untouched"
  _i10_readers_agree "$d" "$(printf '%s\n' 'PR: #10 — partial' 'PR: #1 — complete' 'PR: #2 — complete')" "after the replace"
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #10' --status reverted >/dev/null 2>&1 || true
  _i10_readers_agree "$d" "$(printf '%s\n' 'PR: #10 — reverted' 'PR: #1 — complete' 'PR: #2 — complete')" \
    "PR: #10 replaces only PR: #10 (PR: #1 is not a prefix match of it either)"
  # A bare ref (no " — status") is the ref's entry too.
  printf '%s\n' 'Implementation:' '  - PR: #3' '  - PR: #3' > "$d"
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #3' --status blocked >/dev/null 2>&1 || true
  assert_eq "$(printf '%s\n' 'Implementation:' '  - PR: #3 — blocked')" "$(cat "$d")" "two bare 'PR: #3' entries become one"
  teardown
}

# The awk forms that read differently across awks were rewritten (fix round 1):
# the fence indent ("sub(/^ ? ? ?/)" → a 3-step loop), the fence-like test (a
# regex → substr), the create path's ATX heading ("([[:space:]]|$)" → two
# regexes) and "[]" (a bracket expression → a whitespace-free compare, tested
# by (h) above). These pin what the rewritten forms must mean.
test_i10_fence_indent_and_paragraph_end() {
  echo "test: fences indented up to 3 spaces hide a block (4 do not); an indented fence line ends a block; the create path's paragraph end"
  setup
  mkdir -p docs/adr
  local d

  # (j) A fence indented 1-3 spaces is a fence: its example is not the block.
  d=docs/adr/j.md
  printf '%s\n' '# ADR' '' '   ```yaml' 'Implementation:' '  - PR: #90 — complete' '   ```' '' \
    ' ~~~' 'Implementation:' '  - PR: #91 — complete' ' ~~~' '' 'Implementation:' '  - PR: #1 — complete' > "$d"
  _i10_readers_agree "$d" "PR: #1 — complete" "(j) fences indented 3 and 1 spaces"
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #90' --status reverted >/dev/null 2>&1 || true
  assert_eq "$(printf '%s\n' 'Implementation:' '  - PR: #1 — complete' '  - PR: #90 — reverted')" "$(tail -n 3 "$d")" \
    "(j) the write goes to the real block"
  assert_eq "1" "$(grep -cxF '  - PR: #90 — complete' "$d" || true)" "(j) the indented fenced example is untouched"

  # (k) Four spaces of indent is not a fence (CommonMark: indented code), so
  # it hides nothing.
  d=docs/adr/k.md
  printf '%s\n' 'Notes:' '' '    ```' 'Implementation:' '  - PR: #1 — complete' > "$d"
  _i10_readers_agree "$d" "PR: #1 — complete" "(k) a 4-space '\`\`\`' is not a fence"

  # (l) An indented fence line right after an entry ends the block: it is not
  # a wrapped line of that entry, and an append goes before it.
  d=docs/adr/l.md
  printf '%s\n' 'Implementation:' '  - PR: #1 — complete' '  ```text' '  - PR: #2 — complete' '  ```' > "$d"
  _i10_readers_agree "$d" "PR: #1 — complete" "(l) an indented fence line ends the block"
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #3' --status partial >/dev/null 2>&1 || true
  assert_eq "$(printf '%s\n' 'Implementation:' '  - PR: #1 — complete' '  - PR: #3 — partial' '  ```text' '  - PR: #2 — complete' '  ```')" \
    "$(cat "$d")" "(l) appended before the fence line, the fenced bullet untouched"

  # (m) Creating a block: the anchor's paragraph ends at an ATX heading ("#"
  # alone or "#" + blank), never at "#tag", and at an indented fence line.
  d=docs/adr/m1.md
  printf '%s\n' '# ADR' '' '**Date**: 2026-05-16' '## Context' > "$d"
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #1' --status complete >/dev/null 2>&1 || true
  assert_eq "$(printf '%s\n' '# ADR' '' '**Date**: 2026-05-16' '' 'Implementation:' '  - PR: #1 — complete' '' '## Context')" \
    "$(cat "$d")" "(m) a '## ' heading right after the anchor ends its paragraph"
  d=docs/adr/m2.md
  printf '%s\n' '**Date**: 2026-05-16' '#tag is prose' '#' 'x' > "$d"
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #2' --status complete >/dev/null 2>&1 || true
  assert_eq "$(printf '%s\n' '**Date**: 2026-05-16' '#tag is prose' '' 'Implementation:' '  - PR: #2 — complete' '' '#' 'x')" \
    "$(cat "$d")" "(m) '#tag' continues the paragraph; a bare '#' heading ends it"
  d=docs/adr/m3.md
  printf '%s\n' '**Date**: 2026-05-16' '  ~~~' 'x' '  ~~~' > "$d"
  "$DOC_TOOLS" set-implementation "$d" --ref 'PR: #3' --status complete >/dev/null 2>&1 || true
  assert_eq "$(printf '%s\n' '**Date**: 2026-05-16' '' 'Implementation:' '  - PR: #3 — complete' '' '  ~~~' 'x' '  ~~~')" \
    "$(cat "$d")" "(m) an indented fence line ends the anchor's paragraph"

  # (n) The version parser shares the fence rule: a heading in an indented
  # fence is an example, not the release.
  setup_version_files
  printf '%s\n' '# Release Notes' '' '  ```md' '## v9.9.9 (example)' '  ```' '' '## v1.0.0 (2026-01-01)' > RELEASE-NOTES.md
  assert_contains "$("$DOC_TOOLS" check-version 2>&1)" "Canonical version (RELEASE-NOTES.md): v1.0.0" \
    "(n) check-version skips a heading inside an indented fence"
  teardown
}

test_i10_implementation_status_filter_is_gone() {
  echo "test: implementation-status --filter (broken, ripgrep-dependent, no callers) is removed: an unknown option"
  setup
  printf '%s\n' 'Implementation:' '  - PR: #1 — complete' > adr.md
  local rc=0 out
  out=$("$DOC_TOOLS" implementation-status --filter complete adr.md 2>&1) || rc=$?
  assert_eq "2" "$rc" "--filter is an unknown option (exit 2)"
  assert_contains "$out" "Unknown option '--filter'" "…named as such"
  assert_not_contains "$("$DOC_TOOLS" implementation-status --help 2>&1)" "--filter" "--help no longer offers it"
  teardown
}

test_i10_check_version_reads_the_first_release_heading() {
  echo "test: check-version reads the first line-anchored '## vX.Y.Z' heading outside code fences; a pre-release is refused"
  setup
  setup_version_files
  local rc out
  printf '%s\n' '# Release Notes' '' 'Upgrade note: see ## v8.8.8 below.' '' '```md' '## v9.9.9 (example)' '```' '' \
    '## v1.0.0 (2026-01-01)' '' '## v0.9.0 (2025-01-01)' > RELEASE-NOTES.md
  rc=0
  out=$("$DOC_TOOLS" check-version 2>&1) || rc=$?
  assert_eq "0" "$rc" "the first heading outside a fence and at a line start is v1.0.0: PASS"
  assert_contains "$out" "Canonical version (RELEASE-NOTES.md): v1.0.0" "…and it is the one reported"

  printf '%s\n' '# Release Notes' '' '## v1.1.0-rc.1 (2026-02-01)' '' '## v1.0.0 (2026-01-01)' > RELEASE-NOTES.md
  rc=0
  out=$("$DOC_TOOLS" check-version 2>&1) || rc=$?
  assert_eq "1" "$rc" "a pre-release first heading is refused (not skipped)"
  assert_contains "$out" "## v1.1.0-rc.1" "…naming the heading"

  rm RELEASE-NOTES.md
  rc=0
  out=$("$DOC_TOOLS" check-version 2>&1) || rc=$?
  assert_eq "1" "$rc" "no RELEASE-NOTES.md: exit 1"
  assert_contains "$out" "RELEASE-NOTES.md" "…with a message, never a silent abort"

  printf '%s\n' '# Release Notes' '' 'Nothing yet.' > RELEASE-NOTES.md
  rc=0
  out=$("$DOC_TOOLS" check-version 2>&1) || rc=$?
  assert_eq "1" "$rc" "no release heading: exit 1"
  assert_contains "$out" "release heading" "…with a message"
  teardown
}

# check-version --tag (#28): the version RELEASE-NOTES.md names must have its
# v<version> tag on the remote — the v3 AI workflow templates clone that tag
# (prepare-agent.sh), so a release whose tag never reached origin breaks every
# consumer's AI workflows. A local bare repository stands in for origin.
test_check_version_tag_on_origin() {
  echo "test: check-version --tag fails when v<version> is not a tag on origin (--warn: a warning; --remote names another remote)"
  setup
  setup_version_files
  local origin rc out
  origin=$(harness_mktemp_d origin)
  git init -q --bare "$origin"
  git remote add origin "$origin"
  git add -A && git commit -qm "release: v1.0.0"
  git push -q origin main 2>/dev/null

  rc=0
  out=$("$DOC_TOOLS" check-version 2>&1) || rc=$?
  assert_eq "0" "$rc" "without --tag: the manifests alone (no remote is read)"
  assert_not_contains "$out" "tag" "…and nothing is said about tags"

  rc=0
  out=$("$DOC_TOOLS" check-version --tag 2>&1) || rc=$?
  assert_eq "1" "$rc" "--tag, no tag on origin: exit 1"
  assert_contains "$out" "v1.0.0 is not a tag on origin" "…naming the tag and the remote"
  assert_contains "$out" "git push origin v1.0.0" "…and how to push it"

  rc=0
  out=$("$DOC_TOOLS" check-version --tag --warn 2>&1) || rc=$?
  assert_eq "0" "$rc" "--tag --warn: a missing tag does not fail"
  assert_contains "$out" "WARN" "…but is reported as a warning"
  assert_contains "$out" "v1.0.0 is not a tag on origin" "…naming the tag"

  git tag v1.0.0
  rc=0
  out=$("$DOC_TOOLS" check-version --tag 2>&1) || rc=$?
  assert_eq "1" "$rc" "a local tag only: still exit 1 (origin is what consumers clone)"

  git push -q origin v1.0.0 2>/dev/null
  rc=0
  out=$("$DOC_TOOLS" check-version --tag 2>&1) || rc=$?
  assert_eq "0" "$rc" "the tag pushed: exit 0"
  assert_contains "$out" "tag v1.0.0 on origin" "…reported as ok"

  # An annotated tag counts; a tag that only starts with the name does not.
  "$DOC_TOOLS" bump-version 1.1.0 >/dev/null 2>&1
  printf '%s\n' '# Release Notes' '' '## v1.1.0 (2026-02-01)' '' '## v1.0.0 (2026-01-01)' > RELEASE-NOTES.md
  git add -A && git commit -qm "release: v1.1.0"
  git tag v1.1.0-rc.1 && git push -q origin v1.1.0-rc.1 2>/dev/null
  rc=0
  out=$("$DOC_TOOLS" check-version --tag 2>&1) || rc=$?
  assert_eq "1" "$rc" "only v1.1.0-rc.1 on origin: v1.1.0 is missing (exact name)"
  git tag -a v1.1.0 -m "v1.1.0" && git push -q origin v1.1.0 2>/dev/null
  rc=0
  out=$("$DOC_TOOLS" check-version --tag 2>&1) || rc=$?
  assert_eq "0" "$rc" "an annotated v1.1.0 on origin: exit 0"

  # A manifest mismatch still fails with the tag present.
  echo '{"name":"test","version":"1.0.9"}' > gemini-extension.json
  rc=0
  out=$("$DOC_TOOLS" check-version --tag 2>&1) || rc=$?
  assert_eq "1" "$rc" "a manifest mismatch fails even with the tag on origin"
  assert_contains "$out" "MISMATCH" "…naming the mismatch"
  "$DOC_TOOLS" bump-version 1.1.0 >/dev/null 2>&1

  # --remote: another remote; one that cannot be read fails (--warn: warns).
  git remote add upstream "$SUITE_TMP/no-such-remote.git"
  rc=0
  out=$("$DOC_TOOLS" check-version --tag --remote upstream 2>&1) || rc=$?
  assert_eq "1" "$rc" "an unreadable remote: exit 1, never a vacuous pass"
  assert_contains "$out" "cannot read the tags of upstream" "…saying so"
  rc=0
  out=$("$DOC_TOOLS" check-version --tag --warn --remote upstream 2>&1) || rc=$?
  assert_eq "0" "$rc" "an unreadable remote with --warn: exit 0"
  assert_contains "$out" "WARN" "…as a warning"

  # --warn and --remote only qualify --tag.
  assert_exit_code "2" "--warn without --tag: a usage error" "$DOC_TOOLS" check-version --warn
  assert_exit_code "2" "--remote without --tag: a usage error" "$DOC_TOOLS" check-version --remote origin
  teardown
}

# check-version --tag (#28): the tag must also point at a commit whose
# RELEASE-NOTES.md names that version first — a tag placed on the pre-bump
# commit is a release consumers clone with the old version's files.
test_check_version_tag_points_at_release() {
  echo "test: check-version --tag fails when the tag points at a commit whose RELEASE-NOTES.md first release heading is another version (a commit missing locally: a warning)"
  setup
  setup_version_files
  local origin rc out pre
  origin=$(harness_mktemp_d origin-placed)
  git init -q --bare "$origin"
  git remote add origin "$origin"
  git add -A && git commit -qm "release: v1.0.0"
  pre=$(git rev-parse HEAD)
  "$DOC_TOOLS" bump-version 1.1.0 >/dev/null 2>&1
  printf '%s\n' '# Release Notes' '' '## v1.1.0 (2026-02-01)' '' '## v1.0.0 (2026-01-01)' > RELEASE-NOTES.md
  git add -A && git commit -qm "release: v1.1.0"
  git push -q origin main 2>/dev/null

  # Misplaced: v1.1.0 on the pre-bump commit (lightweight, then annotated).
  git tag v1.1.0 "$pre" && git push -q origin v1.1.0 2>/dev/null
  rc=0
  out=$("$DOC_TOOLS" check-version --tag 2>&1) || rc=$?
  assert_eq "1" "$rc" "a tag on the pre-bump commit: exit 1"
  assert_contains "$out" "MISPLACED" "…reported as misplaced"
  assert_contains "$out" "v1.0.0" "…naming the version that commit's RELEASE-NOTES.md carries"
  assert_contains "$out" "${pre:0:12}" "…and the commit"
  rc=0
  out=$("$DOC_TOOLS" check-version --tag --warn 2>&1) || rc=$?
  assert_eq "0" "$rc" "misplaced with --warn: exit 0"
  assert_contains "$out" "WARN" "…as a warning"
  git push -q --delete origin v1.1.0 2>/dev/null && git tag -d v1.1.0 >/dev/null
  git tag -a v1.1.0 -m "v1.1.0" "$pre" && git push -q origin v1.1.0 2>/dev/null
  rc=0
  out=$("$DOC_TOOLS" check-version --tag 2>&1) || rc=$?
  assert_eq "1" "$rc" "an annotated tag on the pre-bump commit: exit 1 (the tag object is peeled to its commit)"
  assert_contains "$out" "MISPLACED" "…misplaced"

  # Placed on the release commit: ok.
  git push -q --delete origin v1.1.0 2>/dev/null && git tag -d v1.1.0 >/dev/null
  git tag -a v1.1.0 -m "v1.1.0" && git push -q origin v1.1.0 2>/dev/null
  rc=0
  out=$("$DOC_TOOLS" check-version --tag 2>&1) || rc=$?
  assert_eq "0" "$rc" "the tag on the release commit: exit 0"
  assert_not_contains "$out" "MISPLACED" "…not misplaced"

  # The tag's commit is not in this clone: a warning, never a failure.
  local other
  other=$(harness_mktemp_d other-clone)
  git clone -q "$origin" "$other/w" 2>/dev/null
  (
    cd "$other/w"
    git -c user.name=t -c user.email=t@t commit -q --allow-empty -m "elsewhere"
    git push -q --delete origin v1.1.0 2>/dev/null && git tag -d v1.1.0 >/dev/null
    git -c user.name=t -c user.email=t@t tag -a v1.1.0 -m "v1.1.0 elsewhere"
    git push -q origin v1.1.0 2>/dev/null
  )
  rc=0
  out=$("$DOC_TOOLS" check-version --tag 2>&1) || rc=$?
  assert_eq "0" "$rc" "the tag's commit not in this clone: exit 0"
  assert_contains "$out" "WARN" "…a warning"
  assert_contains "$out" "not in this clone" "…saying the commit is unavailable here"
  assert_contains "$out" "git fetch origin tag v1.1.0" "…and how to fetch it"
  teardown
}

test_i10_version_verbs_need_a_manifest() {
  echo "test: bump-version / check-version fail when no manifest is found (run outside the repo root)"
  setup
  printf '%s\n' '# Release Notes' '' '## v1.0.0 (2026-01-01)' > RELEASE-NOTES.md
  local rc out
  rc=0
  out=$("$DOC_TOOLS" bump-version 1.2.3 2>&1) || rc=$?
  assert_eq "1" "$rc" "bump-version with 0 manifests: exit 1"
  assert_contains "$out" "no manifest" "…saying so"
  rc=0
  out=$("$DOC_TOOLS" check-version 2>&1) || rc=$?
  assert_eq "1" "$rc" "check-version with 0 manifests: exit 1 (never a vacuous PASS)"
  assert_contains "$out" "no manifest" "…saying so"
  assert_not_contains "$out" "PASS" "…and no PASS line"
  teardown
}

test_i10_bump_version_is_all_or_nothing_and_keeps_modes() {
  echo "test: bump-version validates every manifest before writing any, and keeps file modes"
  setup
  setup_version_files
  chmod 644 package.json
  chmod 664 .cursor-plugin/plugin.json
  chmod 600 .claude-plugin/plugin.json
  chmod 755 gemini-extension.json
  local rc out
  rc=0
  out=$("$DOC_TOOLS" bump-version 2.0.0 2>&1) || rc=$?
  assert_eq "0" "$rc" "bump exits 0"
  assert_eq "644" "$(_file_mode_of package.json)" "package.json keeps 644"
  assert_eq "664" "$(_file_mode_of .cursor-plugin/plugin.json)" "cursor plugin.json keeps 664"
  assert_eq "600" "$(_file_mode_of .claude-plugin/plugin.json)" "plugin.json keeps 600"
  assert_eq "755" "$(_file_mode_of gemini-extension.json)" "gemini-extension.json keeps 755"
  assert_eq "" "$(find . -name '*.XXXXXX' -o -name '.*.json.*' 2>/dev/null)" "no temp file is left behind"

  # One malformed manifest (sorted last): nothing is written, and it is named.
  echo '{"name":"test","version":' > gemini-extension.json
  local before
  before=$(cat package.json .claude-plugin/plugin.json .claude-plugin/marketplace.json .cursor-plugin/plugin.json | hash_stdin)
  rc=0
  out=$("$DOC_TOOLS" bump-version 3.0.0 2>&1) || rc=$?
  assert_eq "1" "$rc" "a malformed manifest: exit 1"
  assert_contains "$out" "gemini-extension.json" "…naming it"
  assert_contains "$out" "nothing was written" "…and saying nothing was written"
  assert_eq "" "$(find . -name '*.XXXXXX' -o -name '.*.json.*' 2>/dev/null)" \
    "…and no temp file is left behind on the failure path (every rendered manifest is removed)"
  assert_eq "$before" "$(cat package.json .claude-plugin/plugin.json .claude-plugin/marketplace.json .cursor-plugin/plugin.json | hash_stdin)" \
    "…and every valid manifest is untouched (no partial bump)"
  rc=0
  out=$("$DOC_TOOLS" check-version 2>&1) || rc=$?
  assert_eq "1" "$rc" "check-version on a malformed manifest: exit 1"
  assert_contains "$out" "gemini-extension.json" "…naming it, never a silent abort"
  teardown
}

# I-12: claude-code.json is not a manifest. No client reads it (Claude Code
# reads .claude-plugin/plugin.json), so bump-version must not write it and
# check-version must not judge it — a project that keeps one bumps it itself.
test_i12_claude_code_json_is_not_a_version_file() {
  echo "test: I-12: bump-version / check-version leave claude-code.json alone"
  setup
  setup_version_files
  echo '{"name":"test","version":"1.0.0"}' > claude-code.json
  local rc out
  rc=0
  out=$("$DOC_TOOLS" bump-version 2.0.0 2>&1) || rc=$?
  assert_eq "0" "$rc" "bump exits 0"
  assert_contains "$out" "Updated 5 file(s)" "…writing the five manifests"
  assert_eq "1.0.0" "$(jq -r .version claude-code.json)" "…and not claude-code.json"
  printf '%s\n' '# Release Notes' '' '## v2.0.0 (2026-01-01)' > RELEASE-NOTES.md
  echo '{"name":"test","version":"9.9.9"}' > claude-code.json
  rc=0
  out=$("$DOC_TOOLS" check-version 2>&1) || rc=$?
  assert_eq "0" "$rc" "check-version passes although claude-code.json names another version"
  assert_not_contains "$out" "claude-code.json" "…and does not mention it"
  teardown
}

# The doc-release commit step may commit exactly the files bump-version
# writes: its --allow list duplicates VERSION_FILES and the stamp files
# (*_STAMP_FILE, written in the doc-superpowers tree), so pin them in lockstep.
test_i12_doc_release_allows_exactly_the_version_files() {
  echo "test: I-12: doc-release's commit step allows exactly VERSION_FILES and the stamp files (+ the release files)"
  local yml="$SCRIPT_DIR/hooks/ci/doc-release.yml" want got
  want=$({
    sed -n '/^VERSION_FILES=(/,/^)/p' "$SCRIPT_DIR/doc-tools.sh" | sed -n 's/^ *"\([^:]*\):.*/\1/p'
    grep -E '^[A-Z_]+_STAMP_FILE="' "$SCRIPT_DIR/doc-tools.sh" | sed 's/^[^"]*"\([^"]*\)".*/\1/'
  } | sort)
  assert_contains "$want" "scripts/search/launch.sh" "the stamp files are read (the launcher's)"
  got=$(grep -F 'commit-changes.sh' "$yml" | grep -oE -- '--allow [^ ]+' | sed 's/^--allow //' |
    grep -vxE 'RELEASE-NOTES\.md|RELEASE-NOTES\.next/|CLAUDE\.md|README\.md' | sort) || true
  assert_true "VERSION_FILES is not empty" test -n "$want"
  assert_eq "$want" "$got" "doc-release --allow manifests and stamps == VERSION_FILES + the stamp files"
}

# Octal permission bits of a file (GNU or BSD stat).
_file_mode_of() {
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"
}

hash_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  else
    shasum -a 256 | awk '{print $1}'
  fi
}

test_i10_tools_with_helpers_ships_every_helper_the_templates_run() {
  echo "test: tools install --with-helpers ships every .github/scripts helper the CI templates run"
  setup
  local rc=0 out ref missing=""
  out=$("$DOC_TOOLS" tools install --with-helpers 2>&1) || rc=$?
  assert_eq "0" "$rc" "exits 0"
  for ref in $(grep -ho '\.github/scripts/[A-Za-z0-9_./-]*\.sh' "$SCRIPT_DIR"/hooks/ci/*.yml | sort -u); do
    [ -x "$ref" ] || missing="$missing $ref"
  done
  assert_eq "" "$missing" "every helper a template runs is vendored and executable"
  assert_true "the step scripts reach extract-context.sh the way write-context.sh calls it" \
    test -x ".github/scripts/doc-superpowers-steps/../doc-pr-release/extract-context.sh"
  assert_contains "$out" "doc-superpowers-steps" "…and the report names the step scripts"
  teardown
}

test_i10_tools_uninstall_keeps_what_it_did_not_install() {
  echo "test: tools uninstall removes only unmodified plugin files; user-edited and user-added files stay"
  setup
  "$DOC_TOOLS" tools install --with-helpers >/dev/null 2>&1
  echo "# local fix" >> .github/scripts/doc-tools.sh
  # (guarded: a tools install that ships no step scripts must fail the
  # assertions below, not abort the suite here)
  { echo "# local fix" >> .github/scripts/doc-superpowers-steps/precheck.sh; } 2>/dev/null || true
  echo "notes" > .github/scripts/doc-pr-release/NOTES.txt
  printf '#!/bin/sh\n' > .github/scripts/doc-pr-release/my-helper.sh
  local rc=0 out
  out=$("$DOC_TOOLS" tools uninstall 2>&1) || rc=$?
  assert_eq "0" "$rc" "exits 0"
  assert_file_exists ".github/scripts/doc-tools.sh" "a drifted vendored doc-tools.sh is kept"
  assert_file_exists ".github/scripts/doc-superpowers-steps/precheck.sh" "an edited step script is kept"
  assert_file_exists ".github/scripts/doc-pr-release/NOTES.txt" "a user-added non-.sh file is kept"
  assert_file_exists ".github/scripts/doc-pr-release/my-helper.sh" "a user-added .sh file is kept"
  assert_file_not_exists ".github/scripts/doc-pr-release/extract-context.sh" "an unmodified helper is removed"
  assert_file_not_exists ".github/scripts/doc-superpowers-steps/resolve-auth.sh" "an unmodified step script is removed"
  assert_contains "$out" "Kept .github/scripts/doc-tools.sh" "the kept doc-tools.sh is reported"
  assert_contains "$out" "Kept .github/scripts/doc-pr-release/" "the kept helper dir is reported"
  # Nothing modified: everything goes, directories included.
  rm -rf .github
  "$DOC_TOOLS" tools install --with-helpers >/dev/null 2>&1
  rc=0
  "$DOC_TOOLS" tools uninstall >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "an unmodified install uninstalls cleanly"
  assert_true "…leaving no .github/scripts" test ! -e .github/scripts
  assert_true "…and the unmodified RELEASE-NOTES.next/README.md, alone there, goes too (no residue)" test ! -e RELEASE-NOTES.next
  teardown
}

test_i10_tools_reinstall_restores_the_exec_bit() {
  echo "test: tools install leaves every vendored script executable, whatever mode it had (the CI templates run them directly)"
  setup
  "$DOC_TOOLS" tools install --with-helpers >/dev/null 2>&1
  chmod 644 .github/scripts/doc-tools.sh .github/scripts/doc-pr-release/extract-context.sh
  { chmod 664 .github/scripts/doc-superpowers-steps/resolve-auth.sh; } 2>/dev/null || true
  local rc=0 f nonexec=""
  "$DOC_TOOLS" tools install --with-helpers >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "reinstall exits 0"
  assert_eq "755" "$(_file_mode_of .github/scripts/doc-tools.sh)" "a 644 doc-tools.sh is executable again (755)"
  assert_eq "755" "$(_file_mode_of .github/scripts/doc-pr-release/extract-context.sh)" "a 644 helper is executable again (755)"
  assert_eq "775" "$(_file_mode_of .github/scripts/doc-superpowers-steps/resolve-auth.sh 2>/dev/null)" \
    "a 664 step script gains the execute bits and keeps the rest of its mode (775)"
  for f in .github/scripts/doc-tools.sh .github/scripts/*/*.sh; do
    [ -x "$f" ] || nonexec="$nonexec $f"
  done
  assert_eq "" "$nonexec" "every vendored script is executable after the reinstall"
  # Onto itself (the vendored copy run with bash, so its mode never mattered
  # to the run): the copy is not rewritten, but it is left executable.
  chmod 644 .github/scripts/doc-tools.sh
  rc=0
  "$BASH_BIN" .github/scripts/doc-tools.sh tools install >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "install from the vendored copy onto itself exits 0"
  assert_eq "755" "$(_file_mode_of .github/scripts/doc-tools.sh)" "…and leaves it executable (755)"
  teardown
}

test_i10_tools_status_counts_user_added_helpers_apart() {
  echo "test: tools status counts an edited helper as drifted and a user-added one as not the plugin's — never both as drift"
  setup
  "$DOC_TOOLS" tools install --with-helpers >/dev/null 2>&1
  echo "# local fix" >> .github/scripts/doc-pr-release/extract-context.sh
  printf '#!/bin/sh\n' > .github/scripts/doc-pr-release/my-helper.sh
  local out n steps
  n=$(ls .github/scripts/doc-pr-release/*.sh | wc -l | tr -d ' ')
  steps=$(ls .github/scripts/doc-superpowers-steps/*.sh 2>/dev/null | wc -l | tr -d ' ')
  out=$("$DOC_TOOLS" tools status 2>&1) || true
  assert_eq "1" "$(grep -cxF -- "doc-pr-release helpers: $n installed at .github/scripts/doc-pr-release/ (1 differ from the plugin's, 1 not shipped by the plugin)" <<<"$out" || true)" \
    "one edited helper differs; the user-added one is counted apart"
  assert_eq "1" "$(grep -cxF -- "doc-superpowers-steps helpers: $steps installed at .github/scripts/doc-superpowers-steps/" <<<"$out" || true)" \
    "an untouched helper dir has no note"
  # Only a user-added file: no drift at all.
  "$DOC_TOOLS" tools install --with-helpers >/dev/null 2>&1
  out=$("$DOC_TOOLS" tools status 2>&1) || true
  assert_eq "1" "$(grep -cxF -- "doc-pr-release helpers: $n installed at .github/scripts/doc-pr-release/ (1 not shipped by the plugin)" <<<"$out" || true)" \
    "a user-added helper alone is never reported as drift"
  assert_not_contains "$out" "differ from the plugin" "…and nothing is said to differ"
  teardown
}

test_i10_tools_from_the_vendored_copy() {
  echo "test: tools install / status / uninstall run from the vendored copy behave sensibly"
  setup
  printf '%s\n' '# Release Notes' '' '## v7.7.7 (2026-01-01)' > RELEASE-NOTES.md
  git add RELEASE-NOTES.md && git commit -qm notes
  "$DOC_TOOLS" tools install >/dev/null 2>&1
  local vendored=".github/scripts/doc-tools.sh" rc out before plugin_version
  before=$(hash_file "$vendored")
  plugin_version=$(awk '/^## v[0-9]/ { sub(/^## v/, ""); sub(/[[:space:]].*/, ""); print; exit }' "$SCRIPT_DIR/../RELEASE-NOTES.md")

  rc=0
  out=$("$BASH_BIN" "$vendored" tools install 2>&1) || rc=$?
  assert_eq "0" "$rc" "install from the vendored copy onto itself: exit 0 (no 'cp: same file')"
  assert_contains "$out" "already" "…reporting it is already there"
  assert_eq "$before" "$(hash_file "$vendored")" "…and the copy is unchanged"

  rc=0
  out=$("$BASH_BIN" "$vendored" tools status 2>&1) || rc=$?
  assert_eq "0" "$rc" "status from the vendored copy: exit 0"
  assert_not_contains "$out" "matches plugin" "…never claims to match the plugin (it compared itself)"
  assert_not_contains "$out" "7.7.7" "…and never reports the consuming repo's version as the plugin's"

  rc=0
  out=$("$DOC_TOOLS" tools status 2>&1) || rc=$?
  assert_contains "$out" "matches plugin v$plugin_version" "status from the plugin reports the plugin's own version"
  assert_not_contains "$out" "7.7.7" "…not the consuming repo's"

  rc=0
  out=$("$BASH_BIN" "$vendored" tools install --with-helpers --dest vendor2 2>&1) || rc=$?
  assert_eq "1" "$rc" "--with-helpers from the vendored copy (no helpers to ship): exit 1"
  assert_true "…writing nothing" test ! -e vendor2

  rc=0
  out=$("$BASH_BIN" "$vendored" tools uninstall 2>&1) || rc=$?
  assert_eq "1" "$rc" "uninstall from the vendored copy (nothing to compare with): exit 1"
  assert_file_exists "$vendored" "…removing nothing"

  rc=0
  out=$("$DOC_TOOLS" tools version 2>&1) || rc=$?
  assert_eq "0" "$rc" "tools version from the plugin: exit 0"
  assert_eq "$plugin_version" "$out" "…printing the plugin's version"
  rc=0
  out=$("$BASH_BIN" "$vendored" tools version 2>/dev/null) || rc=$?
  assert_eq "1" "$rc" "tools version from the vendored copy: exit 1 (its version is unknown)"
  assert_eq "" "$out" "…printing no version"
  teardown
}

test_tools_security_floor_reads_the_marker() {
  echo "test: tools security-floor — the shared fixture search/tests/fixtures/release-notes-security.md reads as doc_search.releases reads it (first 3.19.0, newest security 3.19.0, fenced and non-release sections not counted); --floor exits 1 below it, 0 at it; a security section above the first heading is dropped; a vendored copy runs it too"
  setup
  local fixture out rc vendored
  fixture="$SCRIPT_DIR/../search/tests/fixtures/release-notes-security.md"
  rc=0
  out=$("$DOC_TOOLS" tools security-floor "$fixture" 2>&1) || rc=$?
  assert_eq "0" "$rc" "the fixture: exit 0"
  assert_eq "first 3.19.0
release 3.19.0 1
release 3.18.0 1
release 3.17.1 0
release 3.17.0 0
newest-security 3.19.0" "$out" "…the first heading, each release with its marker, the newest security release"
  rc=0
  out=$("$DOC_TOOLS" tools security-floor --floor 3.18.0 "$fixture" 2>&1) || rc=$?
  assert_eq "1" "$rc" "--floor 3.18.0: below security release 3.19.0, exit 1"
  assert_contains "$out" "below 3.19.0" "…and says so"
  rc=0
  out=$("$DOC_TOOLS" tools security-floor --floor 3.19.0 "$fixture" 2>&1) || rc=$?
  assert_eq "0" "$rc" "--floor 3.19.0: meets it, exit 0"
  rc=0
  out=$("$DOC_TOOLS" tools security-floor --floor 10.0.0 "$fixture" 2>&1) || rc=$?
  assert_eq "0" "$rc" "--floor 10.0.0: per numeric field, above 3.19.0, exit 0"
  printf '# Release Notes\n\n## v3.20.0 (2026-11-20)\n\nThe release.\n\n## v99999.0.0 (2026-01-01)\n\n### Security\n- Hostile.\n\n## v3.19.0 (2026-11-19)\n\n### Security\n- Real.\n' > hostile.md
  rc=0
  out=$("$DOC_TOOLS" tools security-floor hostile.md 2>&1) || rc=$?
  assert_contains "$out" "newest-security 3.19.0" "a security section above the first release heading (v99999.0.0) is dropped"
  printf '# Release Notes\n\n## v3.20.0 (2026-11-20)\n\n### Changed\n- x\n\n```\n### Security\n```\n' > none.md
  rc=0
  out=$("$DOC_TOOLS" tools security-floor --floor 3.0.0 none.md 2>&1) || rc=$?
  assert_eq "0" "$rc" "no security release: exit 0 whatever the floor"
  assert_not_contains "$out" "newest-security" "…and no newest-security line"
  rc=0
  "$DOC_TOOLS" tools security-floor --floor 3.0 none.md >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "a malformed --floor: usage error, exit 2"
  rc=0
  "$DOC_TOOLS" tools security-floor "no such file.md" >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "a file that cannot be read: exit 2"
  mkdir -p vendor
  cp "$SCRIPT_DIR/doc-tools.sh" vendor/doc-tools.sh
  vendored="$TEST_DIR/vendor/doc-tools.sh"
  rc=0
  out=$("$BASH_BIN" "$vendored" tools security-floor "$fixture" 2>&1) || rc=$?
  assert_eq "0" "$rc" "the vendored copy: exit 0"
  assert_contains "$out" "newest-security 3.19.0" "…the same reading"
  teardown
}

test_tools_security_floor_ceiling_is_the_first_release() {
  echo "test: tools security-floor — the ceiling is the first RELEASE heading (## vX.Y.Z (YYYY-MM-DD)), never a draft heading above it (search/tests/test_releases.py test_ceiling_is_the_first_release_heading_not_a_draft pins the same three)"
  setup
  local out
  printf '## v3.20.0 (draft)\n### Security\n- not out\n\n## v3.20.0 (2026-11-20)\n### Security\n- fix\n\n## v3.19.0 (2026-11-19)\n### Changed\n' > same.md
  printf '## v3.18.0 (draft)\n\n## v3.20.0 (2026-11-20)\n### Security\n- fix\n' > low.md
  printf '## v9.9.9 (draft)\n\n## v3.19.0 (2026-11-19)\n### Changed\n\n## v9.0.0 (2026-11-19)\n### Security\n- hostile\n' > high.md
  out=$("$DOC_TOOLS" tools security-floor same.md 2>&1) || true
  assert_contains "$out" "first 3.20.0" "a (draft) heading of the same version, then the release: first 3.20.0"
  assert_contains "$out" "newest-security 3.20.0" "…newest security 3.20.0"
  out=$("$DOC_TOOLS" tools security-floor low.md 2>&1) || true
  assert_contains "$out" "first 3.20.0" "a lower (draft) heading above the release: first 3.20.0, not 3.18.0"
  assert_contains "$out" "newest-security 3.20.0" "…so 3.20.0's security release counts"
  out=$("$DOC_TOOLS" tools security-floor high.md 2>&1) || true
  assert_contains "$out" "first 3.19.0" "a higher (draft) heading above the release: first 3.19.0, not 9.9.9"
  assert_not_contains "$out" "newest-security" "…so a v9.0.0 security section below it is dropped"
  teardown
}

test_tools_security_floor_ceiling_option() {
  echo "test: tools security-floor --ceiling X.Y.Z — the ceiling is the lower of it and the first release heading (release_cache's min(first, tag)); a malformed one is a usage error"
  setup
  local fixture out rc
  fixture="$SCRIPT_DIR/../search/tests/fixtures/release-notes-security.md"
  out=$("$DOC_TOOLS" tools security-floor --ceiling 3.18.0 "$fixture" 2>&1) || true
  assert_contains "$out" "newest-security 3.18.0" "--ceiling 3.18.0 under notes opening 3.19.0: 3.19.0's security section dropped"
  assert_contains "$out" "first 3.19.0" "…the first heading still reported as it is"
  out=$("$DOC_TOOLS" tools security-floor --ceiling 3.17.9 "$fixture" 2>&1) || true
  assert_not_contains "$out" "newest-security" "--ceiling 3.17.9: no security release at or below it"
  out=$("$DOC_TOOLS" tools security-floor --ceiling 9.0.0 "$fixture" 2>&1) || true
  assert_contains "$out" "newest-security 3.19.0" "--ceiling 9.0.0: the first heading (3.19.0) is the lower, so 3.19.0"
  rc=0
  out=$("$DOC_TOOLS" tools security-floor --ceiling 3.18.0 --floor 3.18.0 "$fixture" 2>&1) || rc=$?
  assert_eq "0" "$rc" "--ceiling 3.18.0 --floor 3.18.0: meets, exit 0 ($out)"
  rc=0
  "$DOC_TOOLS" tools security-floor --ceiling v3.18 "$fixture" >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "a malformed --ceiling: usage error, exit 2"
  teardown
}

test_i10_no_hidden_sed_or_ripgrep_dependency() {
  echo "test: no shipped script needs GNU sed or ripgrep; CI installs no GNU sed"
  local repo_root f hits=""
  repo_root="$(cd "$SCRIPT_DIR/.." && pwd)"
  for f in "$repo_root"/scripts/doc-tools.sh "$repo_root"/scripts/doc-superpowers "$repo_root"/scripts/setup/*.sh \
    "$repo_root"/scripts/merge-doc-index.sh "$repo_root"/scripts/hooks/*.sh "$repo_root"/scripts/hooks/claude/*.sh \
    "$repo_root"/scripts/hooks/git/* "$repo_root"/scripts/hooks/ci/*/*.sh \
    "$repo_root"/scripts/hooks/ci/*.yml "$repo_root"/.github/workflows/*.yml; do
    [ -f "$f" ] || continue
    # (bracketed letters, so this file passes the issue's own acceptance
    # grep over scripts/ too)
    if grep -nE '(^|[^[:alnum:]_-])(g[s]ed|gnu[_]sed|gnu[-]sed|[r]g)([^[:alnum:]_-]|$)' "$f" >/dev/null 2>&1; then
      hits="$hits ${f#"$repo_root/"}"
    fi
  done
  assert_eq "" "$hits" "no GNU sed or ripgrep name in shipped scripts or workflows"
}

# --- Work ledger: the vendored helper set (3.3.0 Task 17) ---
#
# tools install --helper ledger ships the ledger modules (scripts/ledger/*.sh,
# *.awk, *.jq) to <dest>/ledger/ and the reference adapters
# (scripts/adapters/*.sh) to <dest>/adapters/, so a vendored doc-tools.sh
# finds $SCRIPT_DIR/ledger and resolves "doc-superpowers:<adapter>" beside
# itself. Scripts are vendored executable; the awk and jq programs are data.

# _lg_modules <dir>: the files the ledger helper set takes from <dir>, one
# basename per line.
_lg_modules() {
  local f
  for f in "$1"/*.sh "$1"/*.awk "$1"/*.jq; do
    [ -f "$f" ] && printf '%s\n' "${f##*/}"
  done
  return 0
}

test_tools_install_ledger_helper_set() {
  echo "test: tools install --helper ledger vendors scripts/ledger/*.{sh,awk,jq} to <dest>/ledger/ and scripts/adapters/*.sh to <dest>/adapters/; status reports both"
  setup
  local rc=0 out f n na missing="" differ="" nonexec=""
  out=$("$DOC_TOOLS" tools install --helper ledger 2>&1) || rc=$?
  assert_eq "0" "$rc" "exits 0"
  n=$(_lg_modules "$SCRIPT_DIR/ledger" | wc -l | tr -d ' ')
  na=$(_lg_modules "$SCRIPT_DIR/adapters" | wc -l | tr -d ' ')
  assert_true "the plugin has ledger modules ($n) and adapters ($na) to ship" test "$n" -ge 10 -a "$na" -ge 2
  for f in $(_lg_modules "$SCRIPT_DIR/ledger"); do
    if [ ! -f ".github/scripts/ledger/$f" ]; then missing="$missing ledger/$f"
    elif ! cmp -s "$SCRIPT_DIR/ledger/$f" ".github/scripts/ledger/$f"; then differ="$differ ledger/$f"; fi
  done
  for f in $(_lg_modules "$SCRIPT_DIR/adapters"); do
    if [ ! -f ".github/scripts/adapters/$f" ]; then missing="$missing adapters/$f"
    elif ! cmp -s "$SCRIPT_DIR/adapters/$f" ".github/scripts/adapters/$f"; then differ="$differ adapters/$f"; fi
  done
  assert_eq "" "$missing" "every ledger module and adapter is vendored"
  assert_eq "" "$differ" "…as a byte copy"
  assert_eq "$n|$na" "$(ls -A .github/scripts/ledger 2>/dev/null | wc -l | tr -d ' ')|$(ls -A .github/scripts/adapters 2>/dev/null | wc -l | tr -d ' ')" \
    "…and nothing else (no test, no README)"
  for f in .github/scripts/ledger/*.sh .github/scripts/adapters/*.sh; do
    [ -x "$f" ] || nonexec="$nonexec $f"
  done
  assert_eq "" "$nonexec" "every vendored script is executable"
  assert_eq "644" "$(_file_mode_of .github/scripts/ledger/config.jq 2>/dev/null)" "a jq program is vendored 644 (data, not a script)"
  assert_eq "644" "$(_file_mode_of .github/scripts/ledger/frontmatter.awk 2>/dev/null)" "…and so is an awk program"
  assert_file_exists ".github/scripts/doc-tools.sh" "doc-tools.sh is vendored with it"
  assert_true "no CI helper directory is shipped with it" test ! -e .github/scripts/doc-pr-release -a ! -e .github/scripts/doc-superpowers-steps
  assert_contains "$out" "ledger helpers → .github/scripts/ledger/" "the report names the ledger modules"
  assert_contains "$out" "ledger adapters → .github/scripts/adapters/" "…and the adapters"
  out=$("$DOC_TOOLS" tools status 2>&1) || true
  assert_eq "1" "$(grep -cxF -- "ledger helpers: $n installed at .github/scripts/ledger/" <<<"$out" || true)" "status: the ledger modules"
  assert_eq "1" "$(grep -cxF -- "ledger adapters: $na installed at .github/scripts/adapters/" <<<"$out" || true)" "status: the adapters"
  echo "# local" >> .github/scripts/ledger/config.jq
  printf '#!/bin/sh\n' > .github/scripts/adapters/mine.sh
  out=$("$DOC_TOOLS" tools status 2>&1) || true
  assert_eq "1" "$(grep -cxF -- "ledger helpers: $n installed at .github/scripts/ledger/ (1 differ from the plugin's)" <<<"$out" || true)" \
    "status: an edited jq program is drift"
  assert_eq "1" "$(grep -cxF -- "ledger adapters: $((na + 1)) installed at .github/scripts/adapters/ (1 not shipped by the plugin)" <<<"$out" || true)" \
    "status: an adapter of your own is not the plugin's, and not drift"
  # --with-helpers is every helper the templates run: the ledger set too.
  rm -rf .github
  rc=0
  "$DOC_TOOLS" tools install --with-helpers >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "--with-helpers exits 0"
  assert_true "--with-helpers ships the ledger modules and adapters" test -f .github/scripts/ledger/lib.sh -a -x .github/scripts/adapters/ledger-pr-gh.sh
  # A symbolic link on the way is refused before anything is written.
  rm -rf .github
  mkdir -p .github/scripts elsewhere
  ln -s ../../elsewhere .github/scripts/adapters
  rc=0
  out=$("$DOC_TOOLS" tools install --helper ledger 2>&1) || rc=$?
  assert_eq "1" "$rc" "a symlinked adapters directory: refused (exit 1)"
  assert_contains "$out" "symbolic link" "…saying why"
  assert_true "…writing nothing" test ! -e .github/scripts/doc-tools.sh -a ! -e .github/scripts/ledger -a -z "$(ls -A elsewhere)"
  teardown
}

test_tools_uninstall_ledger_byte_identical_only() {
  echo "test: tools uninstall --helper ledger removes only byte-identical modules and adapters; edited and added files, their directories and doc-tools.sh stay"
  setup
  "$DOC_TOOLS" tools install --helper ledger >/dev/null 2>&1
  echo "# local" >> .github/scripts/ledger/config.jq
  printf '#!/bin/sh\n' > .github/scripts/adapters/mine.sh
  local rc=0 out
  out=$("$DOC_TOOLS" tools uninstall --helper ledger 2>&1) || rc=$?
  assert_eq "0" "$rc" "exits 0"
  assert_file_exists ".github/scripts/ledger/config.jq" "an edited jq program is kept"
  assert_file_not_exists ".github/scripts/ledger/lib.sh" "an unmodified module is removed"
  assert_file_not_exists ".github/scripts/ledger/frontmatter.awk" "…an awk program too"
  assert_file_exists ".github/scripts/adapters/mine.sh" "an adapter of your own is kept"
  assert_file_not_exists ".github/scripts/adapters/ledger-pr-gh.sh" "an unmodified adapter is removed"
  assert_contains "$out" "Kept .github/scripts/ledger/" "the kept module directory is reported"
  assert_contains "$out" "Kept .github/scripts/adapters/" "…and the kept adapters directory"
  assert_file_exists ".github/scripts/doc-tools.sh" "--helper ledger leaves doc-tools.sh"
  # Unmodified: both directories go; a plain uninstall takes doc-tools.sh too.
  rm -rf .github
  "$DOC_TOOLS" tools install --helper ledger >/dev/null 2>&1
  rc=0
  "$DOC_TOOLS" tools uninstall >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "an unmodified install uninstalls cleanly"
  assert_true "…leaving no .github/scripts" test ! -e .github/scripts
  # A symlinked module directory is refused before anything is removed.
  "$DOC_TOOLS" tools install --helper ledger >/dev/null 2>&1
  mv .github/scripts/ledger real-ledger
  ln -s ../../real-ledger .github/scripts/ledger
  rc=0
  out=$("$DOC_TOOLS" tools uninstall --helper ledger 2>&1) || rc=$?
  assert_eq "1" "$rc" "a symlinked ledger directory: refused (exit 1)"
  assert_true "…removing nothing through it, nor the adapters" test -f real-ledger/lib.sh -a -f .github/scripts/adapters/ledger-pr-gh.sh
  teardown
}

test_vendored_ledger_runs() {
  echo "test: a vendored doc-tools.sh with the ledger helper set runs the ledger verbs, and resolves doc-superpowers:<adapter> beside itself"
  setup
  mkdir -p docs/issues docs/ledger
  printf '{}\n' > docs/ledger/config.json
  printf '%s\n' '{"schema":"ledger-registry/1","ledgers":[{"id":"app","title":"App","kind":"service","status":"active"}]}' > docs/ledger/ledgers.json
  printf '%s\n' '---' 'key: app-1' 'ledger: app' 'status: Open' 'severity: P2' 'date: 2026-01-05' 'summary: Vendored alpha' '---' '# a' > docs/issues/a.md
  git add -A && git commit -qm items
  local vend rc=0 out err
  vend=$(harness_mktemp_d vendored)
  "$DOC_TOOLS" tools install --helper ledger --dest "$vend" >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "tools install --helper ledger --dest <dir> exits 0"
  # Its own runner (the vendored copy under this suite's bash).
  printf '#!/bin/sh\nexec "%s" "%s" "$@"\n' "$BASH_BIN" "$vend/doc-tools.sh" > "$vend/run"
  chmod +x "$vend/run"
  rc=0
  out=$("$vend/run" ledger ls 2>/dev/null </dev/null) || rc=$?
  assert_eq "0" "$rc" "the vendored copy: ledger ls exits 0"
  assert_eq "app-1  P2  not started  Vendored alpha" "$out" "…and lists the item"
  rc=0
  out=$("$vend/run" ledger show app-1 --format json 2>/dev/null </dev/null) || rc=$?
  assert_eq "0" "$rc" "…ledger show exits 0"
  assert_json_field "$out" '.item.key' "app-1" "…and finds the item"
  printf '%s\n' '{"adapters":{"pr":"doc-superpowers:nope"}}' > docs/ledger/config.json
  err=$(harness_mktemp vendored-err)
  rc=0
  "$vend/run" ledger ls --refresh >/dev/null 2>"$err" </dev/null || rc=$?
  assert_eq "2" "$rc" "an unknown doc-superpowers adapter: exit 2"
  assert_contains "$(cat "$err")" "${vend##*/}/adapters/nope.sh" "…looked up in the vendored adapters directory"
  teardown
}

test_tests_yml_drift_step_covers_vendored_ledger() {
  echo "test: the self-install drift check (scripts/check-self-install.sh, run by tests.yml through check-ci.sh) checks a vendored ledger helper set against scripts/ledger/ and scripts/adapters/ (byte copies, scripts executable, none missing; present beside a claims workflow)"
  setup
  local root step rt rc out yml
  root="$(cd "$SCRIPT_DIR/.." && pwd)"
  yml=$(cat "$root/.github/workflows/tests.yml")
  # shellcheck disable=SC2016  # the workflow's literal text
  assert_contains "$yml" 'scripts/check-ci.sh --bash "$BASH_BIN" --verbose self-install' \
    "tests.yml runs the drift check through check-ci.sh"
  assert_not_contains "$yml" "cmp scripts/doc-tools.sh" "…and carries no inline copy of it (#27: CI and check-ci.sh cannot drift apart)"
  # A copy of the plugin, its CI tier freshly installed with this repo's choices.
  mkdir -p scripts skills/doc-superpowers .claude/doc-superpowers
  cp -R "$root/scripts/ledger" "$root/scripts/adapters" "$root/scripts/hooks" scripts/
  cp "$root/scripts/doc-tools.sh" "$root/scripts/merge-doc-index.sh" "$root/scripts/check-self-install.sh" scripts/
  step="$TEST_DIR/scripts/check-self-install.sh"
  cp "$root/skills/doc-superpowers/SKILL.md" skills/doc-superpowers/
  cp "$root/RELEASE-NOTES.md" "$root/.gitattributes" .
  cp "$root/.claude/doc-superpowers/installed.json" .claude/doc-superpowers/
  rc=0
  "$BASH_BIN" scripts/hooks/install.sh install --ci >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "precondition: install --ci in the copy exits 0"
  rt=$(harness_mktemp_d drift-rt)
  rc=0
  out=$(cd "$SUITE_TMP" && RUNNER_TEMP="$rt" BASH_BIN="$BASH_BIN" "$BASH_BIN" "$step" 2>&1) || rc=$?
  assert_eq "0" "$rc" "a fresh install passes the drift step (run from another directory: it checks its own checkout) ($(printf '%s' "$out" | grep -m1 '::error' || true))"
  assert_contains "$out" "Self-installed CI tier matches its templates:" "…and says so"
  "$BASH_BIN" scripts/doc-tools.sh tools install --helper ledger >/dev/null 2>&1
  rc=0
  out=$(RUNNER_TEMP="$rt" BASH_BIN="$BASH_BIN" "$BASH_BIN" "$step" 2>&1) || rc=$?
  assert_eq "0" "$rc" "the vendored ledger helper set passes it ($(printf '%s' "$out" | grep -m1 '::error' || true))"
  echo "# drift" >> .github/scripts/ledger/views.sh
  rc=0
  out=$(RUNNER_TEMP="$rt" BASH_BIN="$BASH_BIN" "$BASH_BIN" "$step" 2>&1) || rc=$?
  assert_eq "1" "$rc" "an edited vendored module fails it"
  assert_contains "$out" "::error file=.github/scripts/ledger/views.sh::differs from scripts/ledger/views.sh" "…naming the module and its source"
  "$BASH_BIN" scripts/doc-tools.sh tools install --helper ledger >/dev/null 2>&1
  rm -f .github/scripts/adapters/ledger-pr-gh.sh .github/scripts/ledger/render-md.jq
  rc=0
  out=$(RUNNER_TEMP="$rt" BASH_BIN="$BASH_BIN" "$BASH_BIN" "$step" 2>&1) || rc=$?
  assert_eq "1" "$rc" "a partial helper set fails it"
  assert_contains "$out" "lacks ledger-pr-gh.sh" "…naming the missing adapter"
  assert_contains "$out" "lacks render-md.jq" "…and the missing jq program"
  "$BASH_BIN" scripts/doc-tools.sh tools install --helper ledger >/dev/null 2>&1
  chmod a-x .github/scripts/ledger/lib.sh
  rc=0
  out=$(RUNNER_TEMP="$rt" BASH_BIN="$BASH_BIN" "$BASH_BIN" "$step" 2>&1) || rc=$?
  assert_eq "1" "$rc" "a vendored ledger script that is not executable fails it"
  assert_contains "$out" "::error file=.github/scripts/ledger/lib.sh::is not executable" "…naming it"
  # On a ledger host (docs/ledger/config.json) a workflow running the claims
  # step needs the ledger set beside the vendored doc-tools.sh (V5 reads
  # ledger trackers through it); elsewhere none is vendored (final review
  # OPS-I1, ruled).
  "$BASH_BIN" scripts/doc-tools.sh tools install --helper ledger >/dev/null 2>&1
  assert_true "precondition: this repo's choices install doc-freshness-schedule (it runs claims-check.sh)" \
    test -f .github/workflows/doc-freshness-schedule.yml
  rm -rf .github/scripts/ledger .github/scripts/adapters
  rc=0
  out=$(RUNNER_TEMP="$rt" BASH_BIN="$BASH_BIN" "$BASH_BIN" "$step" 2>&1) || rc=$?
  assert_eq "0" "$rc" "no ledger config: a claims workflow without the ledger set passes it ($(printf '%s' "$out" | grep -m1 '::error' || true))"
  mkdir -p docs/ledger
  printf '{}\n' > docs/ledger/config.json
  rc=0
  out=$(RUNNER_TEMP="$rt" BASH_BIN="$BASH_BIN" "$BASH_BIN" "$step" 2>&1) || rc=$?
  assert_eq "1" "$rc" "a ledger host: a claims workflow without the vendored ledger set fails it"
  assert_contains "$out" "::error file=.github/workflows/doc-freshness-schedule.yml::runs claims-check.sh without the vendored ledger helper set" "…naming the workflow"
  teardown
}

test_self_install_check_holds_the_step_companion() {
  echo "test: the self-install drift check (scripts/check-self-install.sh) holds the index merge driver vendored beside doc-index-resolve's step: a byte copy of scripts/merge-doc-index.sh, executable, present"
  setup
  local root step rt rc out
  root="$(cd "$SCRIPT_DIR/.." && pwd)"
  mkdir -p scripts skills/doc-superpowers .claude/doc-superpowers
  cp -R "$root/scripts/ledger" "$root/scripts/adapters" "$root/scripts/hooks" scripts/
  cp "$root/scripts/doc-tools.sh" "$root/scripts/merge-doc-index.sh" "$root/scripts/check-self-install.sh" scripts/
  step="$TEST_DIR/scripts/check-self-install.sh"
  cp "$root/skills/doc-superpowers/SKILL.md" skills/doc-superpowers/
  cp "$root/RELEASE-NOTES.md" "$root/.gitattributes" .
  cp "$root/.claude/doc-superpowers/installed.json" .claude/doc-superpowers/
  rc=0
  "$BASH_BIN" scripts/hooks/install.sh install --ci --workflows=doc-index-resolve --resolve-test-workflow=tests.yml >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "precondition: install --ci --workflows=doc-index-resolve in the copy exits 0"
  assert_true "precondition: the driver is vendored beside the step" test -x .github/scripts/doc-superpowers-steps/merge-doc-index.sh
  rt=$(harness_mktemp_d drift-rt)
  rc=0
  out=$(RUNNER_TEMP="$rt" BASH_BIN="$BASH_BIN" "$BASH_BIN" "$step" 2>&1) || rc=$?
  assert_eq "0" "$rc" "the fresh install passes, the recorded test workflow rendered ($(printf '%s' "$out" | grep -m1 '::error' || true))"
  echo "# drift" >> .github/scripts/doc-superpowers-steps/merge-doc-index.sh
  rc=0
  out=$(RUNNER_TEMP="$rt" BASH_BIN="$BASH_BIN" "$BASH_BIN" "$step" 2>&1) || rc=$?
  assert_eq "1" "$rc" "an edited vendored driver fails it"
  assert_contains "$out" "::error file=.github/scripts/doc-superpowers-steps/merge-doc-index.sh::differs from scripts/merge-doc-index.sh" "…naming it and its source"
  rm -f .github/scripts/doc-superpowers-steps/merge-doc-index.sh
  rc=0
  out=$(RUNNER_TEMP="$rt" BASH_BIN="$BASH_BIN" "$BASH_BIN" "$step" 2>&1) || rc=$?
  assert_eq "1" "$rc" "a missing driver fails it"
  assert_contains "$out" "lacks merge-doc-index.sh" "…naming it"
  teardown
}

# --- Final whole-branch review fixes (sweep 05ea982 final review) ---
#
# set-doc-type (retype an entry in place: record status depends on doc_type);
# deprecate-entry exits 1 for an unknown key (remove-entry stays idempotent);
# repository verbs refuse a subdirectory; _doc_commits takes the doc's last
# commit on its own simplified history; an index symlink is refused; a lock
# owned by another user's live process is never broken; tracked names git
# would quote are matched; --code-refs-from takes NUL-separated lists; the
# fragment-format README is reported when outdated and removed on uninstall
# when it is the plugin's and alone.

test_fw_set_doc_type_retypes_in_place() {
  echo "test: final review: set-doc-type changes doc_type in place and keeps every other field"
  setup
  printf '# spec\n' > docs/spec.md
  printf '# other\n' > docs/other.md
  _i1_commit docs
  printf '%s\n' "docs/spec.md:src/:spec" "docs/other.md:src/:runbook" "docs/architecture.md:src/:architecture" \
    | "$DOC_TOOLS" build-index 2>/dev/null
  "$DOC_TOOLS" update-index docs/spec.md >/dev/null 2>&1
  "$DOC_TOOLS" deprecate-entry docs/architecture.md --superseded-by docs/spec.md >/dev/null 2>&1
  local before after rc out keys_before
  before=$(jq -c '.docs["docs/spec.md"]' docs/.doc-index.json)
  keys_before=$(jq -c '.docs | keys_unsorted' docs/.doc-index.json)
  rc=0
  out=$("$DOC_TOOLS" set-doc-type docs/spec.md design-spec 2>&1) || rc=$?
  assert_eq "0" "$rc" "exits 0"
  assert_contains "$out" "Set doc_type of 1 entry" "reports the entry it retyped"
  after=$(jq -c '.docs["docs/spec.md"]' docs/.doc-index.json)
  assert_eq "design-spec" "$(jq -r '.doc_type' <<<"$after")" "doc_type is the new type"
  assert_eq "$(jq -c 'del(.doc_type)' <<<"$before")" "$(jq -c 'del(.doc_type)' <<<"$after")" \
    "every other field is kept (last_verified, code_oids, code_commit, replaces, …)"
  assert_eq "$(jq -c 'keys_unsorted' <<<"$before")" "$(jq -c 'keys_unsorted' <<<"$after")" "field order is kept"
  assert_eq "$keys_before" "$(jq -c '.docs | keys_unsorted' docs/.doc-index.json)" "the entry keeps its key position"
  assert_contains "$out" "record doc" "says the doc became a record doc"
  assert_json_field "$("$DOC_TOOLS" status docs/spec.md 2>/dev/null)" '.record' "true" "status reads it as a record now"

  # The same type writes nothing.
  local gen
  gen=$(jq -r '.generated_at' docs/.doc-index.json)
  sleep 1
  rc=0
  out=$("$DOC_TOOLS" set-doc-type docs/spec.md design-spec 2>&1) || rc=$?
  assert_eq "0" "$rc" "the same type: exits 0"
  assert_contains "$out" "Unchanged 1 entry" "…reported as unchanged"
  assert_eq "$gen" "$(jq -r '.generated_at' docs/.doc-index.json)" "…and nothing is written"

  # A project's own type (one the index already uses) is known.
  rc=0
  "$DOC_TOOLS" set-doc-type docs/spec.md runbook >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "a type another entry already uses is accepted"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/spec.md"].doc_type' "runbook" "…and written"
  teardown
}

test_fw_set_doc_type_refusals() {
  echo "test: final review: set-doc-type refuses an unknown type, an unindexed doc and bad usage, writing nothing"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index 2>/dev/null
  local sum rc out
  sum=$(hash_file docs/.doc-index.json)
  rc=0
  out=$("$DOC_TOOLS" set-doc-type docs/architecture.md design_spec 2>&1) || rc=$?
  assert_eq "1" "$rc" "an unknown type (a typo): exit 1"
  assert_contains "$out" "unknown doc_type 'design_spec'" "…naming it"
  assert_contains "$out" "design-spec" "…and listing the known types"
  rc=0
  "$DOC_TOOLS" set-doc-type docs/architecture.md '' >/dev/null 2>&1 || rc=$?
  assert_eq "1" "$rc" "an empty type: exit 1"
  rc=0
  out=$("$DOC_TOOLS" set-doc-type docs/nope.md plan 2>&1) || rc=$?
  assert_eq "1" "$rc" "a doc not in the index: exit 1"
  assert_contains "$out" "not found in index" "…saying why"
  rc=0
  "$DOC_TOOLS" set-doc-type docs/architecture.md >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "one argument: exit 2 (usage)"
  rc=0
  "$DOC_TOOLS" set-doc-type docs/architecture.md plan extra >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "three arguments: exit 2 (usage)"
  assert_eq "$sum" "$(hash_file docs/.doc-index.json)" "no refusal wrote the index"
  out=$("$DOC_TOOLS" --help 2>&1) || true
  assert_contains "$out" "set-doc-type <doc_path> <doc_type>" "--help lists set-doc-type"
  teardown
}

test_fw_deprecate_entry_unknown_key_exits_1() {
  echo "test: final review: deprecate-entry applies every known key, then exits 1 for an unknown one; remove-entry stays idempotent"
  setup
  printf '# b\n' > docs/b.md
  printf '%s\n' "docs/architecture.md:src/:architecture" "docs/b.md:src/:guide" | "$DOC_TOOLS" build-index 2>/dev/null
  local rc out
  rc=0
  out=$("$DOC_TOOLS" deprecate-entry docs/architecture.md docs/old-name.md 2>&1) || rc=$?
  assert_eq "1" "$rc" "an unknown key: exit 1"
  assert_contains "$out" "'docs/old-name.md' not found in index" "…naming it"
  assert_contains "$out" "Deprecated 1 entry" "…after deprecating the known one"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/architecture.md"].status' "deprecated" "the known key is deprecated"
  rc=0
  "$DOC_TOOLS" deprecate-entry docs/b.md >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "only known keys: exit 0"
  rc=0
  out=$("$DOC_TOOLS" remove-entry docs/b.md docs/never-indexed.md 2>&1) || rc=$?
  assert_eq "0" "$rc" "remove-entry of an absent key: exit 0 (the absent entry is the end state asked for)"
  assert_contains "$out" "SKIP: 'docs/never-indexed.md' not found in index." "…with a SKIP line"
  teardown
}

test_fw_repo_verbs_refuse_a_subdirectory() {
  echo "test: final review: a repository verb run below the top level exits 2 and writes nothing there"
  setup
  mkdir -p sub
  local rc out
  rc=0
  out=$(cd sub && echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index 2>&1) || rc=$?
  assert_eq "2" "$rc" "build-index from sub/: exit 2"
  assert_contains "$out" "top level" "…saying it must run from the top level"
  assert_true "no stray sub/docs/.doc-index.json" test ! -e sub/docs
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index 2>/dev/null
  rc=0
  (cd sub && "$DOC_TOOLS" check-freshness >/dev/null 2>&1) || rc=$?
  assert_eq "2" "$rc" "check-freshness from sub/: exit 2"
  rc=0
  (cd src && "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1) || rc=$?
  assert_eq "2" "$rc" "update-index from src/: exit 2"
  rc=0
  (cd sub && "$DOC_TOOLS" check-freshness --help >/dev/null 2>&1) || rc=$?
  assert_eq "0" "$rc" "--help works anywhere"
  rc=0
  (cd sub && "$DOC_TOOLS" fragments list >/dev/null 2>&1) || rc=$?
  assert_eq "0" "$rc" "a verb that needs no repository still runs from a subdirectory"
  rc=0
  "$DOC_TOOLS" check-freshness >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "from the top level: exit 0"
  teardown
}

test_fw_doc_commits_follow_the_docs_own_history() {
  echo "test: final review: add-entry baselines a doc at its own last commit, not at a side commit a merge discarded"
  setup
  printf 'v1\n' > docs/a.md
  printf 'b1\n' > docs/b.md
  printf 'code1\n' > src/x.js
  _i1_commit base
  git checkout -q -b side
  printf 'v3\n' > docs/a.md
  printf 'code-side\n' > src/x.js
  GIT_COMMITTER_DATE="2030-01-02T00:00:00" GIT_AUTHOR_DATE="2030-01-02T00:00:00" git commit -qam "X1: side edits a"
  printf 'b2\n' > docs/b.md
  GIT_COMMITTER_DATE="2030-01-03T00:00:00" GIT_AUTHOR_DATE="2030-01-03T00:00:00" git commit -qam "X2: side edits b"
  git checkout -q main
  printf 'v2\n' > docs/a.md
  printf 'code-main\n' > src/x.js
  GIT_COMMITTER_DATE="2030-01-01T00:00:00" GIT_AUTHOR_DATE="2030-01-01T00:00:00" git commit -qam "C0: main edits a"
  local c0
  c0=$(git rev-parse HEAD)
  # Merge side, keeping main's docs/a.md and src/x.js but side's docs/b.md: not
  # TREESAME to either parent over {a, b}, TREESAME to main for docs/a.md.
  git merge -q --no-ff --no-commit side >/dev/null 2>&1 || true
  git checkout -q "$c0" -- docs/a.md src/x.js
  git checkout -q side -- docs/b.md
  GIT_COMMITTER_DATE="2030-01-04T00:00:00" GIT_AUTHOR_DATE="2030-01-04T00:00:00" git commit -qm "M: merge side"
  assert_eq "$c0" "$(git rev-list -1 HEAD -- docs/a.md)" "fixture: git's own last commit of docs/a.md is C0"
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index 2>/dev/null
  printf '%s\n' "docs/a.md:src/x.js:guide" "docs/b.md:src/x.js:guide" | "$DOC_TOOLS" add-entry >/dev/null 2>&1
  local json
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/a.md"].code_oids["src/x.js"]' "$(git rev-parse "$c0:src/x.js")" \
    "docs/a.md's ref is recorded as of C0 (not the discarded side commit)"
  assert_json_field "$json" '.docs["docs/a.md"].code_commit' "$c0" "…and code_commit is C0"
  assert_json_field "$("$DOC_TOOLS" status docs/a.md 2>/dev/null)" '.status' "current" "…so it reads current"
  teardown
}

test_fw_index_symlink_is_refused() {
  echo "test: final review: a writer refuses a docs/.doc-index.json that is a symbolic link, writing nothing"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index 2>/dev/null
  mkdir -p elsewhere
  mv docs/.doc-index.json elsewhere/index.json
  ln -s ../elsewhere/index.json docs/.doc-index.json
  local sum rc out
  sum=$(hash_file elsewhere/index.json)
  echo "v2" >> src/index.js
  rc=0
  out=$("$DOC_TOOLS" update-index docs/architecture.md 2>&1) || rc=$?
  assert_eq "1" "$rc" "update-index: exit 1"
  assert_contains "$out" "symbolic link" "…saying why"
  assert_true "the link is still a link" test -L docs/.doc-index.json
  assert_eq "$sum" "$(hash_file elsewhere/index.json)" "…and its target is unchanged"
  rc=0
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index --force >/dev/null 2>&1 || rc=$?
  assert_eq "1" "$rc" "build-index --force: exit 1"
  assert_true "…the link is still a link" test -L docs/.doc-index.json
  rc=0
  "$DOC_TOOLS" check-freshness >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "a reader still reads through it"
  teardown
}

test_fw_lock_owned_by_another_users_process_is_not_broken() {
  echo "test: final review: a lock whose owner pid is alive but not ours to signal (EPERM) is waited on, never broken"
  setup
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index 2>/dev/null
  if [ "$(id -u)" = 0 ]; then
    record_skip "running as root: kill -0 1 succeeds, so no EPERM can be probed"
    teardown
    return 0
  fi
  mkdir docs/.doc-index.json.lock
  echo 1 > docs/.doc-index.json.lock/pid
  local rc out
  rc=0
  out=$(DOC_TOOLS_LOCK_TIMEOUT=1 "$DOC_TOOLS" update-index docs/architecture.md 2>&1) || rc=$?
  assert_eq "1" "$rc" "the writer times out (exit 1)"
  assert_not_contains "$out" "removed stale lock" "…and never breaks pid 1's lock"
  assert_contains "$out" "held by running pid 1" "…naming the owner"
  assert_true "the lock is still there" test -d docs/.doc-index.json.lock
  rm -rf docs/.doc-index.json.lock
  teardown
}

test_fw_tracked_names_git_would_quote_are_matched() {
  echo "test: final review: a ref naming a tracked file with a quote, backslash or tab draws no 'matches no file' warning"
  setup
  printf 'q\n' > 'src/a"b.js'
  printf 't\n' > "src/t$(printf '\t')b.js"
  _i1_commit odd
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index 2>/dev/null
  local out
  out=$(printf '%s\n' "docs/guide.md:src/a\"b.js,src/t$(printf '\t')b.js:guide" | {
    printf '# g\n' > docs/guide.md
    "$DOC_TOOLS" add-entry 2>&1
  }) || true
  assert_contains "$out" "Added 1 entry" "the entry is added"
  assert_not_contains "$out" "matches no file" "no false 'matches no file tracked by git' warning"
  teardown
}

test_fw_code_refs_from_takes_nul_separated_lists() {
  echo "test: final review: --code-refs-from reads a NUL-separated list (git diff -z), so no name is quoted"
  setup
  printf 'q\n' > 'src/a"b.js'
  printf 'x\n' > src/plain.js
  _i1_commit odd
  printf '# g\n' > docs/guide.md
  _i1_commit guide
  printf '%s\n' "docs/architecture.md:src/plain.js:architecture" "docs/guide.md:src/a\"b.js:guide" \
    | "$DOC_TOOLS" build-index 2>/dev/null
  local out
  out=$(printf 'src/a"b.js\0' | "$DOC_TOOLS" check-freshness --code-refs-from - 2>/dev/null) || true
  assert_json_field "$out" '.docs | keys | join(",")' "docs/guide.md" "the NUL-separated name scopes to its doc"
  out=$(printf 'src/plain.js\0src/a"b.js\0' | "$DOC_TOOLS" check-freshness --code-refs-from - 2>/dev/null) || true
  assert_json_field "$out" '.docs | keys | join(",")' "docs/architecture.md,docs/guide.md" "…every name of the list"
  out=$(printf 'src/plain.js\n' | "$DOC_TOOLS" check-freshness --code-refs-from - 2>/dev/null) || true
  assert_json_field "$out" '.docs | keys | join(",")' "docs/architecture.md" "a newline-separated list still works"
  teardown
}

test_fw_tools_release_notes_readme_status_and_uninstall() {
  echo "test: final review: tools status reports an outdated RELEASE-NOTES.next/README.md; uninstall removes it only when it is the plugin's and alone"
  setup
  "$DOC_TOOLS" tools install --helper doc-pr-release >/dev/null 2>&1
  local out
  out=$("$DOC_TOOLS" tools status 2>&1) || true
  assert_contains "$out" "RELEASE-NOTES.next/README.md: present (matches the plugin's fragment-format spec)" "an untouched README is reported as current"
  echo "old advice" >> RELEASE-NOTES.next/README.md
  out=$("$DOC_TOOLS" tools status 2>&1) || true
  assert_contains "$out" "RELEASE-NOTES.next/README.md: present (differs from the plugin's fragment-format spec" "an outdated or edited README is reported"
  # Edited: kept by uninstall.
  "$DOC_TOOLS" tools uninstall --helper doc-pr-release >/dev/null 2>&1 || true
  assert_file_exists RELEASE-NOTES.next/README.md "an edited README is kept"
  # The plugin's own, alone: removed with the doc-pr-release helpers.
  "$DOC_TOOLS" tools install --helper doc-pr-release >/dev/null 2>&1
  cp "$SCRIPT_DIR/hooks/ci/doc-pr-release/RELEASE-NOTES.next.README.md" RELEASE-NOTES.next/README.md
  out=$("$DOC_TOOLS" tools uninstall --helper doc-pr-release 2>&1) || true
  assert_true "the plugin's README, alone, is removed" test ! -e RELEASE-NOTES.next
  assert_contains "$out" "Removed RELEASE-NOTES.next/README.md" "…and the removal is reported"
  # Beside a fragment: kept (the directory is in use).
  "$DOC_TOOLS" tools install --helper doc-pr-release >/dev/null 2>&1
  printf 'x\n' > RELEASE-NOTES.next/PR-1.md
  "$DOC_TOOLS" tools uninstall >/dev/null 2>&1 || true
  assert_file_exists RELEASE-NOTES.next/README.md "a README beside a fragment is kept"
  teardown
}

test_fw_fragments_merge_ignores_log_show_signature() {
  echo "test: final review: fragments merge reads the fragment list with log.showSignature pinned off"
  setup
  mkdir -p RELEASE-NOTES.next
  _write_fragment RELEASE-NOTES.next/PR-1.md 1 $'### Added\n- one\n'
  git add RELEASE-NOTES.next
  # A commit carrying a (fake) signature. With a user's log.showSignature=true
  # git verifies it on every log: here gpg is not installed, as on many CI
  # runners, and git says so on stderr (with a real gpg, its verdict lines
  # land in the path list itself).
  local tree parent commit out rc
  tree=$(git write-tree)
  parent=$(git rev-parse HEAD)
  printf 'tree %s\nparent %s\nauthor Test <test@test.com> 1700000000 +0000\ncommitter Test <test@test.com> 1700000000 +0000\ngpgsig -----BEGIN PGP SIGNATURE-----\n \n iQFAKE\n -----END PGP SIGNATURE-----\n\nfeat: signed fragment\n' \
    "$tree" "$parent" > "$TEST_DIR/commit.txt"
  commit=$(git hash-object -t commit -w "$TEST_DIR/commit.txt")
  git update-ref refs/heads/main "$commit"
  git reset -q --hard
  git config gpg.program "$TEST_DIR/no-such-gpg"
  git config log.showSignature true
  rc=0
  out=$("$DOC_TOOLS" fragments merge "$parent" HEAD --paths-out "$TEST_DIR/paths" 2>&1) || rc=$?
  assert_eq "0" "$rc" "exits 0"
  assert_eq "RELEASE-NOTES.next/PR-1.md" "$(cat "$TEST_DIR/paths")" "the consumed list is exactly the fragment"
  assert_not_contains "$out" "no-such-gpg" "git never runs gpg for the fragment list (no signature check, no noise)"
  assert_contains "$out" "- one" "the fragment is merged"
  teardown
}

test_fw_harness_int_self_test_skips_when_sigint_is_ignored() {
  echo "test: final review: the SIGINT self-test skips loudly (never fails) when the suite inherited an ignored SIGINT"
  local runner out rc=0
  runner=$(harness_mktemp int-bg)
  # A non-interactive shell's background job ignores SIGINT; the self-test runs
  # inside one here, as it would in a suite launched with '&'.
  cat > "$runner" <<EOF
SCRIPT_DIR="$SCRIPT_DIR"
source "$SCRIPT_DIR/test-helpers.sh"
$(declare -f test_harness_int_stops_suite_and_cleans_up)
test_harness_int_stops_suite_and_cleans_up
echo "counts FAIL=\$FAIL SKIP=\$SKIP"
EOF
  out=$("$BASH_BIN" -c '"$1" "$2" & wait $!' _ "$BASH_BIN" "$runner" 2>&1) || rc=$?
  assert_contains "$out" "counts FAIL=0 SKIP=1" "an inherited-ignored SIGINT is a counted SKIP, not a FAIL"
  assert_contains "$out" "SIGINT is ignored" "…said loudly"
}

# --- Residual fix after the fix-wave re-review (sweep 05ea982) ---

# Deferred 129: _warn_refs listed the tracked files with a plain `git
# ls-files`, which quotes a name holding `"`, a backslash or a tab even with
# core.quotePath=false, so such a ref "matched no tracked file". The warning
# fires for a ref also recorded missing: one committed after the doc's own
# last commit (build-index baselines each doc there). src/plain.js is the
# control — the same history, and never warned about.
test_rf_tracked_quoted_name_postdating_the_doc_is_not_unmatched() {
  echo "test: residual: build-index draws no 'matches no file tracked by git' warning for a tracked name git would quote, committed after the doc"
  setup
  printf '# g\n' > docs/guide.md
  printf '# p\n' > docs/plain.md
  _i1_commit docs
  printf 'q\n' > 'src/a"b.js'
  printf 'x\n' > src/plain.js
  _i1_commit code
  local out rc=0
  out=$(printf '%s\n' 'docs/guide.md:src/a"b.js:guide' 'docs/plain.md:src/plain.js:guide' \
    | "$DOC_TOOLS" build-index 2>&1) || rc=$?
  assert_eq "0" "$rc" "build-index exits 0"
  assert_not_contains "$out" "matches no file tracked by git" "no 'matches no file tracked by git' warning for the tracked src/a\"b.js (nor src/plain.js)"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/guide.md"].code_oids["src/a\"b.js"]' "missing" \
    "…the ref is still recorded missing at the doc's own last commit, as src/plain.js is"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/plain.md"].code_oids["src/plain.js"]' "missing" "…(the control)"
  teardown
}

# Re-review seat A: _doc_commits ends its git log once every doc has its
# commit. With SIGPIPE inherited as ignored (a supervisor, a CI runner, `trap
# '' PIPE`), tr takes EPIPE instead of the signal and exits 1 — GNU tr at once
# (git then ends 141), BSD tr after reading all of git's output (git ends 0)
# — and build-index read that early stop as a failed walk. The doc's long
# path makes each logged commit ~250 bytes, so $n commits outgrow every pipe
# buffer on the way (64 KiB each on Linux) and the stop is early everywhere.
test_rf_doc_commits_early_stop_with_sigpipe_ignored() {
  local n=1000
  echo "test: residual: build-index succeeds when SIGPIPE is inherited ignored and its doc-history walk stops early ($n commits)"
  setup
  local seg doc c st
  seg=$(printf '%0100d' 0)
  doc="docs/$seg/$seg.md"
  mkdir -p "docs/$seg"
  printf '# g\n' > "$doc"
  _i1_commit doc
  {
    c=1
    while [ "$c" -le "$n" ]; do
      printf 'commit refs/heads/main\ncommitter T <t@t> %d +0000\ndata <<EOT\nc%d\nEOT\n' $((1600000000 + c)) "$c"
      if [ "$c" -eq 1 ]; then printf 'from refs/heads/main^0\n'; fi
      printf 'M 100644 inline %s\ndata <<EOT\nv%d\nEOT\n' "$doc" "$c"
      c=$((c + 1))
    done
  } | git fast-import --quiet
  git reset -q --hard
  assert_true "fixture: the doc is in more than $n commits" test "$(git rev-list --count HEAD -- "$doc")" -gt "$n"
  # The walk as _doc_commits runs it, stopped where it stops: tr must be left
  # an EPIPE, or this fixture would not reach the early stop.
  st=$( (trap '' PIPE; set +o pipefail
         printf '%s\n--\n%s\n' HEAD "$doc" | git log --no-renames --format='%x01%H' --name-only -z --stdin 2>/dev/null \
           | tr '\000' '\n' 2>/dev/null | awk 'NR == 3 { exit }'
         echo "${PIPESTATUS[*]}") )
  assert_true "fixture: with SIGPIPE ignored the early stop leaves tr an EPIPE (git tr awk: ${st#* })" test "$(echo "$st" | cut -d' ' -f3)" != 0
  local out rc=0
  out=$( (trap '' PIPE; printf '%s\n' "$doc:src/index.js:guide" | "$DOC_TOOLS" build-index 2>&1 >/dev/null) ) || rc=$?
  assert_eq "0" "$rc" "build-index exits 0 with SIGPIPE ignored"
  assert_not_contains "$out" "git log failed" "…never reading the early stop as a failed walk"
  assert_not_contains "$out" "Broken pipe" "…nor passing tr's EPIPE complaint on"
  assert_json_field "$("$DOC_TOOLS" status "$doc" 2>/dev/null)" '.status' "current" "…and the doc is indexed, current"
  teardown
}

# --- Runner ---

# --- Batch index verbs (GH #21 upgrade-entries, GH #23 --stdin forms) ---

# "<status>|<commits_behind>|<code_refs_changed>" of every doc in a report, one
# line per doc, sorted by key.
_bv_verdicts() {
  jq -r '.docs | to_entries | sort_by(.key)[]
    | "\(.key) \(.value.status)|\(.value.commits_behind)|\(.value.code_refs_changed // [] | join(","))"' <<<"$1"
}

# Turn every entry of the index into a pre-v3 one: no code_oids, code_commit
# the newest commit touching its refs at HEAD (what a v2 update-index stored),
# a fixed last_verified, schema_version 2.
_bv_make_legacy() {
  local k refs cc map
  map=$(while IFS= read -r k; do
    refs=$(jq -r --arg k "$k" '.docs[$k].code_refs[]' docs/.doc-index.json)
    cc=""
    # shellcheck disable=SC2086  # refs are plain test paths
    [ -z "$refs" ] || cc=$(git rev-list -1 HEAD -- $refs)
    printf '%s\t%s\n' "$k" "$cc"
  done < <(jq -r '.docs | keys_unsorted[]' docs/.doc-index.json) \
    | jq -R -n '[inputs | split("\t") | {key: .[0], value: (if .[1] == "" then null else .[1] end)}] | from_entries')
  # shellcheck disable=SC2016  # jq program
  _i3_edit --argjson m "$map" '.schema_version = 2
    | .docs |= with_entries(.value |= (del(.code_oids) | .last_verified = "2026-01-01T00:00:00Z"))
    | .docs |= with_entries(.value.code_commit = $m[.key])'
}

test_gh21_upgrade_entries_fills_code_oids_without_a_baseline_reset() {
  echo "test: GH #21: upgrade-entries fills code_oids from code_commit, keeps last_verified and every verdict, reports what it cannot fill"
  setup
  local k
  printf 'a1\n' > src/a.js
  printf 'b1\n' > src/b.js
  for k in d e f g h i j n; do echo "# $k" > "docs/$k.md"; done
  _i1_commit "docs and code"
  printf '%s\n' docs/d.md:src/a.js:guide docs/e.md:src/,src/b.js:guide docs/f.md:src/a.js:guide \
    docs/g.md:src/b.js:guide docs/h.md:src/a.js,src/nope.js:guide docs/i.md:docs/:guide \
    docs/j.md:src/a.js:guide docs/n.md::guide | "$DOC_TOOLS" build-index 2>/dev/null
  _bv_make_legacy
  # f has no code_commit; g one this repository does not hold; j a glob ref
  # (a v2 pathspec), which names nothing as a literal path.
  # shellcheck disable=SC2016  # jq program
  _i3_edit '.docs["docs/f.md"].code_commit = null
    | .docs["docs/g.md"].code_commit = "0123456789abcdef0123456789abcdef01234567"
    | .docs["docs/j.md"].code_refs = ["src/*.js"]'
  _i1_commit "legacy index"
  printf 'a2\n' > src/a.js
  _i1_commit a2
  local before cf_before rc=0 out json
  before=$(cat docs/.doc-index.json)
  cf_before=$("$DOC_TOOLS" check-freshness)
  assert_eq "stale|1|src/a.js" "$(_i1_verdict "$cf_before" docs/d.md)" "precondition: the legacy d reads stale, 1 behind"
  out=$("$DOC_TOOLS" upgrade-entries --all 2>&1) || rc=$?
  assert_eq "1" "$rc" "--all with entries it cannot fill: exit 1 (the rest applied)"
  assert_contains "$out" "Upgraded 4 entries (code_oids filled from code_commit; last_verified unchanged):" "reports the upgraded entries"
  assert_contains "$out" "Could not upgrade 4 entries" "…and the ones it could not fill"
  assert_contains "$out" "docs/f.md: no code_commit is recorded" "an entry without code_commit is named"
  assert_contains "$out" "docs/g.md: its code_commit 0123456789abcdef0123456789abcdef01234567 is not a commit in this repository" \
    "a code_commit the repository lacks is named"
  assert_contains "$out" "docs/h.md: code ref 'src/nope.js' is missing at its code_commit" "a ref missing at code_commit is named"
  assert_contains "$out" "refs are literal paths since schema 3" "…with why a glob no longer matches (literal paths)"
  assert_contains "$out" "docs/j.md: code ref 'src/*.js' is missing" "…a glob ref too"
  json=$(cat docs/.doc-index.json)
  local cc
  cc=$(jq -r '.docs["docs/d.md"].code_commit' <<<"$json")
  assert_json_field "$json" '.docs["docs/d.md"].code_oids["src/a.js"]' "$(git rev-parse "$cc:src/a.js")" \
    "a ref's id is its content in code_commit's tree, not HEAD's"
  cc=$(jq -r '.docs["docs/e.md"].code_commit' <<<"$json")
  assert_json_field "$json" '.docs["docs/e.md"].code_oids | "\(.["src/"]) \(.["src/b.js"])"' \
    "$(git rev-parse "$cc:src") $(git rev-parse "$cc:src/b.js")" "a directory ref records its tree, in ref order"
  assert_json_field "$json" '.docs["docs/n.md"].code_oids | tojson' "{}" "an entry without refs gets empty code_oids"
  assert_json_field "$json" '[.docs[] | select(has("code_oids"))] | length' "4" "exactly the fillable entries were written"
  assert_eq "$(jq -c '.docs | map_values(del(.code_oids))' <<<"$before")" "$(jq -c '.docs | map_values(del(.code_oids))' <<<"$json")" \
    "nothing but code_oids changed: last_verified, code_commit, code_refs, every field and key order kept"
  assert_json_field "$json" '.schema_version' "3" "the write stamps schema_version 3"
  # Not a baseline reset: every verdict a commit-model entry had, it keeps
  # under the content model (i, whose ref covers the index, aside: the
  # legacy model saw every index commit as a change to docs/).
  local cf_after
  cf_after=$("$DOC_TOOLS" check-freshness)
  assert_eq "$(_bv_verdicts "$cf_before" | grep -v '^docs/i.md ')" "$(_bv_verdicts "$cf_after" | grep -v '^docs/i.md ')" \
    "every verdict is unchanged (status, commits_behind, code_refs_changed)"
  assert_eq "current|0|" "$(_i1_verdict "$cf_after" docs/i.md)" \
    "a ref covering the doc-index is recorded without it (current, not stale on every index write)"
  # Idempotent: a second run writes nothing.
  cp docs/.doc-index.json docs/.idx.before
  rc=0
  out=$("$DOC_TOOLS" upgrade-entries --all 2>&1) || rc=$?
  assert_eq "1" "$rc" "a re-run still reports the unfillable entries (exit 1)"
  assert_contains "$out" "Upgraded 0 entries" "…and upgrades nothing"
  assert_exit_code 0 "…writing nothing" cmp -s docs/.idx.before docs/.doc-index.json
  rc=0
  out=$("$DOC_TOOLS" upgrade-entries docs/d.md docs/e.md 2>&1) || rc=$?
  assert_eq "0" "$rc" "named entries that have code_oids: exit 0"
  assert_contains "$out" "Unchanged 2 entries (already has code_oids)" "…reported unchanged"
  assert_exit_code 0 "…writing nothing" cmp -s docs/.idx.before docs/.doc-index.json
  # --stdin: doc paths, one per line; an unindexed one is reported (exit 1).
  rc=0
  out=$(printf 'docs/f.md\r\n\ndocs/nope.md\ndocs/d.md\n' | "$DOC_TOOLS" upgrade-entries --stdin 2>&1) || rc=$?
  assert_eq "1" "$rc" "--stdin with an unindexed path and an unfillable entry: exit 1"
  assert_contains "$out" "'docs/nope.md' not found in index" "the unindexed path is named"
  assert_contains "$out" "docs/f.md: no code_commit is recorded" "the unfillable entry is named"
  assert_exit_code 0 "…and nothing was written" cmp -s docs/.idx.before docs/.doc-index.json
  # Usage.
  rc=0
  "$DOC_TOOLS" upgrade-entries >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "no target: exit 2 (usage)"
  rc=0
  "$DOC_TOOLS" upgrade-entries --all docs/d.md >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "--all with a path: exit 2"
  rc=0
  "$DOC_TOOLS" upgrade-entries --all --stdin </dev/null >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "--all with --stdin: exit 2"
  out=$("$DOC_TOOLS" --help 2>&1) || true
  assert_contains "$out" "upgrade-entries <doc_path>... | --stdin < doc paths | --all" "--help lists upgrade-entries"
  rm -f docs/.idx.before
  teardown
}

# The upgrade is batched (one jq pass, one batch-check, one _oid_lookup, one
# write) — and so are the --stdin forms: 500 entries well inside a bound
# that a per-entry process would blow on a slow runner.
test_gh21_gh23_batches_scale() {
  echo "test: GH #21/#23: upgrade-entries --all, set-doc-type --stdin and set-code-refs --stdin on 500 entries"
  setup
  local i
  for i in $(seq 1 25); do printf 'm%s\n' "$i" > "src/m$i.js"; done
  _i1_commit modules
  local head
  head=$(git rev-parse HEAD)
  # 500 pre-v3 entries, two refs each (docs need not exist on disk here).
  # shellcheck disable=SC2016  # jq program
  jq -n --arg cc "$head" '{schema_version: 2, generated_at: "2026-01-01T00:00:00Z",
      docs: ([range(1; 501) as $i | {key: "docs/d\($i).md", value: {content_hash: null,
        code_refs: ["src/m\($i % 25 + 1).js", "src/"], code_commit: $cc, doc_type: "spec",
        replaces: null, superseded_by: null, last_verified: "2026-01-01T00:00:00Z"}}] | from_entries)}' \
    > docs/.doc-index.json
  _i1_commit "legacy index"
  local t0 rc=0 out el1 el2 el3
  t0=$SECONDS
  out=$("$DOC_TOOLS" upgrade-entries --all 2>&1) || rc=$?
  el1=$((SECONDS - t0))
  assert_eq "0" "$rc" "upgrade-entries --all on 500 entries exits 0 (${el1}s; output: ${out:0:200})"
  assert_json_field "$(cat docs/.doc-index.json)" '[.docs[] | select((.code_oids | length) == 2)] | length' "500" "…and fills every one"
  assert_true "…within 60 s (took ${el1}s)" test "$el1" -lt 60
  rc=0
  t0=$SECONDS
  out=$(for i in $(seq 1 500); do printf 'docs/d%s.md\tdesign-spec\n' "$i"; done | "$DOC_TOOLS" set-doc-type --stdin 2>&1) || rc=$?
  el2=$((SECONDS - t0))
  assert_eq "0" "$rc" "set-doc-type --stdin on 500 lines exits 0 (${el2}s)"
  assert_json_field "$(cat docs/.doc-index.json)" '[.docs[] | select(.doc_type == "design-spec")] | length' "500" "…and retypes every one"
  assert_true "…within 60 s (took ${el2}s)" test "$el2" -lt 60
  rc=0
  t0=$SECONDS
  out=$(for i in $(seq 1 500); do printf 'docs/d%s.md\tsrc/m%s.js\n' "$i" "$((i % 25 + 1))"; done | "$DOC_TOOLS" set-code-refs --stdin 2>&1) || rc=$?
  el3=$((SECONDS - t0))
  assert_eq "0" "$rc" "set-code-refs --stdin on 500 lines exits 0 (${el3}s)"
  assert_json_field "$(cat docs/.doc-index.json)" '[.docs[] | select(.code_refs | length == 1)] | length' "500" "…and sets every one"
  assert_true "…within 120 s (took ${el3}s)" test "$el3" -lt 120
  echo "  timing: upgrade-entries ${el1}s, set-doc-type --stdin ${el2}s, set-code-refs --stdin ${el3}s (500 entries)"
  teardown
}

test_gh23_set_doc_type_stdin() {
  echo "test: GH #23: set-doc-type --stdin retypes a batch in one write, all or nothing, exactly as the single form"
  setup
  local k
  for k in a b c; do echo "# $k" > "docs/$k.md"; done
  _i1_commit docs
  printf '%s\n' docs/architecture.md:src/:architecture docs/a.md:src/:spec docs/b.md:src/:plan docs/c.md:src/:spec \
    | "$DOC_TOOLS" build-index 2>/dev/null
  "$DOC_TOOLS" update-index docs/a.md >/dev/null 2>&1
  _i1_commit index
  local single
  single=$(harness_mktemp_d gh23-sdt)
  cp -R . "$single/repo"
  (
    cd "$single/repo" || exit 1
    "$DOC_TOOLS" set-doc-type docs/a.md design-spec >/dev/null 2>&1
    "$DOC_TOOLS" set-doc-type docs/b.md guide >/dev/null 2>&1
  )
  local out rc=0
  out=$(printf 'docs/a.md\tdesign-spec\r\n\n  docs/b.md\t guide \ndocs/c.md\tspec\ndocs/a.md\tdesign-spec\n' \
          | "$DOC_TOOLS" set-doc-type --stdin 2>&1) || rc=$?
  assert_eq "0" "$rc" "set-doc-type --stdin exits 0 (output: ${out:0:300})"
  assert_contains "$out" "Set doc_type of 2 entries:" "reports the batch"
  assert_contains "$out" "  docs/a.md (spec → design-spec)" "…entry by entry, old → new"
  assert_contains "$out" "Unchanged 1 entry (doc_type already 'spec'; nothing written)" "an entry already of its type is unchanged"
  assert_contains "$out" "'docs/a.md' is listed more than once with the same doc_type" "a repeated line is applied once"
  assert_contains "$out" "NOTE: 'docs/a.md' is now a record doc" "…with the record-doc note"
  assert_contains "$out" "NOTE: 'docs/b.md' is now a living doc" "…and the living-doc note"
  assert_eq "$(jq -c '.docs' "$single/repo/docs/.doc-index.json")" "$(jq -c '.docs' docs/.doc-index.json)" \
    "the batch leaves exactly the index the single form leaves"
  # All or nothing: every problem is reported, and nothing is written.
  cp docs/.doc-index.json docs/.idx.before
  rc=0
  out=$(printf 'docs/c.md\tguide\ndocs/nope.md\tplan\ndocs/architecture.md\tdesign_spec\n%s\ndocs/b.md\tplan\ndocs/b.md\tissue\ndocs/c.md\t\n' \
          "docs/a.md guide" | "$DOC_TOOLS" set-doc-type --stdin 2>&1) || rc=$?
  assert_eq "1" "$rc" "a batch with bad lines exits 1"
  assert_exit_code 0 "…and writes nothing, not even its good line" cmp -s docs/.idx.before docs/.doc-index.json
  assert_contains "$out" "'docs/nope.md' not found in index" "an unindexed doc is reported"
  assert_contains "$out" "unknown doc_type 'design_spec' for 'docs/architecture.md'" "an unknown type is reported"
  assert_contains "$out" "line 4" "a line without a TAB is reported by number"
  assert_contains "$out" "'docs/b.md' is listed more than once with different doc_types" "a doc given two types is reported"
  assert_contains "$out" "nothing written" "…and the batch is refused as a whole"
  # An empty batch is a no-op; --stdin takes no arguments.
  rc=0
  out=$("$DOC_TOOLS" set-doc-type --stdin </dev/null 2>&1) || rc=$?
  assert_eq "0" "$rc" "an empty batch exits 0"
  assert_exit_code 0 "…and writes nothing" cmp -s docs/.idx.before docs/.doc-index.json
  rc=0
  "$DOC_TOOLS" set-doc-type --stdin docs/a.md plan </dev/null >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "--stdin with arguments is a usage error"
  rm -f docs/.idx.before
  teardown
}

test_gh23_set_code_refs_stdin() {
  echo "test: GH #23: set-code-refs --stdin sets a batch in one write (TAB lines, or --null records), all or nothing"
  setup
  local k
  printf 'a1\n' > src/a.js
  printf 'b1\n' > src/b.js
  mkdir -p "src/x,y"
  printf 'c1\n' > "src/x,y/c.js"
  for k in d e f g; do echo "# $k" > "docs/$k.md"; done
  _i1_commit "docs written"
  printf 'b2\n' > src/b.js
  _i1_commit b2
  printf '%s\n' docs/d.md:src/a.js:guide docs/e.md:src/a.js,src/b.js:guide docs/f.md:src/:guide \
    docs/g.md:src/a.js:guide | "$DOC_TOOLS" build-index 2>/dev/null
  # e and f pre-v3 entries (a kept ref keeps what code_commit recorded).
  # shellcheck disable=SC2016  # jq program
  _i3_edit --arg ab "$(git rev-list -1 HEAD -- src/a.js src/b.js)" --arg s "$(git rev-list -1 HEAD -- src/)" '
    .docs["docs/e.md"] |= (del(.code_oids) | .code_commit = $ab | .last_verified = "2026-01-01T00:00:00Z")
    | .docs["docs/f.md"] |= (del(.code_oids) | .code_commit = $s | .last_verified = "2026-01-01T00:00:00Z")'
  "$DOC_TOOLS" update-index docs/d.md >/dev/null 2>&1
  _i1_commit index
  printf 'a2\n' > src/a.js
  _i1_commit a2
  local single
  single=$(harness_mktemp_d gh23-scr)
  cp -R . "$single/repo"
  (
    cd "$single/repo" || exit 1
    "$DOC_TOOLS" set-code-refs docs/d.md --refs src/a.js,src/b.js >/dev/null 2>&1
    "$DOC_TOOLS" set-code-refs docs/e.md --refs src/b.js,src/index.js >/dev/null 2>&1
    "$DOC_TOOLS" set-code-refs docs/f.md --refs ./src >/dev/null 2>&1
    "$DOC_TOOLS" set-code-refs docs/g.md --refs '' >/dev/null 2>&1
  )
  local out rc=0 json
  out=$(printf 'docs/d.md\tsrc/a.js, src/b.js\r\n\ndocs/e.md\tsrc/b.js,src/index.js\ndocs/f.md\t./src\ndocs/g.md\t\n' \
          | "$DOC_TOOLS" set-code-refs --stdin 2>&1) || rc=$?
  assert_eq "0" "$rc" "set-code-refs --stdin exits 0 (output: ${out:0:300})"
  assert_contains "$out" "Set code_refs of 3 entries:" "reports the entries it set"
  assert_contains "$out" "Unchanged 1 entry (code_refs already as given; nothing written)" "…and the one already as given"
  json=$(cat docs/.doc-index.json)
  assert_eq "$(jq -c '.docs' "$single/repo/docs/.doc-index.json")" "$(jq -c '.docs' <<<"$json")" \
    "the batch leaves exactly the index the single form leaves (kept refs, new refs, code_commit, positions)"
  assert_json_field "$json" '.docs["docs/e.md"].last_verified' "2026-01-01T00:00:00Z" "last_verified is untouched"
  # --null: records "<doc>\0<ref>\0...\0\0", each ref taken whole (a ',' in a path).
  rc=0
  out=$(printf 'docs/d.md\0src/x,y/c.js\0src/a.js\0\0docs/g.md\0src/x,y\0\0' \
          | "$DOC_TOOLS" set-code-refs --stdin --null 2>&1) || rc=$?
  assert_eq "0" "$rc" "--stdin --null exits 0 (output: ${out:0:300})"
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/d.md"].code_refs | join("|")' "src/x,y/c.js|src/a.js" "a ref holding ',' is stored whole"
  assert_json_field "$json" '.docs["docs/d.md"].code_oids["src/x,y/c.js"]' "$(git rev-parse 'HEAD:src/x,y/c.js')" "…and looked up whole"
  assert_json_field "$json" '.docs["docs/g.md"].code_oids["src/x,y"]' "$(git rev-parse 'HEAD:src/x,y')" "…a directory too"
  # All or nothing: every problem is reported, and nothing is written.
  cp docs/.doc-index.json docs/.idx.before
  rc=0
  out=$(printf 'docs/d.md\tsrc/b.js\ndocs/nope.md\tsrc/a.js\ndocs/e.md\t-x\n%s\ndocs/f.md\tsrc/a.js\ndocs/f.md\tsrc/b.js\n' \
          "docs/g.md src/a.js" | "$DOC_TOOLS" set-code-refs --stdin 2>&1) || rc=$?
  assert_eq "1" "$rc" "a batch with bad lines exits 1"
  assert_exit_code 0 "…and writes nothing, not even its good line" cmp -s docs/.idx.before docs/.doc-index.json
  assert_contains "$out" "'docs/nope.md' not found in index" "an unindexed doc is reported"
  assert_contains "$out" "starts with '-'" "a ref that cannot be a key is reported"
  assert_contains "$out" "line 3" "…by line number"
  assert_contains "$out" "line 4" "a line without a TAB is reported by number"
  assert_contains "$out" "'docs/f.md' is listed more than once with different refs" "a doc given two ref lists is reported"
  rc=0
  out=$(printf 'docs/d.md\0src/a.js\0' | "$DOC_TOOLS" set-code-refs --stdin --null 2>&1) || rc=$?
  assert_eq "1" "$rc" "an unterminated --null record exits 1"
  assert_contains "$out" "record 1 is not terminated" "…saying so"
  assert_exit_code 0 "…writing nothing" cmp -s docs/.idx.before docs/.doc-index.json
  # Usage.
  rc=0
  "$DOC_TOOLS" set-code-refs --stdin docs/d.md </dev/null >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "--stdin with a path is a usage error"
  rc=0
  "$DOC_TOOLS" set-code-refs --stdin --refs src/a.js </dev/null >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "--stdin with --refs is a usage error"
  rc=0
  "$DOC_TOOLS" set-code-refs docs/d.md --refs src/a.js --null >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "--null without --stdin is a usage error"
  rc=0
  out=$("$DOC_TOOLS" set-code-refs --stdin </dev/null 2>&1) || rc=$?
  assert_eq "0" "$rc" "an empty batch exits 0"
  assert_exit_code 0 "…and writes nothing" cmp -s docs/.idx.before docs/.doc-index.json
  rm -f docs/.idx.before
  teardown
}

# --- Writing verbs (writing check | range | ceilings | counts | anchors) ---
#
# The writing engine is Python (scripts/writing/). doc-tools.sh only finds an
# interpreter of 3.9 or later and execs it, so Python parses its own command
# line and its exit status (0 clean, 1 findings, 2 unusable) is the verb's; 3
# means the verb could not run here.

# 0 when the interpreter the verbs use, ${DOC_SUPERPOWERS_PYTHON:-python3}, is
# 3.9 or later. The harness unsets the variable, so that is python3 on PATH
# unless a test sets it. Without one, the tests that run the engine skip,
# loudly (check-ci.sh's writing check fails on such a host).
_writing_python_ok() {
  "${DOC_SUPERPOWERS_PYTHON:-python3}" -I -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' >/dev/null 2>&1
}

# One sentence of 49 words: over the terse limit (35) and the full one (40).
_WRITING_LONG='On the first working day of each month the archive worker opens every closed ticket in the old tracker, copies its comments and attachments into the new tracker, links the copy back to its source, and then leaves a short note for whoever owned it so nobody searches twice.'

test_writing_verbs_run_the_engine() {
  echo "test: writing check, range, ceilings, counts and anchors run the engine; its exit status (0 clean, 1 findings) is the verb's"
  if ! _writing_python_ok; then
    record_skip "writing verbs: no python3 3.9 or later on PATH"
    return 0
  fi
  setup
  local out rc ver
  mkdir -p docs/plans docs/guides docs/writing
  printf '# Plan\n\nThe loader reads the file once.\n' > docs/plans/clean.md
  printf '# Guide\n\nStart with the plan.\n' > docs/guides/g.md
  printf '# Rewrite\n\nSee [the guide](../guides/g.md) first.\n' > docs/plans/rewrite.md
  git add -A && git commit -qm "plans"

  # check: files, standard input, the engine's own options
  rc=0
  out=$("$DOC_TOOLS" writing check docs/plans/clean.md 2>&1) || rc=$?
  assert_eq "0" "$rc" "check: a clean file exits 0"
  printf '# Plan\n\n%s\n' "$_WRITING_LONG" > docs/plans/long.md
  rc=0
  out=$("$DOC_TOOLS" writing check docs/plans/long.md 2>&1) || rc=$?
  assert_eq "1" "$rc" "check: a long sentence exits 1"
  assert_contains "$out" "docs/plans/long.md:3: long-sentence" "…naming the file, the line and the rule"
  rc=0
  out=$("$DOC_TOOLS" writing check --format json docs/plans/long.md 2>&1) || rc=$?
  assert_eq "1" "$rc" "check --format json: exits 1 too"
  assert_json_field "$out" '.[0].rule' "long-sentence" "…and the option reached the engine (a JSON list of findings)"
  rc=0
  out=$(printf '%s\n' "$_WRITING_LONG" | "$DOC_TOOLS" writing check --profile terse - 2>&1) || rc=$?
  assert_eq "1" "$rc" "check -: standard input reaches the engine"
  assert_contains "$out" "long-sentence" "…and is judged"

  # range
  git add -A && git commit -qm "a long plan"
  rc=0
  out=$("$DOC_TOOLS" writing range HEAD~1...HEAD 2>&1) || rc=$?
  assert_eq "1" "$rc" "range: the sentence the last commit added exits 1"
  assert_contains "$out" "long-sentence" "…naming the rule"
  rc=0
  out=$("$DOC_TOOLS" writing range HEAD 2>&1) || rc=$?
  assert_eq "0" "$rc" "range: a head that gained nothing over its base exits 0"

  # counts: reports, and gates nothing
  rc=0
  out=$("$DOC_TOOLS" writing counts --format json 2>&1) || rc=$?
  assert_eq "0" "$rc" "counts: exits 0 with a finding in the tree"
  assert_json_field "$out" '[.folders[] | select(.folder == "docs/plans") | .findings] | first' "1" "…and counts it under docs/plans"
  ver=$(jq -r '.counting_version' <<<"$out")

  # ceilings: a count at its ceiling, then over it
  printf '{"counting_version": %s, "paths": {"docs/plans": 1}}\n' "$ver" > docs/writing/ceilings.json
  git add -A && git commit -qm "ceiling 1"
  rc=0
  out=$("$DOC_TOOLS" writing ceilings --base HEAD 2>&1) || rc=$?
  assert_eq "0" "$rc" "ceilings: a count at its ceiling exits 0"
  printf '{"counting_version": %s, "paths": {"docs/plans": 0}}\n' "$ver" > docs/writing/ceilings.json
  git add -A && git commit -qm "ceiling 0"
  rc=0
  out=$("$DOC_TOOLS" writing ceilings --base HEAD 2>&1) || rc=$?
  assert_eq "1" "$rc" "ceilings: a count over its ceiling exits 1"
  assert_contains "$out" "above its ceiling" "…and says so"

  # anchors: its arguments are the engine's own (--base, no subcommand word)
  rc=0
  out=$("$DOC_TOOLS" writing anchors --base HEAD docs/plans/rewrite.md 2>&1) || rc=$?
  assert_eq "0" "$rc" "anchors: an unchanged file exits 0"
  printf '# Rewrite\n\nSee the guide first.\n' > docs/plans/rewrite.md
  rc=0
  out=$("$DOC_TOOLS" writing anchors --base HEAD docs/plans/rewrite.md 2>&1) || rc=$?
  assert_eq "1" "$rc" "anchors: a rewrite that dropped a link exits 1"
  assert_contains "$out" "link-target" "…naming the lost anchor"

  # needs: none — no repository, no jq
  local nogit
  nogit=$(harness_mktemp_d writing-nogit)
  rc=0
  out=$(cd "$nogit" && printf 'The loader reads the file once.\n' | GIT_CEILING_DIRECTORIES="$SUITE_TMP" "$DOC_TOOLS" writing check --profile terse - 2>&1) || rc=$?
  assert_eq "0" "$rc" "check - runs outside a git work tree"
  teardown
}

test_writing_help_comes_from_the_verb_table() {
  echo "test: writing --help lists the five verbs; writing <verb> --help prints that row's help, needing no interpreter; a bare or unknown writing verb exits 2"
  setup
  local out rc v
  rc=0
  out=$("$DOC_TOOLS" writing --help 2>&1) || rc=$?
  assert_eq "0" "$rc" "writing --help exits 0"
  for v in check range ceilings counts anchors; do
    assert_contains "$out" "Usage: doc-tools.sh writing $v" "writing --help lists '$v'"
  done
  for v in check range ceilings counts anchors; do
    rc=0
    out=$(DOC_SUPERPOWERS_PYTHON="$TEST_DIR/no-such-python" "$DOC_TOOLS" writing "$v" --help 2>&1) || rc=$?
    assert_eq "0" "$rc" "writing $v --help exits 0 with no interpreter"
    assert_contains "$out" "Usage: doc-tools.sh writing $v" "…and prints the verb's row"
    assert_not_contains "$out" "usage: writing $v" "…not the engine's own usage"
  done
  rc=0
  out=$("$DOC_TOOLS" writing check --profile terse docs/architecture.md --help 2>&1) || rc=$?
  assert_eq "0" "$rc" "--help after other arguments still wins"
  assert_contains "$out" "Usage: doc-tools.sh writing check" "…printing the row"
  out=$("$DOC_TOOLS" --help 2>&1) || true
  assert_contains "$out" "writing check" "the full usage lists the verbs too"
  rc=0
  out=$("$DOC_TOOLS" writing 2>&1) || rc=$?
  assert_eq "2" "$rc" "a bare 'writing' exits 2"
  assert_contains "$out" "needs a subcommand" "…saying why"
  rc=0
  out=$("$DOC_TOOLS" writing nope 2>&1) || rc=$?
  assert_eq "2" "$rc" "an unknown writing verb exits 2"
  assert_contains "$out" "unknown subcommand 'writing nope'" "…naming it"
  teardown
}

test_writing_needs_python_39() {
  echo "test: an older or missing interpreter (DOC_SUPERPOWERS_PYTHON) skips every writing verb: exit 3, one line on stderr, nothing on stdout"
  setup
  local old missing out rc v want="writing: skipped (needs python3 3.9 or later)" err
  old="$TEST_DIR/python-3.8"
  printf '#!/bin/sh\necho 3.8\nexit 1\n' > "$old"
  chmod +x "$old"
  missing="$TEST_DIR/no-such-python"
  err=$(harness_mktemp writing-stderr)
  for v in check range ceilings counts anchors; do
    rc=0
    out=$(DOC_SUPERPOWERS_PYTHON="$old" "$DOC_TOOLS" writing "$v" docs/architecture.md 2>"$err") || rc=$?
    assert_eq "3||$want" "$rc|$out|$(cat "$err")" "writing $v with a python that is too old: exit 3, the skip line"
    rc=0
    out=$(DOC_SUPERPOWERS_PYTHON="$missing" "$DOC_TOOLS" writing "$v" docs/architecture.md 2>"$err") || rc=$?
    assert_eq "3||$want" "$rc|$out|$(cat "$err")" "writing $v with no such interpreter: the same"
  done
  teardown
}

test_writing_execs_the_engine_isolated() {
  echo "test: writing execs <python> -I -B -X utf8 <scripts>/writing/<lint.py <verb> | anchors.py> with the arguments as given; the engine's exit status is the verb's"
  setup
  local py argv rc
  py="$TEST_DIR/python-recorder"
  argv=$(harness_mktemp writing-argv)
  cat > "$py" <<'PY'
#!/bin/sh
# The version probe (-I -c …) passes; any other call records its arguments
# and exits 7.
if [ "$1" = -I ] && [ "$2" = -c ]; then exit 0; fi
printf '%s\n' "$@" > "$WRITING_ARGV"
exit 7
PY
  chmod +x "$py"
  rc=0
  WRITING_ARGV="$argv" DOC_SUPERPOWERS_PYTHON="$py" "$DOC_TOOLS" writing check --format json "docs/a b.md" || rc=$?
  assert_eq "7" "$rc" "the engine's exit status reaches the caller (exec, not a wrapper)"
  assert_eq "$(printf '%s\n' -I -B -X utf8 "$SCRIPT_DIR/writing/lint.py" check --format json "docs/a b.md")" "$(cat "$argv")" \
    "check: isolated, no bytecode, UTF-8, lint.py <verb> then the arguments untouched"
  rc=0
  WRITING_ARGV="$argv" DOC_SUPERPOWERS_PYTHON="$py" "$DOC_TOOLS" writing counts || rc=$?
  assert_eq "$(printf '%s\n' -I -B -X utf8 "$SCRIPT_DIR/writing/lint.py" counts)" "$(cat "$argv")" \
    "counts: with no arguments, the verb word is the last"
  rc=0
  WRITING_ARGV="$argv" DOC_SUPERPOWERS_PYTHON="$py" "$DOC_TOOLS" writing anchors --base HEAD~2 docs/a.md || rc=$?
  assert_eq "$(printf '%s\n' -I -B -X utf8 "$SCRIPT_DIR/writing/anchors.py" --base HEAD~2 docs/a.md)" "$(cat "$argv")" \
    "anchors: anchors.py takes no verb word"
  teardown
}

test_writing_skipped_where_the_engine_is_not_beside_doc_tools() {
  echo "test: a vendored doc-tools.sh has no scripts/writing/ beside it: every writing verb exits 3 with one line, the help still prints"
  setup
  local vend rc out v want="writing: skipped (no scripts/writing/ beside doc-tools.sh)" err
  vend=$(harness_mktemp_d writing-vendored)
  err=$(harness_mktemp writing-stderr)
  rc=0
  "$DOC_TOOLS" tools install --dest "$vend" >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "precondition: tools install --dest <dir> exits 0"
  assert_true "…and vendors doc-tools.sh alone" test -f "$vend/doc-tools.sh" -a ! -e "$vend/writing"
  printf '#!/bin/sh\nexec "%s" "%s" "$@"\n' "$BASH_BIN" "$vend/doc-tools.sh" > "$vend/run"
  chmod +x "$vend/run"
  for v in check range ceilings counts anchors; do
    rc=0
    out=$("$vend/run" writing "$v" docs/architecture.md 2>"$err") || rc=$?
    assert_eq "3||$want" "$rc|$out|$(cat "$err")" "vendored: writing $v exits 3 with the skip line"
  done
  rc=0
  out=$("$vend/run" writing check --help 2>&1) || rc=$?
  assert_eq "0" "$rc" "vendored: writing check --help exits 0"
  assert_contains "$out" "Usage: doc-tools.sh writing check" "…and prints the row"
  teardown
}

test_writing_verbs_write_no_bytecode() {
  echo "test: the writing verbs leave no __pycache__ in the plugin tree (python runs with -B)"
  if ! _writing_python_ok; then
    record_skip "writing bytecode check: no python3 3.9 or later on PATH"
    return 0
  fi
  setup
  # A copy of the plugin tree the verbs need, so the answer does not depend on
  # what the checkout's own writing/ already holds.
  local tree runner v
  tree=$(harness_mktemp_d writing-tree)
  mkdir "$tree/writing"
  cp "$SCRIPT_DIR/doc-tools.sh" "$tree/"
  cp "$SCRIPT_DIR"/writing/*.py "$SCRIPT_DIR"/writing/*.json "$tree/writing/"
  runner="$tree/run"
  printf '#!/bin/sh\nexec "%s" "%s" "$@"\n' "$BASH_BIN" "$tree/doc-tools.sh" > "$runner"
  chmod +x "$runner"
  mkdir -p docs/plans
  printf '# Plan\n\nThe loader reads the file once.\n' > docs/plans/clean.md
  git add -A && git commit -qm "plan"
  # The control: without -B the same engine does write bytecode here.
  "${DOC_SUPERPOWERS_PYTHON:-python3}" -I -X utf8 "$tree/writing/lint.py" check docs/plans/clean.md >/dev/null 2>&1 || true
  assert_true "control: python writes bytecode into the tree when -B is absent" test -d "$tree/writing/__pycache__"
  rm -rf "$tree/writing/__pycache__"
  "$runner" writing check docs/plans/clean.md >/dev/null 2>&1 || true
  "$runner" writing range HEAD >/dev/null 2>&1 || true
  "$runner" writing counts >/dev/null 2>&1 || true
  "$runner" writing ceilings --base HEAD >/dev/null 2>&1 || true
  "$runner" writing anchors --base HEAD docs/plans/clean.md >/dev/null 2>&1 || true
  v=$(find "$tree/writing" -name __pycache__)
  assert_eq "" "$v" "after check, range, counts, ceilings and anchors: no __pycache__ under writing/"
  teardown
}

# --- Diagram verbs (diagram list | render | install-browser) ---
#
# The renderer is Node (scripts/diagram/): its packages are pinned by
# package.json and package-lock.json and installed into a cache outside the
# repository, never committed. doc-tools.sh finds the blocks, the cache and a
# browser, and moves each PNG in only when its render succeeded.

_DG_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

test_diagram_packages_are_pinned() {
  echo "test: diagram: package.json and its lock pin mermaid 12.3.0, layout-elk 1.0.2 and puppeteer-core 25.17.0 exactly, dompurify overridden to 3.5.1, Node 22.12 or later; no node_modules is tracked"
  local pkg="$SCRIPT_DIR/diagram/package.json" lock="$SCRIPT_DIR/diagram/package-lock.json" name want tracked
  assert_file_exists "$pkg" "scripts/diagram/package.json exists"
  assert_file_exists "$lock" "scripts/diagram/package-lock.json exists"
  [ -f "$pkg" ] && [ -f "$lock" ] || return 0
  for name in mermaid@12.3.0 @mermaid-js/layout-elk@1.0.2 puppeteer-core@25.17.0; do
    want="${name##*@}"
    name="${name%@*}"
    assert_eq "$want" "$(jq -r --arg n "$name" '.dependencies[$n]' "$pkg")" "package.json pins $name to exactly $want"
    assert_eq "$want" "$(jq -r --arg n "$name" '.packages[""].dependencies[$n]' "$lock")" "the lock's root pins $name to exactly $want"
    assert_eq "$want" "$(jq -r --arg n "node_modules/$name" '.packages[$n].version' "$lock")" "the lock installs $name $want"
  done
  assert_eq "3.2.7" "$(jq -r '.packages["node_modules/@puppeteer/browsers"].version' "$lock")" "the lock installs @puppeteer/browsers 3.2.7 (install-browser uses it)"
  assert_eq ">=22.12.0" "$(jq -r '.engines.node' "$pkg")" "package.json names Node 22.12 or later"
  # The security alerts this pin set closed: none of these may come back.
  assert_eq "" "$(jq -r '.packages | keys[] | select(test("(^|/)(basic-ftp|extract-zip)$"))' "$lock")" "the lock installs no basic-ftp and no extract-zip"
  # GHSA-hrxw-jjj6-2g2j: mermaid 12.3.0 accepts any dompurify ^3.4.17, so an
  # exact override holds it at a patched release (3.5.0 or later).
  assert_eq "3.5.1" "$(jq -r '.overrides.dompurify' "$pkg")" "package.json overrides dompurify to exactly 3.5.1"
  assert_eq "3.5.1" "$(jq -r '.packages["node_modules/dompurify"].version' "$lock")" "the lock installs dompurify 3.5.1"
  assert_eq "1" "$(jq '[.packages | keys[] | select(test("(^|/)node_modules/dompurify$"))] | length' "$lock")" "the lock installs one dompurify, no nested older copy"
  assert_eq "0" "$(jq '[.packages | to_entries[] | select(.key != "") | select((.value.resolved // "" | startswith("https://registry.npmjs.org/") | not) or (.value.integrity == null))] | length' "$lock")" "every locked package resolves from registry.npmjs.org with an integrity hash"
  assert_eq "3" "$(jq -r '.lockfileVersion' "$lock")" "the lock is lockfileVersion 3 (npm 7 or later reads it)"
  assert_eq "0" "$(jq '[.dependencies | to_entries[] | select(.value | test("^[0-9]+\\.[0-9]+\\.[0-9]+$") | not)] | length' "$pkg")" "every dependency is an exact version, never a range"
  assert_eq "0" "$(jq '[(.overrides // {}) | to_entries[] | select(.value | test("^[0-9]+\\.[0-9]+\\.[0-9]+$") | not)] | length' "$pkg")" "every override is an exact version, never a range"
  if git -C "$_DG_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    tracked=$(git -C "$_DG_ROOT" ls-files -- 'scripts/diagram' | grep -c 'node_modules' || true)
    assert_eq "0" "$tracked" "git tracks no node_modules under scripts/diagram/"
    assert_true "git ignores scripts/diagram/node_modules/" git -C "$_DG_ROOT" check-ignore -q scripts/diagram/node_modules/x
  else
    record_skip "diagram packages: the plugin is not a git checkout, so what git tracks cannot be checked"
  fi
}

# _dg_doc <path> <image-link|-> <mermaid source…>: a doc holding one block in
# the slot the skill writes — the image link, then <details>, the summary
# line and the mermaid fence. "-" writes no image link.
_dg_doc() {
  local path="$1" link="$2"
  shift 2
  mkdir -p "$(dirname "$path")"
  {
    printf '# %s\n\nSome prose.\n\n' "$(basename "$path" .md)"
    if [ "$link" != - ]; then printf '![Diagram](%s)\n\n' "$link"; fi
    printf '<details>\n<summary>Mermaid source</summary>\n\n```mermaid\n'
    printf '%s\n' "$@"
    printf '```\n\n</details>\n'
  } >> "$path"
}

test_diagram_list_finds_blocks_and_targets() {
  echo "test: diagram list prints each Mermaid source block under docs/ as JSON: the doc, the fence's line, the PNG of the image link above it, and whether it asks for ELK"
  setup
  local out rc
  _dg_doc docs/architecture/overview.md diagrams/c4-context.png 'flowchart LR' '  A --> B'
  _dg_doc docs/architecture/overview.md ./diagrams/../diagrams/second.png 'sequenceDiagram' '  A->>B: hi'
  _dg_doc docs/workflows/flow.md diagrams/flow.png '---' 'config:' '  layout: elk' '---' 'flowchart LR' '  A --> B'
  _dg_doc docs/workflows/init.md diagrams/init.png '%%{init: {"layout": "elk"}}%%' 'flowchart TD' '  A --> B'
  _dg_doc docs/workflows/none.md - 'flowchart LR' '  A --> B'
  # Not blocks: the slot shown inside another fence, and a bare mermaid fence.
  mkdir -p docs/plans
  printf '# Plan\n\n````markdown\n![X](diagrams/x.png)\n\n<details>\n<summary>Mermaid source</summary>\n\n```mermaid\nflowchart LR\n  A --> B\n```\n\n</details>\n````\n' > docs/plans/example.md
  printf '# Bare\n\n```mermaid\nflowchart LR\n  A --> B\n```\n' > docs/guides.md
  rc=0
  out=$("$DOC_TOOLS" diagram list 2>&1) || rc=$?
  assert_eq "0" "$rc" "diagram list exits 0"
  assert_eq "5" "$(jq 'length' <<<"$out" 2>/dev/null)" "five blocks: the fenced example and the bare fence are not blocks"
  assert_eq '{"doc":"docs/architecture/overview.md","line":10,"png":"docs/architecture/diagrams/c4-context.png","elk":false}' \
    "$(jq -c '.[0]' <<<"$out" 2>/dev/null)" "the first block: doc, the mermaid fence's line, the PNG beside the doc"
  assert_eq '{"doc":"docs/architecture/overview.md","line":25,"png":"docs/architecture/diagrams/second.png","elk":false}' \
    "$(jq -c '.[1]' <<<"$out" 2>/dev/null)" "a second block in the same doc; ./ and .. in the link are resolved"
  assert_eq 'docs/workflows/flow.md|docs/workflows/diagrams/flow.png|true' \
    "$(jq -r '.[2] | "\(.doc)|\(.png)|\(.elk)"' <<<"$out" 2>/dev/null)" "layout: elk in the front matter asks for ELK"
  assert_eq 'docs/workflows/init.md|true' \
    "$(jq -r '.[3] | "\(.doc)|\(.elk)"' <<<"$out" 2>/dev/null)" "an init directive with layout elk asks for ELK"
  assert_eq 'docs/workflows/none.md|null' \
    "$(jq -r '.[4] | "\(.doc)|\(.png)"' <<<"$out" 2>/dev/null)" "a block with no image link above it has no PNG (null)"

  rc=0
  out=$("$DOC_TOOLS" diagram list docs/workflows/flow.md docs/architecture/overview.md 2>&1) || rc=$?
  assert_eq "0" "$rc" "diagram list <doc>… exits 0"
  assert_eq 'docs/workflows/flow.md docs/architecture/overview.md docs/architecture/overview.md' \
    "$(jq -r '[.[].doc] | join(" ")' <<<"$out" 2>/dev/null)" "…and lists the named docs only, in the order named"

  rc=0
  out=$("$DOC_TOOLS" diagram list docs/guides.md 2>&1) || rc=$?
  assert_eq "0|[]" "$rc|$(jq -c . <<<"$out" 2>/dev/null)" "a named doc with no block lists nothing, exit 0"

  # A link that leaves the repository, or names another site, has no PNG.
  _dg_doc docs/out.md ../../elsewhere.png 'flowchart LR' '  A --> B'
  _dg_doc docs/out.md 'https://example.com/x.png' 'flowchart LR' '  A --> B'
  rc=0
  out=$("$DOC_TOOLS" diagram list docs/out.md 2>&1) || rc=$?
  assert_eq "0|null null" "$rc|$(jq -r '[.[].png | tostring] | join(" ")' <<<"$out" 2>/dev/null)" "a link outside the repository or to a URL has no PNG"
  teardown
}

# CommonMark's fence rules: a backtick fence's info string holds no backtick,
# so a line whose backticks open and close on it is inline code, not a fence.
# A tilde fence's info string may hold anything, so "~~~foo~~~" opens one.
test_diagram_list_reads_fences_as_commonmark_does() {
  echo "test: diagram list: a line of inline code in backticks opens no fence, so the slot after it is found; a tilde line with text after it opens one"
  setup
  local out rc
  mkdir -p docs
  printf '# Inline\n\n```foo``` is inline code, not a fence.\n\n' > docs/inline.md
  _dg_doc docs/inline.md diagrams/inline.png 'flowchart LR' '  A --> B'
  printf '# Backtick later\n\n```js and `x` later\n\n' > docs/inline2.md
  _dg_doc docs/inline2.md diagrams/inline2.png 'flowchart LR' '  A --> B'
  # A tilde fence with a tilde in its info string: the slot inside it is an
  # example, not a block; the one after its closing fence is a block.
  printf '# Tilde\n\n~~~foo~~~\n' > docs/tilde.md
  _dg_doc docs/tilde.md diagrams/inside.png 'flowchart LR' '  A --> B'
  printf '~~~\n\n' >> docs/tilde.md
  _dg_doc docs/tilde.md diagrams/after.png 'flowchart LR' '  A --> B'
  rc=0
  out=$("$DOC_TOOLS" diagram list docs/inline.md docs/inline2.md docs/tilde.md 2>&1) || rc=$?
  assert_eq "0" "$rc" "diagram list exits 0"
  out=$(jq -c '.[]' <<<"$out" 2>&1)
  assert_contains "$out" '"png":"docs/diagrams/inline.png"' "a slot after a line of inline code (\`\`\`foo\`\`\`) is found"
  assert_contains "$out" '"png":"docs/diagrams/inline2.png"' "…and after a line whose would-be info string holds a backtick further on"
  assert_not_contains "$out" '"png":"docs/diagrams/inside.png"' "a slot inside a ~~~foo~~~ fence is not a block"
  assert_contains "$out" '"png":"docs/diagrams/after.png"' "…and the slot after that fence closes is one"
  teardown
}

# Blocks list must never skip silently: a slot whose mermaid fence is never
# closed is listed, flagged unterminated (render fails it, naming it), and a
# <details> tag with attributes opens a slot as a bare one does.
test_diagram_list_skips_no_block_silently() {
  echo "test: diagram list: a mermaid fence never closed is listed as unterminated and render fails it, naming doc and line; <details open> opens a slot"
  setup
  local out rc
  _dg_doc docs/a.md diagrams/a.png 'flowchart LR' '  A --> B'
  { printf '![D](diagrams/open.png)\n\n<details open>\n<summary>Mermaid source</summary>\n\n```mermaid\nflowchart LR\n  C --> D\n```\n\n</details>\n'
    printf '\n![D](diagrams/tab.png)\n\n<details\tclass="x">\n<summary>Mermaid source</summary>\n\n```mermaid\nflowchart LR\n  C --> D\n```\n\n</details>\n'
    printf '\n![D](diagrams/no.png)\n\n<detailsx>\n<summary>Mermaid source</summary>\n\n```mermaid\nflowchart LR\n  C --> D\n```\n\n</detailsx>\n'
  } >> docs/a.md
  printf '# U\n\n![D](diagrams/u.png)\n\n<details>\n<summary>Mermaid source</summary>\n\n```mermaid\nflowchart LR\n  A --> B\n' > docs/u.md
  rc=0
  out=$("$DOC_TOOLS" diagram list docs/a.md docs/u.md 2>&1) || rc=$?
  assert_eq "0" "$rc" "diagram list exits 0"
  assert_eq "docs/diagrams/a.png docs/diagrams/open.png docs/diagrams/tab.png docs/diagrams/u.png" \
    "$(jq -r '[.[].png] | join(" ")' <<<"$out" 2>/dev/null)" "<details open> and <details<tab>class> open a slot; <detailsx> does not; the unclosed block is listed"
  assert_eq '{"doc":"docs/u.md","line":8,"png":"docs/diagrams/u.png","elk":false,"unterminated":true}' \
    "$(jq -c '.[3]' <<<"$out" 2>/dev/null)" "the block whose fence is never closed is flagged unterminated"
  assert_eq "null" "$(jq -c '.[0].unterminated' <<<"$out" 2>/dev/null)" "…and a closed one carries no flag"

  _dg_stubs
  mkdir -p docs/diagrams
  printf 'old u' > docs/diagrams/u.png
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render docs/a.md docs/u.md 2>&1) || rc=$?
  assert_eq "1" "$rc" "render: an unterminated block exits 1"
  assert_contains "$out" "FAILED docs/u.md:8" "…naming its doc and line"
  assert_contains "$out" "never closed" "…and what is wrong"
  assert_eq "old u" "$(cat docs/diagrams/u.png)" "…its old PNG kept"
  assert_contains "$out" "rendered docs/diagrams/open.png" "…while the other blocks render"
  assert_contains "$out" "3 rendered, 1 failed" "…and the summary counts it"
  _dg_stubs_off
  teardown
}

# The image link is the slot's only when nothing but blank lines stands
# between it and <details>: a fence between them (opened and closed) ends it.
test_diagram_list_takes_no_link_across_a_fence() {
  echo "test: diagram list: an image link above another fence is not the PNG of a slot below that fence"
  setup
  local out rc
  printf '# F\n\n![X](diagrams/x.png)\n\n```sh\necho hi\n```\n\n<details>\n<summary>Mermaid source</summary>\n\n```mermaid\nflowchart LR\n  A --> B\n```\n\n</details>\n' > docs/f.md
  printf '# G\n\n![Y](diagrams/y.png)\n```sh\n```\n<details>\n<summary>Mermaid source</summary>\n\n```mermaid\nflowchart LR\n  A --> B\n```\n\n</details>\n' > docs/g.md
  rc=0
  out=$("$DOC_TOOLS" diagram list docs/f.md docs/g.md 2>&1) || rc=$?
  assert_eq "0|null null" "$rc|$(jq -r '[.[].png | tostring] | join(" ")' <<<"$out" 2>/dev/null)" \
    "a fence between the image link and <details> leaves the slot with no PNG"
  teardown
}

test_diagram_list_finds_elk_nested_in_front_matter() {
  echo "test: diagram list: layout: elk indented under config: in the front matter, beside elk and flowchart settings, asks for ELK"
  setup
  local out rc
  _dg_doc docs/nested.md diagrams/nested.png '---' 'config:' '  layout: elk' '  elk:' \
    '    nodePlacementStrategy: BRANDES_KOEPF' '  flowchart:' '    curve: linear' '---' \
    'flowchart LR' '  A --> B'
  rc=0
  out=$("$DOC_TOOLS" diagram list docs/nested.md 2>&1) || rc=$?
  assert_eq '0|[{"doc":"docs/nested.md","line":10,"png":"docs/diagrams/nested.png","elk":true}]' \
    "$rc|$(jq -c . <<<"$out" 2>/dev/null)" "the block asks for ELK"
  teardown
}

test_diagram_usage_errors_exit_3() {
  echo "test: diagram: usage errors exit 3; --help lists list, render and install-browser; outside a repository exits 2"
  setup
  local out rc v
  rc=0
  out=$("$DOC_TOOLS" diagram 2>&1) || rc=$?
  assert_eq "3" "$rc" "a bare 'diagram' exits 3"
  rc=0
  out=$("$DOC_TOOLS" diagram draw 2>&1) || rc=$?
  assert_eq "3" "$rc" "an unknown diagram verb exits 3"
  assert_contains "$out" "unknown subcommand 'diagram draw'" "…naming it"
  rc=0
  out=$("$DOC_TOOLS" diagram list --bogus 2>&1) || rc=$?
  assert_eq "3" "$rc" "an unknown option exits 3"
  rc=0
  out=$("$DOC_TOOLS" diagram list docs/no-such.md 2>&1) || rc=$?
  assert_eq "3" "$rc" "a doc that does not exist exits 3"
  assert_contains "$out" "docs/no-such.md" "…naming it"
  rc=0
  out=$("$DOC_TOOLS" diagram render docs/no-such.md 2>&1) || rc=$?
  assert_eq "3" "$rc" "render: a doc that does not exist exits 3"
  rc=0
  out=$("$DOC_TOOLS" diagram install-browser docs/x.md 2>&1) || rc=$?
  assert_eq "3" "$rc" "install-browser takes no argument: exit 3"
  rc=0
  out=$("$DOC_TOOLS" diagram --help 2>&1) || rc=$?
  assert_eq "0" "$rc" "diagram --help exits 0"
  for v in list render install-browser; do
    assert_contains "$out" "Usage: doc-tools.sh diagram $v" "diagram --help lists '$v'"
  done
  rc=0
  out=$("$DOC_TOOLS" --help 2>&1) || rc=$?
  assert_contains "$out" "diagram render" "doc-tools.sh --help lists the diagram verbs"
  local nogit
  nogit=$(harness_mktemp_d diagram-nogit)
  rc=0
  out=$(cd "$nogit" && GIT_CEILING_DIRECTORIES="$SUITE_TMP" "$DOC_TOOLS" diagram list 2>&1) || rc=$?
  assert_eq "2" "$rc" "outside a git work tree: exit 2 (could not run)"
  teardown
}

# _dg_stubs: a copy of the plugin tree the diagram verbs need (doc-tools.sh,
# and diagram/ with the real package files and placeholder .mjs files), a
# runner for it ($DG_RUN), a stub node and npm first on PATH, a stub Chrome
# ($DG_CHROME) and an empty cache (XDG_CACHE_HOME). The stubs log to
# $STUB_LOG. The stub node's renderer copies its job file (and its --config
# file, when given) into $STUB_LOG, writes a PNG for every job, fails a
# job whose source holds BAD (with a partial file) or OUTSIDE (naming a
# blocked URL), writes a non-PNG for NOTPNG, and with STUB_RENDER=cannot
# exits 2. DOC_TOOLS_DIAGRAM_SYSTEM_BROWSERS (the system-browser list, a test
# seam) is set empty, so this host's own Chrome is never found.
_dg_stubs() {
  local root
  root=$(harness_mktemp_d diagram-stubs)
  DG_TREE="$root/tree"
  mkdir -p "$DG_TREE/diagram" "$root/bin" "$root/log" "$root/cache"
  cp "$SCRIPT_DIR/doc-tools.sh" "$DG_TREE/"
  cp "$SCRIPT_DIR/diagram/package.json" "$SCRIPT_DIR/diagram/package-lock.json" "$DG_TREE/diagram/"
  printf '// placeholder: the stub node never runs it\n' > "$DG_TREE/diagram/render.mjs"
  printf '// placeholder: the stub node never runs it\n' > "$DG_TREE/diagram/browser.mjs"
  DG_RUN="$root/run"
  # The interpreter by its full path: some tests run with a PATH that has no bash.
  DG_BASH=$(command -v "$BASH_BIN")
  printf '#!/bin/sh\nexec "%s" "%s" "$@"\n' "$DG_BASH" "$DG_TREE/doc-tools.sh" > "$DG_RUN"
  chmod +x "$DG_RUN"
  DG_CHROME="$root/chrome"
  printf '#!/bin/sh\nexit 0\n' > "$DG_CHROME"
  chmod +x "$DG_CHROME"
  cat > "$root/bin/node" <<'STUB'
#!/bin/sh
case "$1" in
  --version) echo "${STUB_NODE_VERSION:-v22.12.0}"; exit 0 ;;
esac
script=$(basename "$1")
shift
printf '%s %s\n' "$script" "$*" >> "$STUB_LOG/node"
case "$script" in
  browser.mjs)
    case "$1" in
      path)
        if [ -n "${STUB_CACHED_BROWSER:-}" ]; then echo "$STUB_CACHED_BROWSER"; exit 0; fi
        exit 1 ;;
      install)
        if [ "${STUB_INSTALL_RC:-0}" != 0 ]; then echo "browser.mjs: download failed" >&2; exit 2; fi
        echo "$3/chrome-headless-shell/stub"
        exit 0 ;;
    esac ;;
  render.mjs)
    jobs="" cfg=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --jobs) jobs="$2"; shift 2 ;;
        --config) cfg="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    cp "$jobs" "$STUB_LOG/jobs.json"
    rm -f "$STUB_LOG/config.json"
    if [ -n "$cfg" ]; then cp "$cfg" "$STUB_LOG/config.json"; fi
    if [ "${STUB_RENDER:-ok}" = cannot ]; then echo "render.mjs: could not launch the browser" >&2; exit 2; fi
    rc=0
    n=$(jq length "$jobs")
    i=0
    while [ "$i" -lt "$n" ]; do
      id=$(jq -r ".[$i].id" "$jobs")
      out=$(jq -r ".[$i].out" "$jobs")
      src=$(jq -r ".[$i].source" "$jobs")
      case "$src" in
        *BAD*) printf 'partial' > "$out"; printf '{"id":%s,"ok":false,"error":"Parse error on line 2"}\n' "$id"; rc=1 ;;
        *OUTSIDE*) printf '{"id":%s,"ok":false,"error":"the page requested an outside URL","blocked":["https://example.com/x.png"]}\n' "$id"; rc=1 ;;
        *NOTPNG*) printf 'not a png' > "$out"; printf '{"id":%s,"ok":true}\n' "$id" ;;
        *) printf '\211PNG\r\n\032\nnew %s' "$id" > "$out"; printf '{"id":%s,"ok":true}\n' "$id" ;;
      esac
      i=$((i + 1))
    done
    exit "$rc" ;;
esac
exit 3
STUB
  cat > "$root/bin/npm" <<'STUB'
#!/bin/sh
printf '%s|%s\n' "$PWD" "$*" >> "$STUB_LOG/npm"
if [ "${STUB_NPM_RC:-0}" != 0 ]; then echo "npm ERR! network unreachable" >&2; exit 1; fi
mkdir -p node_modules && : > node_modules/.package-lock.json
STUB
  chmod +x "$root/bin/node" "$root/bin/npm"
  export STUB_LOG="$root/log" XDG_CACHE_HOME="$root/cache" DOC_TOOLS_DIAGRAM_SYSTEM_BROWSERS=""
  unset DOC_SUPERPOWERS_DIAGRAM_CONFIG
  DG_BIN="$root/bin"
  DG_LOCKHASH=$(hash_file "$SCRIPT_DIR/diagram/package-lock.json")
  DG_CACHE="$root/cache/doc-superpowers/diagram"
}

_dg_stubs_off() {
  unset STUB_LOG XDG_CACHE_HOME DOC_TOOLS_DIAGRAM_SYSTEM_BROWSERS DOC_SUPERPOWERS_CHROME \
    DOC_SUPERPOWERS_DIAGRAM_CONFIG STUB_RENDER STUB_NPM_RC STUB_CACHED_BROWSER STUB_INSTALL_RC STUB_NODE_VERSION
}

# Three docs with blocks and their old PNGs, committed.
_dg_fixture() {
  _dg_doc docs/a.md diagrams/a.png 'flowchart LR' '  A --> B'
  _dg_doc docs/b.md diagrams/b.png '---' 'config:' '  layout: elk' '---' 'flowchart LR' '  A --> B'
  mkdir -p docs/diagrams
  printf 'old a' > docs/diagrams/a.png
  printf 'old b' > docs/diagrams/b.png
  git add -A && git commit -qm "diagrams"
}

test_diagram_render_installs_once_into_the_cache() {
  echo "test: diagram render installs the lock once into \${XDG_CACHE_HOME:-\$HOME/.cache}/doc-superpowers/diagram/<lock sha256> with npm ci --ignore-scripts; a failed install exits 2 and leaves no cache directory"
  setup
  _dg_stubs
  _dg_fixture
  local out rc
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render 2>&1) || rc=$?
  assert_eq "0" "$rc" "render exits 0"
  assert_eq "1" "$(grep -c . "$STUB_LOG/npm" 2>/dev/null || echo 0)" "npm ran once"
  assert_contains "$(cat "$STUB_LOG/npm" 2>/dev/null)" "|ci --ignore-scripts" "…as npm ci --ignore-scripts"
  assert_true "…into <cache>/doc-superpowers/diagram/<sha256 of the lock>" test -f "$DG_CACHE/$DG_LOCKHASH/node_modules/.package-lock.json"
  assert_true "…with the package files beside node_modules" test -f "$DG_CACHE/$DG_LOCKHASH/package-lock.json"
  assert_contains "$(cat "$STUB_LOG/node" 2>/dev/null)" "--modules $DG_CACHE/$DG_LOCKHASH/node_modules" "the renderer is handed that node_modules"
  assert_contains "$out" "installing" "the install says so on stderr"
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render 2>&1) || rc=$?
  assert_eq "0|1" "$rc|$(grep -c . "$STUB_LOG/npm")" "a second render installs nothing"

  # $HOME/.cache when XDG_CACHE_HOME is unset.
  rc=0
  out=$(env -u XDG_CACHE_HOME PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render 2>&1) || rc=$?
  assert_eq "0" "$rc" "render with XDG_CACHE_HOME unset exits 0"
  assert_true "…and installs into \$HOME/.cache/doc-superpowers/diagram/<sha256>" test -f "$HOME/.cache/doc-superpowers/diagram/$DG_LOCKHASH/node_modules/.package-lock.json"

  # A failed install: exit 2, no cache directory, no half-made one left.
  export XDG_CACHE_HOME="$TEST_DIR/cache2"
  : > "$STUB_LOG/npm"
  printf 'old a' > docs/diagrams/a.png
  printf 'old b' > docs/diagrams/b.png
  rc=0
  out=$(PATH="$DG_BIN:$PATH" STUB_NPM_RC=1 DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render 2>&1) || rc=$?
  assert_eq "2" "$rc" "a failed npm ci exits 2"
  assert_contains "$out" "npm ERR! network unreachable" "…showing npm's error"
  assert_true "…and leaves no cache directory for the lock" test ! -e "$XDG_CACHE_HOME/doc-superpowers/diagram/$DG_LOCKHASH"
  assert_eq "" "$(find "$XDG_CACHE_HOME/doc-superpowers/diagram" -mindepth 1 -maxdepth 1 2>/dev/null)" "…and no install directory half made"
  assert_eq "old a|old b" "$(cat docs/diagrams/a.png)|$(cat docs/diagrams/b.png)" "…and the old PNGs as they were"
  _dg_stubs_off
  teardown
}

test_diagram_render_needs_node_22_12() {
  echo "test: diagram render without Node 22.12 or later, without npm, or from a copy without scripts/diagram/ exits 2; with no blocks it exits 0 needing nothing"
  setup
  _dg_stubs
  _dg_fixture
  local out rc nonode
  nonode=$(harness_mktemp_d diagram-nonode)
  ln -s "$(command -v jq)" "$nonode/jq"
  ln -s "$(command -v git)" "$nonode/git"
  for t in sha256sum shasum awk sed find sort head od tr dirname basename mkdir mktemp cp mv rm cat env perl; do
    if command -v "$t" >/dev/null 2>&1; then ln -s "$(command -v "$t")" "$nonode/$t"; fi
  done
  rc=0
  out=$(PATH="$nonode" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render 2>&1) || rc=$?
  assert_eq "2" "$rc" "no node on PATH: exit 2"
  assert_contains "$out" "Node 22.12 or later" "…naming what it needs"
  rc=0
  out=$(PATH="$DG_BIN:$PATH" STUB_NODE_VERSION=v16.20.2 DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render 2>&1) || rc=$?
  assert_eq "2" "$rc" "Node 16: exit 2"
  assert_contains "$out" "16.20.2" "…naming the version found"
  assert_eq "old a|old b" "$(cat docs/diagrams/a.png)|$(cat docs/diagrams/b.png)" "…and the old PNGs as they were"
  # The floor is a minor version: 22.11 is refused, a higher major with a
  # lower minor is not, and a version without a minor is not read as one.
  local nv
  for nv in v18.20.8 v20.19.2 v22.11.0 v22.9.0 v22 vx.1.0; do
    rc=0
    out=$(PATH="$DG_BIN:$PATH" STUB_NODE_VERSION=$nv DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render 2>&1) || rc=$?
    assert_eq "2" "$rc" "Node $nv: exit 2"
    assert_contains "$out" "needs Node 22.12 or later" "…Node $nv: naming the floor"
  done
  for nv in v22.12.0 v22.12.1 v23.0.0 v24.1.0; do
    rc=0
    out=$(PATH="$DG_BIN:$PATH" STUB_NODE_VERSION=$nv DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render 2>&1) || rc=$?
    assert_not_contains "$out" "needs Node" "Node $nv passes the floor"
  done

  # A copy of doc-tools.sh without diagram/ beside it (a vendored copy).
  local vend
  vend=$(harness_mktemp_d diagram-vendored)
  cp "$SCRIPT_DIR/doc-tools.sh" "$vend/"
  printf '#!/bin/sh\nexec "%s" "%s" "$@"\n' "$BASH_BIN" "$vend/doc-tools.sh" > "$vend/run"
  chmod +x "$vend/run"
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$vend/run" diagram render 2>&1) || rc=$?
  assert_eq "2" "$rc" "a copy without scripts/diagram/ beside it exits 2"
  assert_contains "$out" "scripts/diagram/" "…naming what is missing"
  rc=0
  out=$(PATH="$DG_BIN:$PATH" "$vend/run" diagram list docs/a.md 2>&1) || rc=$?
  assert_eq "0" "$rc" "…but it can still list"

  # No blocks: nothing to render, nothing needed.
  rc=0
  out=$(PATH="$nonode" "$DG_RUN" diagram render docs/architecture.md 2>&1) || rc=$?
  assert_eq "0" "$rc" "a doc with no block: exit 0 without Node"
  assert_contains "$out" "no Mermaid source blocks" "…saying so"
  _dg_stubs_off
  teardown
}

test_diagram_render_finds_a_browser() {
  echo "test: diagram render's browser: DOC_SUPERPOWERS_CHROME, then a system Chrome or Chromium, then the cache's chrome-headless-shell; none exits 2 naming install-browser"
  setup
  _dg_stubs
  _dg_fixture
  local out rc sys
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render 2>&1) || rc=$?
  assert_eq "0" "$rc" "DOC_SUPERPOWERS_CHROME: exit 0"
  assert_contains "$(tail -n 1 "$STUB_LOG/node")" "--browser $DG_CHROME " "…and the renderer runs that browser"
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$TEST_DIR/no-such-chrome" "$DG_RUN" diagram render 2>&1) || rc=$?
  assert_eq "2" "$rc" "DOC_SUPERPOWERS_CHROME naming no executable: exit 2"
  assert_contains "$out" "no-such-chrome" "…naming it"

  sys=$(harness_mktemp_d diagram-sys)
  printf '#!/bin/sh\nexit 0\n' > "$sys/Google Chrome"
  chmod +x "$sys/Google Chrome"
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_TOOLS_DIAGRAM_SYSTEM_BROWSERS="$TEST_DIR/none:$sys/Google Chrome" STUB_CACHED_BROWSER="$TEST_DIR/cached" "$DG_RUN" diagram render 2>&1) || rc=$?
  assert_eq "0" "$rc" "a system browser: exit 0"
  assert_contains "$(tail -n 1 "$STUB_LOG/node")" "--browser $sys/Google Chrome " "…the first system path that exists, before the cache"

  printf '#!/bin/sh\nexit 0\n' > "$TEST_DIR/home/cached-shell"
  chmod +x "$TEST_DIR/home/cached-shell"
  rc=0
  out=$(PATH="$DG_BIN:$PATH" STUB_CACHED_BROWSER="$TEST_DIR/home/cached-shell" "$DG_RUN" diagram render 2>&1) || rc=$?
  assert_eq "0" "$rc" "no system browser, one in the cache: exit 0"
  assert_contains "$(cat "$STUB_LOG/node")" "browser.mjs path $DG_CACHE/$DG_LOCKHASH/node_modules $DG_CACHE/browsers" "…asking browser.mjs for the cache's chrome-headless-shell"
  assert_contains "$(tail -n 1 "$STUB_LOG/node")" "--browser $TEST_DIR/home/cached-shell " "…and rendering with it"

  printf 'old a' > docs/diagrams/a.png
  printf 'old b' > docs/diagrams/b.png
  rc=0
  out=$(PATH="$DG_BIN:$PATH" "$DG_RUN" diagram render 2>&1) || rc=$?
  assert_eq "2" "$rc" "no browser anywhere: exit 2"
  assert_contains "$out" "doc-tools.sh diagram install-browser" "…naming install-browser"
  assert_contains "$out" "DOC_SUPERPOWERS_CHROME" "…and the variable"
  assert_eq "old a|old b" "$(cat docs/diagrams/a.png)|$(cat docs/diagrams/b.png)" "…and the old PNGs as they were"
  _dg_stubs_off
  teardown
}

test_diagram_render_replaces_a_png_only_on_success() {
  echo "test: diagram render moves each new PNG in only when its render succeeded: a failed, blocked, non-PNG or PNG-less block exits 1 and keeps the old PNG; a renderer that cannot run exits 2"
  setup
  _dg_stubs
  _dg_fixture
  local out rc
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render 2>/dev/null) || rc=$?
  assert_eq "0" "$rc" "every block renders: exit 0"
  assert_contains "$(cat docs/diagrams/a.png)" "new " "a.png is the new render"
  assert_contains "$(cat docs/diagrams/b.png)" "new " "b.png is the new render"
  assert_contains "$out" "rendered docs/diagrams/a.png" "stdout names each PNG rendered"
  assert_eq "flowchart LR
  A --> B" "$(jq -r '.[0].source' "$STUB_LOG/jobs.json")" "the job holds the block's source, without its fences"
  assert_eq "false|true" "$(jq -r '[.[].elk | tostring] | join("|")' "$STUB_LOG/jobs.json")" "…and its ELK flag"
  assert_eq "" "$(find docs -name '.*.render.*')" "no temporary file is left beside the PNGs"

  printf 'old a' > docs/diagrams/a.png
  printf 'old b' > docs/diagrams/b.png
  : > docs/a.md
  _dg_doc docs/a.md diagrams/a.png 'flowchart LR' '  A --> BAD'
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render 2>&1) || rc=$?
  assert_eq "1" "$rc" "an invalid source exits 1"
  assert_eq "old a" "$(cat docs/diagrams/a.png)" "…its old PNG kept, not the partial file"
  assert_contains "$(cat docs/diagrams/b.png)" "new " "…and the other block still rendered"
  assert_contains "$out" "docs/a.md:10" "…the failure names the doc and the line"
  assert_contains "$out" "Parse error on line 2" "…and the renderer's error"
  assert_eq "" "$(find docs -name '.*.render.*')" "…and no temporary file is left"

  : > docs/a.md
  _dg_doc docs/a.md diagrams/a.png 'flowchart LR' '  A --> OUTSIDE'
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render docs/a.md 2>&1) || rc=$?
  assert_eq "1|old a" "$rc|$(cat docs/diagrams/a.png)" "a request to an outside URL exits 1 and keeps the old PNG"
  assert_contains "$out" "https://example.com/x.png" "…naming the URL"

  : > docs/a.md
  _dg_doc docs/a.md diagrams/a.png 'flowchart LR' '  A --> NOTPNG'
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render docs/a.md 2>&1) || rc=$?
  assert_eq "1|old a" "$rc|$(cat docs/diagrams/a.png)" "a render that wrote no PNG exits 1 and keeps the old PNG"

  _dg_doc docs/c.md - 'flowchart LR' '  A --> B'
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render docs/c.md docs/b.md 2>&1) || rc=$?
  assert_eq "1" "$rc" "a block with no image link above it exits 1"
  assert_contains "$out" "docs/c.md:8" "…naming it"
  assert_contains "$out" "image link" "…and what it lacks"

  printf 'old b' > docs/diagrams/b.png
  rc=0
  out=$(PATH="$DG_BIN:$PATH" STUB_RENDER=cannot DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render docs/b.md 2>&1) || rc=$?
  assert_eq "2" "$rc" "a renderer that cannot run exits 2"
  assert_contains "$out" "could not launch the browser" "…its error shown"
  assert_eq "old b" "$(cat docs/diagrams/b.png)" "…and the old PNG kept"

  # A PNG whose directory does not exist yet.
  _dg_doc docs/new/d.md diagrams/d.png 'flowchart LR' '  A --> B'
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render docs/new/d.md 2>&1) || rc=$?
  assert_eq "0" "$rc" "a PNG in a directory not made yet: exit 0"
  assert_true "…the directory and the PNG made" test -f docs/new/diagrams/d.png
  _dg_stubs_off
  teardown
}

test_diagram_render_keeps_pngs_inside_the_work_tree() {
  echo "test: diagram: a PNG path through a symbolic link out of the repository, or into .git, has no PNG (list null, render fails it and writes nothing there); a failed block makes no directory"
  setup
  _dg_stubs
  local out rc outside
  outside=$(harness_mktemp_d diagram-outside)
  ln -s "$outside" docs/out
  _dg_doc docs/l.md out/l.png 'flowchart LR' '  A --> B'
  _dg_doc docs/g.md ../.git/g.png 'flowchart LR' '  A --> B'
  _dg_doc docs/h.md diagrams/.git/h.png 'flowchart LR' '  A --> B'
  _dg_doc docs/k.md .GIT/k.png 'flowchart LR' '  A --> B'
  _dg_doc docs/ok.md diagrams/ok.png 'flowchart LR' '  A --> B'
  rc=0
  out=$("$DOC_TOOLS" diagram list docs/l.md docs/g.md docs/h.md docs/k.md docs/ok.md 2>&1) || rc=$?
  assert_eq "0|null null null null docs/diagrams/ok.png" "$rc|$(jq -r '[.[].png | tostring] | join(" ")' <<<"$out" 2>/dev/null)" \
    "list: a link through a symbolic link out of the repository, or with a .git component, has no PNG"
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render docs/l.md docs/g.md docs/h.md docs/k.md docs/ok.md 2>&1) || rc=$?
  assert_eq "1" "$rc" "render: those blocks fail, exit 1"
  assert_contains "$out" "1 rendered, 4 failed" "…four failed, the plain one rendered"
  assert_eq "" "$(ls -A "$outside")" "…nothing is written through the link"
  assert_true "…nor into .git" test ! -e .git/g.png -a ! -e docs/diagrams/.git -a ! -e docs/.GIT

  # A block that fails makes no directory for its PNG.
  _dg_doc docs/new3/f.md diagrams/f.png 'flowchart LR' '  A --> BAD'
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render docs/new3/f.md 2>&1) || rc=$?
  assert_eq "1" "$rc" "a failing block in a doc whose diagrams/ does not exist: exit 1"
  assert_true "…and no diagrams/ directory is left behind" test ! -e docs/new3/diagrams
  _dg_stubs_off
  teardown
}

test_diagram_render_names_one_config_file() {
  echo "test: diagram render hands the renderer one Mermaid config file: --config, else DOC_SUPERPOWERS_DIAGRAM_CONFIG, else docs/diagrams/config.json if it exists, else none; an explicit path that is missing or not a JSON object exits 3, naming it"
  setup
  _dg_stubs
  local out rc
  _dg_fixture
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render docs/a.md 2>&1) || rc=$?
  assert_eq "0" "$rc" "no config anywhere: exit 0"
  assert_file_not_exists "$STUB_LOG/config.json" "…and the renderer gets no --config"

  printf '{"theme": "base", "themeVariables": {"primaryColor": "#ff0000"}}\n' > docs/diagrams/config.json
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render docs/a.md 2>&1) || rc=$?
  assert_eq "0" "$rc" "docs/diagrams/config.json exists: exit 0"
  assert_eq '{"theme":"base","themeVariables":{"primaryColor":"#ff0000"}}' \
    "$(jq -c . "$STUB_LOG/config.json" 2>/dev/null)" "…and the renderer gets that file"
  assert_contains "$out" "Mermaid config: docs/diagrams/config.json" "…named on stdout"

  printf '{"theme": "forest"}\n' > env.json
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_DIAGRAM_CONFIG=env.json DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render docs/a.md 2>&1) || rc=$?
  assert_eq '0|{"theme":"forest"}' "$rc|$(jq -c . "$STUB_LOG/config.json" 2>/dev/null)" "DOC_SUPERPOWERS_DIAGRAM_CONFIG wins over the default path"

  printf '{"theme": "dark"}\n' > flag.json
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_DIAGRAM_CONFIG=env.json DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render --config flag.json docs/a.md 2>&1) || rc=$?
  assert_eq '0|{"theme":"dark"}' "$rc|$(jq -c . "$STUB_LOG/config.json" 2>/dev/null)" "--config wins over the variable"
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render docs/a.md --config=flag.json 2>&1) || rc=$?
  assert_eq '0|{"theme":"dark"}' "$rc|$(jq -c . "$STUB_LOG/config.json" 2>/dev/null)" "…written --config=<path>, after the docs too"

  printf 'old a' > docs/diagrams/a.png
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render --config no-such.json docs/a.md 2>&1) || rc=$?
  assert_eq "3" "$rc" "--config naming no file: exit 3"
  assert_contains "$out" "no-such.json" "…naming the path"
  assert_eq "old a" "$(cat docs/diagrams/a.png)" "…and no PNG is changed"
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_DIAGRAM_CONFIG=gone.json DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render docs/a.md 2>&1) || rc=$?
  assert_eq "3" "$rc" "DOC_SUPERPOWERS_DIAGRAM_CONFIG naming no file: exit 3"
  assert_contains "$out" "gone.json" "…naming the path"
  printf '{"theme": ' > broken.json
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render --config broken.json docs/a.md 2>&1) || rc=$?
  assert_eq "3" "$rc" "a config that is not JSON: exit 3"
  assert_contains "$out" "broken.json" "…naming the path"
  printf '["theme"]\n' > list.json
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render --config list.json docs/a.md 2>&1) || rc=$?
  assert_eq "3" "$rc" "a config that is JSON but not an object: exit 3"
  assert_contains "$out" "list.json" "…naming the path"
  printf '{"theme": ' > docs/diagrams/config.json
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render docs/a.md 2>&1) || rc=$?
  assert_eq "3" "$rc" "the default file, present but not JSON: exit 3"
  assert_contains "$out" "docs/diagrams/config.json" "…naming it"
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram render --config flag.json --config env.json docs/a.md 2>&1) || rc=$?
  assert_eq "3" "$rc" "--config given twice: exit 3"
  rc=0
  out=$(PATH="$DG_BIN:$PATH" DOC_SUPERPOWERS_CHROME="$DG_CHROME" "$DG_RUN" diagram list --config flag.json 2>&1) || rc=$?
  assert_eq "3" "$rc" "diagram list takes no --config: exit 3"
  _dg_stubs_off
  teardown
}

test_diagram_install_browser() {
  echo "test: diagram install-browser installs the packages if needed, then runs browser.mjs install into <cache>/browsers and prints the path; a failed download exits 2"
  setup
  _dg_stubs
  local out rc
  rc=0
  out=$(PATH="$DG_BIN:$PATH" "$DG_RUN" diagram install-browser 2>/dev/null) || rc=$?
  assert_eq "0" "$rc" "install-browser exits 0"
  assert_eq "$DG_CACHE/browsers/chrome-headless-shell/stub" "$out" "…printing the browser's path"
  assert_contains "$(cat "$STUB_LOG/node")" "browser.mjs install $DG_CACHE/$DG_LOCKHASH/node_modules $DG_CACHE/browsers" "…from the cache's packages, into <cache>/browsers"
  assert_eq "1" "$(grep -c . "$STUB_LOG/npm")" "…having installed the packages first"
  rc=0
  out=$(PATH="$DG_BIN:$PATH" STUB_INSTALL_RC=2 "$DG_RUN" diagram install-browser 2>&1) || rc=$?
  assert_eq "2" "$rc" "a failed download exits 2"
  assert_contains "$out" "download failed" "…showing why"
  _dg_stubs_off
  teardown
}

# _dg_real_browser: a browser the real-render test can use, into
# _DG_REAL_BROWSER — DOC_SUPERPOWERS_CHROME, or one at the usual system paths.
_dg_real_browser() {
  local c
  _DG_REAL_BROWSER=""
  for c in "${DOC_SUPERPOWERS_CHROME:-}" \
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
    "/Applications/Chromium.app/Contents/MacOS/Chromium" \
    /usr/bin/google-chrome-stable /usr/bin/google-chrome /opt/google/chrome/chrome \
    /usr/bin/chromium /usr/bin/chromium-browser; do
    if [ -n "$c" ] && [ -f "$c" ] && [ -x "$c" ]; then
      _DG_REAL_BROWSER="$c"
      return 0
    fi
  done
  return 1
}

# _dg_png_facts <png>: "<width> <r>,<g>,<b>" — the image's width and its
# top-left pixel. That pixel is the raw bytes of the first scanline whatever
# its filter (every predictor of the first pixel of row 0 is 0).
_dg_png_facts() {
  node -e '
    const fs = require("fs"), zlib = require("zlib");
    const b = fs.readFileSync(process.argv[1]);
    const w = b.readUInt32BE(16), ct = b[25];
    let p = 8, idat = [];
    while (p < b.length) {
      const n = b.readUInt32BE(p), t = b.toString("latin1", p + 4, p + 8);
      if (t === "IDAT") idat.push(b.subarray(p + 8, p + 8 + n));
      p += 12 + n;
    }
    const raw = zlib.inflateSync(Buffer.concat(idat));
    console.log(w + " " + [raw[1], raw[2], raw[3]].join(",") + (ct === 6 ? "," + raw[4] : ""));
  ' "$1"
}

# _dg_real_ready <label>: Node 22.12 or later, npm and a browser (into
# _DG_REAL_BROWSER), or a SKIP line naming what is missing and return 1.
_dg_real_ready() {
  local v m
  v=$(node --version 2>/dev/null || true)
  v="${v#v}"
  case "${v%%.*}" in
    ''|*[!0123456789]*) record_skip "$1: no node on PATH"; return 1 ;;
  esac
  case "$v" in
    *.*) m="${v#*.}"; m="${m%%.*}" ;;
    *) m=0 ;;
  esac
  case "$m" in
    ''|*[!0123456789]*) m=0 ;;
  esac
  if [ "${v%%.*}" -lt 22 ] || { [ "${v%%.*}" -eq 22 ] && [ "$m" -lt 12 ]; }; then record_skip "$1: node $v is older than 22.12"; return 1; fi
  if ! command -v npm >/dev/null 2>&1; then record_skip "$1: no npm on PATH"; return 1; fi
  if ! _dg_real_browser; then record_skip "$1: no Chrome or Chromium (set DOC_SUPERPOWERS_CHROME)"; return 1; fi
}

# _dg_real_render <out-var> <rc-var> <label> <args…>: diagram render with
# the real renderer and the shared package cache (one npm ci per suite run;
# DOC_SP_TEST_DIAGRAM_CACHE reuses one across runs). Returns 1, with a SKIP
# line, when the packages could not be installed.
_dg_real_render() {
  local __out_var="$1" __rc_var="$2" label="$3" __o __r=0
  shift 3
  __o=$(XDG_CACHE_HOME="${DOC_SP_TEST_DIAGRAM_CACHE:-$_HARNESS_TMP/diagram-cache}" \
    DOC_SUPERPOWERS_CHROME="$_DG_REAL_BROWSER" "$DOC_TOOLS" diagram render "$@" 2>&1) || __r=$?
  printf -v "$__out_var" '%s' "$__o"
  printf -v "$__rc_var" '%s' "$__r"
  if [ "$__r" = 2 ]; then
    case "$__o" in
      *"npm ci failed"*)
        record_skip "$label: the packages could not be installed (no registry?): $(printf '%s' "$__o" | tail -n 1)"
        return 1 ;;
    esac
  fi
  return 0
}

# _dg_svg_paths <svg>: the d attribute of every flowchart edge, one a line.
_dg_svg_paths() {
  grep -oE '<path[^>]*flowchart-link[^>]*>' "$1" | grep -oE ' d="[^"]*"'
}

test_diagram_render_for_real() {
  echo "test: diagram render, for real: a default and an ELK diagram render at width 1248, scale 2, on white; a diagram that requests an outside URL fails, naming it, and keeps its old PNG"
  _dg_real_ready "diagram real render" || return 0
  unset DOC_SUPERPOWERS_DIAGRAM_CONFIG
  setup
  # One install per suite run (npm ci of the lock); DOC_SP_TEST_DIAGRAM_CACHE
  # reuses one across runs.
  export XDG_CACHE_HOME="${DOC_SP_TEST_DIAGRAM_CACHE:-$_HARNESS_TMP/diagram-cache}"
  local out rc long="" i
  i=1
  while [ "$i" -lt 30 ]; do long="$long N$i[Step $i] -->"; i=$((i + 1)); done
  _dg_doc docs/a.md diagrams/a.png 'flowchart LR' '  A[Start here] --> B{Pick} -->|yes| C[Done]'
  _dg_doc docs/wide.md diagrams/wide.png 'flowchart LR' "  $long N30[End]"
  _dg_doc docs/b.md diagrams/b.png '---' 'config:' '  layout: elk' '---' 'flowchart LR' '  A[Start] --> B[Middle] --> C[End]' '  A --> C'
  _dg_doc docs/b2.md diagrams/b2.png 'flowchart LR' '  A[Start] --> B[Middle] --> C[End]' '  A --> C'
  _dg_doc docs/x.md diagrams/x.png 'flowchart LR' '  A@{ img: "https://example.invalid/logo.png", label: "Logo", pos: "t", h: 60, constraint: "on" }' '  A --> B'
  _dg_doc docs/y.md diagrams/y.png 'flowchart LR' "  A[\"<img src='https://example.invalid/inline.png' width='20'/> hi\"] --> B"
  mkdir -p docs/diagrams
  printf 'old x' > docs/diagrams/x.png
  printf 'old y' > docs/diagrams/y.png
  rc=0
  out=$(DOC_SUPERPOWERS_CHROME="$_DG_REAL_BROWSER" "$DOC_TOOLS" diagram render docs/a.md docs/wide.md docs/b.md docs/b2.md 2>&1) || rc=$?
  if [ "$rc" = 2 ]; then
    case "$out" in
      *"npm ci failed"*)
        record_skip "diagram real render: the packages could not be installed (no registry?): $(printf '%s' "$out" | tail -n 1)"
        unset XDG_CACHE_HOME
        teardown
        return 0 ;;
    esac
  fi
  assert_eq "0" "$rc" "four diagrams render: exit 0 ($(printf '%s' "$out" | tail -n 3 | tr '\n' ' '))"
  assert_contains "$out" "rendered docs/diagrams/b.png (docs/b.md:10, ELK)" "the ELK block renders with ELK registered"
  assert_not_contains "$out" "rendered docs/diagrams/b2.png (docs/b2.md:10, ELK)" "…and the same graph without layout: elk does not"
  assert_true "…and the two images differ" test -f docs/diagrams/b.png -a -f docs/diagrams/b2.png
  if [ -f docs/diagrams/b.png ] && [ -f docs/diagrams/b2.png ]; then
    assert_true "the ELK image is not the default layout's" sh -c '! cmp -s docs/diagrams/b.png docs/diagrams/b2.png'
  fi
  local facts
  facts=$(_dg_png_facts docs/diagrams/wide.png 2>/dev/null || true)
  assert_eq "2464" "${facts%% *}" "a diagram wider than the page fills it: 1248 less the 8px margins, at scale 2 (2464 px)"
  # shellcheck disable=SC2016  # expands in the inner sh
  assert_true "…on a white background (top-left pixel ${facts#* })" \
    sh -c 'case "$1" in 255,255,255|255,255,255,255) exit 0 ;; esac; exit 1' _ "${facts#* }"
  facts=$(_dg_png_facts docs/diagrams/a.png 2>/dev/null || true)
  local w="${facts%% *}"
  case "$w" in ''|*[!0123456789]*) w=1 ;; esac
  assert_true "a small diagram keeps its own width, at scale 2 ($w px: even, below 2464)" \
    test "$w" -gt 1 -a "$w" -lt 2464 -a $((w % 2)) -eq 0

  rc=0
  out=$(DOC_SUPERPOWERS_CHROME="$_DG_REAL_BROWSER" "$DOC_TOOLS" diagram render docs/x.md docs/y.md 2>&1) || rc=$?
  assert_eq "1" "$rc" "diagrams that request outside URLs exit 1"
  assert_contains "$out" "https://example.invalid/logo.png" "…naming the image URL of a node"
  assert_contains "$out" "https://example.invalid/inline.png" "…and of an <img> in a label, which rendered but asked the network"
  assert_eq "old x|old y" "$(cat docs/diagrams/x.png)|$(cat docs/diagrams/y.png)" "…and both old PNGs are kept"

  # browser.mjs path: no chrome-headless-shell in an empty cache.
  local mods
  mods=$(find "$XDG_CACHE_HOME/doc-superpowers/diagram" -mindepth 2 -maxdepth 2 -name node_modules | head -n 1)
  rc=0
  node "$SCRIPT_DIR/diagram/browser.mjs" path "$mods" "$TEST_DIR/no-browsers" >/dev/null 2>&1 || rc=$?
  assert_eq "1" "$rc" "browser.mjs path: an empty cache has no chrome-headless-shell (exit 1)"
  unset XDG_CACHE_HOME
  teardown
}

test_diagram_render_refuses_local_files_for_real() {
  echo "test: diagram render, for real: a file: request outside the page's directory and the pinned packages (an <img> of a local PNG in a label, a url() in themeCSS) is refused, named, and fails its block, which keeps its old PNG"
  _dg_real_ready "diagram local-file real render" || return 0
  unset DOC_SUPERPOWERS_DIAGRAM_CONFIG
  setup
  local out rc private
  private="$TEST_DIR/private.png"
  cp "$SCRIPT_DIR/../docs/workflows/diagrams/workflow-init.png" "$private"
  _dg_doc docs/i.md diagrams/i.png 'flowchart LR' "  A[\"<img src='$private' width='20'/> hi\"] --> B"
  _dg_doc docs/c.md diagrams/c.png 'flowchart LR' '  A --> B'
  printf '{"themeCSS": ".node rect { fill: url(\\"%s\\"); }"}\n' "$private" > look.json
  mkdir -p docs/diagrams
  printf 'old i' > docs/diagrams/i.png
  printf 'old c' > docs/diagrams/c.png
  _dg_real_render out rc "diagram local-file real render" docs/i.md || { teardown; return 0; }
  assert_eq "1" "$rc" "an <img> of a local file outside the page fails its block: exit 1"
  assert_contains "$out" "file://${private// /%20}" "…naming the file: URL it refused"
  assert_eq "old i" "$(cat docs/diagrams/i.png)" "…and its old PNG is kept"
  _dg_real_render out rc "diagram local-file real render" --config look.json docs/c.md || { teardown; return 0; }
  assert_eq "1" "$rc" "a themeCSS url() of a local file fails the block: exit 1"
  assert_contains "$out" "file://${private// /%20}" "…naming the file: URL it refused"
  assert_eq "old c" "$(cat docs/diagrams/c.png)" "…and its old PNG is kept"
  teardown
}

test_diagram_render_browser_failure_exits_2_for_real() {
  echo "test: diagram render, for real: a browser that goes away under the renderer (the DOC_TOOLS_DIAGRAM_CLOSE_BROWSER seam) is 'could not run', exit 2, and no PNG is changed"
  _dg_real_ready "diagram browser failure real render" || return 0
  unset DOC_SUPERPOWERS_DIAGRAM_CONFIG
  setup
  local out rc
  _dg_doc docs/a.md diagrams/a.png 'flowchart LR' '  A --> B'
  mkdir -p docs/diagrams
  printf 'old a' > docs/diagrams/a.png
  DOC_TOOLS_DIAGRAM_CLOSE_BROWSER=1 _dg_real_render out rc "diagram browser failure real render" docs/a.md \
    || { teardown; return 0; }
  assert_eq "2" "$rc" "the browser gone before the first page: exit 2 ($(printf '%s' "$out" | tail -n 2 | tr '\n' ' '))"
  assert_contains "$out" "the renderer could not run" "…reported as could not run"
  assert_eq "old a" "$(cat docs/diagrams/a.png)" "…and the old PNG is kept"
  teardown
}

# A graph whose edges bend under the default layout, and whose nodes ELK
# places differently by strategy.
_DG_BENT='flowchart LR
  A --> B & C & D
  B --> E
  C --> E
  D --> F
  E --> G
  F --> G
  A --> G
  H --> C'

test_diagram_render_config_for_real() {
  echo "test: diagram render --config, for real: the file reaches mermaid.initialize (theme variables, theme CSS, flowchart settings); a block's front matter overrides it; the security level stays strict whatever the file or the block says"
  _dg_real_ready "diagram config real render" || return 0
  unset DOC_SUPERPOWERS_DIAGRAM_CONFIG
  setup
  local out rc svg
  svg="$TEST_DIR/svg"
  # securityLevel loose would keep a javascript: link in the SVG (strict drops
  # it); secure: [] would let a block's front matter set securityLevel.
  printf '%s\n' '{"securityLevel": "loose", "secure": [], "theme": "base",' \
    ' "themeVariables": {"primaryColor": "#ff0000"},' \
    ' "themeCSS": ".node rect { stroke-width: 7px; }",' \
    ' "flowchart": {"curve": "linear"}}' > look.json
  _dg_doc docs/s.md diagrams/s.png 'flowchart LR' '  A --> B' '  click A href "javascript:void(0)"'
  _dg_doc docs/v.md diagrams/v.png '---' 'config:' '  securityLevel: loose' '---' 'flowchart LR' '  A --> B' '  click A href "javascript:void(0)"'
  _dg_doc docs/t.md diagrams/t.png "$_DG_BENT"
  _dg_doc docs/u.md diagrams/u.png '---' 'config:' '  flowchart:' '    curve: basis' '---' "$_DG_BENT"
  # The SVGs come from the renderer's test seam, DOC_TOOLS_DIAGRAM_SVG_DIR.
  DOC_TOOLS_DIAGRAM_SVG_DIR="$svg" _dg_real_render out rc "diagram config real render" \
    --config look.json docs/s.md docs/v.md docs/t.md docs/u.md || { teardown; return 0; }
  assert_eq "0" "$rc" "four diagrams render with the config: exit 0 ($(printf '%s' "$out" | tail -n 2 | tr '\n' ' '))"
  assert_true "the SVGs are kept where the seam names" test -f "$svg/s.svg" -a -f "$svg/v.svg" -a -f "$svg/t.svg" -a -f "$svg/u.svg"
  assert_contains "$(cat "$svg/s.svg" 2>/dev/null)" "#ff0000" "themeVariables reach the theme"
  assert_contains "$(cat "$svg/s.svg" 2>/dev/null)" "stroke-width:7px" "themeCSS reaches the SVG's style"
  assert_not_contains "$(cat "$svg/s.svg" 2>/dev/null)" "javascript:" "a file setting securityLevel loose still renders strict: the javascript: link is dropped"
  assert_not_contains "$(cat "$svg/v.svg" 2>/dev/null)" "javascript:" "…and so does a block whose front matter says loose, though the file emptied secure"
  local n
  n=$(_dg_svg_paths "$svg/t.svg" 2>/dev/null | grep -c C || true)
  assert_eq "10|0" "$(_dg_svg_paths "$svg/t.svg" 2>/dev/null | wc -l | tr -d ' ')|$n" \
    "the file's flowchart curve (linear) reaches the layout: ten edges, no cubic C commands"
  n=$(_dg_svg_paths "$svg/u.svg" 2>/dev/null | grep -c C || true)
  assert_true "a block's front matter overrides the file: curve basis draws cubic C commands ($n)" test "${n:-0}" -gt 0
  # Control: without the file the same graph draws curves, so linear came from it.
  DOC_TOOLS_DIAGRAM_SVG_DIR="$svg/none" _dg_real_render out rc "diagram config real render" docs/t.md \
    || { teardown; return 0; }
  n=$(_dg_svg_paths "$svg/none/t.svg" 2>/dev/null | grep -c C || true)
  assert_true "without the file the same graph draws cubic C commands ($n)" test "${n:-0}" -gt 0
  teardown
}

test_diagram_render_config_allowlist_for_real() {
  echo "test: diagram render --config, for real: only the allowlisted Mermaid keys reach mermaid.initialize; dompurifyConfig, secure, securityLevel, startOnLoad and any __proto__/constructor/prototype key are dropped, each named on one warning line"
  _dg_real_ready "diagram config allowlist real render" || return 0
  unset DOC_SUPERPOWERS_DIAGRAM_CONFIG
  setup
  local out rc svg
  svg="$TEST_DIR/svg"
  # FORBID_TAGS b would strip the <b> of the label if dompurifyConfig reached
  # Mermaid's sanitiser: its <b> staying shows the key was dropped.
  printf '%s\n' '{"dompurifyConfig": {"FORBID_TAGS": ["b"]}, "startOnLoad": true, "theme": "base",' \
    ' "themeVariables": {"primaryColor": "#00ff00", "constructor": {"x": 1}},' \
    ' "flowchart": {"__proto__": {"curve": "basis"}, "curve": "linear"}, "notAKey": 1}' > look.json
  _dg_doc docs/s.md diagrams/s.png 'flowchart LR' '  A["<b>bold</b> text"] --> B'
  DOC_TOOLS_DIAGRAM_SVG_DIR="$svg" _dg_real_render out rc "diagram config allowlist real render" \
    --config look.json docs/s.md || { teardown; return 0; }
  assert_eq "0" "$rc" "the diagram renders with the config: exit 0 ($(printf '%s' "$out" | tail -n 2 | tr '\n' ' '))"
  assert_contains "$(cat "$svg/s.svg" 2>/dev/null)" "<b>bold</b>" "dompurifyConfig never reaches Mermaid: the label keeps its <b>"
  assert_contains "$(cat "$svg/s.svg" 2>/dev/null)" "#00ff00" "an allowlisted key (themeVariables) still reaches the theme"
  local warn
  warn=$(printf '%s\n' "$out" | grep -c 'not accepted' || true)
  assert_eq "1" "$warn" "one warning line names the dropped keys"
  local k
  for k in dompurifyConfig startOnLoad notAKey themeVariables.constructor flowchart.__proto__; do
    assert_contains "$(printf '%s\n' "$out" | grep 'not accepted')" "$k" "…naming $k"
  done
  assert_not_contains "$(printf '%s\n' "$out" | grep 'not accepted')" "primaryColor" "…and no accepted key"
  teardown
}

# _dg_svg_nodes <svg>: each flowchart node's id and translate, one a line.
_dg_svg_nodes() {
  grep -oE '<g class="node [^>]*>' "$1" | grep -oE 'flowchart-[A-Za-z0-9]+|translate\([^)]*\)' | paste -d' ' - -
}

test_diagram_render_nested_front_matter_for_real() {
  echo "test: diagram render, for real: settings nested under config: in a block's front matter reach the layout (ELK's node placement; the flowchart curve under the default layout; under ELK the curve has no effect)"
  _dg_real_ready "diagram nested front matter real render" || return 0
  unset DOC_SUPERPOWERS_DIAGRAM_CONFIG
  setup
  local out rc svg n
  svg="$TEST_DIR/svg"
  # The verbatim block of the list test, then the same front matter over a
  # graph large enough for the placement strategy to move nodes.
  _dg_doc docs/v.md diagrams/v.png '---' 'config:' '  layout: elk' '  elk:' \
    '    nodePlacementStrategy: BRANDES_KOEPF' '  flowchart:' '    curve: linear' '---' \
    'flowchart LR' '  A --> B'
  _dg_doc docs/bk.md diagrams/bk.png '---' 'config:' '  layout: elk' '  elk:' \
    '    nodePlacementStrategy: BRANDES_KOEPF' '  flowchart:' '    curve: linear' '---' "$_DG_BENT"
  _dg_doc docs/si.md diagrams/si.png '---' 'config:' '  layout: elk' '  elk:' \
    '    nodePlacementStrategy: SIMPLE' '  flowchart:' '    curve: linear' '---' "$_DG_BENT"
  _dg_doc docs/eb.md diagrams/eb.png '---' 'config:' '  layout: elk' '  elk:' \
    '    nodePlacementStrategy: BRANDES_KOEPF' '  flowchart:' '    curve: basis' '---' "$_DG_BENT"
  _dg_doc docs/dl.md diagrams/dl.png '---' 'config:' '  flowchart:' '    curve: linear' '---' "$_DG_BENT"
  _dg_doc docs/db.md diagrams/db.png '---' 'config:' '  flowchart:' '    curve: basis' '---' "$_DG_BENT"
  DOC_TOOLS_DIAGRAM_SVG_DIR="$svg" _dg_real_render out rc "diagram nested front matter real render" \
    docs/v.md docs/bk.md docs/si.md docs/eb.md docs/dl.md docs/db.md || { teardown; return 0; }
  assert_eq "0" "$rc" "six diagrams render: exit 0 ($(printf '%s' "$out" | tail -n 2 | tr '\n' ' '))"
  assert_contains "$out" "docs/diagrams/v.png" "the verbatim block renders to its PNG"
  assert_contains "$out" "ELK" "…with ELK"
  assert_eq "8" "$(_dg_svg_nodes "$svg/bk.svg" 2>/dev/null | wc -l | tr -d ' ')" "the BRANDES_KOEPF render places eight nodes"
  assert_true "nodePlacementStrategy reaches ELK: BRANDES_KOEPF and SIMPLE place the nodes differently" \
    test "$(_dg_svg_nodes "$svg/bk.svg" 2>/dev/null)" != "$(_dg_svg_nodes "$svg/si.svg" 2>/dev/null)"
  n=$(_dg_svg_paths "$svg/dl.svg" 2>/dev/null | grep -c C || true)
  assert_eq "10|0" "$(_dg_svg_paths "$svg/dl.svg" 2>/dev/null | wc -l | tr -d ' ')|$n" \
    "under the default layout, curve linear reaches the edges: ten edges, no cubic C commands"
  n=$(_dg_svg_paths "$svg/db.svg" 2>/dev/null | grep -c C || true)
  assert_true "…and curve basis draws cubic C commands ($n)" test "${n:-0}" -gt 0
  # Measured with the pinned Mermaid 12.3.0 and layout-elk 1.0.2: ELK routes
  # its own edges and does not read flowchart.curve. If a new pin changes
  # this, this assert is the one that says so.
  assert_eq "$(_dg_svg_paths "$svg/bk.svg" 2>/dev/null)" "$(_dg_svg_paths "$svg/eb.svg" 2>/dev/null)" \
    "under ELK, curve linear and basis draw the same edges"
  teardown
}

# Defence in depth behind the request interception: the page carries a
# Content-Security-Policy that names no network source, and Chrome starts
# with a dead proxy and a resolver that resolves nothing. Static: the real
# render tests show the page still renders under them.
test_diagram_renderer_closes_the_network_twice() {
  echo "test: diagram: render.mjs gives its page a CSP with no network source, and starts Chrome with a dead proxy (loopback not bypassed) and a resolver that resolves nothing"
  local src
  src=$(cat "$SCRIPT_DIR/diagram/render.mjs")
  assert_contains "$src" "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; script-src file: 'unsafe-eval' 'unsafe-inline'; style-src 'unsafe-inline' file:; img-src data: file:; font-src data: file:; connect-src 'none'\">" \
    "the page carries the CSP meta"
  assert_contains "$src" "'--proxy-server=127.0.0.1:9'" "Chrome starts with a dead proxy"
  assert_contains "$src" "'--proxy-bypass-list=<-loopback>'" "…that loopback does not bypass"
  assert_contains "$src" "'--host-resolver-rules=MAP * ~NOTFOUND'" "…and a resolver that resolves no host"
}

# R8 of the design: no tracked file outside the dated records and the release
# history names a renderer service or the Mermaid MCP tool, whose URL outputs
# put the diagram source in a link to an outside service. The needles are
# built from parts, so this file does not name them itself; the skill names
# the danger generically ("a renderer service", "an MCP tool's URL outputs").
test_diagram_no_renderer_service_is_named() {
  echo "test: diagram: no tracked file outside docs/plans, docs/issues, docs/archive, docs/superpowers and RELEASE-NOTES.md names a Mermaid renderer service or the Mermaid MCP tool"
  if ! git -C "$_DG_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    record_skip "diagram renderer-service guard: the plugin is not a git checkout"
    return 0
  fi
  local needle hits rc
  for needle in "mermaid""\\.ink" "kro""ki" "mcp__""mermaid"; do
    rc=0
    hits=$(git -C "$_DG_ROOT" grep -n -i -E -e "$needle" -- . \
      ':(exclude)docs/plans' ':(exclude)docs/issues' ':(exclude)docs/archive' \
      ':(exclude)docs/superpowers' ':(exclude)RELEASE-NOTES.md' 2>&1) || rc=$?
    assert_eq "1|" "$rc|$hits" "no tracked file names '${needle//\\/}'"
  done
  # The guard itself still finds a planted name.
  local probe
  probe=$(harness_mktemp_d diagram-guard-probe)
  git -C "$probe" init -q
  printf 'render it at https://%s/svg/x\n' "mermaid"".ink" > "$probe/notes.md"
  git -C "$probe" add notes.md
  rc=0
  git -C "$probe" grep -q -i -E -e "mermaid""\\.ink" -- . ':(exclude)docs/plans' || rc=$?
  assert_eq "0" "$rc" "control: the same search finds a planted name"
}

# --- archive: docs whose status is terminal for their type -------------------

# _ar_doc <path> <text>: write a doc with exactly <text> (printf %b, so "\n"
# and "\r" in <text> are line ends), creating its directory. A file git does
# not track yet is staged (a candidate must be tracked); a tracked one is not.
_ar_doc() {
  mkdir -p "$(dirname "$1")"
  printf '%b' "$2" > "$1"
  git --literal-pathspecs ls-files --error-unmatch -- "$1" >/dev/null 2>&1 \
    || git --literal-pathspecs add -- "$1"
}

# _ar_filler <n>: n plain lines, each ending in "\n" (as %b text).
_ar_filler() {
  local i=1 out=""
  while [ "$i" -le "$1" ]; do
    out="${out}filler line $i\\n"
    i=$((i + 1))
  done
  printf '%s' "$out"
}

# _ar_run <args…>: run archive from the current directory, outside CI (a
# CI runner sets CI and GITHUB_ACTIONS, and --apply refuses there); its
# stdout and stderr in AR_OUT, its exit status in AR_RC.
_ar_run() {
  AR_RC=0
  AR_OUT=$(CI='' GITHUB_ACTIONS='' "$DOC_TOOLS" archive "$@" 2>&1) || AR_RC=$?
}

test_archive_lists_nothing_by_default_and_writes_nothing() {
  echo "test: archive with no candidate says so, exits 0 and writes nothing"
  setup
  _ar_doc docs/plans/live.md "# Live\n\n**Status**: Draft\n"
  printf '%s\n' "docs/architecture.md::architecture" "docs/plans/live.md::plan" \
    | "$DOC_TOOLS" build-index >/dev/null 2>&1
  cp docs/.doc-index.json docs/.idx.before
  _ar_run --base main
  assert_eq "0" "$AR_RC" "exits 0"
  assert_eq "No archive candidates." "$AR_OUT" "says there is nothing to archive"
  assert_exit_code 0 "index bytes unchanged" cmp -s docs/.idx.before docs/.doc-index.json
  _ar_run
  assert_eq "0" "$AR_RC" "exits 0 when the default base (no origin) is missing"
  assert_eq "No archive candidates.
quiet: unavailable (base origin/main not found)" "$AR_OUT" "and says the quiet rule did not run"
  teardown
}

test_archive_status_front_matter_and_bold() {
  echo "test: archive reads a front-matter status and a bold status line either way"
  setup
  _ar_doc docs/issues/a.md "---\ntitle: A\nstatus: Resolved\n---\n# A\n"
  _ar_doc docs/adr/0001-x.md "# ADR 1\n\n**Status**: Superseded by ADR-7\n"
  _ar_doc docs/adr/0002-y.md "# ADR 2\n\n**Status:** Rejected\n"
  _ar_doc docs/adr/0003-z.md "# ADR 3\n\n**Status**: Accepted\n"
  _ar_doc docs/specs/s.md "# S\n\n**Status**: Implemented\n"
  printf '%s\n' "docs/issues/a.md::issue" "docs/adr/0001-x.md::adr" "docs/adr/0002-y.md::adr" \
    "docs/adr/0003-z.md::adr" "docs/specs/s.md::spec" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run
  assert_eq "0" "$AR_RC" "exits 0"
  assert_contains "$AR_OUT" "By status (3)" "three status candidates"
  assert_contains "$AR_OUT" "docs/issues/a.md" "front matter status: Resolved (issue) is listed"
  assert_contains "$AR_OUT" "docs/adr/0001-x.md" "**Status**: Superseded by ADR-7 (adr) is listed"
  assert_contains "$AR_OUT" "Superseded by ADR-7" "the status text is shown as written"
  assert_contains "$AR_OUT" "docs/adr/0002-y.md" "**Status:** Rejected (adr) is listed"
  assert_not_contains "$AR_OUT" "docs/adr/0003-z.md" "an Accepted ADR is not"
  assert_not_contains "$AR_OUT" "docs/specs/s.md" "an Implemented spec is not"
  teardown
}

test_archive_status_window_and_fences() {
  echo "test: archive reads a bold status only in the 20 lines after the front matter, outside fences"
  setup
  _ar_doc docs/plans/late.md "---\ntitle: Late\n---\n$(_ar_filler 21)**Status**: Completed\n"
  _ar_doc docs/plans/edge.md "---\ntitle: Edge\n---\n$(_ar_filler 19)**Status**: Completed\n"
  _ar_doc docs/plans/fenced.md "# Fenced\n\n\`\`\`\n**Status**: Completed\n\`\`\`\n"
  printf '%s\n' "docs/plans/late.md::plan" "docs/plans/edge.md::plan" "docs/plans/fenced.md::plan" \
    | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run
  assert_eq "0" "$AR_RC" "exits 0"
  assert_not_contains "$AR_OUT" "docs/plans/late.md" "a status on line 22 after the front matter is not read"
  assert_contains "$AR_OUT" "docs/plans/edge.md" "a status on line 20 after the front matter is read"
  assert_not_contains "$AR_OUT" "docs/plans/fenced.md" "a status inside a fenced block is not read"
  teardown
}

test_archive_status_template_line_is_draft() {
  echo "test: archive reads the template's status line as Draft, not as a terminal status"
  setup
  _ar_doc docs/plans/t.md "# T\n\n**Status**: Draft | In Review | Approved | Implemented | Superseded\n"
  echo "docs/plans/t.md::plan" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run --base main
  assert_eq "0" "$AR_RC" "exits 0"
  assert_eq "No archive candidates." "$AR_OUT" "the template line is not a status candidate"
  teardown
}

test_archive_plan_implemented_is_terminal() {
  echo "test: archive takes Implemented as terminal for a plan, not for a spec"
  setup
  _ar_doc docs/plans/p.md "---\nstatus: Implemented\n---\n# P\n"
  _ar_doc docs/specs/s.md "---\nstatus: Implemented\n---\n# S\n"
  printf '%s\n' "docs/plans/p.md::plan" "docs/specs/s.md::spec" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run
  assert_contains "$AR_OUT" "docs/plans/p.md" "an Implemented plan is a candidate"
  assert_not_contains "$AR_OUT" "docs/specs/s.md" "an Implemented spec is not"
  teardown
}

test_archive_crlf_status() {
  echo "test: archive reads a status in a CRLF file"
  setup
  _ar_doc docs/issues/c.md "---\r\nstatus: Resolved\r\n---\r\n# C\r\n"
  _ar_doc docs/adr/0001-c.md "# C\r\n\r\n**Status**: Rejected\r\n"
  printf '%s\n' "docs/issues/c.md::issue" "docs/adr/0001-c.md::adr" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run --json
  assert_eq "0" "$AR_RC" "exits 0"
  assert_json_field "$AR_OUT" '[.candidates[].doc] | sort | join(",")' "docs/adr/0001-c.md,docs/issues/c.md" \
    "status: Resolved\\r\\n and **Status**: Rejected\\r\\n match"
  assert_json_field "$AR_OUT" '[.candidates[].status] | sort | join(",")' "Rejected,Resolved" \
    "no CR is left in the status text"
  teardown
}

# --- amend: a dated AMENDED block at the end of a section ---------------------

_AM_SPEC="# S\n\n**Status**: Implemented\n\n## Intro\n\nintro text\n\n## Design\n\ndesign text\n\n### Detail\n\ndetail text\n\n\n## Notes\n\nnotes\n"
_AM_LC='awk -v h='"'"'{h}'"'"' '"'"'{ sub(/\r$/, "") } /^(```|~~~)/ { f = !f } !f && /^#+ / { n = index($0, " ") - 1; if (s && n <= l) s = 0; if ($0 == h) { s = 1; l = n } } s && !f && /^> .*\*\*AMENDED [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] / { if (b != "") print b; b = $0; next } b != "" && /^>/ { b = b " " $0; next } b != "" { print b; b = "" } END { if (b != "") print b }'"'"' '"'"'{doc}'"'"' | grep -F '"'"'{cite}'"'"

# _am_run <args…>: run amend from the current directory; its stdout and
# stderr in AM_OUT, its exit status in AM_RC. A body is given as a here-string.
_am_run() {
  AM_RC=0
  AM_OUT=$("$DOC_TOOLS" amend "$@" 2>&1) || AM_RC=$?
}

# _am_index <mapping line>…: build the index from the mapping lines.
_am_index() {
  printf '%s\n' "$@" | "$DOC_TOOLS" build-index --force >/dev/null 2>&1
}

# _am_landed <section> <doc> <cite>: the landed-check of
# references/spec-lifecycle-actions.md, with its placeholders filled; prints
# what it prints.
_am_landed() {
  local cmd="$_AM_LC"
  cmd="${cmd//\{h\}/$1}"
  cmd="${cmd//\{doc\}/$2}"
  cmd="${cmd//\{cite\}/$3}"
  sh -c "$cmd"
}

test_amend_writes_block_at_section_end() {
  echo "test: amend writes the block after the last line of the section, one blank line each side"
  setup
  local today bq='`'
  today=$(date +%F)
  _ar_doc docs/issues/i.md "# I\n"
  _ar_doc docs/specs/s.md "$_AM_SPEC"
  _am_index "docs/specs/s.md::spec"
  _am_run docs/specs/s.md --section '## Design' --what 'Sort by date' --cite docs/issues/i.md
  assert_eq "0" "$AM_RC" "exits 0"
  assert_eq "amended docs/specs/s.md § ## Design" "$AM_OUT" "says what it did"
  printf '%b' "# S\n\n**Status**: Implemented\n\n## Intro\n\nintro text\n\n## Design\n\ndesign text\n\n### Detail\n\ndetail text\n\n> ⚠️ **AMENDED $today — Sort by date.** Recorded in ${bq}docs/issues/i.md${bq}.\n\n\n## Notes\n\nnotes\n" > exp.out
  assert_exit_code 0 "the block is in place: one blank line before, the original two after, subsection included" cmp -s exp.out docs/specs/s.md
  printf '%b' "$_AM_SPEC" > orig.out
  sed '16,17d' docs/specs/s.md > stripped.out
  assert_exit_code 0 "without the blank and the block line, the bytes are the original's" cmp -s orig.out stripped.out
  _am_run docs/specs/s.md --section '## Design' --what 'Link it' --cite https://example.com/pr/1
  assert_eq "0" "$AM_RC" "a URL citation is not checked for existence"
  assert_contains "$(cat docs/specs/s.md)" "Recorded in ${bq}https://example.com/pr/1${bq}." "and is cited"
  teardown
}

test_amend_body_and_date() {
  echo "test: amend --body - adds the stdin lines as quoted lines; --date sets the date"
  setup
  local bq='`'
  _ar_doc docs/issues/i.md "# I\n"
  _ar_doc docs/specs/s.md "$_AM_SPEC"
  _am_index "docs/specs/s.md::spec"
  _am_run docs/specs/s.md --section '## Design' --what 'Sort by date' --cite docs/issues/i.md \
    --body - --date 2026-01-02 <<<$'Line one\n\nLine three'
  assert_eq "0" "$AM_RC" "exits 0"
  printf '%b' "# S\n\n**Status**: Implemented\n\n## Intro\n\nintro text\n\n## Design\n\ndesign text\n\n### Detail\n\ndetail text\n\n> ⚠️ **AMENDED 2026-01-02 — Sort by date.** Recorded in ${bq}docs/issues/i.md${bq}.\n> Line one\n>\n> Line three\n\n\n## Notes\n\nnotes\n" > exp.out
  assert_exit_code 0 "the body follows the first line, an empty line as '>'" cmp -s exp.out docs/specs/s.md
  teardown
}

test_amend_landed_by_form() {
  echo "test: amend --landed-by writes the in-plan form and the landed-check passes on both forms"
  setup
  local bq='`' out
  _ar_doc docs/issues/i.md "# I\n"
  _ar_doc docs/superpowers/plans/p.md "# P\n"
  _ar_doc docs/specs/s.md "$_AM_SPEC"
  _am_index "docs/specs/s.md::spec"
  _am_run docs/specs/s.md --section '## Design' --what 'Sort by date' --landed-by docs/superpowers/plans/p.md:3 --date 2026-01-02
  assert_eq "0" "$AM_RC" "exits 0"
  assert_contains "$(cat docs/specs/s.md)" "> ⚠️ **AMENDED 2026-01-02 — Sort by date.** Landed by ${bq}docs/superpowers/plans/p.md${bq} Task 3." "the in-plan form"
  out=$(_am_landed '## Design' docs/specs/s.md docs/superpowers/plans/p.md)
  assert_eq "1" "$(printf '%s\n' "$out" | grep -c .)" "the landed-check prints one line"
  _am_run docs/specs/s.md --section '## Design' --what 'Other' --cite docs/issues/i.md
  assert_eq "0" "$AM_RC" "a --cite amend exits 0"
  out=$(_am_landed '## Design' docs/specs/s.md docs/issues/i.md)
  assert_eq "1" "$(printf '%s\n' "$out" | grep -c .)" "the landed-check passes on the --cite form too"
  _am_run docs/specs/s.md --section '## Design' --what 'Dotted' --landed-by docs/superpowers/plans/p.md:N.0
  assert_eq "0" "$AM_RC" "a task token N.0 is taken"
  teardown
}

test_amend_adr() {
  echo "test: amend takes an accepted ADR"
  setup
  _ar_doc docs/issues/i.md "# I\n"
  _ar_doc docs/adr/0001-a.md "# A\n\n**Status**: Accepted\n\n## Consequences\n\ntext\n"
  _am_index "docs/adr/0001-a.md::adr"
  _am_run docs/adr/0001-a.md --section '## Consequences' --what 'Narrowed' --cite docs/issues/i.md
  assert_eq "0" "$AM_RC" "exits 0"
  assert_contains "$(cat docs/adr/0001-a.md)" "**AMENDED" "the block is written"
  teardown
}

# _am_case <doc_type> <status text> <message> <doc-name>: amend is refused
# (exit 1, the message on stderr) and the file is not touched.
_am_case() {
  local d=docs/specs
  [ "$1" = adr ] && d=docs/adr
  local f="$d/$4.md"
  _ar_doc "$f" "# X\n\n**Status**: $2\n\n## Design\n\nt\n"
  _am_index "$f::$1"
  cp "$f" "$f.before"
  _am_run "$f" --section '## Design' --what w --cite docs/issues/i.md
  assert_eq "1" "$AM_RC" "$1 at '$2': exits 1"
  assert_contains "$AM_OUT" "$3" "$1 at '$2': says '$3'"
  assert_exit_code 0 "$1 at '$2': the file is unchanged" cmp -s "$f.before" "$f"
}

test_amend_refuses_unapproved_and_terminal() {
  echo "test: amend refuses an unapproved text (edit directly) and a terminal one (not amendable)"
  setup
  _ar_doc docs/issues/i.md "# I\n"
  _am_case spec Draft "edit the text directly" a
  _am_case spec "In Review" "edit the text directly" b
  _am_case adr Proposed "edit the text directly" c
  _am_case adr "Superseded by ADR-7" "not amendable" d
  _am_case spec Deprecated "not amendable" e
  teardown
}

test_amend_refuses_bad_targets() {
  echo "test: amend refuses a doc outside the index, a doc of another type, a missing or repeated section, a missing record"
  setup
  _ar_doc docs/issues/i.md "# I\n"
  _ar_doc docs/specs/s.md "# S\n\n**Status**: Implemented\n\n## Design\n\nt\n\n## Other\n\nu\n\n## Other\n\nv\n"
  _ar_doc docs/specs/loose.md "# L\n\n**Status**: Implemented\n\n## Design\n\nt\n"
  _ar_doc docs/architecture.md "# A\n\n**Status**: Implemented\n\n## Design\n\nt\n"
  _am_index "docs/specs/s.md::spec" "docs/architecture.md::architecture"
  cp docs/specs/s.md s.before
  cp docs/specs/loose.md loose.before
  cp docs/architecture.md arch.before
  _am_run docs/specs/loose.md --section '## Design' --what w --cite docs/issues/i.md
  assert_eq "1" "$AM_RC" "a doc not in the index: exit 1"
  assert_contains "$AM_OUT" "not in the index" "says so"
  _am_run docs/architecture.md --section '## Design' --what w --cite docs/issues/i.md
  assert_eq "1" "$AM_RC" "a doc of type architecture: exit 1"
  _am_run docs/specs/s.md --section '## Missing' --what w --cite docs/issues/i.md
  assert_eq "1" "$AM_RC" "a heading that is absent: exit 1"
  assert_contains "$AM_OUT" "not found" "says so"
  _am_run docs/specs/s.md --section '## Other' --what w --cite docs/issues/i.md
  assert_eq "1" "$AM_RC" "a heading present twice: exit 1"
  assert_contains "$AM_OUT" "found 2 times" "says how many"
  _am_run docs/specs/s.md --section '## Design' --what w --cite docs/missing.md
  assert_eq "1" "$AM_RC" "a --cite path that does not exist: exit 1"
  _am_run docs/specs/s.md --section '## Design' --what w --landed-by docs/plans/none.md:1
  assert_eq "1" "$AM_RC" "a --landed-by plan that does not exist: exit 1"
  assert_exit_code 0 "the spec is unchanged" cmp -s s.before docs/specs/s.md
  assert_exit_code 0 "the unindexed doc is unchanged" cmp -s loose.before docs/specs/loose.md
  assert_exit_code 0 "the architecture doc is unchanged" cmp -s arch.before docs/architecture.md
  teardown
}

test_amend_refuses_bad_values() {
  echo "test: amend refuses an empty value, a newline or a backtick in --what or --cite, and a bad date (exit 2)"
  setup
  _ar_doc docs/issues/i.md "# I\n"
  _ar_doc docs/specs/s.md "$_AM_SPEC"
  _am_index "docs/specs/s.md::spec"
  cp docs/specs/s.md s.before
  local w
  for w in '' $'a\nb' 'a`b'; do
    _am_run docs/specs/s.md --section '## Design' --what "$w" --cite docs/issues/i.md
    assert_eq "2" "$AM_RC" "--what '${w//$'\n'/\\n}': exit 2"
    _am_run docs/specs/s.md --section '## Design' --what ok --cite "$w"
    assert_eq "2" "$AM_RC" "--cite '${w//$'\n'/\\n}': exit 2"
  done
  _am_run docs/specs/s.md --section '## Design' --what ok --cite docs/issues/i.md --date 2026-13-01x
  assert_eq "2" "$AM_RC" "a malformed date: exit 2"
  _am_run docs/specs/s.md --section '## Design' --what ok --cite docs/issues/i.md --date 2026-13-01
  assert_eq "2" "$AM_RC" "month 13: exit 2"
  assert_exit_code 0 "the spec is unchanged" cmp -s s.before docs/specs/s.md
  teardown
}

test_amend_usage() {
  echo "test: amend usage errors exit 2"
  setup
  _ar_doc docs/issues/i.md "# I\n"
  _ar_doc docs/specs/s.md "$_AM_SPEC"
  _am_index "docs/specs/s.md::spec"
  _am_run docs/specs/s.md --section '## Design' --what w
  assert_eq "2" "$AM_RC" "neither --cite nor --landed-by"
  _am_run docs/specs/s.md --section '## Design' --what w --cite docs/issues/i.md --landed-by docs/issues/i.md:1
  assert_eq "2" "$AM_RC" "both --cite and --landed-by"
  _am_run docs/specs/s.md --section '## Design' --what w --landed-by docs/issues/i.md
  assert_eq "2" "$AM_RC" "--landed-by with no :task"
  _am_run docs/specs/s.md --section '## Design' --what w --landed-by 'docs/issues/i.md:a b'
  assert_eq "2" "$AM_RC" "--landed-by with a bad task token"
  _am_run --section '## Design' --what w --cite docs/issues/i.md
  assert_eq "2" "$AM_RC" "no doc"
  _am_run docs/specs/s.md docs/specs/s.md --section '## Design' --what w --cite docs/issues/i.md
  assert_eq "2" "$AM_RC" "two docs"
  _am_run docs/specs/s.md --what w --cite docs/issues/i.md
  assert_eq "2" "$AM_RC" "no --section"
  _am_run docs/specs/s.md --section '## Design' --cite docs/issues/i.md
  assert_eq "2" "$AM_RC" "no --what"
  teardown
}

test_amend_dry_run_and_json() {
  echo "test: amend --dry-run writes nothing; --json reports the block"
  setup
  _ar_doc docs/issues/i.md "# I\n"
  _ar_doc docs/specs/s.md "$_AM_SPEC"
  _am_index "docs/specs/s.md::spec"
  cp docs/specs/s.md s.before
  cp docs/.doc-index.json idx.before
  _am_run docs/specs/s.md --section '## Design' --what 'Sort by date' --cite docs/issues/i.md --date 2026-01-02 --dry-run
  assert_eq "0" "$AM_RC" "dry-run exits 0"
  assert_contains "$AM_OUT" "> ⚠️ **AMENDED 2026-01-02 — Sort by date.**" "prints the block"
  assert_contains "$AM_OUT" "would insert at line 17" "and where it would go"
  assert_exit_code 0 "the file is unchanged" cmp -s s.before docs/specs/s.md
  assert_exit_code 0 "the index is unchanged" cmp -s idx.before docs/.doc-index.json
  _am_run docs/specs/s.md --section '## Design' --what 'Sort by date' --cite docs/issues/i.md --date 2026-01-02 --json
  assert_eq "0" "$AM_RC" "--json exits 0"
  assert_json_field "$AM_OUT" '.doc' "docs/specs/s.md" "doc"
  assert_json_field "$AM_OUT" '.section' "## Design" "section"
  assert_json_field "$AM_OUT" '.date' "2026-01-02" "date"
  assert_json_field "$AM_OUT" '.cite' "docs/issues/i.md" "cite"
  assert_json_field "$AM_OUT" '.line' "17" "line"
  assert_eq "$(sed -n 17p docs/specs/s.md)" "$(printf '%s\n' "> ⚠️ **AMENDED 2026-01-02 — Sort by date.** Recorded in \`docs/issues/i.md\`.")" "the line is the block's first line"
  _ar_doc docs/superpowers/plans/p.md "# P\n"
  _am_run docs/specs/s.md --section '## Intro' --what w --landed-by docs/superpowers/plans/p.md:2 --json
  assert_json_field "$AM_OUT" '.cite' "docs/superpowers/plans/p.md:2" "cite for --landed-by is <plan>:<task>"
  teardown
}

test_amend_fences() {
  echo "test: amend ignores headings inside fenced code, as the landed-check does"
  setup
  local f='```' bq='`' today
  today=$(date +%F)
  _ar_doc docs/issues/i.md "# I\n"
  _ar_doc docs/specs/s.md "# S\n\n**Status**: Implemented\n\n## Intro\n\n${f}\n## Design\n${f}\n\n## Design\n\ndesign text\n\n${f}\n## Notes\ncode\n${f}\n\nafter fence\n\n## Notes\n\nnotes\n"
  _am_index "docs/specs/s.md::spec"
  _am_run docs/specs/s.md --section '## Design' --what w --cite docs/issues/i.md
  assert_eq "0" "$AM_RC" "the fenced '## Design' does not make it ambiguous"
  printf '%b' "# S\n\n**Status**: Implemented\n\n## Intro\n\n${f}\n## Design\n${f}\n\n## Design\n\ndesign text\n\n${f}\n## Notes\ncode\n${f}\n\nafter fence\n\n> ⚠️ **AMENDED $today — w.** Recorded in ${bq}docs/issues/i.md${bq}.\n\n## Notes\n\nnotes\n" > exp.out
  assert_exit_code 0 "the block lands after the fence, before the real '## Notes'" cmp -s exp.out docs/specs/s.md
  teardown
}

test_amend_last_section_no_newline() {
  echo "test: amend on the file's last section, with no trailing newline, lands on its own line"
  setup
  local bq='`' today
  today=$(date +%F)
  _ar_doc docs/issues/i.md "# I\n"
  _ar_doc docs/specs/s.md "# S\n\n**Status**: Implemented\n\n## Design\n\nlast line"
  _am_index "docs/specs/s.md::spec"
  _am_run docs/specs/s.md --section '## Design' --what w --cite docs/issues/i.md
  assert_eq "0" "$AM_RC" "exits 0"
  printf '%b' "# S\n\n**Status**: Implemented\n\n## Design\n\nlast line\n\n> ⚠️ **AMENDED $today — w.** Recorded in ${bq}docs/issues/i.md${bq}.\n" > exp.out
  assert_exit_code 0 "one blank line, then the block, ending in a newline" cmp -s exp.out docs/specs/s.md
  teardown
}

test_amend_crlf() {
  echo "test: amend matches a CRLF heading and writes CRLF lines"
  setup
  local bq='`'
  _ar_doc docs/issues/i.md "# I\n"
  _ar_doc docs/specs/s.md "# S\r\n\r\n**Status**: Implemented\r\n\r\n## Design\r\n\r\ntext\r\n\r\n## Notes\r\n\r\nn\r\n"
  _am_index "docs/specs/s.md::spec"
  _am_run docs/specs/s.md --section '## Design' --what w --cite docs/issues/i.md --date 2026-01-02 --body - <<<$'one'
  assert_eq "0" "$AM_RC" "exits 0"
  printf '%b' "# S\r\n\r\n**Status**: Implemented\r\n\r\n## Design\r\n\r\ntext\r\n\r\n> ⚠️ **AMENDED 2026-01-02 — w.** Recorded in ${bq}docs/issues/i.md${bq}.\r\n> one\r\n\r\n## Notes\r\n\r\nn\r\n" > exp.out
  assert_exit_code 0 "every inserted line ends in CRLF" cmp -s exp.out docs/specs/s.md
  local out
  out=$(_am_landed '## Design' docs/specs/s.md docs/issues/i.md)
  assert_eq "1" "$(printf '%s\n' "$out" | grep -c .)" "the landed-check finds the block in a CRLF doc"
  teardown
}

test_amend_landed_check_copy() {
  echo "test: the landed-check these tests run is the one references/spec-lifecycle-actions.md prints"
  local ref mine p1='{h}' r1='{section-heading}' p2='{doc}' r2='{spec-path}' p3='{cite}' r3='{plan-path}'
  ref=$(grep -E "^[[:space:]]*awk -v h='\{section-heading\}'" "$SCRIPT_DIR/../references/spec-lifecycle-actions.md" | sed 's/^[[:space:]]*//' | sort -u)
  mine="$_AM_LC"
  mine="${mine//$p1/$r1}"
  mine="${mine//$p2/$r2}"
  mine="${mine//$p3/$r3}"
  assert_eq "$ref" "$mine" "byte-identical to every copy in the reference"
}

test_amend_temp_file_registered() {
  echo "test: amend registers its temp file for the EXIT cleanup, so INT/TERM mid-write leaves none"
  local body
  body=$(awk '/^cmd_amend\(\) \{/ { s = 1 } s { print } s && /^}/ { exit }' "$SCRIPT_DIR/doc-tools.sh")
  assert_contains "$body" '  _TMP_PATHS+=("$tmp")' "the temp file is in _TMP_PATHS"
  assert_eq "1" "$(grep -c 'mktemp' <<<"$body")" "one temp file"
}

test_amend_unclosed_fence() {
  echo "test: amend refuses a doc whose code fence never closes"
  setup
  local f='```'
  _ar_doc docs/issues/i.md "# I\n"
  _ar_doc docs/specs/s.md "# S\n\n**Status**: Implemented\n\n## Design\n\ntext\n\n${f}\ncode\n"
  _am_index "docs/specs/s.md::spec"
  cp docs/specs/s.md s.before
  _am_run docs/specs/s.md --section '## Design' --what w --cite docs/issues/i.md
  assert_eq "1" "$AM_RC" "exit 1"
  assert_contains "$AM_OUT" "amend: docs/specs/s.md: unclosed code fence; nothing written" "says so"
  assert_exit_code 0 "the spec is unchanged" cmp -s s.before docs/specs/s.md
  teardown
}

test_amend_refuses_outside_paths() {
  echo "test: amend refuses a --cite or --landed-by path outside the repository"
  setup
  _ar_doc docs/issues/i.md "# I\n"
  _ar_doc docs/specs/s.md "$_AM_SPEC"
  _am_index "docs/specs/s.md::spec"
  cp docs/specs/s.md s.before
  printf 'x\n' > ../outside-record.md
  local p
  for p in "$PWD/docs/issues/i.md" /etc/hosts ../outside-record.md docs/../../outside-record.md; do
    _am_run docs/specs/s.md --section '## Design' --what w --cite "$p"
    assert_eq "1" "$AM_RC" "--cite $p: exit 1"
    assert_contains "$AM_OUT" "amend: docs/specs/s.md: $p is outside the repository" "--cite $p: says so"
    _am_run docs/specs/s.md --section '## Design' --what w --landed-by "$p:1"
    assert_eq "1" "$AM_RC" "--landed-by $p:1: exit 1"
    assert_contains "$AM_OUT" "amend: docs/specs/s.md: $p is outside the repository" "--landed-by $p:1: says so"
  done
  /bin/rm -f ../outside-record.md
  assert_exit_code 0 "the spec is unchanged" cmp -s s.before docs/specs/s.md
  _am_run docs/specs/s.md --section '## Design' --what w --cite docs/specs/../issues/i.md
  assert_eq "0" "$AM_RC" "a '..' that stays inside is taken"
  teardown
}

test_amend_what_trailing_period() {
  echo "test: amend drops one trailing period from --what (the block adds its own)"
  setup
  local bq='`'
  _ar_doc docs/issues/i.md "# I\n"
  _ar_doc docs/specs/s.md "$_AM_SPEC"
  _am_index "docs/specs/s.md::spec"
  _am_run docs/specs/s.md --section '## Design' --what 'Sort by date.' --cite docs/issues/i.md --date 2026-01-02
  assert_eq "0" "$AM_RC" "exits 0"
  assert_contains "$(cat docs/specs/s.md)" "> ⚠️ **AMENDED 2026-01-02 — Sort by date.** Recorded in ${bq}docs/issues/i.md${bq}." "one period"
  assert_not_contains "$(cat docs/specs/s.md)" "date..**" "never two"
  _am_run docs/specs/s.md --section '## Design' --what '.' --cite docs/issues/i.md
  assert_eq "2" "$AM_RC" "a --what of only a period is empty: exit 2"
  teardown
}

test_amend_keeps_bytes_around_the_block() {
  echo "test: amend keeps every other byte: blank runs after the block, EOF blanks, a heading right after"
  setup
  local bq='`'
  _ar_doc docs/issues/i.md "# I\n"
  # a heading right after the last line: one separator is added
  _ar_doc docs/specs/s.md "# S\n\n**Status**: Implemented\n\n## Design\n\ntext\n## Notes\n\nn\n"
  _am_index "docs/specs/s.md::spec"
  _am_run docs/specs/s.md --section '## Design' --what w --cite docs/issues/i.md --date 2026-01-02
  printf '%b' "# S\n\n**Status**: Implemented\n\n## Design\n\ntext\n\n> ⚠️ **AMENDED 2026-01-02 — w.** Recorded in ${bq}docs/issues/i.md${bq}.\n\n## Notes\n\nn\n" > exp.out
  assert_exit_code 0 "a heading that followed directly is separated by one blank" cmp -s exp.out docs/specs/s.md
  # trailing blank lines at EOF stay after the block
  _ar_doc docs/specs/s.md "# S\n\n**Status**: Implemented\n\n## Design\n\ntext\n\n\n\n"
  _am_run docs/specs/s.md --section '## Design' --what w --cite docs/issues/i.md --date 2026-01-02
  printf '%b' "# S\n\n**Status**: Implemented\n\n## Design\n\ntext\n\n> ⚠️ **AMENDED 2026-01-02 — w.** Recorded in ${bq}docs/issues/i.md${bq}.\n\n\n\n" > exp.out
  assert_exit_code 0 "blank lines at EOF are kept after the block" cmp -s exp.out docs/specs/s.md
  # CRLF blank runs
  _ar_doc docs/specs/s.md "# S\r\n\r\n**Status**: Implemented\r\n\r\n## Design\r\n\r\ntext\r\n\r\n\r\n## Notes\r\n"
  _am_run docs/specs/s.md --section '## Design' --what w --cite docs/issues/i.md --date 2026-01-02
  printf '%b' "# S\r\n\r\n**Status**: Implemented\r\n\r\n## Design\r\n\r\ntext\r\n\r\n> ⚠️ **AMENDED 2026-01-02 — w.** Recorded in ${bq}docs/issues/i.md${bq}.\r\n\r\n\r\n## Notes\r\n" > exp.out
  assert_exit_code 0 "a CRLF blank run is kept as it was" cmp -s exp.out docs/specs/s.md
  teardown
}

test_amend_url_test_and_date_and_section_cr() {
  echo "test: amend takes a real URL scheme only, a pasted CR heading, and a calendar date"
  setup
  _ar_doc docs/issues/i.md "# I\n"
  _ar_doc docs/specs/s.md "$_AM_SPEC"
  _am_index "docs/specs/s.md::spec"
  _am_run docs/specs/s.md --section '## Design' --what w --cite docs/x://y
  assert_eq "1" "$AM_RC" "docs/x://y is a path, refused when missing"
  _am_run docs/specs/s.md --section $'## Design\r' --what w --cite docs/issues/i.md
  assert_eq "0" "$AM_RC" "a --section with a trailing CR matches"
  _am_run docs/specs/s.md --section '## Design' --what w --cite docs/issues/i.md --date 2026-02-31
  assert_eq "2" "$AM_RC" "2026-02-31 is refused"
  _am_run docs/specs/s.md --section '## Design' --what w --cite docs/issues/i.md --date 2025-02-29
  assert_eq "2" "$AM_RC" "29 Feb of a common year is refused"
  _am_run docs/specs/s.md --section '## Design' --what w --cite docs/issues/i.md --date 2028-02-29
  assert_eq "0" "$AM_RC" "29 Feb of a leap year is taken"
  teardown
}

# _am_attested_fixture: spec s.md on src/a.js, indexed, src moved and
# committed, then attested (unedited, code moved). Leaves the cwd in it.
_am_attested_fixture() {
  setup
  mkdir -p src docs/specs
  echo "a1" > src/a.js
  _ar_doc docs/issues/i.md "# I\n"
  _ar_doc docs/specs/s.md "$_AM_SPEC"
  git add -A && git commit -m "base" --quiet
  echo "docs/specs/s.md:src/:spec" | "$DOC_TOOLS" build-index --force >/dev/null 2>&1
  git add -A && git commit -m "index" --quiet
  git branch -f base-ref HEAD
  echo "a2" > src/a.js
  git add -A && git commit -m "move code" --quiet
  "$DOC_TOOLS" update-index docs/specs/s.md --unchanged-because "checked the sort" >/dev/null 2>&1
}

test_amend_records_the_edit() {
  echo "test: amend re-baselines the entry: current, last_verified set"
  setup
  _ar_doc docs/issues/i.md "# I\n"
  _ar_doc docs/specs/s.md "$_AM_SPEC"
  _am_index "docs/specs/s.md::spec"
  _am_run docs/specs/s.md --section '## Design' --what 'Sort by date' --cite docs/issues/i.md
  assert_eq "0" "$AM_RC" "exits 0"
  assert_json_field "$("$DOC_TOOLS" status docs/specs/s.md)" '.status' "current" "status reports current"
  assert_json_field "$(jq -c '.docs["docs/specs/s.md"]' docs/.doc-index.json)" '.last_verified != null' "true" "last_verified set"
  assert_json_field "$("$DOC_TOOLS" check-freshness)" '.docs["docs/specs/s.md"].status' "current" "check-freshness lists it current"
  _am_run docs/specs/s.md --section '## Design' --what 'Again' --cite docs/issues/i.md --dry-run
  assert_eq "0" "$AM_RC" "a dry run still exits 0"
  teardown
}

test_amend_is_never_attested() {
  echo "test: amend after an attested stamp drops attested; the range check lists nothing for the doc"
  _am_attested_fixture
  local e
  e=$(jq -c '.docs["docs/specs/s.md"]' docs/.doc-index.json)
  assert_json_field "$e" 'has("attested")' "true" "precondition: the entry is attested"
  assert_json_field "$("$DOC_TOOLS" attested)" '.count' "1" "precondition: attested lists the doc"
  _am_run docs/specs/s.md --section '## Design' --what 'Sort by date' --cite docs/issues/i.md
  assert_eq "0" "$AM_RC" "amend exits 0 ($AM_OUT)"
  e=$(jq -c '.docs["docs/specs/s.md"]' docs/.doc-index.json)
  assert_json_field "$e" 'has("attested")' "false" "the entry has no attested object"
  assert_json_field "$("$DOC_TOOLS" attested)" '.count' "0" "attested count is 0"
  assert_json_field "$("$DOC_TOOLS" check-freshness)" '.summary.attested' "0" "check-freshness attested is 0"
  git add -A && git commit -m "amend" --quiet
  local out
  out=$("$DOC_TOOLS" attested --range base-ref...HEAD 2>&1)
  assert_json_field "$out" '.count' "0" "range: not attested"
  assert_json_field "$out" '.unexplained_count' "0" "range: not unexplained"
  teardown
}

test_amend_takes_no_unchanged_because() {
  echo "test: amend --unchanged-because is a usage error and leaves the file alone"
  setup
  _ar_doc docs/issues/i.md "# I\n"
  _ar_doc docs/specs/s.md "$_AM_SPEC"
  _am_index "docs/specs/s.md::spec"
  local before
  before=$(cat docs/specs/s.md)
  _am_run docs/specs/s.md --section '## Design' --what 'x' --cite docs/issues/i.md --unchanged-because x
  assert_eq "2" "$AM_RC" "exit 2"
  assert_eq "$before" "$(cat docs/specs/s.md)" "file untouched"
  teardown
}

test_amend_in_ci_is_still_an_edit() {
  echo "test: amend under CI=true GITHUB_ACTIONS=true succeeds and carries no attested"
  _am_attested_fixture
  AM_RC=0
  AM_OUT=$(CI=true GITHUB_ACTIONS=true "$DOC_TOOLS" amend docs/specs/s.md --section '## Design' --what 'Sort' --cite docs/issues/i.md 2>&1) || AM_RC=$?
  assert_eq "0" "$AM_RC" "exits 0 ($AM_OUT)"
  assert_json_field "$(jq -c '.docs["docs/specs/s.md"]' docs/.doc-index.json)" 'has("attested")' "false" "no attested"
  teardown
}

test_archive_index_deprecated_is_status() {
  echo "test: archive lists an entry deprecated in the index, whatever its type and text"
  setup
  _ar_doc docs/guides/g.md "# G\n\n**Status**: Active\n"
  echo "docs/guides/g.md::guide" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  "$DOC_TOOLS" deprecate-entry docs/guides/g.md >/dev/null 2>&1
  _ar_run
  assert_contains "$AR_OUT" "docs/guides/g.md" "the deprecated guide is listed"
  assert_contains "$AR_OUT" "deprecated in index" "with detail 'deprecated in index'"
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[0].detail' "deprecated in index" "--json detail"
  assert_json_field "$AR_OUT" '.candidates[0].reason' "status" "--json reason"
  teardown
}

test_archive_superseded_by_alone_is_not_status() {
  echo "test: archive needs a terminal text status besides superseded_by"
  setup
  _ar_doc docs/adr/0001-a.md "# A\n\n**Status**: Accepted\n"
  _ar_doc docs/adr/0002-b.md "# B\n\n**Status**: Accepted\n"
  printf '%s\n' "docs/adr/0001-a.md::adr" "docs/adr/0002-b.md::adr" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  jq '.docs["docs/adr/0001-a.md"].superseded_by = "docs/adr/0002-b.md"' docs/.doc-index.json \
    > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
  _ar_run --base main
  assert_eq "No archive candidates." "$AR_OUT" "superseded_by with an Accepted text is not a status candidate"
  _ar_doc docs/adr/0001-a.md "# A\n\n**Status**: Superseded\n"
  _ar_run --json
  assert_json_field "$AR_OUT" '[.candidates[].doc] | join(",")' "docs/adr/0001-a.md" \
    "with the text Superseded it is"
  assert_json_field "$AR_OUT" '.candidates[0].detail' "superseded by docs/adr/0002-b.md" \
    "its detail names the successor"
  teardown
}

test_archive_skips_archive_and_outside_docs() {
  echo "test: archive never lists docs already under docs/archive/ or outside docs/"
  setup
  _ar_doc docs/archive/plans/x.md "---\nstatus: Completed\n---\n# X\n"
  _ar_doc README.md "# Readme\n\n**Status**: Deprecated\n"
  printf '%s\n' "docs/archive/plans/x.md::plan" "README.md::guide" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  "$DOC_TOOLS" deprecate-entry docs/archive/plans/x.md README.md >/dev/null 2>&1
  _ar_run --base main
  assert_eq "0" "$AR_RC" "exits 0"
  assert_eq "No archive candidates." "$AR_OUT" "neither is listed"
  teardown
}

test_archive_missing_file_is_not_candidate() {
  echo "test: archive does not list an indexed doc whose file is gone"
  setup
  _ar_doc docs/plans/m.md "---\nstatus: Completed\n---\n# M\n"
  _ar_doc docs/plans/n.md "# N\n"
  printf '%s\n' "docs/plans/m.md::plan" "docs/plans/n.md::plan" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  "$DOC_TOOLS" deprecate-entry docs/plans/n.md >/dev/null 2>&1
  rm -f docs/plans/m.md docs/plans/n.md
  _ar_run --base main
  assert_eq "0" "$AR_RC" "exits 0"
  assert_eq "No archive candidates." "$AR_OUT" "a missing doc is not a candidate, deprecated or not"
  teardown
}

test_archive_config_overrides_type() {
  echo "test: docs/archive/config.json replaces a type's phrases; the shared ones still apply"
  setup
  _ar_doc docs/plans/s.md "---\nstatus: Shipped\n---\n"
  _ar_doc docs/plans/c.md "---\nstatus: Completed\n---\n"
  _ar_doc docs/plans/d.md "---\nstatus: Deprecated\n---\n"
  printf '%s\n' "docs/plans/s.md::plan" "docs/plans/c.md::plan" "docs/plans/d.md::plan" \
    | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_doc docs/archive/config.json '{"terminal":{"plan":["shipped"]}}\n'
  _ar_run --json
  assert_eq "0" "$AR_RC" "exits 0"
  assert_json_field "$AR_OUT" '[.candidates[].doc] | sort | join(",")' "docs/plans/d.md,docs/plans/s.md" \
    "Shipped (config) and Deprecated (shared) are candidates; Completed (a replaced default) is not"
  _ar_doc docs/archive/config.json '[\n'
  cp docs/.doc-index.json docs/.idx.before
  _ar_run
  assert_eq "1" "$AR_RC" "an invalid config exits 1"
  assert_contains "$AR_OUT" "docs/archive/config.json" "and names the file"
  assert_exit_code 0 "index bytes unchanged" cmp -s docs/.idx.before docs/.doc-index.json
  _ar_doc docs/archive/config.json '{"terminal":{"plan":"shipped"}}\n'
  _ar_run
  assert_eq "1" "$AR_RC" "a phrase list that is not a list exits 1"
  _ar_doc docs/archive/config.json '{"quiet_days":-1}\n'
  _ar_run
  assert_eq "1" "$AR_RC" "a negative quiet_days exits 1"
  teardown
}

test_archive_json_shape() {
  echo "test: archive --json gives each candidate's fields and a summary"
  setup
  _ar_doc docs/issues/a.md "---\nstatus: Resolved\n---\n# A\n"
  echo "docs/issues/a.md::issue" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run --json
  assert_eq "0" "$AR_RC" "exits 0"
  assert_json_field "$AR_OUT" \
    '.candidates[0] | (["doc","doc_type","reason","status","detail","dest"] - keys) | length' "0" \
    "a candidate has doc, doc_type, reason, status, detail and dest"
  assert_json_field "$AR_OUT" '.candidates[0] | [.doc, .doc_type, .reason, .status, .detail] | join("|")' \
    "docs/issues/a.md|issue|status|Resolved|Resolved" "with their values"
  assert_json_field "$AR_OUT" '.candidates[0] | [.last_change, .blocked, (.mentions | length)] | tostring' \
    "[null,null,0]" "the fields later checks fill are present and empty"
  assert_json_field "$AR_OUT" '.summary.status' "1" "summary.status counts it"
  assert_json_field "$AR_OUT" '[.summary.quiet, .summary.blocked] | tostring' "[0,0]" "no quiet or blocked candidate"
  teardown
}

test_archive_dest_mirrors_path() {
  echo "test: archive's destination mirrors the path below docs/"
  setup
  _ar_doc docs/superpowers/plans/c.md "---\nstatus: Completed\n---\n# C\n"
  echo "docs/superpowers/plans/c.md::plan" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[0].dest' "docs/archive/superpowers/plans/c.md" "dest keeps the subpath"
  _ar_run
  assert_contains "$AR_OUT" "→ docs/archive/superpowers/plans/c.md" "the list shows it"
  teardown
}

test_archive_usage() {
  echo "test: archive's usage errors exit 2; --help exits 0"
  setup
  echo "docs/architecture.md::architecture" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run --json --apply
  assert_eq "2" "$AR_RC" "--json with --apply exits 2"
  _ar_run --quiet-days x
  assert_eq "2" "$AR_RC" "--quiet-days x exits 2"
  _ar_run --bogus
  assert_eq "2" "$AR_RC" "an unknown option exits 2"
  _ar_run docs/architecture.md
  assert_eq "2" "$AR_RC" "a doc path without --apply exits 2"
  _ar_run --quiet-days 0 --base origin/main
  assert_eq "0" "$AR_RC" "--quiet-days 0 and --base are taken"
  cd docs
  _ar_run
  assert_eq "2" "$AR_RC" "from a subdirectory exits 2"
  cd ..
  _ar_run --help
  assert_eq "0" "$AR_RC" "--help exits 0"
  assert_contains "$AR_OUT" "--apply [<doc>...]" "--help shows the apply form"
  assert_contains "$AR_OUT" "origin/HEAD" "--help says where the default base comes from"
  assert_contains "$AR_OUT" "--quiet-days" "--help describes --quiet-days"
  teardown
}

test_archive_status_doc_search_parity() {
  echo "test: archive reads unclosed front matter, a non-word front-matter status and a BOM as doc-search does"
  setup
  # Unclosed front matter is no front matter: its status: line is not read.
  _ar_doc docs/plans/u1.md "---\nstatus: Completed\ntitle: U\n\n**Status**: Draft\n"
  _ar_doc docs/plans/u2.md "---\nstatus: Draft\n\n**Status**: Completed\n"
  # A front-matter status that is not a word falls back to the bold line,
  # and a later status: key does not replace it (doc-search keeps the first).
  _ar_doc docs/plans/n1.md '---\nstatus: "\342\200\224"\n---\n**Status**: Completed\n'
  _ar_doc docs/plans/n2.md '---\nstatus: "\342\200\224"\nstatus: Draft\n---\n**Status**: Completed\n'
  # A UTF-8 BOM is dropped before front matter or a bold line.
  _ar_doc docs/plans/b1.md '\357\273\277---\nstatus: Completed\n---\n# B\n'
  _ar_doc docs/plans/b2.md '\357\273\277**Status**: Completed\n'
  printf '%s\n' docs/plans/u1.md::plan docs/plans/u2.md::plan docs/plans/n1.md::plan docs/plans/n2.md::plan \
    docs/plans/b1.md::plan docs/plans/b2.md::plan | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run --json --base main
  assert_eq "0" "$AR_RC" "exits 0"
  assert_json_field "$AR_OUT" '[.candidates[] | select(.reason == "status") | .doc] | sort | join(",")' \
    "docs/plans/b1.md,docs/plans/b2.md,docs/plans/n1.md,docs/plans/n2.md,docs/plans/u2.md" \
    "u2 (bold Completed), n1 and n2 (bold fallback), b1 and b2 (BOM) are terminal; u1 (bold Draft) is not"
  assert_json_field "$AR_OUT" '[.candidates[] | .status] | unique | join(",")' "Completed" \
    "each reads Completed"
  teardown
}

# --- archive: the quiet rule -------------------------------------------------

# _ar_commit_ago <days> <message>: commit what is staged, authored and
# committed <days> days ago.
_ar_commit_ago() {
  local when
  when="$(( $(date +%s) - $1 * 86400 )) +0000"
  GIT_COMMITTER_DATE="$when" GIT_AUTHOR_DATE="$when" git commit -q -m "$2"
}

# _ar_land <days> <path> <type> <text>: write a doc, index it and commit it
# (with the index) on the current branch <days> days ago.
_ar_land() {
  _ar_doc "$2" "$4"
  if [ -f docs/.doc-index.json ]; then
    echo "$2::$3" | "$DOC_TOOLS" add-entry >/dev/null 2>&1
  else
    echo "$2::$3" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  fi
  git add "$2" docs/.doc-index.json
  _ar_commit_ago "$1" "land $2"
}

test_archive_quiet_squash_merge() {
  echo "test: archive lists a plan that landed on the base 40 days ago as quiet"
  setup
  _ar_land 40 docs/plans/p.md plan "# P\n\n**Status**: Draft\n"
  _ar_run --base main
  assert_eq "0" "$AR_RC" "exits 0"
  assert_contains "$AR_OUT" "Landed and quiet, no terminal status (1)" "a quiet section with one row"
  assert_contains "$AR_OUT" "move only by name (\`archive --apply <doc>\`)" "which says how it moves"
  assert_contains "$AR_OUT" "docs/plans/p.md" "the plan is listed"
  assert_contains "$AR_OUT" "40 days" "with its age"
  assert_not_contains "$AR_OUT" "By status" "no status section"
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '.candidates[0] | [.doc, .reason, .status] | join("|")' "docs/plans/p.md|quiet|Draft" \
    "--json: a quiet candidate with its status text"
  assert_json_field "$AR_OUT" '.candidates[0].last_change.days >= 40' "true" "last_change.days >= 40"
  assert_json_field "$AR_OUT" '.candidates[0].last_change.commit' "$(git rev-parse HEAD | cut -c1-7)" \
    "last_change.commit is the landing commit, 7 characters"
  assert_json_field "$AR_OUT" '.candidates[0].last_change.date | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")' "true" \
    "last_change.date is a day"
  assert_json_field "$AR_OUT" '[.base, .quiet_days, .quiet_available, .quiet_unavailable_reason] | tostring' \
    '["main",30,true,null]' "base, quiet_days (default 30), quiet_available, no reason"
  assert_json_field "$AR_OUT" '.summary | [.status, .quiet] | tostring' "[0,1]" "summary.quiet counts it"
  _ar_run --json --base main --quiet-days 60
  assert_json_field "$AR_OUT" '.candidates | length' "0" "with --quiet-days 60 it is not quiet"
  _ar_doc docs/archive/config.json '{"quiet_days":45}\n'
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '[.quiet_days, (.candidates | length)] | tostring' "[45,0]" \
    "the config's quiet_days (45) is the default"
  _ar_run --json --base main --quiet-days 10
  assert_json_field "$AR_OUT" '[.quiet_days, (.candidates | length)] | tostring' "[10,1]" \
    "--quiet-days wins over the config"
  teardown
}

test_archive_quiet_merge_commit_dated_by_merge() {
  echo "test: archive dates a plan merged with --no-ff by the merge, not by the branch's commit"
  setup
  git checkout -q -b feat
  _ar_land 90 docs/plans/m.md plan "# M\n\n**Status**: Draft\n"
  git checkout -q main
  local when
  when="$(( $(date +%s) - 10 * 86400 )) +0000"
  GIT_COMMITTER_DATE="$when" GIT_AUTHOR_DATE="$when" git merge -q --no-ff -m "merge feat" feat
  _ar_run --json --base main
  assert_eq "0" "$AR_RC" "exits 0"
  assert_json_field "$AR_OUT" '.candidates | length' "0" "not quiet at 30 days: the merge is 10 days old"
  _ar_run --json --base main --quiet-days 5
  assert_json_field "$AR_OUT" '.candidates[0].last_change.days' "10" "its age is the merge's"
  assert_json_field "$AR_OUT" '.candidates[0].last_change.commit' "$(git rev-parse HEAD | cut -c1-7)" \
    "its last change is the merge commit"
  teardown
}

test_archive_quiet_feature_branch_only() {
  echo "test: archive never lists a plan that exists only on the feature branch as quiet"
  setup
  git checkout -q -b feat
  _ar_land 40 docs/plans/f.md plan "# F\n\n**Status**: Draft\n"
  _ar_run --json --base main
  assert_eq "0" "$AR_RC" "exits 0"
  assert_json_field "$AR_OUT" '[.quiet_available, (.candidates | length)] | tostring' "[true,0]" \
    "the quiet rule ran and lists nothing"
  teardown
}

test_archive_quiet_edit_at_head_or_worktree() {
  echo "test: archive does not list a landed plan as quiet when HEAD, the worktree or the staging area differs"
  setup
  _ar_land 40 docs/plans/e.md plan "# E\n\n**Status**: Draft\n"
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '.summary.quiet' "1" "landed and untouched: quiet"
  # Edited in a HEAD commit on a branch.
  git checkout -q -b feat
  echo "more" >> docs/plans/e.md
  git commit -q -am "edit e"
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '.summary.quiet' "0" "edited in a HEAD commit: not quiet"
  git checkout -q main
  # Edited in the worktree, uncommitted.
  echo "more" >> docs/plans/e.md
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '.summary.quiet' "0" "edited in the worktree: not quiet"
  # Staged.
  git add docs/plans/e.md
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '.summary.quiet' "0" "edited and staged: not quiet"
  # Staged, with the worktree file put back as it was.
  _ar_doc docs/plans/e.md "# E\n\n**Status**: Draft\n"
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '.summary.quiet' "0" "a staged edit alone: not quiet"
  git reset -q -- docs/plans/e.md
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '.summary.quiet' "1" "unstaged again: quiet"
  teardown
}

test_archive_quiet_shallow_clone() {
  echo "test: archive lists no quiet candidate in a shallow clone"
  setup
  _ar_land 40 docs/plans/s.md plan "# S\n\n**Status**: Draft\n"
  _ar_land 40 docs/issues/r.md issue "---\nstatus: Resolved\n---\n# R\n"
  git clone -q --depth 1 "file://$TEST_DIR" "$TEST_DIR/home/shallow" 2>/dev/null
  cd "$TEST_DIR/home/shallow"
  _ar_run --base main
  assert_eq "0" "$AR_RC" "exits 0"
  assert_contains "$AR_OUT" "quiet: unavailable (shallow clone)" "the list says why there are no quiet candidates"
  assert_contains "$AR_OUT" "docs/issues/r.md" "status candidates are still listed"
  assert_not_contains "$AR_OUT" "docs/plans/s.md" "the plan is not"
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '[.quiet_available, .quiet_unavailable_reason, .summary.quiet] | tostring' \
    '[false,"shallow clone",0]' "--json: quiet unavailable, the reason, none listed"
  cd "$TEST_DIR"
  teardown
}

test_archive_quiet_missing_base() {
  echo "test: archive with a missing base lists no quiet candidate, still lists status ones, exits 0"
  setup
  _ar_land 40 docs/plans/q.md plan "# Q\n\n**Status**: Draft\n"
  _ar_land 40 docs/issues/r.md issue "---\nstatus: Resolved\n---\n# R\n"
  _ar_run --base nope
  assert_eq "0" "$AR_RC" "exits 0"
  assert_contains "$AR_OUT" "quiet: unavailable (base nope not found)" "the list says the base is missing"
  assert_contains "$AR_OUT" "docs/issues/r.md" "the status candidate is listed"
  assert_not_contains "$AR_OUT" "docs/plans/q.md" "the plan is not"
  _ar_run --json --base nope
  assert_json_field "$AR_OUT" '[.base, .base_commit, .quiet_available, .quiet_unavailable_reason] | tostring' \
    '["nope",null,false,"base nope not found"]' "--json: no base commit, the reason"
  _ar_run --json --base=--all
  assert_json_field "$AR_OUT" '.quiet_unavailable_reason' "base --all not found" "an option-shaped base is not found"
  teardown
}

test_archive_quiet_zero_days() {
  echo "test: archive --quiet-days 0 lists a plan that landed today"
  setup
  _ar_land 0 docs/plans/z.md plan "# Z\n\n**Status**: Draft\n"
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '.summary.quiet' "0" "not quiet at 30 days"
  _ar_run --json --base main --quiet-days 0
  assert_json_field "$AR_OUT" '[.summary.quiet, .candidates[0].last_change.days] | tostring' "[1,0]" \
    "quiet at 0 days, 0 days old"
  teardown
}

test_archive_header_names_base_commit() {
  echo "test: archive's header names the base, its commit and its date, and the quiet days"
  setup
  _ar_doc docs/issues/r.md "---\nstatus: Resolved\n---\n# R\n"
  echo "docs/issues/r.md::issue" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  git add docs/issues/r.md docs/.doc-index.json
  GIT_COMMITTER_DATE="2030-01-02T12:00:00 +0000" GIT_AUTHOR_DATE="2030-01-02T12:00:00 +0000" git commit -q -m "r"
  local short
  short=$(git rev-parse main | cut -c1-7)
  _ar_run --base main
  assert_eq "0" "$AR_RC" "exits 0"
  assert_contains "$AR_OUT" "Archive candidates (base main at $short, 2030-01-02; quiet after 30 days)" \
    "the header names the base commit and its date"
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '[.base_commit, .base_date] | join(" ")' "$short 2030-01-02" "--json: base_commit, base_date"
  teardown
}

test_archive_quiet_audit_type() {
  echo "test: archive lists a landed audit report with no status as quiet, not a guide"
  setup
  _ar_land 40 docs/plans/a.md audit "# Audit\n\nFindings.\n"
  _ar_land 40 docs/guides/g.md guide "# Guide\n"
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '[.candidates[] | .doc + ":" + .reason] | join(",")' "docs/plans/a.md:quiet" \
    "the audit is quiet; the guide is not"
  assert_json_field "$AR_OUT" '.candidates[0].status' "null" "with no status text"
  _ar_run --base main
  assert_contains "$AR_OUT" "audit  —" "the list shows — for no status"
  teardown
}

test_archive_quiet_superseded_by_any_type() {
  echo "test: archive lists a landed entry with superseded_by and a living text as quiet, whatever its type"
  setup
  _ar_doc docs/adr/0002-b.md "# B\n\n**Status**: Accepted\n"
  echo "docs/adr/0002-b.md::adr" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_land 40 docs/adr/0001-a.md adr "# A\n\n**Status**: Accepted\n"
  jq '.docs["docs/adr/0001-a.md"].superseded_by = "docs/adr/0002-b.md"' docs/.doc-index.json \
    > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '[.candidates[] | .doc + ":" + .reason] | join(",")' "docs/adr/0001-a.md:quiet" \
    "the superseded ADR is quiet (the uncommitted successor is not a candidate)"
  assert_json_field "$AR_OUT" '.candidates[0].detail' "Accepted; superseded_by docs/adr/0002-b.md" \
    "its detail names the successor"
  teardown
}

test_archive_quiet_odd_path() {
  echo "test: archive reads the history of a doc whose name holds a space and glob characters literally"
  setup
  _ar_land 40 "docs/plans/a b[1]*.md" plan "# A\n\n**Status**: Draft\n"
  _ar_doc "docs/plans/a b1x.md" "# Other\n"
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '[.candidates[] | .doc + ":" + .reason] | join(",")' "docs/plans/a b[1]*.md:quiet" \
    "the doc is quiet"
  teardown
}

test_archive_quiet_old_git() {
  echo "test: archive's quiet rule is unavailable with git older than 2.31"
  setup
  _ar_land 40 docs/plans/o.md plan "# O\n\n**Status**: Draft\n"
  local real_git
  real_git=$(command -v git)
  mkdir -p "$TEST_DIR/home/bin"
  printf '#!/bin/sh\nif [ "$1" = "--version" ]; then echo "git version 2.30.9"; exit 0; fi\nexec "%s" "$@"\n' \
    "$real_git" > "$TEST_DIR/home/bin/git"
  chmod +x "$TEST_DIR/home/bin/git"
  AR_RC=0
  AR_OUT=$(PATH="$TEST_DIR/home/bin:$PATH" "$DOC_TOOLS" archive --json --base main 2>&1) || AR_RC=$?
  assert_eq "0" "$AR_RC" "exits 0"
  assert_json_field "$AR_OUT" '[.quiet_available, .quiet_unavailable_reason, .summary.quiet] | tostring' \
    '[false,"git older than 2.31",0]' "quiet unavailable, the reason"
  teardown
}

test_archive_quiet_newest_change_dates_it() {
  echo "test: archive dates a plan changed twice on the base by its newer change"
  setup
  _ar_land 60 docs/plans/p.md plan "# P\n\n**Status**: Draft\n"
  echo "more" >> docs/plans/p.md
  git add docs/plans/p.md
  _ar_commit_ago 35 "edit p"
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '.candidates[0].last_change.days' "35" "its age is the newer change's"
  assert_json_field "$AR_OUT" '.candidates[0].last_change.commit' "$(git rev-parse HEAD | cut -c1-7)" \
    "its last change is the newer commit"
  teardown
}

test_archive_quiet_each_path_its_own_age() {
  echo "test: archive dates each of two quiet plans by its own last change, in one pass"
  setup
  _ar_land 50 docs/plans/p1.md plan "# P1\n\n**Status**: Draft\n"
  local c1
  c1=$(git rev-parse HEAD | cut -c1-7)
  _ar_land 40 docs/plans/p2.md plan "# P2\n\n**Status**: Draft\n"
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '[.candidates[] | "\(.doc):\(.last_change.days)"] | sort | join(",")' \
    "docs/plans/p1.md:50,docs/plans/p2.md:40" "each plan has its own age"
  assert_json_field "$AR_OUT" '.candidates[] | select(.doc == "docs/plans/p1.md") | .last_change.commit' "$c1" \
    "p1's last change is its own landing commit"
  teardown
}

test_archive_base_empty_is_usage() {
  echo "test: archive --base= with an empty value is a usage error"
  setup
  echo "docs/architecture.md::architecture" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run --base=
  assert_eq "2" "$AR_RC" "--base= exits 2"
  assert_contains "$AR_OUT" "--base" "and names the option"
  teardown
}

test_archive_status_display_trims_trailing_markup() {
  echo "test: archive shows a status without its closing markup; matching is unchanged"
  setup
  _ar_doc docs/plans/a.md "# A\n\n**Status**: \`Cancelled\`\n"
  _ar_doc docs/plans/b.md "# B\n\n**Status**: **Completed**\n"
  _ar_doc docs/plans/c.md "# C\n\n**Status**: _Draft_\n"
  printf '%s\n' "docs/plans/a.md::plan" "docs/plans/b.md::plan" "docs/plans/c.md::plan" \
    | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run --json
  assert_json_field "$AR_OUT" '[.candidates[] | select(.reason == "status") | "\(.doc)=\(.status)"] | sort | join(",")' \
    "docs/plans/a.md=Cancelled,docs/plans/b.md=Completed" "Cancelled and Completed, trimmed, are terminal"
  _ar_run
  assert_contains "$AR_OUT" "Cancelled → docs/archive/plans/a.md" "the list shows \`Cancelled\` as Cancelled"
  teardown
}

test_archive_status_underscore_emphasis_not_terminal() {
  echo "test: archive matches the status as written: _Completed_ is not terminal (as in doc-search)"
  setup
  _ar_doc docs/plans/u.md "---\nstatus: _Completed_\n---\n# U\n"
  _ar_doc docs/plans/v.md "# V\n\n**Status**: _Completed_\n"
  printf '%s\n' "docs/plans/u.md::plan" "docs/plans/v.md::plan" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run --json --base main
  assert_eq "0" "$AR_RC" "exits 0"
  assert_json_field "$AR_OUT" '[.candidates[] | select(.reason == "status")] | length' "0" \
    "neither front-matter nor bold _Completed_ is a status candidate"
  teardown
}

test_archive_config_shared_phrases_add() {
  echo "test: docs/archive/config.json's \"*\" list adds to the shared phrases"
  setup
  _ar_doc docs/guides/g.md "---\nstatus: Retired\n---\n"
  _ar_doc docs/guides/h.md "---\nstatus: Deprecated\n---\n"
  printf '%s\n' "docs/guides/g.md::guide" "docs/guides/h.md::guide" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_doc docs/archive/config.json '{"terminal":{"*":["retired"]}}\n'
  _ar_run --json
  assert_json_field "$AR_OUT" '[.candidates[].doc] | sort | join(",")' "docs/guides/g.md,docs/guides/h.md" \
    "Retired (added) and Deprecated (a shared default) are both candidates"
  teardown
}

# --- archive: blocked candidates ---------------------------------------------

test_archive_blocked_destination_exists() {
  echo "test: archive blocks a candidate whose destination exists on disk or as an index key"
  setup
  _ar_doc docs/issues/a.md "---\nstatus: Resolved\n---\n# A\n"
  _ar_doc docs/issues/b.md "---\nstatus: Resolved\n---\n# B\n"
  printf '%s\n' "docs/issues/a.md::issue" "docs/issues/b.md::issue" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_doc docs/archive/issues/a.md "# old A\n"
  _ar_run --json
  assert_eq "0" "$AR_RC" "exits 0"
  assert_json_field "$AR_OUT" '.candidates[] | select(.doc == "docs/issues/a.md") | .blocked' "destination exists" \
    "a destination on disk blocks"
  assert_json_field "$AR_OUT" '.candidates[] | select(.doc == "docs/issues/b.md") | .blocked' "null" \
    "a free destination does not"
  assert_json_field "$AR_OUT" '[.summary.status, .summary.blocked] | tostring' "[1,1]" "summary.blocked counts it; summary.status only the unblocked one"
  _ar_run
  assert_contains "$AR_OUT" "By status (1)" "the status section holds the unblocked candidate"
  assert_contains "$AR_OUT" "Blocked (1)" "a Blocked section holds the other"
  assert_contains "$AR_OUT" "docs/issues/a.md  issue  destination exists" "with its reason"
  rm -f docs/archive/issues/a.md
  jq '.docs["docs/archive/issues/b.md"] = {doc_type: "issue"}' docs/.doc-index.json \
    > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
  _ar_run --json
  assert_json_field "$AR_OUT" '[.candidates[] | "\(.doc)=\(.blocked)"] | sort | join(",")' \
    "docs/issues/a.md=null,docs/issues/b.md=destination exists" "an index key at the destination blocks"
  teardown
}

test_archive_blocked_untracked_file() {
  echo "test: archive blocks a candidate git does not track"
  setup
  mkdir -p docs/issues
  printf -- '---\nstatus: Resolved\n---\n# U\n' > docs/issues/u.md
  echo "docs/issues/u.md::issue" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[0].blocked' "not tracked by git" "an untracked doc is blocked"
  _ar_run
  assert_contains "$AR_OUT" "Blocked (1)" "under Blocked"
  assert_not_contains "$AR_OUT" "By status" "and not under By status"
  git add docs/issues/u.md
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[0].blocked' "null" "staged, it is tracked"
  teardown
}

# _ar_ledger <config-json>: turn the work ledger on with that config.
_ar_ledger() {
  _ar_doc docs/ledger/config.json "$1\n"
}

# _ar_item <path> <frontmatter lines…>: a ledger item file, staged.
_ar_item() {
  local f="$1" body="---\n"
  shift
  while [ $# -gt 0 ]; do body="$body$1\n"; shift; done
  _ar_doc "$f" "$body---\n# $(basename "$f" .md)\n"
}

test_archive_ledger_derived_decides() {
  echo "test: on a ledger host the ledger's derived status decides for its items"
  setup
  _ar_ledger '{"items":{"archive_globs":["docs/archive/issues/*.md","docs/old/*.md"]}}'
  _ar_item docs/issues/a.md "key: app-1" "ledger: app" "status: Fixed" "owed: deploy"
  _ar_item docs/issues/b.md "key: app-2" "ledger: app" "status: Closed"
  _ar_item docs/old/c.md "key: app-3" "ledger: app" "status: Closed"
  printf '%s\n' "docs/issues/a.md::issue" "docs/issues/b.md::issue" "docs/old/c.md::issue" \
    | "$DOC_TOOLS" build-index >/dev/null 2>&1
  "$DOC_TOOLS" deprecate-entry docs/issues/a.md >/dev/null 2>&1
  git commit -q -m items
  _ar_run --json
  assert_eq "0" "$AR_RC" "exits 0"
  assert_json_field "$AR_OUT" '[.candidates[].doc] | join(",")' "docs/issues/b.md" \
    "only the closed item: merged · owed (Fixed, even deprecated in the index) and archived are not"
  assert_json_field "$AR_OUT" '.candidates[0] | [.reason, .detail, .blocked] | tostring' \
    '["status","ledger: closed",null]' "a status candidate with the ledger's words"
  assert_json_field "$AR_OUT" '[.ledger_available, .ledger_unavailable_reason] | tostring' '[true,null]' \
    "--json: the ledger answered"
  teardown
}

test_archive_ledger_unavailable_no_issue_candidates() {
  echo "test: when ledger ls fails, no issue doc is a status candidate and the list says why"
  setup
  _ar_ledger '[]'
  _ar_item docs/issues/r.md "key: app-1" "ledger: app" "status: Resolved"
  _ar_doc docs/plans/p.md "---\nstatus: Completed\n---\n# P\n"
  printf '%s\n' "docs/issues/r.md::issue" "docs/plans/p.md::plan" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run --base main
  assert_eq "0" "$AR_RC" "exits 0"
  assert_contains "$AR_OUT" "ledger items: unavailable (" "the list says the ledger did not answer"
  assert_contains "$AR_OUT" "docs/ledger/config.json" "naming the ledger's error"
  assert_not_contains "$AR_OUT" "docs/issues/r.md" "the issue is not listed"
  assert_contains "$AR_OUT" "docs/plans/p.md" "the plan still is"
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '.ledger_available' "false" "--json: ledger_available false"
  assert_json_field "$AR_OUT" '.ledger_unavailable_reason | test("config.json")' "true" "--json: the reason"
  teardown
}

test_archive_ledger_archive_globs_block() {
  echo "test: on a ledger host an item whose destination no archive_glob matches is blocked"
  setup
  _ar_ledger '{"items":{"archive_globs":["docs/old/*.md"]}}'
  _ar_item docs/issues/b.md "key: app-2" "ledger: app" "status: Closed"
  _ar_doc docs/plans/p.md "---\nstatus: Completed\n---\n# P\n"
  printf '%s\n' "docs/issues/b.md::issue" "docs/plans/p.md::plan" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run --json
  assert_json_field "$AR_OUT" '[.candidates[] | "\(.doc)=\(.blocked)"] | sort | join(",")' \
    "docs/issues/b.md=destination not in items.archive_globs,docs/plans/p.md=null" \
    "the item is blocked; a doc that is no item is not"
  _ar_run
  assert_contains "$AR_OUT" "destination not in items.archive_globs" "the list gives the reason"
  _ar_ledger '{"items":{"archive_globs":["docs/archive/**/*.md"]}}'
  _ar_run --json
  assert_json_field "$AR_OUT" '.summary.blocked' "0" "a ** glob that matches the destination does not block"
  teardown
}

test_archive_ledger_map_blocks() {
  echo "test: on a ledger host a candidate named in the legacy or finalized map is blocked"
  setup
  _ar_ledger '{}'
  _ar_item docs/issues/b.md "key: app-2" "ledger: app" "status: Closed"
  _ar_item docs/issues/c.md "key: app-3" "ledger: app" "status: Closed"
  _ar_item docs/issues/d.md "key: app-4" "ledger: app" "status: Closed"
  printf '%s\n' "docs/issues/b.md::issue" "docs/issues/c.md::issue" "docs/issues/d.md::issue" \
    | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_doc docs/ledger/legacy.json '{"old#3": "docs/issues/b.md", "old#4": {"archived": "docs/archive/x.md#row-4"}}\n'
  _ar_doc docs/ledger/finalized.json '{"app-~ab12": "docs/issues/c.md"}\n'
  _ar_run --json
  assert_json_field "$AR_OUT" '[.candidates[] | "\(.doc)=\(.blocked)"] | sort | join(",")' \
    "docs/issues/b.md=path named in docs/ledger/legacy.json,docs/issues/c.md=path named in docs/ledger/finalized.json,docs/issues/d.md=null" \
    "each map names its file"
  teardown
}

# _ar_sidecar <file> <doc> <claims-json>: a spec-claims sidecar.
_ar_sidecar() {
  _ar_doc "$1" "{\"schema\": 1, \"doc\": \"$2\", \"claims\": $3}\n"
}

test_archive_claims_doc_sidecar_blocks_until_retired() {
  echo "test: archive blocks a doc whose sidecar holds a claim that is not retired"
  setup
  _ar_doc docs/adr/0001-a.md "# A\n\n**Status**: Superseded\n"
  echo "docs/adr/0001-a.md::adr" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_sidecar docs/spec-claims/0001-a.json docs/adr/0001-a.md \
    '[{"id": "0001-a#x", "status": "retired", "tracker": null}, {"id": "0001-a#y", "status": "built", "tracker": null}]'
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[0].blocked' "spec claims not retired (docs/spec-claims/0001-a.json)" \
    "one live claim blocks"
  _ar_sidecar docs/spec-claims/0001-a.json docs/adr/0001-a.md \
    '[{"id": "0001-a#x", "status": "retired", "tracker": null}, {"id": "0001-a#y", "status": "retired", "tracker": null}]'
  # Neither config.json nor a file in a subdirectory is a sidecar.
  _ar_doc docs/spec-claims/config.json '{"doc": "docs/adr/0001-a.md", "claims": [{"id": "c#z", "status": "built"}]}\n'
  _ar_sidecar docs/spec-claims/sub/0001-a.json docs/adr/0001-a.md '[{"id": "s#z", "status": "built", "tracker": null}]'
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[0].blocked' "null" "every claim retired: not blocked"
  teardown
}

test_archive_claims_tracker_blocks() {
  echo "test: archive blocks a doc that is the tracker of a claim that is not retired"
  setup
  _ar_doc docs/issues/t.md "---\nstatus: Resolved\n---\n# T\n"
  echo "docs/issues/t.md::issue" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_sidecar docs/spec-claims/s.json docs/specs/s.md \
    '[{"id": "s#old", "status": "retired", "tracker": "docs/issues/t.md"}, {"id": "s#y", "status": "unbuilt", "tracker": "docs/issues/t.md"}]'
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[0].blocked' "tracker of unretired claim s#y" "the live claim blocks"
  _ar_sidecar docs/spec-claims/s.json docs/specs/s.md \
    '[{"id": "s#old", "status": "retired", "tracker": "docs/issues/t.md"}]'
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[0].blocked' "null" "a retired claim's tracker does not"
  teardown
}

test_archive_claims_open_gate_blocks_plan() {
  echo "test: archive blocks a plan whose claims gate has a chunk record and no final.json"
  setup
  _ar_doc docs/plans/2026-01-01-p.md "---\nstatus: Completed\n---\n# P\n"
  echo "docs/plans/2026-01-01-p.md::plan" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_doc docs/spec-claims/gates/2026-01-01-p/chunk-1.json '{"schema": 1}\n'
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[0].blocked' "claims gate open (docs/spec-claims/gates/2026-01-01-p/)" \
    "an open gate blocks"
  _ar_doc docs/spec-claims/gates/2026-01-01-p/final.json '{"schema": 1}\n'
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[0].blocked' "null" "a final.json closes it"
  teardown
}

test_archive_claims_open_gate_blocks_any_type() {
  echo "test: archive blocks any candidate with an open claims gate, an untyped one too"
  setup
  _ar_doc docs/plans/2026-01-02-u.md "# U\n"
  echo "docs/plans/2026-01-02-u.md::" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  "$DOC_TOOLS" deprecate-entry docs/plans/2026-01-02-u.md >/dev/null 2>&1
  _ar_doc docs/spec-claims/gates/2026-01-02-u/chunk-1.json '{"schema": 1}\n'
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[0] | [.doc, .doc_type, .reason] | tostring' \
    '["docs/plans/2026-01-02-u.md",null,"status"]' "the untyped plan is a status candidate"
  assert_json_field "$AR_OUT" '.candidates[0].blocked' "claims gate open (docs/spec-claims/gates/2026-01-02-u/)" \
    "its open gate blocks it"
  teardown
}

test_archive_summary_counts_unblocked() {
  echo "test: archive's summary.status and summary.quiet count only unblocked candidates"
  setup
  _ar_doc docs/issues/a.md "---\nstatus: Resolved\n---\n# A\n"
  mkdir -p docs/issues
  printf -- '---\nstatus: Resolved\n---\n# U\n' > docs/issues/u.md
  printf '%s\n' "docs/issues/a.md::issue" "docs/issues/u.md::issue" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run --json
  assert_json_field "$AR_OUT" '.summary | [.status, .quiet, .blocked] | tostring' "[1,0,1]" \
    "status counts the movable one, blocked the other"
  teardown
}

test_archive_columns_align_across_sections() {
  echo "test: archive's sections share their doc and type columns; each pads its own detail"
  setup
  _ar_doc docs/plans/a-longer-name.md "---\nstatus: Completed\n---\n# A\n"
  _ar_doc docs/adr/0001-b.md "# B\n\n**Status**: Superseded by ADR-9\n"
  mkdir -p docs/issues
  printf -- '---\nstatus: Resolved\n---\n# U\n' > docs/issues/u.md
  printf '%s\n' "docs/plans/a-longer-name.md::plan" "docs/adr/0001-b.md::adr" "docs/issues/u.md::issue" \
    | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run
  assert_contains "$AR_OUT" "  docs/plans/a-longer-name.md  plan   Completed           → docs/archive/plans/a-longer-name.md" \
    "a status row: the detail is padded to its section's widest"
  assert_contains "$AR_OUT" "  docs/adr/0001-b.md           adr    Superseded by ADR-9 → docs/archive/adr/0001-b.md" \
    "the widest detail"
  assert_contains "$AR_OUT" "  docs/issues/u.md             issue  not tracked by git" \
    "a blocked row uses the same doc and type columns"
  teardown
}

test_archive_ledger_unavailable_item_globs_mute() {
  echo "test: when ledger ls fails, a doc items.globs matches is no candidate, whatever its type"
  setup
  _ar_ledger '{"items":{"globs":["docs/work/*.md"]},"status":5}'
  _ar_doc docs/work/w.md "---\nstatus: Completed\n---\n# W\n"
  _ar_doc docs/plans/p.md "---\nstatus: Completed\n---\n# P\n"
  printf '%s\n' "docs/work/w.md::plan" "docs/plans/p.md::plan" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '.ledger_available' "false" "the ledger did not answer"
  assert_json_field "$AR_OUT" '[.candidates[].doc] | join(",")' "docs/plans/p.md" \
    "the plan items.globs matches is not listed; the other plan is"
  git commit -q -m docs
  _ar_land 40 docs/work/q.md plan "---\nstatus: Draft\n---\n# Q\n"
  _ar_run --json --base main
  assert_json_field "$AR_OUT" '[.candidates[] | select(.doc | startswith("docs/work/"))] | length' "0" \
    "nor is a landed and quiet one"
  teardown
}

test_archive_ledger_issue_outside_globs_uses_phrases() {
  echo "test: on a ledger host an issue doc that is no ledger item is judged by the phrase table"
  setup
  _ar_ledger '{"items":{"globs":["docs/work/*.md"]}}'
  _ar_doc docs/issues/x.md "---\nstatus: Resolved\n---\n# X\n"
  echo "docs/issues/x.md::issue" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run --json
  assert_json_field "$AR_OUT" '.ledger_available' "true" "the ledger answered"
  assert_json_field "$AR_OUT" '.candidates[0] | [.doc, .reason, .detail] | tostring' \
    '["docs/issues/x.md","status","Resolved"]' "Resolved makes it a status candidate"
  teardown
}

# --- archive: mentions -------------------------------------------------------

test_archive_mentions_paths() {
  echo "test: archive lists the tracked files that name a candidate by its path or its path below docs/"
  setup
  _ar_doc docs/plans/a.md "---\nstatus: Completed\n---\n# A\n"
  echo "docs/plans/a.md::plan" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_doc docs/guides/g.md "# G\n\nSee [the plan](../plans/a.md).\n"
  _ar_doc docs/data/a.json '{"source": "docs/plans/a.md"}\n'
  _ar_doc .github/workflows/w.yml "on: push\njobs: {}\n# reads docs/plans/a.md\n"
  _ar_doc "docs/odd naïve.md" "plans/a.md twice: docs/plans/a.md\n"
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[0].mentions | join(",")' \
    ".github/workflows/w.yml,docs/data/a.json,docs/guides/g.md,docs/odd naïve.md" \
    "a link, a JSON value and a workflow, sorted and once each"
  _ar_run
  assert_contains "$AR_OUT" "Mentioned elsewhere (fix these links after moving):" "the list has the section"
  assert_contains "$AR_OUT" \
    "  docs/plans/a.md: .github/workflows/w.yml, docs/data/a.json, docs/guides/g.md, docs/odd naïve.md" \
    "one line per candidate"
  teardown
}

test_archive_mentions_not_bare_filename() {
  echo "test: archive does not count a bare file name as a mention"
  setup
  _ar_doc docs/plans/a.md "---\nstatus: Completed\n---\n# A\n"
  echo "docs/plans/a.md::plan" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_doc docs/guides/g.md "# G\n\nSee a.md and [this](a.md).\n"
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[0].mentions | length' "0" "a.md alone is no mention"
  _ar_run
  assert_not_contains "$AR_OUT" "Mentioned elsewhere" "and there is no section"
  teardown
}

test_archive_mentions_exclusions() {
  echo "test: archive leaves out docs/archive/, the index, the doc itself and untracked files; a longer path counts for its own candidate"
  setup
  _ar_doc docs/plans/a.md "---\nstatus: Completed\n---\n# A\n\nThis is docs/plans/a.md.\n"
  _ar_doc docs/superpowers/plans/a.md "---\nstatus: Completed\n---\n# SA\n"
  printf '%s\n' "docs/plans/a.md::plan" "docs/superpowers/plans/a.md::plan" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  git add docs/.doc-index.json
  _ar_doc docs/archive/old.md "# Old\n\nsee docs/plans/a.md\n"
  printf 'docs/plans/a.md\n' > docs/untracked.md
  _ar_doc docs/guides/g.md "# G\n\nOnly docs/superpowers/plans/a.md and superpowers/plans/a.md here.\n"
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[] | select(.doc == "docs/plans/a.md") | .mentions | length' "0" \
    "the archive, the index, the doc itself and an untracked file are left out, and the longer path is not its mention"
  assert_json_field "$AR_OUT" '.candidates[] | select(.doc == "docs/superpowers/plans/a.md") | .mentions | join(",")' \
    "docs/guides/g.md" "the longer path counts for its own candidate"
  teardown
}

test_archive_mentions_segment_boundary() {
  echo "test: archive counts a path below docs/ only where a path segment starts"
  setup
  _ar_doc docs/plans/a.md "---\nstatus: Completed\n---\n# A\n"
  echo "docs/plans/a.md::plan" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_doc docs/guides/no.md "# No\n\nSee oldplans/a.md, my-plans/a.md and xplans/a.md.\n"
  _ar_doc docs/guides/link.md "# Link\n\nSee [it](plans/a.md).\n"
  _ar_doc docs/guides/rel.md "# Rel\n\nSee ../plans/a.md.\n"
  _ar_doc docs/guides/tick.md "# Tick\n\nRun \`docs/plans/a.md\`.\n"
  _ar_doc docs/guides/tab.md "# Tab\n\n\tplans/a.md\n"
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[0].mentions | join(",")' \
    "docs/guides/link.md,docs/guides/rel.md,docs/guides/tab.md,docs/guides/tick.md" \
    "a link, a relative path, a code span and a tab-led path count; oldplans/a.md and the like do not"
  teardown
}

test_archive_mentions_top_level_doc() {
  echo "test: archive takes only the repository path of a doc directly under docs/"
  setup
  _ar_doc docs/old.md "---\nstatus: Deprecated\n---\n# Old\n"
  echo "docs/old.md::guide" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_doc docs/guides/g.md "# G\n\nSee other/old.md, (old.md) and old.md.\n"
  _ar_doc docs/guides/h.md "# H\n\nSee docs/old.md.\n"
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[0] | [.doc, .reason] | join("|")' "docs/old.md|status" "the doc is a candidate"
  assert_json_field "$AR_OUT" '.candidates[0].mentions | join(",")' "docs/guides/h.md" \
    "its bare file name is no mention; its repository path is"
  teardown
}

test_archive_mentions_both_ends() {
  echo "test: archive counts a path only with no path character right before or after it"
  setup
  _ar_doc docs/plans/a.md "---\nstatus: Completed\n---\n# A\n"
  echo "docs/plans/a.md::plan" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_doc docs/guides/sp.md "# SP\n\nSee superpowers/plans/a.md and docs/superpowers/plans/a.md.\n"
  _ar_doc docs/guides/bak.md "# Bak\n\nCopies: plans/a.md.bak, docs/plans/a.mdx and plans/a.md/x.\n"
  _ar_doc docs/guides/dots.md "# Dots\n\nSee x../plans/a.md and a/../plans/a.md.\n"
  _ar_doc docs/guides/up.md "# Up\n\nSee [it](../plans/a.md).\n"
  _ar_doc docs/guides/here.md "# Here\n\nSee ./plans/a.md here.\n"
  _ar_doc docs/guides/anchor.md "# Anchor\n\nSee docs/plans/a.md#x.\n"
  _ar_doc docs/guides/col1.md "plans/a.md is done.\n"
  _ar_doc docs/guides/stop.md "# Stop\n\nRead docs/plans/a.md.\n"
  _ar_doc docs/guides/root.md "# Root\n\nSee [it](/docs/plans/a.md).\n"
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[0].mentions | join(",")' \
    "docs/guides/anchor.md,docs/guides/col1.md,docs/guides/here.md,docs/guides/root.md,docs/guides/stop.md,docs/guides/up.md" \
    "../ and ./ links, an anchor, column 1, a full stop and a root link count; a longer path, .bak, .mdx and x../ do not"
  teardown
}

# _ar_url_mention <url text>: index docs/plans/a.md as a Completed plan,
# write <url text> into docs/guides/u.md, and list; AR_OUT holds the JSON.
_ar_url_mention() {
  _ar_doc docs/plans/a.md "---\nstatus: Completed\n---\n# A\n"
  echo "docs/plans/a.md::plan" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_doc docs/guides/u.md "# U\n\nSee [it]($1).\n"
  _ar_run --json
}

test_archive_mentions_github_blob_url() {
  echo "test: archive counts a GitHub /blob/<ref>/ URL to a candidate as a mention"
  setup
  _ar_url_mention "https://github.com/acme/widgets/blob/main/docs/plans/a.md#plan"
  assert_json_field "$AR_OUT" '.candidates[0].mentions | join(",")' "docs/guides/u.md" "a blob URL counts"
  teardown
}

test_archive_mentions_github_tree_url() {
  echo "test: archive counts a GitHub /tree/<ref>/ URL to a candidate as a mention"
  setup
  _ar_url_mention "https://github.com/acme/widgets/tree/v1.2.0/docs/plans/a.md"
  assert_json_field "$AR_OUT" '.candidates[0].mentions | join(",")' "docs/guides/u.md" "a tree URL counts"
  teardown
}

test_archive_mentions_github_raw_url() {
  echo "test: archive counts a GitHub /raw/<ref>/ URL to a candidate as a mention"
  setup
  _ar_url_mention "https://github.com/acme/widgets/raw/1a2b3c4/docs/plans/a.md"
  assert_json_field "$AR_OUT" '.candidates[0].mentions | join(",")' "docs/guides/u.md" "a raw URL counts"
  teardown
}

test_archive_mentions_other_url_is_none() {
  echo "test: archive does not count a URL whose path is not /blob/, /tree/ or /raw/<ref>/ before the doc's path"
  setup
  _ar_url_mention "https://example.com/docs/plans/a.md"
  assert_json_field "$AR_OUT" '.candidates[0].mentions | length' "0" "a plain host path is no mention"
  _ar_doc docs/guides/u.md "# U\n\nSee https://github.com/acme/widgets/blob/feature/x/docs/plans/a.md and https://github.com/acme/widgets/blob/plans/a.md.\n"
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[0].mentions | length' "0" \
    "nor a ref of two segments, nor the path below docs/ after /blob/"
  teardown
}

test_archive_mentions_many_candidates() {
  echo "test: archive finds the mentions of 300 candidates, side by side and one character apart"
  setup
  local i=1 map="" sides="" ups=""
  mkdir -p docs/issues docs/guides
  while [ "$i" -le 300 ]; do
    printf -- '---\nstatus: Resolved\n---\n# I%s\n' "$i" > "docs/issues/i-$i.md"
    map="${map}docs/issues/i-$i.md::issue"$'\n'
    # Every even one by its repository path, one space apart on one line;
    # every one divisible by 3 by a relative link; none by a .bak copy.
    [ $((i % 2)) -eq 0 ] && sides="${sides}docs/issues/i-$i.md "
    [ $((i % 3)) -eq 0 ] && ups="${ups}[i](../issues/i-$i.md)"$'\n'
    i=$((i + 1))
  done
  printf '%s\n' "$sides" > docs/guides/side.md
  printf '%s' "$ups" > docs/guides/up.md
  printf 'issues/i-7.md.bak\n' > docs/guides/bak.md
  git add docs
  printf '%s' "$map" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run --json
  assert_eq "0" "$AR_RC" "exits 0"
  assert_json_field "$AR_OUT" '.candidates | length' "300" "300 candidates"
  assert_json_field "$AR_OUT" '[.candidates[] | (.doc | ltrimstr("docs/issues/i-") | rtrimstr(".md") | tonumber) as $n
      | .mentions == ((if $n % 2 == 0 then ["docs/guides/side.md"] else [] end)
                      + (if $n % 3 == 0 then ["docs/guides/up.md"] else [] end))] | all' \
    "true" "each candidate has exactly its mentions"
  teardown
}

test_archive_text_cuts_long_status() {
  echo "test: archive's text list cuts a long status to 60 characters and keeps the destination column aligned"
  setup
  local long="Resolved after a long review that ran over three weeks and many commits, with notes on each one of them"
  _ar_doc docs/issues/long.md "---\nstatus: $long\n---\n# L\n"
  _ar_doc docs/issues/s1.md "---\nstatus: Resolved\n---\n# S1\n"
  _ar_doc docs/issues/s2.md "---\nstatus: Closed\n---\n# S2\n"
  printf '%s\n' "docs/issues/long.md::issue" "docs/issues/s1.md::issue" "docs/issues/s2.md::issue" \
    | "$DOC_TOOLS" build-index >/dev/null 2>&1
  _ar_run --json
  assert_json_field "$AR_OUT" '.candidates[] | select(.doc == "docs/issues/long.md") | .detail | length > 60' \
    "true" "--json keeps the whole status"
  _ar_run
  assert_contains "$AR_OUT" "  docs/issues/long.md  issue  ${long:0:59}… → docs/archive/issues/long.md" \
    "the long status is cut to 60 characters, the last an ellipsis"
  local rows cols widths
  rows=$(printf '%s\n' "$AR_OUT" | grep '→ docs/archive/')
  assert_eq "3" "$(printf '%s\n' "$rows" | wc -l | tr -d ' ')" "three status rows"
  # The ellipsis is one character in three bytes: count it as one.
  cols=$(printf '%s\n' "$rows" | sed 's/…/./' | awk '{ print index($0, "→") }' | sort -u | wc -l | tr -d ' ')
  assert_eq "1" "$cols" "the destination column starts at one place on every row"
  widths=$(printf '%s\n' "$rows" | sed 's/…/./' | awk '{ if (length($0) > m) m = length($0) } END { print m }')
  assert_true "every row stays within 140 columns ($widths)" test "$widths" -le 140
  teardown
}

test_archive_ledger_unavailable_no_glob_helper_prefix_mutes() {
  echo "test: when ledger ls fails and scripts/ledger/ is not beside doc-tools.sh, docs under an items.globs directory are no status candidates"
  setup
  local lone
  lone=$(harness_mktemp_d archive-lone)
  cp "$SCRIPT_DIR/doc-tools.sh" "$lone/doc-tools.sh"
  _ar_ledger '{"items":{"globs":["docs/work/*.md"]}}'
  _ar_doc docs/issues/i.md "---\nstatus: Resolved\n---\n# I\n"
  # Closed is terminal for an audit, not for an untyped doc (which takes the
  # shared phrases only), so each is given a status its type would take.
  _ar_doc docs/work/w.md "---\nstatus: Superseded\n---\n# W\n"
  _ar_doc docs/work/a.md "---\nstatus: Closed\n---\n# A\n"
  _ar_doc docs/plans/p.md "---\nstatus: Completed\n---\n# P\n"
  printf '%s\n' "docs/issues/i.md::issue" "docs/work/w.md::" "docs/work/a.md::audit" "docs/plans/p.md::plan" \
    | "$DOC_TOOLS" build-index >/dev/null 2>&1
  AR_RC=0
  AR_OUT=$(CI='' GITHUB_ACTIONS='' "$BASH_BIN" "$lone/doc-tools.sh" archive --json --base main 2>&1) || AR_RC=$?
  assert_json_field "$AR_OUT" '[.candidates[] | select(.reason == "status") | .doc] | join(",")' "docs/plans/p.md" \
    "uncommitted: only the plan outside docs/work/ is a status candidate"
  git add docs/.doc-index.json
  git commit -q -m docs
  _ar_land 40 docs/work/q.md plan "---\nstatus: Draft\n---\n# Q\n"
  AR_RC=0
  AR_OUT=$(CI='' GITHUB_ACTIONS='' "$BASH_BIN" "$lone/doc-tools.sh" archive --json --base main 2>&1) || AR_RC=$?
  assert_eq "0" "$AR_RC" "exits 0"
  assert_json_field "$AR_OUT" '.ledger_available' "false" "the ledger did not answer"
  assert_json_field "$AR_OUT" '[.candidates[] | select(.reason == "status") | .doc] | join(",")' "docs/plans/p.md" \
    "the Resolved issue and the Closed doc under docs/work/ are no status candidates; the plan outside is"
  assert_json_field "$AR_OUT" '[.candidates[] | select(.reason == "quiet") | .doc] | join(",")' "docs/work/q.md" \
    "a landed and quiet plan under docs/work/ is still listed as quiet"
  rm -rf "$lone"
  teardown
}

# --- archive --apply ---------------------------------------------------------

# _ar_apply_fixture: a committed repository with a Resolved issue (a status
# candidate), a plan that landed 40 days ago (quiet with --base main) and a
# living guide, all indexed.
_ar_apply_fixture() {
  _ar_land 40 docs/plans/q.md plan "# Q\n\n**Status**: Draft\n"
  _ar_doc docs/issues/r.md "---\nstatus: Resolved\n---\n# R\n"
  _ar_doc docs/guides/g.md "# G\n\nA living guide.\n"
  printf '%s\n' "docs/issues/r.md::issue" "docs/guides/g.md::guide" | "$DOC_TOOLS" add-entry >/dev/null 2>&1
  git add docs/.doc-index.json
  git commit -q -m "issue and guide"
}

test_archive_apply_moves_status_only() {
  echo "test: archive --apply moves the status candidates through move-entry and deprecate-entry, not the quiet ones"
  setup
  _ar_apply_fixture
  _ar_run --apply --base main
  assert_eq "0" "$AR_RC" "exits 0"
  assert_eq "Archived 1 doc(s)
  docs/issues/r.md → docs/archive/issues/r.md" "$AR_OUT" "reports the one move"
  assert_file_exists docs/archive/issues/r.md "the file is at its destination"
  assert_file_not_exists docs/issues/r.md "and gone from its old path"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs | [has("docs/issues/r.md"), has("docs/archive/issues/r.md")] | tostring' \
    "[false,true]" "the index key moved"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/archive/issues/r.md"].status' "deprecated" \
    "the moved entry is deprecated"
  assert_contains "$(git status --porcelain)" "R  docs/issues/r.md -> docs/archive/issues/r.md" "git status shows a staged rename"
  assert_file_exists docs/plans/q.md "the quiet plan stays where it is"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/plans/q.md"].status // "none"' "none" "and is not deprecated"
  teardown
}

test_archive_apply_named_quiet() {
  echo "test: archive --apply <quiet plan> moves exactly that plan"
  setup
  _ar_apply_fixture
  _ar_run --apply docs/plans/q.md --base main
  assert_eq "0" "$AR_RC" "exits 0"
  assert_contains "$AR_OUT" "Archived 1 doc(s)" "one doc archived"
  assert_contains "$AR_OUT" "  docs/plans/q.md → docs/archive/plans/q.md" "the plan"
  assert_file_exists docs/archive/plans/q.md "the plan moved"
  assert_file_exists docs/issues/r.md "the status candidate was not named and stays"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/archive/plans/q.md"].status' "deprecated" "deprecated"
  teardown
}

test_archive_apply_report_names_moved_mentions_at_new_paths() {
  echo "test: archive --apply reports a mentioning file the same batch moved at its new path"
  setup
  _ar_doc docs/issues/a.md "---\nstatus: Resolved\n---\n# A\n\nSee docs/issues/b.md.\n"
  _ar_doc docs/issues/b.md "---\nstatus: Resolved\n---\n# B\n\nSee [a](../issues/a.md).\n"
  _ar_doc docs/guides/g.md "# G\n\nSee docs/issues/a.md.\n"
  printf '%s\n' "docs/issues/a.md::issue" "docs/issues/b.md::issue" "docs/guides/g.md::guide" \
    | "$DOC_TOOLS" build-index >/dev/null 2>&1
  git add docs/.doc-index.json
  git commit -q -m "two issues that name each other"
  _ar_run --apply --base main
  assert_eq "0" "$AR_RC" "exits 0"
  assert_contains "$AR_OUT" "Mentioned elsewhere (fix these links after moving):
  docs/issues/a.md: docs/archive/issues/b.md, docs/guides/g.md
  docs/issues/b.md: docs/archive/issues/a.md" "each is named at the other's new path; an unmoved file keeps its path"
  teardown
}

test_archive_apply_named_non_candidate_refuses() {
  echo "test: archive --apply naming a doc that is no candidate moves nothing"
  setup
  _ar_apply_fixture
  cp docs/.doc-index.json "$TEST_DIR/idx.before"
  _ar_run --apply docs/issues/r.md docs/guides/g.md --base main
  assert_eq "1" "$AR_RC" "exits 1"
  assert_contains "$AR_OUT" "archive: 'docs/guides/g.md' is not an archive candidate" "names the doc"
  assert_file_exists docs/issues/r.md "the candidate named with it did not move"
  assert_true "no docs/archive/ was created" test ! -e docs/archive
  assert_exit_code 0 "index bytes unchanged" cmp -s "$TEST_DIR/idx.before" docs/.doc-index.json
  _ar_run --apply ./docs/issues/../issues/r.md --base main
  assert_eq "0" "$AR_RC" "a named path is normalized"
  assert_file_exists docs/archive/issues/r.md "and moves"
  teardown
}

test_archive_apply_blocked() {
  echo "test: a plain archive --apply skips blocked candidates and says so; naming one fails the batch"
  setup
  _ar_doc docs/issues/a.md "---\nstatus: Resolved\n---\n# A\n"
  _ar_doc docs/issues/b.md "---\nstatus: Resolved\n---\n# B\n"
  printf '%s\n' "docs/issues/a.md::issue" "docs/issues/b.md::issue" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  git add docs/.doc-index.json
  git commit -q -m docs
  mkdir -p docs/archive/issues
  printf '# old A\n' > docs/archive/issues/a.md
  cp docs/.doc-index.json "$TEST_DIR/idx.before"
  _ar_run --apply docs/issues/a.md docs/issues/b.md
  assert_eq "1" "$AR_RC" "naming a blocked doc exits 1"
  assert_contains "$AR_OUT" "archive: 'docs/issues/a.md' cannot be moved: destination exists" "with the reason"
  assert_file_exists docs/issues/b.md "and moves nothing"
  assert_exit_code 0 "index bytes unchanged" cmp -s "$TEST_DIR/idx.before" docs/.doc-index.json
  _ar_run --apply
  assert_eq "0" "$AR_RC" "a plain --apply exits 0"
  assert_eq "Archived 1 doc(s)
  docs/issues/b.md → docs/archive/issues/b.md

Skipped (blocked):
  docs/issues/a.md  destination exists" "$AR_OUT" "moves the other and lists the blocked one"
  assert_file_exists docs/issues/a.md "the blocked doc stays"
  teardown
}

test_archive_apply_refuses_in_ci() {
  echo "test: archive --apply refuses in CI and moves nothing; a list still runs"
  setup
  _ar_apply_fixture
  local err rc
  rc=0
  err=$(CI='' GITHUB_ACTIONS=true "$DOC_TOOLS" archive --apply 2>&1 >/dev/null) || rc=$?
  assert_eq "1" "$rc" "GITHUB_ACTIONS set: exits 1"
  assert_eq "archive: --apply refuses to run in CI (GITHUB_ACTIONS or CI is set); CI never moves files" "$err" \
    "with the refusal on stderr"
  assert_file_exists docs/issues/r.md "nothing moved"
  rc=0
  err=$(CI=1 GITHUB_ACTIONS='' "$DOC_TOOLS" archive --apply docs/issues/r.md 2>&1 >/dev/null) || rc=$?
  assert_eq "1" "$rc" "CI set: exits 1"
  assert_contains "$err" "refuses to run in CI" "with the refusal"
  assert_file_exists docs/issues/r.md "nothing moved"
  assert_true "no docs/archive/ was created" test ! -e docs/archive
  rc=0
  CI=1 GITHUB_ACTIONS=true "$DOC_TOOLS" archive --base main >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "a list run in CI exits 0"
  teardown
}

test_archive_apply_keeps_superseded_by() {
  echo "test: archive --apply keeps superseded_by and repoints the successor's replaces"
  setup
  _ar_doc docs/adr/0003-queue.md "---\nstatus: Superseded by 0007\n---\n# Queue\n"
  _ar_doc docs/adr/0007-stream.md "---\nstatus: Accepted\n---\n# Stream\n"
  printf '%s\n' "docs/adr/0003-queue.md::adr" "docs/adr/0007-stream.md::adr" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  jq '.docs["docs/adr/0003-queue.md"].superseded_by = "docs/adr/0007-stream.md"
      | .docs["docs/adr/0007-stream.md"].replaces = "docs/adr/0003-queue.md"' docs/.doc-index.json \
    > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
  git add docs/.doc-index.json
  git commit -q -m adrs
  _ar_run --apply
  assert_eq "0" "$AR_RC" "exits 0"
  assert_json_field "$(cat docs/.doc-index.json)" \
    '.docs["docs/archive/adr/0003-queue.md"] | [.status, .superseded_by] | join("|")' \
    "deprecated|docs/adr/0007-stream.md" "deprecated, superseded_by kept"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/adr/0007-stream.md"].replaces' \
    "docs/archive/adr/0003-queue.md" "the successor's replaces names the new path"
  teardown
}

# P1 x P3: archive --apply moves a doc through move-entry --stdin and
# deprecate-entry. An attested stamp the archived doc holds travels with its
# entry (inert there: deprecated, under docs/archive/), and a stamp on another
# doc whose ref is the archived doc follows the ref to its new path and stays in
# force once the moves are committed. The archive commit brings no attested
# or unexplained stamp.
test_archive_apply_carries_attested_stamps() {
  echo "test: archive --apply keeps attested stamps consistent: the archived doc's goes inert, a citing doc's follows the ref"
  setup
  _ar_doc docs/adr/0003-queue.md "---\nstatus: Superseded by 0007\n---\n# Queue\n"
  _ar_doc docs/adr/0007-stream.md "---\nstatus: Accepted\n---\n# Stream\n"
  _ar_doc docs/guides/g.md "# G\n\nSee the queue ADR.\n"
  git commit -q -m docs
  printf '%s\n' "docs/adr/0003-queue.md:src/:adr" "docs/adr/0007-stream.md::adr" \
    "docs/guides/g.md:docs/adr/0003-queue.md,src/:guide" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  "$DOC_TOOLS" update-index docs/adr/0003-queue.md docs/guides/g.md >/dev/null 2>&1
  jq '.docs["docs/adr/0003-queue.md"] |= (.attested = {reason: "the queue code was reformatted", at: .last_verified,
        content_hash: .content_hash,
        refs: {"src/": {from: "1111111111111111111111111111111111111111", to: .code_oids["src/"]}}})
      | .docs["docs/guides/g.md"] |= (.attested = {reason: "the cited ADR gained a link", at: .last_verified,
        content_hash: .content_hash,
        refs: {"docs/adr/0003-queue.md": {from: "2222222222222222222222222222222222222222",
                                          to: .code_oids["docs/adr/0003-queue.md"]}}})' \
    docs/.doc-index.json > docs/.idx.tmp && mv docs/.idx.tmp docs/.doc-index.json
  git add docs/.doc-index.json
  git commit -q -m index
  local base before_own before_ref json out
  base=$(git rev-parse HEAD)
  assert_json_field "$("$DOC_TOOLS" check-freshness)" '.summary.attested' "2" "before: both stamps in force"
  before_own=$(jq -c '.docs["docs/adr/0003-queue.md"].attested' docs/.doc-index.json)
  before_ref=$(jq -c '.docs["docs/guides/g.md"].attested.refs["docs/adr/0003-queue.md"]' docs/.doc-index.json)
  _ar_run --apply docs/adr/0003-queue.md
  assert_eq "0" "$AR_RC" "exits 0"
  json=$(cat docs/.doc-index.json)
  assert_json_field "$json" '.docs["docs/archive/adr/0003-queue.md"].attested | tojson' "$before_own" \
    "the archived entry carries its attested object unchanged"
  assert_json_field "$json" '.docs["docs/archive/adr/0003-queue.md"].status' "deprecated" "and is deprecated"
  assert_json_field "$json" '.docs["docs/guides/g.md"].attested.refs | keys | join(",")' "docs/archive/adr/0003-queue.md" \
    "the citing doc's attested ref key follows the move"
  assert_json_field "$json" '.docs["docs/guides/g.md"].attested.refs["docs/archive/adr/0003-queue.md"] | tojson' \
    "$before_ref" "with the same {from, to}"
  assert_json_field "$json" '.docs["docs/guides/g.md"] | .code_oids | has("docs/archive/adr/0003-queue.md")' "true" \
    "its code_oids key moved with it"
  # check-freshness reads the refs at HEAD: commit the staged moves first.
  git commit -q -m archive
  out=$("$DOC_TOOLS" check-freshness)
  assert_json_field "$out" '.docs["docs/archive/adr/0003-queue.md"] | has("attested")' "false" \
    "check-freshness shows no stamp on the archived doc"
  assert_json_field "$out" '.docs["docs/guides/g.md"] | "\(.status) \(.attested.refs | map(.ref) | join(","))"' \
    "current docs/archive/adr/0003-queue.md" "the citing doc stays current and attested, under the new ref"
  assert_json_field "$out" '.summary.attested' "1" "summary.attested 1"
  assert_json_field "$("$DOC_TOOLS" attested)" '[.attested[].doc] | join(",")' "docs/guides/g.md" \
    "the attested verb lists the citing doc only"
  out=$("$DOC_TOOLS" attested --range "$base...HEAD")
  assert_json_field "$out" '"\(.count) \(.unexplained | length)"' "0 0" \
    "the archive commit brings no attested and no unexplained stamp"
  teardown
}

# _ar_two_status_fixture: two committed status candidates, an issue and a
# plan, so a batch moves into two new directories.
_ar_two_status_fixture() {
  _ar_doc docs/issues/r.md "---\nstatus: Resolved\n---\n# R\n"
  _ar_doc docs/plans/p.md "---\nstatus: Completed\n---\n# P\n"
  printf '%s\n' "docs/issues/r.md::issue" "docs/plans/p.md::plan" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  git add docs/.doc-index.json
  git commit -q -m docs
}

test_archive_apply_rollback_on_move_entry_failure() {
  echo "test: when move-entry fails, archive --apply puts the files back and removes the directories it created"
  setup
  _ar_two_status_fixture
  # move-entry refuses a symbolic link as the index (it would replace it).
  mv docs/.doc-index.json docs/real-index.json
  ln -s real-index.json docs/.doc-index.json
  cp docs/real-index.json "$TEST_DIR/idx.before"
  local staged_before
  staged_before=$(git status --porcelain -- docs/issues docs/plans docs/archive)
  _ar_run --apply
  assert_eq "1" "$AR_RC" "exits 1"
  assert_contains "$AR_OUT" "symbolic link" "move-entry's error is shown"
  assert_file_exists docs/issues/r.md "the issue is back"
  assert_file_exists docs/plans/p.md "the plan is back"
  assert_true "docs/archive/ (created by the run) is gone" test ! -e docs/archive
  assert_exit_code 0 "index bytes unchanged" cmp -s "$TEST_DIR/idx.before" docs/real-index.json
  assert_eq "$staged_before" "$(git status --porcelain -- docs/issues docs/plans docs/archive)" "git status as before"
  mkdir -p docs/archive/plans
  _ar_run --apply
  assert_eq "1" "$AR_RC" "again exits 1"
  assert_true "docs/archive/plans/, there before, stays" test -d docs/archive/plans
  assert_true "docs/archive/issues/, created by the run, is gone" test ! -e docs/archive/issues
  assert_file_exists docs/issues/r.md "the issue is back"
  teardown
}

# _ar_fake_git <dir> <mode> [<signal>]: a git first on PATH (in <dir>)
# that delegates to the real one and counts its "mv" calls. mode signal: the
# second mv sends <signal> to its parent (doc-tools), then runs. mode fail:
# the second mv and every later one fail without running.
_ar_fake_git() {
  local real
  real=$(command -v git)
  printf '#!/bin/sh\nif [ "$1" = mv ]; then\n  n=$(cat "%s/count" 2>/dev/null || echo 0)\n  n=$((n + 1))\n  echo "$n" > "%s/count"\n  if [ "%s" = signal ] && [ "$n" -eq 2 ]; then kill -%s "$PPID"; fi\n  if [ "%s" = fail ] && [ "$n" -ge 2 ]; then echo "fake git: mv refused" >&2; exit 1; fi\nfi\nexec "%s" "$@"\n' \
    "$1" "$1" "$2" "${3:-TERM}" "$2" "$real" > "$1/git"
  chmod +x "$1/git"
}

# _ar_int_sig: INT, and its exit status after a "-", when this run can
# deliver it; else TERM (a suite started with '&' inherits INT ignored, and
# a signal ignored at entry can be neither trapped nor delivered).
_ar_int_sig() {
  if [ "$("$BASH_BIN" -c 'kill -INT $$; echo ALIVE' 2>/dev/null)" = ALIVE ]; then
    echo TERM-143
  else
    echo INT-130
  fi
}

# _ar_assert_archived <label>: both docs of _ar_two_status_fixture moved,
# re-keyed and deprecated, the renames staged, no index lock left.
_ar_assert_archived() {
  assert_file_exists docs/archive/issues/r.md "$1: the issue is moved"
  assert_file_exists docs/archive/plans/p.md "$1: the plan is moved"
  assert_file_not_exists docs/issues/r.md "$1: not back at its old path"
  assert_json_field "$(cat docs/.doc-index.json)" \
    '[.docs["docs/archive/issues/r.md"].status, .docs["docs/archive/plans/p.md"].status, (.docs | has("docs/issues/r.md"))] | tostring' \
    '["deprecated","deprecated",false]' "$1: the index holds the new keys, deprecated"
  assert_contains "$(git status --porcelain)" "R  docs/issues/r.md -> docs/archive/issues/r.md" "$1: the rename is staged"
  assert_eq "" "$(ls -a docs | grep 'doc-index\.json\.lock' || true)" "$1: no index lock is left behind"
}

test_archive_apply_signal_during_moves_is_deferred() {
  echo "test: a signal during the moves is held until the batch is consistent, then ends the run (130/143)"
  setup
  _ar_two_status_fixture
  local fake s sig code
  s=$(_ar_int_sig)
  sig="${s%-*}" code="${s#*-}"
  fake=$(harness_mktemp_d archive-fake-git)
  _ar_fake_git "$fake" signal "$sig"
  AR_RC=0
  AR_OUT=$(PATH="$fake:$PATH" CI='' GITHUB_ACTIONS='' "$DOC_TOOLS" archive --apply 2>&1) || AR_RC=$?
  assert_eq "$code" "$AR_RC" "$sig during the second git mv: exits $code"
  assert_eq "2" "$(cat "$fake/count")" "both moves ran and none was reversed (2 git mv calls)"
  _ar_assert_archived "$sig"
  assert_contains "$AR_OUT" "Archived 2 doc(s)" "the report is printed"
  assert_eq "archive: interrupt deferred until the move was consistent" "$(printf '%s\n' "$AR_OUT" | tail -n 1)" \
    "the last line says the interrupt was held"
  rm -rf "$fake"
  teardown
}

test_archive_apply_unrecoverable_prints_lines() {
  echo "test: when a reverse git mv fails, archive --apply prints the lines that restore it"
  setup
  _ar_two_status_fixture
  local fake first_old first_new err
  fake=$(harness_mktemp_d archive-fake-git)
  _ar_fake_git "$fake" fail
  AR_RC=0
  err=$(PATH="$fake:$PATH" CI='' GITHUB_ACTIONS='' "$DOC_TOOLS" archive --apply 2>&1 >/dev/null) || AR_RC=$?
  assert_eq "1" "$AR_RC" "exits 1"
  # The first move ran; the second failed, and so did the first's reverse.
  if [ -e docs/archive/issues/r.md ]; then
    first_old=docs/issues/r.md first_new=docs/archive/issues/r.md
  else
    first_old=docs/plans/p.md first_new=docs/archive/plans/p.md
  fi
  assert_contains "$err" "archive: could not undo every move; run these to restore:
git mv -- $first_new $first_old" "the message and the restoring line"
  git mv -- "$first_new" "$first_old" >/dev/null 2>&1 || true
  assert_file_exists "$first_old" "running the line restores the file"
  rm -rf "$fake"
  teardown
}

# _ar_fake_mv <dir> <to> [<signal>]: an mv first on PATH (in <dir>) that
# runs the real one; then, the first time its target is the index: <to>
# child sends <signal> to its parent (the doc-tools child that installed the
# index), parent sends it to that child's parent (archive --apply), garble
# overwrites the index with text that is not JSON, garble-signal does both
# that and sends <signal> to the child and to archive --apply (what a
# Ctrl-C to the process group reaches at that moment).
_ar_fake_mv() {
  local real
  real=$(command -v mv)
  printf '#!/bin/sh\neval "last=\\${$#}"\n"%s" "$@"; rc=$?\ncase "$last" in\n  *.doc-index.json)\n    if [ ! -e "%s/fired" ]; then\n      : > "%s/fired"\n      case "%s" in\n        child) kill -%s "$PPID" ;;\n        parent) kill -%s "$(ps -o ppid= -p "$PPID" | tr -d " ")" ;;\n        garble) printf "not json\\n" > "$last" ;;\n        garble-signal) printf "not json\\n" > "$last"; kill -%s "$PPID" "$(ps -o ppid= -p "$PPID" | tr -d " ")" ;;\n      esac\n    fi ;;\nesac\nexit $rc\n' \
    "$real" "$1" "$1" "$2" "${3:-TERM}" "${3:-TERM}" "${3:-TERM}" > "$1/mv"
  chmod +x "$1/mv"
}

test_archive_apply_signal_after_index_write() {
  echo "test: a signal right after the index write leaves files and index agreeing"
  setup
  _ar_two_status_fixture
  local fake sig s code
  for sig in INT KILL; do
    git reset -q --hard
    git clean -q -f -d -- docs
    fake=$(harness_mktemp_d archive-fake-mv)
    _ar_fake_mv "$fake" child "$sig"
    AR_RC=0
    AR_OUT=$(PATH="$fake:$PATH" CI='' GITHUB_ACTIONS='' "$DOC_TOOLS" archive --apply 2>&1) || AR_RC=$?
    assert_true "$sig to move-entry: the signal was sent" test -e "$fake/fired"
    assert_eq "0" "$AR_RC" "$sig to move-entry: exits 0 (the batch finished)"
    _ar_assert_archived "$sig to move-entry"
    rm -rf "$fake"
  done
  assert_contains "$AR_OUT" "move-entry exited 137 after re-keying the index; the files and keys agree, so the moves stand." \
    "KILL: the run says the moves stand"
  # The same moment, the signal to archive --apply itself.
  s=$(_ar_int_sig)
  sig="${s%-*}" code="${s#*-}"
  git reset -q --hard
  git clean -q -f -d -- docs
  fake=$(harness_mktemp_d archive-fake-mv)
  _ar_fake_mv "$fake" parent "$sig"
  AR_RC=0
  AR_OUT=$(PATH="$fake:$PATH" CI='' GITHUB_ACTIONS='' "$DOC_TOOLS" archive --apply 2>&1) || AR_RC=$?
  assert_true "$sig to archive: the signal was sent" test -e "$fake/fired"
  assert_eq "$code" "$AR_RC" "$sig to archive: exits $code once the batch is consistent"
  _ar_assert_archived "$sig to archive"
  assert_eq "archive: interrupt deferred until the move was consistent" "$(printf '%s\n' "$AR_OUT" | tail -n 1)" \
    "$sig to archive: the last line says the interrupt was held"
  rm -rf "$fake"
  teardown
}

test_archive_apply_signal_in_message_branch_never_silent() {
  echo "test: a Ctrl-C reaching archive --apply while it reports an unreadable index still prints the state, the commands and the deferral line"
  setup
  _ar_two_status_fixture
  local fake s sig code
  s=$(_ar_int_sig)
  sig="${s%-*}" code="${s#*-}"
  fake=$(harness_mktemp_d archive-fake-mv)
  _ar_fake_mv "$fake" garble-signal "$sig"
  # A cat or sed run as a child on the section's files would be killed by
  # the group's signal: none may run while the branch prints.
  local tool
  for tool in cat sed; do
    printf '#!/bin/sh\ncase "$*" in *archive-child.err*|*archive-index-state*) : > "%s/called-%s" ;; esac\nexec "%s" "$@"\n' \
      "$fake" "$tool" "$(command -v "$tool")" > "$fake/$tool"
    chmod +x "$fake/$tool"
  done
  AR_RC=0
  AR_OUT=$(PATH="$fake:$PATH" CI='' GITHUB_ACTIONS='' "$DOC_TOOLS" archive --apply 2>&1) || AR_RC=$?
  assert_true "the signal was sent" test -e "$fake/fired"
  assert_eq "$code" "$AR_RC" "exits $code"
  assert_contains "$AR_OUT" "could not be read afterwards; nothing was undone." "the state is printed"
  assert_contains "$AR_OUT" " move-entry docs/issues/r.md docs/archive/issues/r.md" "the re-key command is printed"
  assert_contains "$AR_OUT" "  git mv -- docs/archive/issues/r.md docs/issues/r.md" "the restoring line is printed"
  assert_eq "archive: interrupt deferred until the move was consistent" "$(printf '%s\n' "$AR_OUT" | tail -n 1)" \
    "the deferral line comes last"
  assert_true "no cat or sed ran in the section" test ! -e "$fake/called-cat" -a ! -e "$fake/called-sed"
  rm -rf "$fake"
  teardown
}

test_archive_apply_read_back_failure() {
  echo "test: when the index cannot be read back after move-entry, archive --apply guesses nothing"
  setup
  _ar_two_status_fixture
  local fake
  fake=$(harness_mktemp_d archive-fake-mv)
  _ar_fake_mv "$fake" garble
  AR_RC=0
  AR_OUT=$(PATH="$fake:$PATH" CI='' GITHUB_ACTIONS='' "$DOC_TOOLS" archive --apply 2>&1) || AR_RC=$?
  assert_eq "1" "$AR_RC" "exits 1"
  assert_contains "$AR_OUT" "and docs/.doc-index.json could not be read afterwards; nothing was undone." \
    "says the index could not be read"
  assert_contains "$AR_OUT" "  docs/issues/r.md → docs/archive/issues/r.md" "lists the pairs"
  assert_contains "$AR_OUT" " move-entry docs/issues/r.md docs/archive/issues/r.md" "gives the re-key command per pair"
  assert_contains "$AR_OUT" " deprecate-entry docs/archive/" "and the deprecate command"
  assert_contains "$AR_OUT" "  git mv -- docs/archive/issues/r.md docs/issues/r.md" "and the restoring git mv lines"
  assert_file_exists docs/archive/issues/r.md "the files stay at their new paths"
  assert_file_exists docs/archive/plans/p.md "both of them"
  assert_not_contains "$AR_OUT" "Archived" "no report"
  rm -rf "$fake"
  teardown
}

test_archive_apply_path_with_space() {
  echo "test: archive --apply moves and re-keys a doc whose path holds a space"
  setup
  _ar_doc "docs/issues/a b.md" "---\nstatus: Resolved\n---\n# AB\n"
  echo "docs/issues/a b.md::issue" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  git add docs/.doc-index.json
  git commit -q -m docs
  _ar_run --apply "docs/issues/a b.md"
  assert_eq "0" "$AR_RC" "exits 0"
  assert_file_exists "docs/archive/issues/a b.md" "the file moved"
  assert_json_field "$(cat docs/.doc-index.json)" '.docs["docs/archive/issues/a b.md"].status' "deprecated" \
    "re-keyed and deprecated"
  teardown
}

test_archive_apply_uncommitted_status_edit() {
  echo "test: archive --apply moves a doc whose terminal status is only in the working tree"
  setup
  _ar_doc docs/issues/u.md "---\nstatus: Open\n---\n# U\n"
  echo "docs/issues/u.md::issue" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  git add docs/.doc-index.json
  git commit -q -m docs
  printf -- '---\nstatus: Resolved\n---\n# U\n' > docs/issues/u.md
  _ar_run --apply
  assert_eq "0" "$AR_RC" "exits 0"
  assert_file_exists docs/archive/issues/u.md "the doc moved"
  assert_contains "$(cat docs/archive/issues/u.md)" "status: Resolved" "with its uncommitted edit"
  teardown
}

run_tests() {
  echo "=== doc-tools.sh test suite ==="
  echo ""
  # --- harness self-tests (run first: every later result depends on them) ---
  test_harness_asserts_are_pipefail_safe
  test_harness_int_stops_suite_and_cleans_up

  test_no_args_prints_usage
  test_unknown_subcommand_prints_usage
  test_help_flag
  test_build_index_creates_index
  test_build_index_hashes_doc
  test_build_index_stores_code_commit
  test_build_index_multiple_code_refs
  test_build_index_multiple_docs
  test_build_index_stores_no_status_and_no_verification
  test_build_index_null_code_commit_for_untracked
  test_check_freshness_requires_index
  test_check_freshness_current
  test_check_freshness_stale_after_code_change
  test_check_freshness_doc_modified
  test_check_freshness_missing_doc
  test_check_freshness_deprecated_preserved
  test_check_freshness_commits_behind
  test_check_freshness_no_commits_behind
  test_check_freshness_code_refs_filter
  test_check_freshness_code_refs_bidirectional_prefix
  test_check_freshness_scope_equivalence
  test_check_freshness_untracked_docs
  test_check_freshness_scales_to_large_index
  test_update_index_refreshes_entry
  test_update_index_preserves_build_commit
  test_update_index_preserves_replaces
  test_update_index_unknown_path_errors
  test_status_single_doc
  test_status_stale_doc
  test_status_unknown_path
  test_status_requires_path_arg
  test_check_freshness_current_includes_doc_type
  test_check_freshness_current_includes_last_verified
  test_check_freshness_stale_includes_code_refs_changed
  test_status_stale_includes_code_refs_changed
  test_check_freshness_attested_in_force
  test_check_freshness_attested_inert_cases
  test_status_attested
  test_doc_links_source_moved
  test_doc_links_mixed_refs
  test_doc_links_no_links_unchanged
  test_doc_links_retired
  test_doc_links_follow_archive
  test_doc_links_follow_move_stdin
  test_doc_links_attest_needed
  test_attested_lists_in_force
  test_attested_tree
  test_attested_range_new_changed_unchanged
  test_attested_range_inert_at_head
  test_attested_range_renamed_doc
  test_attested_range_unexplained
  test_attested_range_rename_and_drop_not_unexplained
  test_attested_range_errors
  test_attested_range_edges
  test_check_freshness_attested_on_legacy_entry
  test_attested_older_writer_paths
  test_coverage_range_basics
  test_coverage_living_only
  test_coverage_docs_and_excludes
  test_coverage_whole_tree
  test_coverage_odd_paths
  test_coverage_errors
  test_update_index_moved_unedited_needs_reason
  test_update_index_attests_with_reason
  test_update_index_edit_drops_attested
  test_update_index_reverify_keeps_and_refreshes_at
  test_update_index_same_second_rerun_is_unchanged
  test_update_index_drops_inert
  test_update_index_reason_ignored_when_not_needed
  test_update_index_record_and_deprecated_need_no_reason
  test_update_index_mixed_batch
  test_update_index_batch_limit
  test_update_index_reason_usage_errors
  test_update_index_ci_gate
  test_update_index_uncommitted_code_moves
  test_update_index_racy_same_size_edit
  test_update_index_ref_with_space_and_comma
  test_update_index_legacy_entry
  test_update_index_move_entry_rehash_reads_unedited
  test_update_index_concurrent_attest
  test_update_index_init_paths
  test_update_index_preserves_superseded_by
  test_update_index_updates_generated_at
  test_build_index_empty_stdin
  test_update_index_multiple_paths

  # --- cross-platform regression guards (CI matrix: bash 5.x + bash 3.2) ---
  test_scripts_are_free_of_bash4_only_constructs
  test_shipped_scripts_pass_shellcheck
  test_shipped_jq_is_free_of_jq17_only_forms
  test_build_index_accepts_entry_with_no_code_refs
  test_update_index_when_every_target_is_skipped
  test_build_index_and_check_freshness_beyond_argv_limits
  test_bump_version_updates_all_files
  test_bump_version_idempotent
  test_bump_version_validates_semver
  test_bump_version_requires_arg
  test_check_version_detects_mismatch
  test_check_version_passes_when_synced
  test_bump_version_rewrites_launcher_stamp
  test_check_version_checks_launcher_stamp
  test_bump_version_rewrites_search_rule_stamp
  test_check_version_checks_search_rule_stamp
  test_stamps_only_in_the_doc_superpowers_tree
  test_bump_version_rewrites_writing_rule_stamp
  test_check_version_checks_writing_rule_stamp
  test_fragments_list_empty
  test_fragments_list_valid
  test_fragments_validate_drifted
  test_fragments_merge_orders_by_n
  test_fragments_merge_includes_drifted
  test_fragments_merge_preserves_non_canonical_sections
  test_fragments_merge_dedupes_bullets
  test_fragments_list_skips_non_numeric
  test_fragments_merge_paths_out
  test_fragments_merge_errors_outside_git_repo
  test_i9_merge_lossless_or_excluded
  test_i9_merge_refs_and_paths_out_forms
  test_i9_merge_presence_is_unreleased
  test_i9_merge_one_pass_finds_renamed_and_merge_added
  test_i9_merge_refuses_a_release_that_never_reached_the_branch
  test_i9_merge_ignores_other_release_lines
  test_i9_merge_remove
  test_i9_merge_keeps_prose_and_wrapped_lines
  test_i9_merge_folds_the_section_vocabulary
  test_i9_fragments_list_is_loud_and_linear
  test_i9_merge_is_one_history_pass
  test_set_implementation_creates_block
  test_set_implementation_appends_to_existing
  test_set_implementation_replaces_existing_ref
  test_set_implementation_rejects_invalid_status
  test_implementation_status_parses_block
  test_implementation_status_no_field
  test_update_index_captures_implementation

  # --- tools subcommand (Feature A) ---
  test_tools_install_vendors_doc_tools_default_dest
  test_tools_install_custom_dest
  test_tools_install_with_helpers
  test_tools_install_without_helpers_default
  test_tools_uninstall_removes_vendored_copy
  test_tools_uninstall_removes_unmodified_helpers
  test_tools_uninstall_keeps_modified_helpers
  test_tools_uninstall_preserves_release_notes_next_readme
  test_tools_status_not_installed
  test_tools_status_installed_matches_plugin
  test_tools_status_reports_drift
  test_tools_install_unknown_flag_errors
  test_tools_helper_selects_directories
  test_tools_step_selects_step_scripts
  test_tools_refuses_symlinked_parent

  # --- doc-path key normalization (add-entry + siblings) ---
  test_add_entry_accepts_relative_path
  test_add_entry_normalizes_absolute_path_inside_repo
  test_add_entry_rejects_path_outside_repo
  test_add_entry_mixed_batch_applies_valid_and_fails
  test_add_entry_reports_added_paths
  test_add_entry_normalizes_dot_segments
  test_add_entry_preserves_dots_in_filenames
  test_build_index_rejects_path_outside_repo
  test_build_index_normalizes_absolute_path_inside_repo
  test_update_index_accepts_absolute_path_inside_repo
  test_remove_entry_accepts_absolute_path_inside_repo
  test_remove_entry_rejects_path_outside_repo
  test_remove_entry_missing_relative_path_still_skips
  test_deprecate_entry_normalizes_paths_and_superseded_by
  test_status_accepts_absolute_path_inside_repo

  # --- move-entry (re-key without metadata loss) ---
  test_move_entry_preserves_all_metadata
  test_move_entry_preserves_unknown_fields
  test_move_entry_preserves_key_position
  test_move_entry_status_deprecated_survives
  test_move_entry_bumps_generated_at
  test_move_entry_requires_two_args
  test_move_entry_unknown_old_path_errors
  test_move_entry_refuses_existing_target
  test_move_entry_requires_new_file_on_disk
  test_move_entry_same_path_is_noop
  test_move_entry_warns_when_old_file_remains
  test_move_entry_normalizes_absolute_paths
  test_move_entry_repoints_references
  test_move_entry_repoints_code_refs
  test_move_entry_code_refs_no_duplicate
  test_move_entry_code_oids_own_id_wins_in_either_order
  test_move_entry_code_refs_keeps_an_existing_duplicate
  test_move_entry_stdin_reports_code_refs_repoint
  test_move_entry_stdin_chain_repoints_code_refs_once
  test_move_entry_repoints_legacy_code_refs
  test_move_entry_repoints_attested_refs
  test_move_entry_attested_refs_own_key_wins
  test_move_entry_keeps_a_moved_entrys_attested_in_force
  test_move_entry_stdin_batch_repoints_attested_refs
  test_move_entry_stdin_chain_repoints_attested_refs_once
  test_attested_def_matches_merge_driver
  test_audit_merges_finds_a_silent_revert
  test_audit_merges_clean_through_the_driver
  test_audit_merges_reports_a_refusal
  test_audit_merges_arguments
  test_audit_merges_classifies_parent_2_and_neither
  test_audit_merges_unreadable_and_derived_status
  test_audit_merges_range_and_parent_filter
  test_audit_merges_one_sided_index
  test_audit_merges_unreadable_parent_index
  test_audit_merges_skips_an_octopus
  test_audit_merges_needs_the_plugin_driver
  test_move_entry_usage_lists_move_entry
  test_empty_code_refs_field_yields_empty_array

  # --- index persistence: one locked atomic writer (sweep 05ea982 I-2) ---
  test_index_single_write_path_static
  test_archive_critical_section_static
  test_index_term_mid_build_index_keeps_previous_index
  test_index_term_while_build_index_blocked_on_stdin
  test_index_term_mid_check_freshness_prints_nothing
  test_index_parallel_update_index_loses_nothing
  test_index_reader_never_sees_a_partial_write
  test_index_zero_byte_index_rejected_by_every_verb
  test_index_malformed_shapes_rejected
  test_index_build_index_recovers_a_zero_byte_index
  test_index_mode_is_0644_and_prior_mode_is_kept
  test_index_noop_writers_leave_the_file_byte_identical
  test_index_writers_report_only_changed_keys
  test_index_stale_lock_from_dead_owner_is_broken
  test_index_live_lock_times_out_with_clear_error
  test_index_term_during_lock_acquire_leaves_no_lock
  test_index_term_while_breaking_a_stale_lock_leaves_no_mutex
  test_index_term_while_holding_the_lock
  test_jq_version_gate
  test_update_index_is_one_batch_pass

  # --- CLI and input robustness (sweep 05ea982 I-4) ---
  test_i4_help_lists_every_dispatchable_verb
  test_i4_flags_anywhere_and_unknown_flags_exit_2
  test_i4_build_index_refuses_empty_input_and_existing_index
  test_i4_mapping_line_parser
  test_i4_check_freshness_and_status_agree
  test_i4_code_refs_match_by_path_segment
  test_i4_doc_paths_normalized_and_targets_deduped
  test_i4_outside_a_git_repo
  test_i4_show_signature_does_not_leak_into_code_commit
  test_i4_unborn_head
  test_i4_update_index_unknown_key_applies_the_rest
  test_i4_hostile_names_and_stored_values
  test_i4_option_spec_is_not_glob_expanded
  test_i4_arity_errors_exit_2

  # --- Content identity: code_oids and --tree (sweep 05ea982 I-1) ---
  test_i1_writers_record_code_oids
  test_i1_squash_merge_is_current
  test_i1_rebase_merge_is_current
  test_i1_cherry_pick_is_current
  test_i1_revert_to_verified_bytes_is_current
  test_i1_code_doc_and_update_index_in_one_commit
  test_i1_staged_change_seen_via_tree
  test_i6_tree_reads_the_index_from_the_tree
  test_i6_tree_reads_the_docs_from_the_tree
  test_i6_tree_without_the_index_falls_back
  test_i6_tree_with_an_invalid_index
  test_i1_shallow_clone
  test_i1_code_refs_changed_is_exact
  test_i1_commits_behind_null_when_unreachable
  test_i1_mixed_v2_v3_index
  test_i1_glob_looking_refs_are_literal
  test_i1_index_file_is_not_part_of_a_ref
  test_i1_ref_without_code_oids_is_unverified
  test_i1_untracked_files_under_a_ref_are_warned_about
  test_i1_empty_or_all_ignored_dirs_are_not_untracked
  test_i1_submodule_ref_goes_stale_on_a_bump
  test_i1_commits_behind_null_when_not_an_ancestor
  test_i1_move_entry_preserves_code_oids
  test_i1_check_freshness_scale
  test_i1_writer_reports_are_linear

  # --- Honest stored state: what is stored, who may attest (sweep 05ea982 I-3) ---
  test_i3_update_index_keeps_deprecation
  test_i3_build_index_force_preserves_deprecations
  test_i3_add_entry_baselines_to_the_docs_last_commit
  test_i3_deprecate_entry_sets_replaces_not_last_verified
  test_deprecate_entry_keeps_an_existing_superseded_by
  test_undeprecate_entry_lifts_a_deprecation
  test_undeprecate_entry_clear_superseded_by
  test_undeprecate_entry_reports_unknown_and_missing
  test_archive_lists_nothing_by_default_and_writes_nothing
  test_archive_status_front_matter_and_bold
  test_archive_status_window_and_fences
  test_archive_status_template_line_is_draft
  test_archive_plan_implemented_is_terminal
  test_archive_crlf_status
  test_amend_writes_block_at_section_end
  test_amend_body_and_date
  test_amend_landed_by_form
  test_amend_adr
  test_amend_refuses_unapproved_and_terminal
  test_amend_refuses_bad_targets
  test_amend_refuses_bad_values
  test_amend_usage
  test_amend_dry_run_and_json
  test_amend_fences
  test_amend_last_section_no_newline
  test_amend_crlf
  test_amend_landed_check_copy
  test_amend_temp_file_registered
  test_amend_unclosed_fence
  test_amend_refuses_outside_paths
  test_amend_what_trailing_period
  test_amend_keeps_bytes_around_the_block
  test_amend_url_test_and_date_and_section_cr
  test_amend_records_the_edit
  test_amend_is_never_attested
  test_amend_takes_no_unchanged_because
  test_amend_in_ci_is_still_an_edit
  test_archive_index_deprecated_is_status
  test_archive_superseded_by_alone_is_not_status
  test_archive_skips_archive_and_outside_docs
  test_archive_missing_file_is_not_candidate
  test_archive_config_overrides_type
  test_archive_json_shape
  test_archive_dest_mirrors_path
  test_archive_usage
  test_archive_status_doc_search_parity
  test_archive_quiet_squash_merge
  test_archive_quiet_merge_commit_dated_by_merge
  test_archive_quiet_feature_branch_only
  test_archive_quiet_edit_at_head_or_worktree
  test_archive_quiet_shallow_clone
  test_archive_quiet_missing_base
  test_archive_quiet_zero_days
  test_archive_header_names_base_commit
  test_archive_quiet_audit_type
  test_archive_quiet_superseded_by_any_type
  test_archive_quiet_odd_path
  test_archive_quiet_old_git
  test_archive_quiet_newest_change_dates_it
  test_archive_quiet_each_path_its_own_age
  test_archive_base_empty_is_usage
  test_archive_status_display_trims_trailing_markup
  test_archive_status_underscore_emphasis_not_terminal
  test_archive_config_shared_phrases_add
  test_archive_blocked_destination_exists
  test_archive_blocked_untracked_file
  test_archive_ledger_derived_decides
  test_archive_ledger_unavailable_no_issue_candidates
  test_archive_ledger_archive_globs_block
  test_archive_ledger_map_blocks
  test_archive_claims_doc_sidecar_blocks_until_retired
  test_archive_claims_tracker_blocks
  test_archive_claims_open_gate_blocks_plan
  test_archive_claims_open_gate_blocks_any_type
  test_archive_summary_counts_unblocked
  test_archive_columns_align_across_sections
  test_archive_ledger_unavailable_item_globs_mute
  test_archive_ledger_issue_outside_globs_uses_phrases
  test_archive_mentions_paths
  test_archive_mentions_not_bare_filename
  test_archive_mentions_exclusions
  test_archive_mentions_segment_boundary
  test_archive_mentions_top_level_doc
  test_archive_mentions_both_ends
  test_archive_mentions_github_blob_url
  test_archive_mentions_github_tree_url
  test_archive_mentions_github_raw_url
  test_archive_mentions_other_url_is_none
  test_archive_mentions_many_candidates
  test_archive_text_cuts_long_status
  test_archive_ledger_unavailable_no_glob_helper_prefix_mutes
  test_archive_apply_moves_status_only
  test_archive_apply_named_quiet
  test_archive_apply_report_names_moved_mentions_at_new_paths
  test_archive_apply_named_non_candidate_refuses
  test_archive_apply_blocked
  test_archive_apply_refuses_in_ci
  test_archive_apply_keeps_superseded_by
  test_archive_apply_carries_attested_stamps
  test_archive_apply_rollback_on_move_entry_failure
  test_archive_apply_signal_during_moves_is_deferred
  test_archive_apply_unrecoverable_prints_lines
  test_archive_apply_signal_after_index_write
  test_archive_apply_read_back_failure
  test_archive_apply_signal_in_message_branch_never_silent
  test_archive_apply_path_with_space
  test_archive_apply_uncommitted_status_edit
  test_i3_set_code_refs_edits_in_place
  test_i3_set_code_refs_on_a_legacy_entry
  test_i3_set_code_refs_added_ref_never_masks_commits_behind
  test_i3_set_code_refs_mixed_baselines_record_the_older_commit
  test_i3_set_code_refs_mixed_baselines_legacy_entry
  test_i3_set_code_refs_off_line_code_commit_is_not_usable
  test_i3_set_code_refs_off_line_code_commit_legacy_entry
  test_i3_advice_names_set_code_refs
  test_i3_move_entry_batch
  test_i3_record_docs_are_never_stale
  test_i3_stored_status_is_deprecated_or_absent
  test_i3_update_index_report_is_honest
  test_i3_fatal_error_exits_nonzero

  # --- Implementation / version / vendoring verbs (sweep 05ea982 I-10) ---
  test_i10_set_implementation_writes_values_literally
  test_i10_set_implementation_create_anchors
  test_i10_set_implementation_replaces_the_doc_atomically
  test_i10_one_block_grammar_in_all_three_verbs
  test_i10_set_implementation_replaces_one_entry_per_ref
  test_i10_fence_indent_and_paragraph_end
  test_i10_implementation_status_filter_is_gone
  test_i10_check_version_reads_the_first_release_heading
  test_check_version_tag_on_origin
  test_check_version_tag_points_at_release
  test_i10_version_verbs_need_a_manifest
  test_i10_bump_version_is_all_or_nothing_and_keeps_modes
  test_i12_claude_code_json_is_not_a_version_file
  test_i12_doc_release_allows_exactly_the_version_files
  test_i10_tools_with_helpers_ships_every_helper_the_templates_run
  test_i10_tools_uninstall_keeps_what_it_did_not_install
  test_i10_tools_reinstall_restores_the_exec_bit
  test_i10_tools_status_counts_user_added_helpers_apart
  test_i10_tools_from_the_vendored_copy
  test_tools_security_floor_reads_the_marker
  test_tools_security_floor_ceiling_is_the_first_release
  test_tools_security_floor_ceiling_option
  test_i10_no_hidden_sed_or_ripgrep_dependency

  # --- Work ledger: the vendored helper set (3.3.0 Task 17) ---
  test_tools_install_ledger_helper_set
  test_tools_uninstall_ledger_byte_identical_only
  test_vendored_ledger_runs
  test_tests_yml_drift_step_covers_vendored_ledger
  test_self_install_check_holds_the_step_companion

  # --- Final whole-branch review fixes (sweep 05ea982 final review) ---
  test_fw_set_doc_type_retypes_in_place
  test_fw_set_doc_type_refusals
  test_fw_deprecate_entry_unknown_key_exits_1
  test_fw_repo_verbs_refuse_a_subdirectory
  test_fw_doc_commits_follow_the_docs_own_history
  test_fw_index_symlink_is_refused
  test_fw_lock_owned_by_another_users_process_is_not_broken
  test_fw_tracked_names_git_would_quote_are_matched
  test_fw_code_refs_from_takes_nul_separated_lists
  test_fw_tools_release_notes_readme_status_and_uninstall
  test_fw_fragments_merge_ignores_log_show_signature
  test_fw_harness_int_self_test_skips_when_sigint_is_ignored

  # --- Residual fix after the fix-wave re-review ---
  test_rf_tracked_quoted_name_postdating_the_doc_is_not_unmatched
  test_rf_doc_commits_early_stop_with_sigpipe_ignored

  # --- Batch index verbs (GH #21 upgrade-entries, GH #23 --stdin forms) ---
  test_gh21_upgrade_entries_fills_code_oids_without_a_baseline_reset
  test_gh21_gh23_batches_scale
  test_gh23_set_doc_type_stdin
  test_gh23_set_code_refs_stdin

  # --- Hostile index content (security posture, arithmetic contexts) ---
  test_hostile_index_fields_never_reach_arithmetic
  test_tool_advice_names_versions_with_known_holes

  # --- Writing verbs ---
  test_writing_verbs_run_the_engine
  test_writing_help_comes_from_the_verb_table
  test_writing_needs_python_39
  test_writing_execs_the_engine_isolated
  test_writing_skipped_where_the_engine_is_not_beside_doc_tools
  test_writing_verbs_write_no_bytecode

  # --- Diagram verbs ---
  test_diagram_packages_are_pinned
  test_diagram_list_finds_blocks_and_targets
  test_diagram_list_reads_fences_as_commonmark_does
  test_diagram_list_skips_no_block_silently
  test_diagram_list_takes_no_link_across_a_fence
  test_diagram_list_finds_elk_nested_in_front_matter
  test_diagram_usage_errors_exit_3
  test_diagram_render_installs_once_into_the_cache
  test_diagram_render_needs_node_22_12
  test_diagram_render_finds_a_browser
  test_diagram_render_replaces_a_png_only_on_success
  test_diagram_render_keeps_pngs_inside_the_work_tree
  test_diagram_render_names_one_config_file
  test_diagram_install_browser
  test_diagram_render_for_real
  test_diagram_render_refuses_local_files_for_real
  test_diagram_render_browser_failure_exits_2_for_real
  test_diagram_render_config_for_real
  test_diagram_render_config_allowlist_for_real
  test_diagram_render_nested_front_matter_for_real
  test_diagram_renderer_closes_the_network_twice
  test_diagram_no_renderer_service_is_named

  print_summary
}

run_tests
