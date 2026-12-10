#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOKS_DIR="$SCRIPT_DIR/hooks"

# shellcheck source=scripts/test-helpers.sh
source "$SCRIPT_DIR/test-helpers.sh"

# Shimmed so that BOTH this suite's direct calls and the hooks' own
# `"$DOC_TOOLS"` invocations run under $BASH_BIN. See bash_bin_shim().
DOC_TOOLS="$(bash_bin_shim "$SCRIPT_DIR/doc-tools.sh")"

# Build a doc-index for testing. Requires: docs/ and src/ exist with committed files.
build_test_index() {
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index
}

# --- Real hook contracts ------------------------------------------------------
#
# The hooks are driven the way their callers drive them, never as templates
# with an injected environment:
#   - the git hooks by git itself: `git commit`, `git merge`, `git checkout`
#     run the copies the installer put in .git/hooks, with git's own
#     arguments, stdin and GIT_INDEX_FILE;
#   - the Claude Code hooks through the command string the installer
#     registered in .claude/settings.local.json, run as Claude Code runs a
#     command hook: `sh -c <command>`, the event as JSON on stdin, TOOL_INPUT
#     unset, cwd the project.
# Both start `bash` by name (`#!/usr/bin/env bash`, `bash -c`), so PATH begins
# with a directory whose `bash` is $BASH_BIN, the interpreter under test.
_REAL_BIN="$_SHIM_DIR/realbin"
mkdir -p "$_REAL_BIN"
ln -s "$(type -P "$BASH_BIN" || printf '%s' "$BASH_BIN")" "$_REAL_BIN/bash"
REAL_PATH="$_REAL_BIN:$PATH"

# Install the git and Claude tiers into the current fixture (or only the tiers
# named), keeping what the installer writes out of the fixture's commits.
install_tiers() {
  [ "$#" -gt 0 ] || set -- --git --claude
  PATH="$REAL_PATH" "$BASH_BIN" "$HOOKS_DIR/install.sh" install "$@" >/dev/null 2>&1 \
    || { echo "install_tiers: installer failed" >&2; return 1; }
  printf '.claude/\n.gitattributes\n' >> .git/info/exclude
}

# A fixture whose doc cites <refs> (default src/), verified and committed, so
# the tree is clean and the doc current; src/util.js exists for file refs.
indexed_fixture() {
  setup
  echo "util" > src/util.js
  git add src/util.js && git commit -qm "util"
  echo "docs/architecture.md:${1:-src/}:architecture" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  # src/util.js came after the doc's last commit, so src/ moved since its
  # baseline and the stamp needs a reason.
  "$DOC_TOOLS" update-index docs/architecture.md \
    --unchanged-because "fixture: the doc read against src/util.js, still true" >/dev/null 2>&1
  git add docs/.doc-index.json && git commit -qm "index"
}

# indexed_fixture, then the git and Claude tiers installed.
hooked_fixture() {
  indexed_fixture "$@"
  install_tiers
}

# run_hooked [VAR=value ...] -- <command...>
# Run <command> in the fixture with the environment the installed hooks see:
# DOC_TOOLS and PATH as above (a VAR=value pair overrides them; DOC_TOOLS=
# makes a hook resolve doc-tools.sh itself), TOOL_INPUT unset, stdin from the
# file $RUN_STDIN. Sets RUN_RC, RUN_OUT (stdout) and RUN_ERR (stderr).
RUN_STDIN=/dev/null
run_hooked() {
  local errf envs=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    envs+=("$1")
    shift
  done
  [ "$#" -gt 0 ] && shift
  errf=$(harness_mktemp run.err)
  RUN_RC=0
  RUN_OUT=$(
    unset TOOL_INPUT
    env DOC_TOOLS="$DOC_TOOLS" PATH="$REAL_PATH" ${envs[@]+"${envs[@]}"} "$@" <"$RUN_STDIN" 2>"$errf"
  ) || RUN_RC=$?
  RUN_ERR=$(cat "$errf")
  rm -f "$errf"
}

# The command the installer registered for <event> whose script is <name>.
registered_cmd() {
  jq -r --arg e "$1" --arg s "$2" \
    '[.hooks[$e][]?.hooks[]? | select(.command | contains($s)) | .command][0] // empty' \
    .claude/settings.local.json
}

# run_claude_hook <event> <script> <payload-json> [VAR=value ...]
# Every run is also held to the contract Claude Code relies on (see
# _claude_hook_contract): a violation is a FAIL of the test that ran it.
CLAUDE_HOOK_RUNS=0 CLAUDE_HOOK_BREACHES=0
run_claude_hook() {
  local event="$1" script="$2" payload="$3" cmd
  shift 3
  cmd=$(registered_cmd "$event" "$script")
  if [ -z "$cmd" ]; then
    RUN_RC=99 RUN_OUT="" RUN_ERR="no $event hook registered for $script"
    return 0
  fi
  RUN_STDIN=$(harness_mktemp payload)
  printf '%s' "$payload" > "$RUN_STDIN"
  run_hooked CLAUDE_PROJECT_DIR="$TEST_DIR" ${1+"$@"} -- sh -c "$cmd"
  rm -f "$RUN_STDIN"
  RUN_STDIN=/dev/null
  _claude_hook_contract "$script" ${1+"$@"}
}

# One JSON object, or nothing, on stdout.
stdout_is_one_json_object() {
  [ -z "$RUN_OUT" ] || [ "$(jq -cs 'length == 1 and (.[0] | type == "object")' <<<"$RUN_OUT" 2>/dev/null)" = "true" ]
}

# _claude_hook_contract <script> [VAR=value ...]: the exit code is 0, or 2
# (a block) only when DOC_SUPERPOWERS_STRICT=1 was set — a syntax error also
# exits 2, and a PreToolUse hook's exit 2 blocks the commit, so a broken hook
# must never pass as a block — and stdout is one JSON object or nothing (stray
# output breaks the JSON Claude Code parses). Silent when held, so the
# assertion counts stay fixed; test_claude_hook_contract_held reports the tally.
_claude_hook_contract() {
  local script="$1" strict=0 a
  shift
  for a in "$@"; do
    [ "$a" = DOC_SUPERPOWERS_STRICT=1 ] && strict=1
  done
  CLAUDE_HOOK_RUNS=$((CLAUDE_HOOK_RUNS + 1))
  if ! { [ "$RUN_RC" = 0 ] || { [ "$RUN_RC" = 2 ] && [ "$strict" = 1 ]; }; }; then
    CLAUDE_HOOK_BREACHES=$((CLAUDE_HOOK_BREACHES + 1))
    assert_eq "0$([ "$strict" = 1 ] && echo ' or 2')" "$RUN_RC" "$script: contract: exit code (stderr: $(head -c 300 <<<"$RUN_ERR"))"
  fi
  if ! stdout_is_one_json_object; then
    CLAUDE_HOOK_BREACHES=$((CLAUDE_HOOK_BREACHES + 1))
    assert_eq "one JSON object or nothing" "$(head -c 300 <<<"$RUN_OUT")" "$script: contract: stdout"
  fi
}

pretool_json() {
  jq -cn --arg c "$1" '{tool_name: "Bash", tool_input: {command: $c}}'
}
posttool_json() {
  jq -cn --arg c "$1" '{session_id: "t", hook_event_name: "PostToolUse", tool_name: "Bash",
    tool_input: {command: $c}, tool_response: {stdout: "", stderr: "", interrupted: false}}'
}
STOP_JSON='{"session_id":"t","hook_event_name":"Stop","stop_hook_active":false}'

# Non-empty lines in $1.
line_count() {
  awk 'NF { n++ } END { print n + 0 }' <<<"$1"
}

# A PATH without jq — the launchd PATH macOS (<= 14) GUI git clients run hooks
# with — holding every other tool the hooks and doc-tools.sh call.
make_nojq_path() {
  local dir t p
  dir=$(harness_mktemp_d nojq)
  ln -s "$(type -P "$BASH_BIN" || printf '%s' "$BASH_BIN")" "$dir/bash"
  for t in sh env git awk sed tr sort tail head cat cut wc grep mktemp rm cp mv \
    mkdir ln date dirname basename xargs shasum sha256sum uname sleep ls readlink chmod \
    find expr tee touch kill; do
    p=$(type -P "$t" 2>/dev/null) || continue
    [ -e "$dir/$t" ] || ln -s "$p" "$dir/$t"
  done
  printf '%s' "$dir"
}

# A copy of the plugin at <dir> (scripts/, SKILL.md, RELEASE-NOTES.md): a
# plugin-cache version dir when <dir> is named like 1.2.3, a checkout otherwise.
plugin_copy() {
  mkdir -p "$1/skills/doc-superpowers"
  cp -R "$SCRIPT_DIR" "$1/scripts"
  cp "$SCRIPT_DIR/../skills/doc-superpowers/SKILL.md" "$1/skills/doc-superpowers/"
  cp "$SCRIPT_DIR/../RELEASE-NOTES.md" "$1/"
}

# inst [--from <install.sh>] <args…>: run the installer from the cwd.
# Sets IRC and IOUT (stdout + stderr).
inst() {
  local sh="$HOOKS_DIR/install.sh"
  if [ "${1:-}" = "--from" ]; then
    sh="$2"
    shift 2
  fi
  IRC=0
  IOUT=$(PATH="$REAL_PATH" "$BASH_BIN" "$sh" "$@" 2>&1) || IRC=$?
}

# Everything an install could touch, content included: the work tree (minus
# the harness's home/ and xdg/), git's hooks/ and info/, the local config.
_tree_state() {
  local f
  {
    find . -path ./.git -prune -o -path ./home -prune -o -path ./xdg -prune -o -print
    find .git/hooks .git/info 2>/dev/null || true
  } | LC_ALL=C sort | while IFS= read -r f; do
    if [ -L "$f" ]; then
      printf '%s -> %s\n' "$f" "$(readlink "$f")"
    elif [ -f "$f" ]; then
      printf '%s %s\n' "$f" "$(cksum < "$f")"
    else
      printf '%s/\n' "$f"
    fi
  done
  git config --local --list 2>/dev/null || true
}

# --- pre-commit hook tests ---

test_pre_commit_exits_0_no_index() {
  echo "test: pre-commit exits 0 when no doc-index exists"
  setup
  # No index built — hook should skip silently
  local output exit_code
  set +e
  output=$(DOC_TOOLS="$DOC_TOOLS" "$BASH_BIN" "$HOOKS_DIR/git/pre-commit" 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0 with no index"
  assert_eq "" "$output" "produces no output"
  teardown
}

test_pre_commit_exits_0_no_stale() {
  echo "test: pre-commit exits 0 when docs are current"
  setup
  build_test_index
  # Stage a file that is NOT a code_ref for any doc
  echo "unrelated" > unrelated.txt
  git add unrelated.txt
  set +e
  output=$(DOC_TOOLS="$DOC_TOOLS" "$BASH_BIN" "$HOOKS_DIR/git/pre-commit" 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0 with no stale docs"
  teardown
}

test_pre_commit_warns_on_stale() {
  echo "test: pre-commit warns when staged files make docs stale"
  setup
  build_test_index
  # Modify src/ (which is a code_ref) and commit to make docs stale
  echo "changed" > src/index.js
  git add src/index.js && git commit -m "change code" --quiet
  # Now stage another change — docs are now stale relative to code
  echo "changed again" > src/index.js
  git add src/index.js
  set +e
  output=$(DOC_TOOLS="$DOC_TOOLS" "$BASH_BIN" "$HOOKS_DIR/git/pre-commit" 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0 (warn mode)"
  assert_contains "$output" "doc-superpowers" "mentions doc-superpowers"
  assert_contains "$output" "stale" "mentions stale"
  teardown
}

test_pre_commit_blocks_in_strict_mode() {
  echo "test: pre-commit exits 1 in strict mode when stale"
  setup
  build_test_index
  echo "changed" > src/index.js
  git add src/index.js && git commit -m "change code" --quiet
  echo "changed again" > src/index.js
  git add src/index.js
  set +e
  output=$(DOC_SUPERPOWERS_STRICT=1 DOC_TOOLS="$DOC_TOOLS" "$BASH_BIN" "$HOOKS_DIR/git/pre-commit" 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits 1 in strict mode"
  assert_contains "$output" "stale" "mentions stale"
  teardown
}

test_pre_commit_skip_env() {
  echo "test: pre-commit exits 0 when DOC_SUPERPOWERS_SKIP=1"
  setup
  build_test_index
  echo "changed" > src/index.js
  git add src/index.js && git commit -m "change code" --quiet
  echo "changed again" > src/index.js
  git add src/index.js
  set +e
  output=$(DOC_SUPERPOWERS_SKIP=1 DOC_TOOLS="$DOC_TOOLS" "$BASH_BIN" "$HOOKS_DIR/git/pre-commit" 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0 with SKIP"
  assert_eq "" "$output" "produces no output"
  teardown
}

test_pre_commit_quiet_mode() {
  echo "test: pre-commit suppresses output in quiet mode"
  setup
  build_test_index
  echo "changed" > src/index.js
  git add src/index.js && git commit -m "change code" --quiet
  echo "changed again" > src/index.js
  git add src/index.js
  set +e
  output=$(DOC_SUPERPOWERS_QUIET=1 DOC_TOOLS="$DOC_TOOLS" "$BASH_BIN" "$HOOKS_DIR/git/pre-commit" 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0 in quiet mode"
  assert_eq "" "$output" "produces no output in quiet mode"
  teardown
}

test_pre_commit_exits_0_no_doc_tools() {
  echo "test: pre-commit exits 0 when doc-tools.sh is missing"
  setup
  build_test_index
  echo "changed" > src/index.js
  git add src/index.js
  set +e
  output=$(DOC_TOOLS="/nonexistent/doc-tools.sh" "$BASH_BIN" "$HOOKS_DIR/git/pre-commit" 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0 with missing doc-tools"
  assert_eq "" "$output" "produces no output"
  teardown
}

test_pre_commit_exits_0_corrupted_index() {
  echo "test: pre-commit exits 0 with corrupted doc-index, but says the check failed"
  setup
  echo "NOT VALID JSON{{{" > docs/.doc-index.json
  echo "changed" > src/index.js
  git add src/index.js
  local errf
  errf=$(harness_mktemp err)
  set +e
  output=$(DOC_TOOLS="$DOC_TOOLS" "$BASH_BIN" "$HOOKS_DIR/git/pre-commit" 2>"$errf")
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0 with corrupted index"
  assert_eq "1" "$(line_count "$(cat "$errf")")" "one stderr line: tooling failing is not tooling absent"
  assert_contains "$(cat "$errf")" "doc-superpowers" "the line names its source"
  # The index was never committed, so doc-tools notes its fallback first; the
  # line must carry the error, not that note.
  assert_contains "$(cat "$errf")" "not a valid doc-index" "…and the cause (the error, not the fallback note)"
  assert_not_contains "$(cat "$errf")" "NOTE:" "…not the fallback note"
  teardown
}

echo ""
echo "=== Git Hook: pre-commit ==="
test_pre_commit_exits_0_no_index
test_pre_commit_exits_0_no_stale
test_pre_commit_warns_on_stale
test_pre_commit_blocks_in_strict_mode
test_pre_commit_skip_env
test_pre_commit_quiet_mode
test_pre_commit_exits_0_no_doc_tools
test_pre_commit_exits_0_corrupted_index

# --- post-merge hook tests ---

test_post_merge_silent_no_stale() {
  echo "test: post-merge silent when no stale docs"
  setup
  build_test_index
  set +e
  output=$(DOC_TOOLS="$DOC_TOOLS" "$BASH_BIN" "$HOOKS_DIR/git/post-merge" 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "always exits 0"
  assert_eq "" "$output" "silent when current"
  teardown
}

test_post_merge_reports_stale() {
  echo "test: post-merge reports stale docs"
  setup
  build_test_index
  # The hook scopes to ORIG_HEAD..HEAD, so a real merge must bring in the
  # code change. Change src/ on a feature branch and merge it (git merge
  # sets ORIG_HEAD), making the src/-referencing doc stale within the range.
  base=$(git rev-parse --abbrev-ref HEAD)
  git checkout -b feature --quiet
  echo "changed" > src/index.js
  git add src/index.js && git commit -m "change code" --quiet
  git checkout "$base" --quiet
  git merge --no-ff feature -m "merge feature" --quiet
  set +e
  output=$(DOC_TOOLS="$DOC_TOOLS" "$BASH_BIN" "$HOOKS_DIR/git/post-merge" 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "always exits 0"
  assert_contains "$output" "stale" "reports stale docs"
  assert_contains "$output" "doc-superpowers" "identifies source"
  teardown
}

test_post_merge_silent_when_merge_untouched_code() {
  echo "test: post-merge silent when merge changed no referenced code"
  setup
  build_test_index
  # Merge brings in only an unrelated file — scoped check finds nothing stale.
  base=$(git rev-parse --abbrev-ref HEAD)
  git checkout -b feature --quiet
  echo "unrelated" > unrelated.txt
  git add unrelated.txt && git commit -m "unrelated" --quiet
  git checkout "$base" --quiet
  git merge --no-ff feature -m "merge feature" --quiet
  set +e
  output=$(DOC_TOOLS="$DOC_TOOLS" "$BASH_BIN" "$HOOKS_DIR/git/post-merge" 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_eq "" "$output" "silent — merge touched no referenced code"
  teardown
}

test_post_merge_skip_env() {
  echo "test: post-merge respects SKIP env"
  setup
  build_test_index
  echo "changed" > src/index.js
  git add src/index.js && git commit -m "change code" --quiet
  set +e
  output=$(DOC_SUPERPOWERS_SKIP=1 DOC_TOOLS="$DOC_TOOLS" "$BASH_BIN" "$HOOKS_DIR/git/post-merge" 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_eq "" "$output" "silent with SKIP"
  teardown
}

echo ""
echo "=== Git Hook: post-merge ==="
test_post_merge_silent_no_stale
test_post_merge_reports_stale
test_post_merge_silent_when_merge_untouched_code
test_post_merge_skip_env

# --- post-checkout hook tests ---

test_post_checkout_skips_file_checkout() {
  echo "test: post-checkout skips file checkouts (flag=0)"
  setup
  build_test_index
  echo "changed" > src/index.js
  git add src/index.js && git commit -m "change" --quiet
  set +e
  # $1=prev_head $2=new_head $3=flag (0=file, 1=branch)
  output=$(DOC_TOOLS="$DOC_TOOLS" "$BASH_BIN" "$HOOKS_DIR/git/post-checkout" abc123 def456 0 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_eq "" "$output" "silent on file checkout"
  teardown
}

test_post_checkout_reports_on_branch_switch() {
  echo "test: post-checkout reports stale on branch switch (flag=1)"
  setup
  build_test_index
  # The hook scopes to the diff between the two checked-out revisions ($1,$2),
  # so pass the real prev/new SHAs spanning the src/ change.
  prev=$(git rev-parse HEAD)
  echo "changed" > src/index.js
  git add src/index.js && git commit -m "change" --quiet
  new=$(git rev-parse HEAD)
  set +e
  output=$(DOC_TOOLS="$DOC_TOOLS" "$BASH_BIN" "$HOOKS_DIR/git/post-checkout" "$prev" "$new" 1 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "always exits 0"
  assert_contains "$output" "stale" "reports stale docs"
  teardown
}

test_post_checkout_silent_when_current() {
  echo "test: post-checkout silent when docs current"
  setup
  build_test_index
  set +e
  output=$(DOC_TOOLS="$DOC_TOOLS" "$BASH_BIN" "$HOOKS_DIR/git/post-checkout" abc123 def456 1 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_eq "" "$output" "silent when current"
  teardown
}

echo ""
echo "=== Git Hook: post-checkout ==="
test_post_checkout_skips_file_checkout
test_post_checkout_reports_on_branch_switch
test_post_checkout_silent_when_current

# --- prepare-commit-msg hook tests ---

test_prepare_commit_msg_appends_stale() {
  echo "test: prepare-commit-msg appends stale doc comments"
  setup
  build_test_index
  echo "changed" > src/index.js
  git add src/index.js && git commit -m "change" --quiet
  echo "changed again" > src/index.js
  git add src/index.js
  # Create a temp commit message file (git passes this as $1)
  local msg_file="$TEST_DIR/.git/COMMIT_EDITMSG"
  echo "my commit message" > "$msg_file"
  set +e
  DOC_TOOLS="$DOC_TOOLS" "$BASH_BIN" "$HOOKS_DIR/git/prepare-commit-msg" "$msg_file" 2>/dev/null
  exit_code=$?
  set -e
  local content
  content=$(cat "$msg_file")
  assert_eq "0" "$exit_code" "exits 0"
  assert_contains "$content" "my commit message" "preserves original message"
  assert_contains "$content" "# Doc freshness" "appends freshness comment"
  assert_contains "$content" "stale" "mentions stale docs"
  teardown
}

test_prepare_commit_msg_skips_when_current() {
  echo "test: prepare-commit-msg does nothing when docs current"
  setup
  build_test_index
  echo "unrelated" > unrelated.txt
  git add unrelated.txt
  local msg_file="$TEST_DIR/.git/COMMIT_EDITMSG"
  echo "my commit message" > "$msg_file"
  set +e
  DOC_TOOLS="$DOC_TOOLS" "$BASH_BIN" "$HOOKS_DIR/git/prepare-commit-msg" "$msg_file" 2>/dev/null
  exit_code=$?
  set -e
  local content
  content=$(cat "$msg_file")
  assert_eq "0" "$exit_code" "exits 0"
  assert_not_contains "$content" "Doc freshness" "does not append when current"
  teardown
}

test_prepare_commit_msg_skips_no_index() {
  echo "test: prepare-commit-msg skips when no index"
  setup
  local msg_file="$TEST_DIR/.git/COMMIT_EDITMSG"
  echo "my commit message" > "$msg_file"
  set +e
  DOC_TOOLS="$DOC_TOOLS" "$BASH_BIN" "$HOOKS_DIR/git/prepare-commit-msg" "$msg_file" 2>/dev/null
  exit_code=$?
  set -e
  local content
  content=$(cat "$msg_file")
  assert_eq "0" "$exit_code" "exits 0"
  assert_not_contains "$content" "Doc freshness" "does not append without index"
  teardown
}

echo ""
echo "=== Git Hook: prepare-commit-msg ==="
test_prepare_commit_msg_appends_stale
test_prepare_commit_msg_skips_when_current
test_prepare_commit_msg_skips_no_index

# --- pre-push hook tests ---

# git feeds pre-push one "<local ref> <local oid> <remote ref> <remote oid>"
# line per ref being pushed; the reminder is about what is pushed, not HEAD.
ZERO_OID=0000000000000000000000000000000000000000
# push_line <local-branch> → the stdin line pushing that branch to origin.
push_line() {
  printf 'refs/heads/%s %s refs/heads/%s %s\n' "$1" "$(git rev-parse "$1")" "$1" "$ZERO_OID"
}
# run_pre_push <stdin-text> [VAR=value ...]
run_pre_push() {
  local text="$1"
  shift
  RUN_STDIN=$(harness_mktemp push)
  printf '%s' "$text" > "$RUN_STDIN"
  run_hooked ${1+"$@"} -- "$BASH_BIN" "$HOOKS_DIR/git/pre-push" origin https://example.invalid/r.git
  rm -f "$RUN_STDIN"
  RUN_STDIN=/dev/null
}

commit_n() {
  local i
  for i in $(seq 1 "$1"); do
    echo "change $i" > src/index.js
    git add src/index.js && git commit -m "change $i" --quiet
  done
}

test_pre_push_silent_few_commits() {
  echo "test: pre-push silent when <=5 commits since tag"
  setup
  git tag v1.0.0
  commit_n 1
  run_pre_push "$(push_line main)"
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_eq "" "$RUN_OUT$RUN_ERR" "silent with few commits"
  teardown
}

test_pre_push_warns_many_commits() {
  echo "test: pre-push warns when >5 commits since tag"
  setup
  git tag v1.0.0
  commit_n 6
  run_pre_push "$(push_line main)"
  assert_eq "0" "$RUN_RC" "always exits 0"
  assert_contains "$RUN_OUT" "6 commits since v1.0.0" "reports commit count"
  assert_contains "$RUN_OUT" "release" "suggests release"
  teardown
}

test_pre_push_silent_no_tags() {
  echo "test: pre-push silent when no tags exist"
  setup
  run_pre_push "$(push_line main)"
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_eq "" "$RUN_OUT$RUN_ERR" "silent with no tags"
  teardown
}

test_pre_push_skip_env() {
  echo "test: pre-push respects SKIP"
  setup
  git tag v1.0.0
  commit_n 6
  run_pre_push "$(push_line main)" DOC_SUPERPOWERS_SKIP=1
  assert_eq "0" "$RUN_RC" "exits 0 with SKIP"
  assert_eq "" "$RUN_OUT$RUN_ERR" "silent with SKIP"
  teardown
}

test_pre_push_reads_pushed_refs() {
  echo "test: pre-push counts the commits of the refs being pushed (stdin), not HEAD"
  setup
  git tag v1.0.0
  git checkout -q -b feature
  commit_n 6
  git checkout -q main
  commit_n 1
  run_pre_push "$(push_line feature)"
  assert_contains "$RUN_OUT" "6 commits since v1.0.0" "the pushed branch's 6 commits, although HEAD has 1"
  run_pre_push "$(push_line main)"
  assert_eq "" "$RUN_OUT$RUN_ERR" "pushing main (1 commit since the tag) is silent, although feature has 6"
  run_pre_push "refs/heads/feature $ZERO_OID refs/heads/feature $(git rev-parse feature)"
  assert_eq "" "$RUN_OUT$RUN_ERR" "a branch deletion (null local oid) is silent"
  run_pre_push ""
  assert_eq "0" "$RUN_RC" "nothing pushed: exits 0"
  assert_eq "" "$RUN_OUT$RUN_ERR" "nothing pushed: silent"
  teardown
}

test_pre_push_silent_without_doc_tools() {
  echo "test: pre-push is silent when doc-tools.sh is absent (the skill was removed)"
  setup
  git tag v1.0.0
  commit_n 6
  run_pre_push "$(push_line main)" DOC_TOOLS=/nonexistent/doc-tools.sh
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_eq "" "$RUN_OUT$RUN_ERR" "tooling absent: silent"
  teardown
}

echo ""
echo "=== Git Hook: pre-push ==="
test_pre_push_silent_few_commits
test_pre_push_warns_many_commits
test_pre_push_silent_no_tags
test_pre_push_skip_env
test_pre_push_reads_pushed_refs
test_pre_push_silent_without_doc_tools

# --- Git hooks: the claims legs ---
#
# claims_hook_fixture: indexed_fixture (its doc citing src/util.js only, so
# the claims files leave it current), plus one governing spec whose one
# sidecar claim (unbuilt, tracked) is bound to a /bin/sh stub runner's node,
# and docs/spec-claims/config.json naming `main` as the base and the stub as
# runner "stub" (paths src/, tests/). The spec carries its rendered status
# block, so V11 holds. All committed on main, then `feature` checked out and
# the git tier installed. The stub is this suite's own (test-spec-claims.sh
# is not sourced): `list` cats tools/claims/list.jsonl (the node bound to the
# claim, so V3 holds), `run [--root <dir>] <node>…` reports each node
# $STUB_OUTCOME (default assert-fail: the unbuilt claim's check is red, as it
# should be; pass makes it a finding), anything else prints nothing. Every
# call appends its subcommand, its arguments (one per line) and
# "stdin <bytes it read>" to $STUB_LOG, a harness_mktemp file outside the
# work tree.
CLAIMS_NODE="tests/test_token.py::test_ttl"
CLAIMS_ID="SPEC-AUTH-001#token-ttl"
CLAIMS_DOC="docs/specs/SPEC-AUTH-001-token.md"

claims_hook_fixture() {
  indexed_fixture src/util.js
  mkdir -p docs/specs docs/issues docs/spec-claims src/auth tools/claims
  cat > "$CLAIMS_DOC" <<'EOF'
# SPEC-AUTH-001: Token lifetimes

**Status**: Draft
**Created**: 2026-10-10

## Summary

How long issued tokens stay valid.

<!-- spec-claims:status:begin -->
## Claim status

| Claim | Status | Tracker |
|---|---|---|
| `SPEC-AUTH-001#token-ttl` | unbuilt | docs/issues/token-ttl.md |

<!-- spec-claims:status:end -->
## Requirements

- Access tokens expire after 15 minutes.
- Refresh tokens are single-use.
EOF
  printf 'TTL_SECONDS = 900\n' > src/auth/token.py
  cat > docs/issues/token-ttl.md <<'EOF'
# Token TTL

**Status**: Open

Build the 15-minute access-token expiry (SPEC-AUTH-001#token-ttl).
EOF
  jq -n '{schema: 1, base: "main",
    runners: {stub: {adapter: "tools/claims/runner", paths: ["src/", "tests/"]}}}' \
    > docs/spec-claims/config.json
  jq -n --arg id "$CLAIMS_ID" --arg doc "$CLAIMS_DOC" --arg node "$CLAIMS_NODE" '{
    schema: 1, doc: $doc,
    claims: [{
      id: $id, quote: "Access tokens expire after 15 minutes",
      states: "An issued access token is rejected 15 minutes after issue.",
      kind: "behaviour", subject: ["src/auth/token.py"], status: "unbuilt",
      enforced_by: "test", test: {runner: "stub", node: $node}, nonvacuity: null,
      promotion: null, tracker: "docs/issues/token-ttl.md", frozen_at: null,
      restates: [], rulings: []
    }]
  }' > docs/spec-claims/SPEC-AUTH-001.json
  cat > tools/claims/runner <<'EOF'
#!/bin/sh
dir=$(cd "$(dirname "$0")" && pwd)
log=${STUB_LOG:-/dev/null}
sub=${1:-}
[ $# -eq 0 ] || shift
n=$(cat | wc -c | tr -d ' ')
{
  printf '%s\n' "$sub"
  for a in "$@"; do printf '%s\n' "$a"; done
  printf 'stdin %s\n' "$n"
} >> "$log"
case $sub in
  list) cat "$dir/list.jsonl" ;;
  run)
    if [ "${1:-}" = --root ]; then shift 2; fi
    for node in "$@"; do
      printf '{"node":"%s","outcome":"%s","reason":null}\n' "$node" "${STUB_OUTCOME:-assert-fail}"
    done
    ;;
esac
exit 0
EOF
  chmod 755 tools/claims/runner
  jq -nc --arg id "$CLAIMS_ID" --arg node "$CLAIMS_NODE" \
    '{id: $id, node: $node, file: ($node | split("::")[0]), in_gate: true, subject_imports_ok: true, when: null}' \
    > tools/claims/list.jsonl
  git add -A && git commit -qm "claims fixture"
  git checkout -qb feature
  install_tiers --git
  STUB_LOG=$(harness_mktemp claims-stub)
  export STUB_LOG
}

# A commit made in a test's setup, past the installed hooks.
fixture_commit() {
  DOC_SUPERPOWERS_SKIP=1 git commit -qm "$1"
}

# run_pre_commit [VAR=value ...]: the installed pre-commit, run as git runs
# it (cwd the top level, the staged index), its stdout in RUN_OUT.
run_pre_commit() {
  run_hooked ${1+"$@"} -- "$BASH_BIN" .git/hooks/pre-commit
}

# Stage an edit that breaks the claim's quote (15 → 30 minutes): V2.
stage_quote_break() {
  local tmp
  tmp=$(harness_mktemp doc)
  awk '{ sub(/expire after 15 minutes/, "expire after 30 minutes"); print }' "$CLAIMS_DOC" > "$tmp"
  cat "$tmp" > "$CLAIMS_DOC"
  git add "$CLAIMS_DOC"
}

# A doc-tools.sh wrapper that appends its argv (one line per call) to <log>,
# then runs the shim; echoes its path.
argv_logging_doc_tools() {
  local wrap
  wrap="$(harness_mktemp_d dt-wrap)/doc-tools.sh"
  cat > "$wrap" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$1"
exec "$DOC_TOOLS" "\$@"
EOF
  chmod 755 "$wrap"
  printf '%s' "$wrap"
}

test_pre_commit_claims_inert_without_dir() {
  echo "test: pre-commit — no docs/spec-claims/: the claims leg never runs"
  hooked_fixture
  local log wrap
  log=$(harness_mktemp dt-argv)
  wrap=$(argv_logging_doc_tools "$log")
  echo "unrelated" > unrelated.txt
  git add unrelated.txt
  run_pre_commit DOC_TOOLS="$wrap"
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_eq "" "$RUN_OUT$RUN_ERR" "silent"
  assert_contains "$(cat "$log")" "check-freshness" "the freshness leg ran through the wrapper (the log is live)"
  assert_eq "0" "$(grep -c '^claims' "$log" || true)" "no doc-tools call starts with 'claims'"
  teardown
}

test_pre_commit_claims_blocks_on_v2() {
  echo "test: pre-commit — a staged doc edit breaking a claim's quote blocks (V2)"
  claims_hook_fixture
  stage_quote_break
  run_pre_commit
  assert_eq "1" "$RUN_RC" "exits 1: a finding blocks, without STRICT"
  assert_contains "$RUN_OUT" "V2" "the finding names its check"
  assert_contains "$RUN_OUT" "doc-superpowers: claims: V2 $CLAIMS_ID: quote not found" "one line per finding: check, claim, message"
  assert_contains "$RUN_OUT" "  Commit blocked (claims). Fix, or rule the direction — see references/spec-claims.md. DOC_SUPERPOWERS_CLAIMS_SKIP=1 bypasses." "the block line"
  run_pre_commit DOC_SUPERPOWERS_QUIET=1
  assert_eq "1" "$RUN_RC" "QUIET: still exits 1"
  assert_eq "" "$RUN_OUT$RUN_ERR" "QUIET: silent"
  local head
  head=$(git rev-parse HEAD)
  run_hooked -- git commit -qm "break the quote"
  assert_true "git commit is refused (rc $RUN_RC)" test "$RUN_RC" -ne 0
  assert_eq "$head" "$(git rev-parse HEAD)" "…and nothing is committed"
  teardown
}

test_pre_commit_claims_advisory_v8_does_not_block() {
  echo "test: pre-commit — an advisory (V8: normative text no claim covers) prints, never blocks"
  claims_hook_fixture
  printf -- '- Sessions last one day.\n' >> "$CLAIMS_DOC"
  git add "$CLAIMS_DOC"
  run_pre_commit
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_contains "$RUN_OUT" "doc-superpowers: claims: V8: $CLAIMS_DOC:" "the advisory is printed (no claim: none named)"
  assert_not_contains "$RUN_OUT" "Commit blocked" "no block line"
  run_pre_commit DOC_SUPERPOWERS_STRICT=1
  assert_eq "0" "$RUN_RC" "STRICT: an advisory still does not block"
  run_pre_commit DOC_SUPERPOWERS_QUIET=1
  assert_eq "0" "$RUN_RC" "QUIET: exits 0"
  assert_eq "" "$RUN_OUT$RUN_ERR" "QUIET: silent"
  teardown
}

test_pre_commit_claims_indeterminate_warns() {
  echo "test: pre-commit — a claims check that cannot run warns; blocks only under STRICT"
  claims_hook_fixture
  local tmp
  tmp=$(harness_mktemp cfg)
  jq '.base = "nope"' docs/spec-claims/config.json > "$tmp"
  cat "$tmp" > docs/spec-claims/config.json
  git add docs/spec-claims/config.json
  run_pre_commit
  assert_eq "0" "$RUN_RC" "exit 2 from validate: the commit goes on"
  assert_contains "$RUN_ERR" "doc-superpowers: pre-commit: claims check could not run: base-unresolvable" "one line on stderr, with the first indeterminate reason"
  assert_eq "1" "$(line_count "$RUN_ERR")" "…one line"
  assert_eq "" "$RUN_OUT" "nothing on stdout"
  run_pre_commit DOC_SUPERPOWERS_STRICT=1
  assert_eq "1" "$RUN_RC" "STRICT: exits 1"
  assert_contains "$RUN_ERR" "claims check could not run: base-unresolvable" "STRICT: the same reason"
  run_pre_commit DOC_SUPERPOWERS_QUIET=1
  assert_eq "0" "$RUN_RC" "QUIET: exits 0"
  assert_eq "" "$RUN_OUT$RUN_ERR" "QUIET: silent"
  # A doc-tools.sh older than the claims verb (3.1.0 exits 2: unknown subcommand).
  git checkout -q HEAD -- docs/spec-claims/config.json
  local old
  old="$(harness_mktemp_d dt-old)/doc-tools.sh"
  cat > "$old" <<EOF
#!/bin/sh
if [ "\$1" = claims ]; then echo "ERROR: unknown subcommand 'claims'." >&2; exit 2; fi
exec "$DOC_TOOLS" "\$@"
EOF
  chmod 755 "$old"
  stage_quote_break
  run_pre_commit DOC_TOOLS="$old"
  assert_eq "0" "$RUN_RC" "an older doc-tools.sh: the commit goes on"
  assert_contains "$RUN_ERR" "doc-superpowers: pre-commit: claims check could not run: unknown subcommand 'claims'" "…saying why"
  run_pre_commit DOC_TOOLS="$old" DOC_SUPERPOWERS_STRICT=1
  assert_eq "1" "$RUN_RC" "an older doc-tools.sh under STRICT: exits 1"
  teardown
}

test_pre_commit_claims_skip_env() {
  echo "test: pre-commit — DOC_SUPERPOWERS_CLAIMS_SKIP=1 bypasses the claims leg alone"
  claims_hook_fixture
  stage_quote_break
  run_pre_commit DOC_SUPERPOWERS_CLAIMS_SKIP=1
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_not_contains "$RUN_OUT$RUN_ERR" "claims" "no claims output"
  assert_eq "" "$(cat "$STUB_LOG")" "the claims check never ran (no adapter call)"
  # The freshness leg still runs: a stale doc is still reported.
  echo "changed" > src/util.js
  git add src/util.js
  run_pre_commit DOC_SUPERPOWERS_CLAIMS_SKIP=1
  assert_contains "$RUN_OUT" "stale" "the freshness leg still reports"
  teardown
}

test_pre_commit_claims_runs_without_doc_index() {
  echo "test: pre-commit — the claims leg runs without docs/.doc-index.json"
  claims_hook_fixture
  git rm -q docs/.doc-index.json
  fixture_commit "no doc-index"
  stage_quote_break
  run_pre_commit
  assert_eq "1" "$RUN_RC" "exits 1"
  assert_contains "$RUN_OUT" "doc-superpowers: claims: V2 $CLAIMS_ID" "blocks on V2"
  teardown
}

# A commit on the current branch touching src/ (a stub runner path), so
# claims run --planes-of selects the stub's test claims.
claims_code_commit() {
  printf 'TTL_SECONDS = %s\n' "$1" > src/auth/token.py
  git add src/auth/token.py
  fixture_commit "ttl $1"
}

# The stub's run calls: the number of "run" lines in $STUB_LOG.
stub_runs() {
  grep -c '^run$' "$STUB_LOG" || true
}

test_pre_push_claims_advisory_never_blocks() {
  echo "test: pre-push — a red claim is reported, never blocks"
  claims_hook_fixture
  claims_code_commit 901
  run_pre_push "$(push_line feature)" STUB_OUTCOME=pass
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_contains "$RUN_OUT" "doc-superpowers: claims (advisory): 1 red, 0 indeterminate" "the tally"
  assert_contains "$RUN_OUT" "  run $CLAIMS_ID: passes: promote" "…and the finding line"
  assert_eq "1" "$(stub_runs)" "one run call"
  run_pre_push "$(push_line feature)"
  assert_eq "0" "$RUN_RC" "nothing red: exits 0"
  assert_contains "$RUN_OUT" "doc-superpowers: claims (advisory): 0 red, 0 indeterminate" "nothing red or indeterminate: the tally still prints"
  : > "$STUB_LOG"
  run_pre_push "$(push_line feature)" STUB_OUTCOME=pass DOC_SUPERPOWERS_CLAIMS_SKIP=1
  assert_eq "0" "$RUN_RC" "CLAIMS_SKIP: exits 0"
  assert_eq "" "$RUN_OUT$RUN_ERR" "CLAIMS_SKIP: silent"
  assert_eq "0" "$(stub_runs)" "CLAIMS_SKIP: no run call"
  run_pre_push "$(push_line feature)" STUB_OUTCOME=indeterminate
  assert_eq "0" "$RUN_RC" "an indeterminate outcome: exits 0"
  assert_contains "$RUN_OUT" "doc-superpowers: claims (advisory): 0 red, 1 indeterminate" "…counted indeterminate"
  run_pre_push "refs/heads/feature $(git rev-parse feature) refs/heads/feature $(git rev-parse feature~1)" STUB_OUTCOME=pass
  assert_contains "$RUN_OUT" "claims (advisory): 1 red" "an existing remote branch: <remote oid>..<local oid>"
  run_pre_push "refs/heads/feature $(git rev-parse feature) refs/heads/feature $(git rev-parse main)" STUB_OUTCOME=pass DOC_SUPERPOWERS_STRICT=1
  assert_eq "0" "$RUN_RC" "STRICT: still exits 0"
  teardown
}

test_pre_push_claims_could_not_run() {
  echo "test: pre-push — a claims check that cannot run is counted indeterminate, never blocks"
  claims_hook_fixture
  claims_code_commit 901
  local tmp old
  tmp=$(harness_mktemp cfg)
  jq '.base = "nope"' docs/spec-claims/config.json > "$tmp"
  cat "$tmp" > docs/spec-claims/config.json
  run_pre_push "$(push_line feature)" DOC_SUPERPOWERS_STRICT=1
  assert_eq "0" "$RUN_RC" "an unresolvable base, under STRICT: exits 0"
  assert_contains "$RUN_OUT" "claims (advisory): 0 red, 1 indeterminate" "…counted indeterminate"
  assert_contains "$RUN_OUT" "  claims run could not run: 'nope'" "…saying why"
  git checkout -q -- docs/spec-claims/config.json
  old="$(harness_mktemp_d dt-old)/doc-tools.sh"
  cat > "$old" <<'EOF'
#!/bin/sh
echo "ERROR: unknown subcommand 'claims'." >&2
exit 2
EOF
  chmod 755 "$old"
  run_pre_push "$(push_line feature)" DOC_TOOLS="$old"
  assert_eq "0" "$RUN_RC" "an older doc-tools.sh: exits 0"
  assert_contains "$RUN_OUT" "  claims run could not run: unknown subcommand 'claims'" "…saying why"
  teardown
}

test_pre_push_claims_force_push_ranges_from_merge_base() {
  echo "test: pre-push — a remote oid that is not an ancestor (force-push, unfetched): from the merge-base"
  claims_hook_fixture
  claims_code_commit 901
  claims_code_commit 902
  local remote
  remote=$(git rev-parse HEAD)
  git reset -q --hard HEAD~1
  # remote..local is empty here: only the merge-base range reaches 901's change.
  run_pre_push "refs/heads/feature $(git rev-parse HEAD) refs/heads/feature $remote" STUB_OUTCOME=pass
  assert_eq "0" "$RUN_RC" "a force-push: exits 0"
  assert_contains "$RUN_OUT" "claims (advisory): 1 red, 0 indeterminate" "a force-push: the branch's own commits are run"
  run_pre_push "refs/heads/feature $(git rev-parse HEAD) refs/heads/feature 1234567890abcdef1234567890abcdef12345678" STUB_OUTCOME=pass
  assert_eq "0" "$RUN_RC" "an unfetched remote oid: exits 0"
  assert_contains "$RUN_OUT" "claims (advisory): 1 red, 0 indeterminate" "an unfetched remote oid: from the merge-base too"
  teardown
}

test_pre_push_claims_runs_without_tags() {
  echo "test: pre-push — the claims leg runs where the release reminder stops (no tag)"
  claims_hook_fixture
  claims_code_commit 901
  assert_eq "" "$(git tag)" "the fixture has no tag"
  run_pre_push "$(push_line feature)"
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_contains "$RUN_OUT" "doc-superpowers: claims (advisory): 0 red, 0 indeterminate" "the claims line is printed"
  assert_eq "1" "$(stub_runs)" "…after the claims ran"
  assert_not_contains "$RUN_OUT" "commits since" "no release reminder"
  teardown
}

test_pre_push_claims_two_refs_both_processed() {
  echo "test: pre-push — two pushed refs: the claims leg runs for both, reading none of the ref lines"
  claims_hook_fixture
  claims_code_commit 901
  DOC_SUPERPOWERS_SKIP=1 git checkout -qb feature2 main
  claims_code_commit 902
  DOC_SUPERPOWERS_SKIP=1 git checkout -q feature
  local stdin
  stdin="$(push_line feature)
refs/heads/feature2 $(git rev-parse feature2) refs/heads/feature2 $(git rev-parse main)"
  # DOC_TOOLS logs the stdin bytes each doc-tools call received: a call the
  # hook made without </dev/null would read (and so drop) the next ref line.
  local log wrap
  log=$(harness_mktemp dt-stdin)
  wrap="$(harness_mktemp_d dt-wrap)/doc-tools.sh"
  cat > "$wrap" <<EOF
#!/bin/sh
n=\$(cat | wc -c | tr -d ' ')
printf '%s stdin %s\n' "\$1 \$2" "\$n" >> "$log"
exec "$DOC_TOOLS" "\$@"
EOF
  chmod 755 "$wrap"
  run_pre_push "$stdin" STUB_OUTCOME=pass DOC_TOOLS="$wrap"
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_eq "2" "$(grep -c 'claims (advisory): 1 red' <<<"$RUN_OUT" || true)" "a claims line per ref"
  assert_eq "2" "$(grep -c '^claims run stdin ' "$log" || true)" "doc-tools saw two claims run calls"
  assert_eq "0" "$(grep -vc ' stdin 0$' "$log" || true)" "every doc-tools call read 0 stdin bytes"
  assert_eq "2" "$(stub_runs)" "the stub ran once per ref"
  assert_eq "0" "$(grep '^stdin ' "$STUB_LOG" | grep -vc '^stdin 0$' || true)" "the stub read no stdin bytes"
  assert_not_contains "$(cat "$STUB_LOG")" "refs/heads/" "no ref line reached the stub"
  teardown
}

test_pre_push_claims_quiet() {
  echo "test: pre-push — DOC_SUPERPOWERS_QUIET=1 silences the claims leg"
  claims_hook_fixture
  claims_code_commit 901
  run_pre_push "$(push_line feature)" STUB_OUTCOME=pass DOC_SUPERPOWERS_QUIET=1
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_eq "" "$RUN_OUT$RUN_ERR" "silent"
  assert_eq "0" "$(stub_runs)" "nothing is run for output nobody sees"
  teardown
}

test_pre_push_claims_attests_open_plans() {
  echo "test: pre-push — each plan with gate records and no final.json is attested, for the branch checked out"
  claims_hook_fixture
  mkdir -p docs/plans docs/spec-claims/gates/p docs/spec-claims/gates/done docs/spec-claims/gates/gone
  # p names the (unbuilt) fixture claim: its attest is red.
  printf '# Plan\n\n## Chunk 1\n\n### Task 1: TTL\n\n**Files:**\n- Modify: `src/auth/token.py`\n\n**Claims:** %s\n' \
    "$CLAIMS_ID" > docs/plans/p.md
  printf '# Done\n' > docs/plans/done.md
  printf '{"schema":1,"plan":"docs/plans/p.md","chunk":1}\n' > docs/spec-claims/gates/p/chunk-1.json
  printf '{"schema":1,"plan":"docs/plans/done.md","chunk":1}\n' > docs/spec-claims/gates/done/chunk-1.json
  printf '{"schema":1}\n' > docs/spec-claims/gates/done/final.json
  printf '{"schema":1,"plan":"docs/plans/gone.md","chunk":1}\n' > docs/spec-claims/gates/gone/chunk-1.json
  git add -A
  fixture_commit "gate records"
  local log wrap
  log=$(harness_mktemp dt-argv)
  wrap=$(argv_logging_doc_tools "$log")
  run_pre_push "$(push_line feature)" DOC_TOOLS="$wrap"
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_contains "$(cat "$log")" "claims attest --plan docs/plans/p.md" "the open plan is attested"
  assert_eq "1" "$(grep -c '^claims attest' "$log" || true)" "…only it (final.json present, or the plan gone: not attested)"
  assert_contains "$RUN_OUT" "claims (advisory): 1 red, 0 indeterminate" "its findings join the tally"
  assert_contains "$RUN_OUT" "  attest $CLAIMS_ID: named claim still unbuilt" "…and the finding lines"
  : > "$log"
  run_pre_push "$(push_line feature)
refs/heads/feature $(git rev-parse feature) refs/heads/mirror $ZERO_OID" DOC_TOOLS="$wrap"
  assert_eq "2" "$(grep -c '^claims run' "$log" || true)" "HEAD's oid pushed under two names: run per ref"
  assert_eq "1" "$(grep -c '^claims attest' "$log" || true)" "…attest once per push"
  : > "$log"
  DOC_SUPERPOWERS_SKIP=1 git checkout -qb other
  DOC_SUPERPOWERS_SKIP=1 git commit -q --allow-empty -m other
  run_pre_push "$(push_line feature)" DOC_TOOLS="$wrap"
  assert_eq "0" "$RUN_RC" "another branch checked out: exits 0"
  assert_contains "$(cat "$log")" "claims run --planes-of" "the pushed branch's claims still run"
  assert_eq "0" "$(grep -c '^claims attest' "$log" || true)" "…but attest (which judges HEAD) does not"
  teardown
}

echo ""
echo "=== Git Hooks: claims legs ==="
test_pre_commit_claims_inert_without_dir
test_pre_commit_claims_blocks_on_v2
test_pre_commit_claims_advisory_v8_does_not_block
test_pre_commit_claims_indeterminate_warns
test_pre_commit_claims_skip_env
test_pre_commit_claims_runs_without_doc_index
test_pre_push_claims_advisory_never_blocks
test_pre_push_claims_could_not_run
test_pre_push_claims_force_push_ranges_from_merge_base
test_pre_push_claims_runs_without_tags
test_pre_push_claims_two_refs_both_processed
test_pre_push_claims_quiet
test_pre_push_claims_attests_open_plans

# --- Claude Code hooks: the real contract ---
#
# Every test below drives the INSTALLED copy through the command the installer
# REGISTERED, with the event JSON on stdin and TOOL_INPUT unset (run_claude_hook).
# The earlier tests injected a TOOL_INPUT variable Claude Code never sets, so
# they passed while the gate and the sync hook never fired.

# Stage a change under src/: the doc citing src/ is stale in the staged tree.
stage_stale_change() {
  echo "changed ${1:-}" > src/index.js
  git add src/index.js
}

# The JSON field <jq-path> of $RUN_OUT ("" when stdout is not JSON).
out_field() {
  jq -r "$1 // empty" <<<"$RUN_OUT" 2>/dev/null || true
}

test_claude_gate_skips_non_commit() {
  echo "test: claude pre-commit-gate skips non-commit bash commands"
  hooked_fixture
  stage_stale_change
  local c
  for c in 'ls -la' 'git commit-graph write' 'git log --oneline -1' 'git status'; do
    run_claude_hook PreToolUse pre-commit-gate "$(pretool_json "$c")" DOC_SUPERPOWERS_STRICT=1
    assert_eq "0" "$RUN_RC" "'$c': exits 0, even under STRICT"
    assert_eq "" "$RUN_OUT$RUN_ERR" "'$c': silent"
  done
  teardown
}

test_claude_gate_reports_through_json() {
  echo "test: claude pre-commit-gate reads the PreToolUse JSON on stdin and reports through its JSON channels"
  hooked_fixture
  stage_stale_change
  run_claude_hook PreToolUse pre-commit-gate '{"tool_name":"Bash","tool_input":{"command":"git commit -m x"}}'
  assert_eq "0" "$RUN_RC" "exits 0 (advisory)"
  assert_json_field "$RUN_OUT" '.hookSpecificOutput.hookEventName' "PreToolUse" "stdout is one PreToolUse hookSpecificOutput object"
  assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "docs/architecture.md" "additionalContext (read by Claude) names the stale doc"
  assert_contains "$(out_field .systemMessage)" "stale" "systemMessage (shown to the user) says stale"
  teardown
}

test_claude_gate_blocks_strict() {
  echo "test: claude pre-commit-gate blocks under STRICT: exit 2 with the reason on stderr"
  hooked_fixture
  stage_stale_change
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_SUPERPOWERS_STRICT=1
  assert_eq "2" "$RUN_RC" "exits 2 in strict mode"
  assert_contains "$RUN_ERR" "docs/architecture.md" "stderr (fed to Claude) names the stale doc"
  assert_contains "$RUN_ERR" "stale" "stderr says why"
  teardown
}

test_claude_gate_matches_git_options() {
  echo "test: claude pre-commit-gate recognizes 'git -C <dir> commit' and 'git -c k=v commit'"
  hooked_fixture
  stage_stale_change
  local c
  for c in 'git -C . commit -m x' 'git -c user.name=t commit -m x' 'cd . && git commit -m x'; do
    run_claude_hook PreToolUse pre-commit-gate "$(pretool_json "$c")" DOC_SUPERPOWERS_STRICT=1
    assert_eq "2" "$RUN_RC" "'$c': gated (exit 2 under STRICT)"
  done
  teardown
}

test_claude_gate_silent_when_current() {
  echo "test: claude pre-commit-gate is silent when the staged tree leaves every doc current"
  hooked_fixture
  echo "unrelated" > unrelated.txt
  git add unrelated.txt
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_SUPERPOWERS_STRICT=1
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_eq "" "$RUN_OUT$RUN_ERR" "silent"
  teardown
}

test_claude_gate_skip_env() {
  echo "test: claude pre-commit-gate respects SKIP"
  hooked_fixture
  stage_stale_change
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_SUPERPOWERS_SKIP=1 DOC_SUPERPOWERS_STRICT=1
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_eq "" "$RUN_OUT$RUN_ERR" "silent with SKIP"
  teardown
}

test_claude_gate_defers_commands_that_stage() {
  echo "test: claude pre-commit-gate defers 'git add … && git commit' / 'commit -a' to the git pre-commit hook"
  hooked_fixture
  echo "changed" > src/index.js   # not staged: the gate cannot see it before the command runs
  local c ctx
  for c in 'git add -A && git commit -m x' 'git commit -am x' 'git commit -a -m x' \
    'git commit -m x -- src/index.js' 'bash scripts/doc-tools.sh update-index docs/a.md && git commit -m x'; do
    run_claude_hook PreToolUse pre-commit-gate "$(pretool_json "$c")" DOC_SUPERPOWERS_STRICT=1
    ctx=$(out_field .hookSpecificOutput.additionalContext)
    assert_eq "0" "$RUN_RC" "'$c': the gate does not decide (it cannot see the commit yet)"
    assert_contains "$ctx" "git pre-commit hook" "'$c': it says the git pre-commit hook decides"
    assert_not_contains "$RUN_OUT$RUN_ERR" "current" "'$c': never a false 'all current'"
  done
  # …and the installed git pre-commit hook does decide, on the real index.
  run_hooked DOC_SUPERPOWERS_STRICT=1 -- sh -c 'git add -A && git commit -qm x'
  assert_eq "1" "$RUN_RC" "'git add -A && git commit': blocked by the git pre-commit hook under STRICT"
  assert_contains "$RUN_ERR" "docs/architecture.md" "the git hook names the stale doc"
  git reset -q
  run_hooked DOC_SUPERPOWERS_STRICT=1 -- git commit -qam x
  assert_eq "1" "$RUN_RC" "'git commit -am': blocked by the git pre-commit hook under STRICT"
  assert_contains "$RUN_ERR" "docs/architecture.md" "the git hook names the stale doc"
  teardown
}

test_claude_gate_defer_without_git_tier() {
  echo "test: claude pre-commit-gate warns when no git pre-commit hook will check a staging commit"
  hooked_fixture
  rm -f .git/hooks/pre-commit
  echo "changed" > src/index.js
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -am x')" DOC_SUPERPOWERS_STRICT=1
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "no doc-superpowers git pre-commit hook" "context: nothing will check this commit"
  assert_contains "$(out_field .systemMessage)" "no doc-superpowers git pre-commit hook" "STRICT: the user is told too"
  teardown
}

test_claude_gate_jq_missing() {
  echo "test: claude pre-commit-gate with jq missing from PATH prints one line instead of passing silently"
  hooked_fixture
  stage_stale_change
  local nojq
  nojq=$(make_nojq_path)
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" PATH="$nojq"
  assert_eq "0" "$RUN_RC" "exits 0 (not STRICT)"
  assert_eq "1" "$(line_count "$RUN_ERR")" "one stderr line"
  assert_contains "$RUN_ERR" "jq" "it names jq"
  assert_contains "$(out_field .systemMessage)" "jq" "and the user sees it (systemMessage)"
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" PATH="$nojq" DOC_SUPERPOWERS_STRICT=1
  assert_eq "2" "$RUN_RC" "STRICT: a check that cannot run blocks"
  assert_contains "$RUN_ERR" "jq" "STRICT: the reason names jq"
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'ls -la')" PATH="$nojq"
  assert_eq "" "$RUN_OUT$RUN_ERR" "a non-commit command stays silent"
  teardown
}

test_claude_gate_tests_command_before_resolving_doc_tools() {
  echo "test: claude pre-commit-gate decides 'not a commit' before resolving doc-tools.sh"
  hooked_fixture
  # Resolution is observable (a sort) only for a plugin-cache install: a
  # checkout install names its own doc-tools.sh (no process to watch).
  local probe log cache
  cache="$(harness_mktemp_d cache)/doc-superpowers"
  plugin_copy "$cache/1.0.0"
  PATH="$REAL_PATH" "$BASH_BIN" "$cache/1.0.0/scripts/hooks/install.sh" install --claude >/dev/null 2>&1
  probe=$(harness_mktemp_d probe)
  log="$probe/sort.log"
  printf '#!/bin/sh\necho called >> "%s"\nexec "%s" "$@"\n' "$log" "$(type -P sort)" > "$probe/sort"
  chmod +x "$probe/sort"
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'ls -la')" DOC_TOOLS= PATH="$probe:$REAL_PATH"
  assert_file_not_exists "$log" "no doc-tools.sh resolution for a non-commit command"
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_TOOLS= PATH="$probe:$REAL_PATH"
  assert_file_exists "$log" "a commit does resolve it (the probe is live)"
  teardown
}

test_claude_gate_ignores_commit_text_that_is_not_a_command() {
  echo "test: claude pre-commit-gate ignores 'git commit' that is not in command position"
  hooked_fixture
  stage_stale_change
  local c
  for c in 'echo git commit' 'echo "git commit -m x"' 'legit commit' \
    'gh pr create --body "run git commit -m first"' 'grep "git commit -m" .'; do
    run_claude_hook PreToolUse pre-commit-gate "$(pretool_json "$c")" DOC_SUPERPOWERS_STRICT=1
    assert_eq "0" "$RUN_RC" "'$c': not gated, even under STRICT with a stale change staged"
    assert_eq "" "$RUN_OUT$RUN_ERR" "'$c': silent"
    run_claude_hook PostToolUse post-commit-sync "$(posttool_json "$c")"
    assert_eq "" "$RUN_OUT$RUN_ERR" "'$c': post-commit-sync silent too"
  done
  teardown
}

test_claude_gate_matches_commit_in_command_position() {
  echo "test: claude pre-commit-gate gates 'git commit' wherever the shell would run it"
  hooked_fixture
  stage_stale_change
  local c
  for c in 'GIT_AUTHOR_NAME=t git commit -m x' '/usr/bin/git commit -m x' \
    'if true; then git commit -m x; fi' '(git commit -m x)' '{ git commit -m x; }' \
    "ls"$'\n'"git commit -m x" 'x=$(git commit -m x)' \
    "git commit -m \"\$(cat <<'EOF'"$'\n'"subject"$'\n'"EOF"$'\n'")\""; do
    run_claude_hook PreToolUse pre-commit-gate "$(pretool_json "$c")" DOC_SUPERPOWERS_STRICT=1
    assert_eq "2" "$RUN_RC" "'$c': gated (exit 2 under STRICT)"
  done
  teardown
}

test_claude_hooks_share_one_commit_regex() {
  echo "test: the gate and post-commit-sync define the same commit regex"
  local a b
  a=$(grep '^re_commit=' "$HOOKS_DIR/claude/pre-commit-gate.sh")
  b=$(grep '^re_commit=' "$HOOKS_DIR/claude/post-commit-sync.sh")
  assert_true "the gate defines re_commit" test -n "$a"
  assert_eq "$a" "$b" "one definition, byte for byte"
}

test_claude_gate_quiet_strict_still_gives_the_reason() {
  echo "test: under QUIET, a STRICT block still gives Claude its reason on stderr"
  hooked_fixture
  stage_stale_change
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_SUPERPOWERS_STRICT=1 DOC_SUPERPOWERS_QUIET=1
  assert_eq "2" "$RUN_RC" "blocked"
  assert_contains "$RUN_ERR" "docs/architecture.md" "stderr (Claude's feedback) names the doc"
  assert_eq "" "$RUN_OUT" "nothing on stdout"
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_SUPERPOWERS_QUIET=1
  assert_eq "0" "$RUN_RC" "not STRICT: exits 0"
  assert_eq "" "$RUN_OUT$RUN_ERR" "not STRICT: QUIET silences the advisory"
  teardown
}

test_claude_gate_judges_the_staged_index() {
  echo "test: the gate and git pre-commit judge the staged doc-index, not the working copy's (update-index without git add)"
  hooked_fixture
  stage_stale_change
  # not staged; the doc's text is unchanged, so the re-verify carries a reason
  "$DOC_TOOLS" update-index docs/architecture.md \
    --unchanged-because "fixture: re-verified in the working copy, index not staged" >/dev/null 2>&1
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_SUPERPOWERS_STRICT=1
  assert_eq "2" "$RUN_RC" "gate: the commit would record the old index, so it is blocked"
  assert_contains "$RUN_ERR" "docs/architecture.md" "gate: names the doc"
  local head
  head=$(git rev-parse HEAD)
  run_hooked DOC_SUPERPOWERS_STRICT=1 -- git commit -qm x
  assert_eq "1" "$RUN_RC" "git pre-commit: blocked"
  assert_eq "$head" "$(git rev-parse HEAD)" "git pre-commit: nothing committed"
  git add docs/.doc-index.json
  run_hooked DOC_SUPERPOWERS_STRICT=1 -- git commit -qm x
  assert_eq "0" "$RUN_RC" "with the re-verified index staged: committed"
  assert_eq "current" "$("$DOC_TOOLS" check-freshness | jq -r '.docs["docs/architecture.md"].status')" "…and HEAD reads current"
  teardown
}

echo ""
echo "=== Claude Code Hook: pre-commit-gate ==="
test_claude_gate_skips_non_commit
test_claude_gate_reports_through_json
test_claude_gate_blocks_strict
test_claude_gate_matches_git_options
test_claude_gate_silent_when_current
test_claude_gate_skip_env
test_claude_gate_defers_commands_that_stage
test_claude_gate_defer_without_git_tier
test_claude_gate_jq_missing
test_claude_gate_tests_command_before_resolving_doc_tools
test_claude_gate_ignores_commit_text_that_is_not_a_command
test_claude_gate_matches_commit_in_command_position
test_claude_hooks_share_one_commit_regex
test_claude_gate_quiet_strict_still_gives_the_reason
test_claude_gate_judges_the_staged_index

# --- Pre-commit hooks: staged new docs the index lacks (report only) ---

# The two hooks' text for the cases below: run the git hook directly (GIT) or
# the Claude gate through its registered command (CLAUDE). Sets NEW_RC and
# NEW_TEXT (everything the hook printed, JSON unwrapped for the gate).
run_newdocs_hook() {
  local kind="$1"
  shift
  if [ "$kind" = git ]; then
    set +e
    NEW_TEXT=$(env ${1+"$@"} DOC_TOOLS="$DOC_TOOLS" "$BASH_BIN" "$HOOKS_DIR/git/pre-commit" 2>&1)
    NEW_RC=$?
    set -e
  else
    run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" ${1+"$@"}
    NEW_RC=$RUN_RC
    NEW_TEXT="$RUN_ERR$(jq -r '[.systemMessage, .hookSpecificOutput.additionalContext] | map(select(. != null)) | join("\n")' <<<"$RUN_OUT" 2>/dev/null || true)"
  fi
}

check_newdocs_cases() {
  local kind="$1" sum_before sum_after
  hooked_fixture
  sum_before=$(shasum docs/.doc-index.json)

  echo "# New" > docs/new.md
  git add docs/new.md
  run_newdocs_hook "$kind"
  assert_eq "0" "$NEW_RC" "$kind: a staged new doc the index lacks: exits 0"
  assert_contains "$NEW_TEXT" "1 new doc(s) not in the index" "$kind: the section's heading"
  assert_contains "$NEW_TEXT" "  docs/new.md" "$kind: names the doc"
  assert_contains "$NEW_TEXT" "Index each: printf '%s\\n' '<doc>:<code_refs>:<doc_type>' | doc-tools.sh add-entry (a record such as a plan: '<doc>::plan')." "$kind: the add-entry line"

  run_newdocs_hook "$kind" DOC_SUPERPOWERS_STRICT=1
  assert_eq "0" "$NEW_RC" "$kind: STRICT with only this section: not blocked"
  assert_contains "$NEW_TEXT" "docs/new.md" "$kind: STRICT still names the doc"
  assert_not_contains "$NEW_TEXT" "Commit blocked" "$kind: STRICT prints no block line"

  run_newdocs_hook "$kind" DOC_SUPERPOWERS_QUIET=1
  assert_not_contains "$NEW_TEXT" "new doc(s)" "$kind: QUIET silences it"

  # Staged under docs/archive/: not named.
  git reset -q docs/new.md
  mkdir -p docs/archive
  echo "# Old" > docs/archive/old.md
  git add docs/archive/old.md
  run_newdocs_hook "$kind"
  assert_not_contains "$NEW_TEXT" "new doc(s)" "$kind: a staged doc under docs/archive/: no section"
  git reset -q docs/archive/old.md
  trash docs/archive 2>/dev/null || /bin/rm -rf docs/archive

  # Unstaged and untracked: not named (nothing is staged but an unrelated file).
  echo "unrelated" > unrelated.txt
  git add unrelated.txt
  run_newdocs_hook "$kind"
  assert_not_contains "$NEW_TEXT" "new doc(s)" "$kind: an unstaged untracked doc: no section"
  git reset -q unrelated.txt

  # Staged and indexed: not named.
  git add docs/new.md
  printf '%s\n' 'docs/new.md:src/:architecture' | "$DOC_TOOLS" add-entry >/dev/null 2>&1
  git add docs/.doc-index.json
  run_newdocs_hook "$kind"
  assert_not_contains "$NEW_TEXT" "new doc(s)" "$kind: staged and indexed: no section"
  git reset -q
  git rm -q --cached docs/new.md 2>/dev/null || true
  git checkout -q -- docs/.doc-index.json
  rm -f docs/new.md

  # A staged edit of a committed, never-indexed doc: not new.
  echo "# Plain" > docs/plain.md
  git add docs/plain.md && git commit -qm "plain doc" >/dev/null 2>&1
  echo "edited" >> docs/plain.md
  git add docs/plain.md
  run_newdocs_hook "$kind"
  assert_not_contains "$NEW_TEXT" "new doc(s)" "$kind: a staged edit of a committed doc: no section"

  sum_after=$(shasum docs/.doc-index.json)
  assert_eq "$sum_before" "$sum_after" "$kind: the hooks never write the index"
  teardown
}

test_pre_commit_names_staged_new_docs() {
  echo "test: git pre-commit names staged new docs the index lacks, report only"
  check_newdocs_cases git
}

test_claude_gate_names_staged_new_docs() {
  echo "test: claude pre-commit-gate names staged new docs the index lacks, report only"
  check_newdocs_cases claude
}

test_pre_commit_new_docs_with_other_findings_strict_blocks() {
  echo "test: a stale doc beside a new doc: STRICT still blocks, for the stale doc"
  hooked_fixture
  stage_stale_change
  echo "# New" > docs/new.md
  git add docs/new.md
  run_newdocs_hook git DOC_SUPERPOWERS_STRICT=1
  assert_eq "1" "$NEW_RC" "git: STRICT blocks for the stale doc"
  assert_contains "$NEW_TEXT" "docs/new.md" "git: the new doc is named too"
  run_newdocs_hook claude DOC_SUPERPOWERS_STRICT=1
  assert_eq "2" "$NEW_RC" "claude: STRICT blocks for the stale doc"
  teardown
}

test_pre_commit_names_staged_new_docs
test_claude_gate_names_staged_new_docs
test_pre_commit_new_docs_with_other_findings_strict_blocks

# --- Claude Code Hook: session-summary (Stop) ---
#
# Stop fires every time Claude finishes a response, not at session end, so the
# hook is scoped to the working tree's changes (tracked and untracked) and
# judges them as the working tree holds them.

test_session_summary_reports_working_tree_staleness() {
  echo "test: session-summary reports docs whose code changed in the working tree (systemMessage)"
  hooked_fixture
  echo "changed" > src/index.js
  run_claude_hook Stop session-summary "$STOP_JSON"
  assert_eq "0" "$RUN_RC" "always exits 0"
  assert_contains "$(out_field .systemMessage)" "docs/architecture.md" "systemMessage names the doc"
  assert_not_contains "$RUN_OUT" "session ending" "does not claim the session is ending"
  teardown
}

test_session_summary_untracked_file_in_scope() {
  echo "test: session-summary counts an untracked file under a doc's ref"
  hooked_fixture
  echo "new" > src/new.js
  run_claude_hook Stop session-summary "$STOP_JSON"
  assert_contains "$(out_field .systemMessage)" "docs/architecture.md" "an untracked src/new.js makes the src/ doc stale"
  teardown
}

test_session_summary_silent_when_tree_clean() {
  echo "test: session-summary is silent on a clean working tree, even with a doc stale at HEAD"
  hooked_fixture
  echo "changed" > src/index.js
  DOC_SUPERPOWERS_SKIP=1 git commit -qam "code"
  run_claude_hook Stop session-summary "$STOP_JSON"
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_eq "" "$RUN_OUT$RUN_ERR" "silent: nothing changed in the working tree"
  teardown
}

test_session_summary_silent_after_reverify() {
  echo "test: session-summary is silent once the changed code's doc is re-verified in the working tree"
  hooked_fixture
  echo "changed" > src/index.js
  "$DOC_TOOLS" update-index docs/architecture.md \
    --unchanged-because "fixture: the doc read against the changed code, still true" >/dev/null 2>&1
  run_claude_hook Stop session-summary "$STOP_JSON"
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_eq "" "$RUN_OUT$RUN_ERR" "silent: the doc was verified against this working tree"
  teardown
}

test_session_summary_sees_racy_same_size_edit() {
  echo "test: session-summary lists a same-size edit made in the second git's index was written (racy git)"
  hooked_fixture
  # The index entry's cached mtime, the edited file's and git's index file's
  # are one second (touch -t, no timing); core.checkStat=minimal makes git
  # compare only that second and the size. Git re-reads the file only while
  # the index it reads is no newer than the entry: the hook's private copy
  # must keep git's index's mtime.
  git config core.checkStat minimal
  touch -t 202601011200.00 src/index.js
  git update-index --refresh >/dev/null
  echo "console.log('HELLO')" > src/index.js
  touch -t 202601011200.00 src/index.js "$(git rev-parse --git-path index)"
  run_claude_hook Stop session-summary "$STOP_JSON"
  assert_eq "0" "$RUN_RC" "always exits 0"
  assert_contains "$(out_field .systemMessage)" "docs/architecture.md" "the edit is listed: systemMessage names the doc"
  teardown
}

test_session_summary_skip_env() {
  echo "test: session-summary respects SKIP"
  hooked_fixture
  echo "changed" > src/index.js
  run_claude_hook Stop session-summary "$STOP_JSON" DOC_SUPERPOWERS_SKIP=1
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_eq "" "$RUN_OUT$RUN_ERR" "silent with SKIP"
  teardown
}

test_session_summary_timeout_note() {
  echo "test: session-summary gives up after its budget with a one-line note, and kills the whole check"
  hooked_fixture
  echo "changed" > src/index.js
  local stubdir start elapsed pid gone i
  stubdir=$(harness_mktemp_d slow)
  printf '#!/bin/sh\nsleep 30 &\necho $! > "%s/child.pid"\nwait\n' "$stubdir" > "$stubdir/doc-tools.sh"
  chmod +x "$stubdir/doc-tools.sh"
  start=$SECONDS
  run_claude_hook Stop session-summary "$STOP_JSON" DOC_TOOLS="$stubdir/doc-tools.sh"
  elapsed=$((SECONDS - start))
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_eq "1" "$(line_count "$(out_field .systemMessage)")" "a one-line note"
  assert_contains "$(out_field .systemMessage)" "longer than" "it says the check ran out of time"
  assert_true "returns within its budget, not the check's 30 s (took ${elapsed}s)" test "$elapsed" -lt 10
  pid=$(cat "$stubdir/child.pid" 2>/dev/null || echo "")
  gone=no
  for i in 1 2 3 4 5 6 7 8 9 10; do
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then gone=yes; break; fi
    sleep 0.2
  done
  [ -z "$pid" ] || kill "$pid" 2>/dev/null || true
  assert_eq "yes" "$gone" "the check's own children are killed too (process group)"
  teardown
}

test_session_summary_releases_output_promptly() {
  echo "test: session-summary does not hold its output open for the timeout watchdog"
  hooked_fixture
  echo "changed" > src/index.js
  # The watchdog sleeps the hook's BUDGET. A shim `sleep` stretches exactly
  # that sleep to 60 s (any other sleep runs as asked), so a watchdog left
  # holding the hook's stdout would keep the caller waiting a minute — a gap
  # no machine load closes — while the check itself is never cut short. (The
  # old bound, "< 2 s" of wall time against the 2 s budget, failed on a
  # loaded machine.)
  local budget shim real start elapsed
  budget=$(sed -n 's/^BUDGET=//p' .claude/hooks/doc-superpowers/session-summary.sh)
  assert_true "precondition: the installed hook has a numeric BUDGET ($budget)" \
    grep -qxE '[0-9]+' <<<"$budget"
  shim=$(harness_mktemp_d sleep-shim)
  real=$(command -v sleep)
  printf '#!/bin/sh\nif [ "$1" = "%s" ]; then exec "%s" 60; fi\nexec "%s" "$@"\n' "$budget" "$real" "$real" > "$shim/sleep"
  chmod +x "$shim/sleep"
  start=$SECONDS
  run_claude_hook Stop session-summary "$STOP_JSON" PATH="$shim:$REAL_PATH"
  elapsed=$((SECONDS - start))
  assert_contains "$(out_field .systemMessage)" "docs/architecture.md" "the check completed"
  assert_true "returned without waiting out the watchdog's sleep (took ${elapsed}s; a held output takes >= 60 s)" \
    test "$elapsed" -lt 30
  teardown
}

echo ""
echo "=== Claude Code Hook: session-summary ==="
test_session_summary_reports_working_tree_staleness
test_session_summary_untracked_file_in_scope
test_session_summary_silent_when_tree_clean
test_session_summary_silent_after_reverify
test_session_summary_sees_racy_same_size_edit
test_session_summary_skip_env
test_session_summary_timeout_note
test_session_summary_releases_output_promptly

# --- Claude Code Hook: post-commit-sync (PostToolUse) ---

test_post_commit_sync_skips_non_commit() {
  echo "test: post-commit-sync skips non-commit bash commands"
  hooked_fixture
  echo "changed" > src/index.js
  DOC_SUPERPOWERS_SKIP=1 git commit -qam "code"
  run_claude_hook PostToolUse post-commit-sync "$(posttool_json 'ls -la')"
  assert_eq "0" "$RUN_RC" "exits 0 for non-commit"
  assert_eq "" "$RUN_OUT$RUN_ERR" "silent for non-commit"
  teardown
}

test_post_commit_sync_reports_stale_after_commit() {
  echo "test: post-commit-sync reports the docs the commit left stale, through its JSON channels"
  hooked_fixture
  echo "changed" > src/index.js
  DOC_SUPERPOWERS_SKIP=1 git commit -qam "code"
  run_claude_hook PostToolUse post-commit-sync "$(posttool_json 'git commit -am code')"
  assert_eq "0" "$RUN_RC" "always exits 0"
  assert_json_field "$RUN_OUT" '.hookSpecificOutput.hookEventName' "PostToolUse" "stdout is one PostToolUse hookSpecificOutput object"
  assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "docs/architecture.md" "additionalContext names the doc"
  assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "update" "and suggests updating it"
  assert_contains "$(out_field .systemMessage)" "stale" "systemMessage tells the user"
  teardown
}

test_post_commit_sync_silent_when_current() {
  echo "test: post-commit-sync silent when the commit left every doc current"
  hooked_fixture
  echo "unrelated" > unrelated.txt
  git add unrelated.txt
  DOC_SUPERPOWERS_SKIP=1 git commit -qm "unrelated"
  run_claude_hook PostToolUse post-commit-sync "$(posttool_json 'git commit -m unrelated')"
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_eq "" "$RUN_OUT$RUN_ERR" "silent when current"
  teardown
}

test_post_commit_sync_skip_env() {
  echo "test: post-commit-sync respects SKIP"
  hooked_fixture
  echo "changed" > src/index.js
  DOC_SUPERPOWERS_SKIP=1 git commit -qam "code"
  run_claude_hook PostToolUse post-commit-sync "$(posttool_json 'git commit -am code')" DOC_SUPERPOWERS_SKIP=1
  assert_eq "0" "$RUN_RC" "exits 0 with SKIP"
  assert_eq "" "$RUN_OUT$RUN_ERR" "silent with SKIP"
  teardown
}

test_post_commit_sync_root_commit() {
  echo "test: post-commit-sync handles a repository's first commit (git diff-tree --root)"
  setup
  rm -rf .git
  git init -q -b main 2>/dev/null || { git init -q && git symbolic-ref HEAD refs/heads/main; }
  printf 'home/\nxdg/\n' >> .git/info/exclude
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  echo "changed before the first commit" > src/index.js
  git add -A && git commit -qm "root"
  install_tiers
  run_claude_hook PostToolUse post-commit-sync "$(posttool_json 'git commit -qm root')"
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "docs/architecture.md" "the root commit's stale doc is reported"
  teardown
}

test_post_commit_sync_stdin_edge_cases() {
  echo "test: post-commit-sync with empty stdin exits at once; with a 1 MB tool_response it still reports"
  hooked_fixture
  echo "changed" > src/index.js
  DOC_SUPERPOWERS_SKIP=1 git commit -qam "code"
  local cmd big
  cmd=$(registered_cmd PostToolUse post-commit-sync)
  run_hooked CLAUDE_PROJECT_DIR="$TEST_DIR" -- sh -c "$cmd"
  assert_eq "0" "$RUN_RC" "empty stdin: exits 0"
  assert_eq "" "$RUN_OUT$RUN_ERR" "empty stdin: silent"
  big=$(harness_mktemp big)
  awk 'BEGIN { s = "0123456789abcdef"; for (i = 0; i < 16; i++) s = s s; print s }' > "$big.out"
  jq -cn --rawfile o "$big.out" '{tool_name: "Bash", tool_input: {command: "git commit -am code"},
    tool_response: {stdout: $o, stderr: "", interrupted: false}}' > "$big"
  RUN_STDIN="$big"
  run_hooked CLAUDE_PROJECT_DIR="$TEST_DIR" -- sh -c "$cmd"
  RUN_STDIN=/dev/null
  assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "docs/architecture.md" "1 MB payload: the stale doc is reported"
  teardown
}

echo ""
echo "=== Claude Code Hook: post-commit-sync ==="
test_post_commit_sync_skips_non_commit
test_post_commit_sync_reports_stale_after_commit
test_post_commit_sync_silent_when_current
test_post_commit_sync_skip_env
test_post_commit_sync_root_commit
test_post_commit_sync_stdin_edge_cases

# --- Claude Code hooks: bounded output, time budget, shared library ---
#
# Claude Code keeps each hook string (systemMessage, additionalContext, the
# stderr of a blocking exit 2) inline only up to 10,000 characters; past that
# the model gets a 2,000-character preview (code.claude.com/docs/en/hooks). So
# these tests measure what the INSTALLED hooks emit, run the way Claude Code
# runs them — never a source file.

# big_report <file>: a check-freshness report of BIG_STALE stale docs (long
# paths, 40 changed refs each) and BIG_MISSING missing ones.
BIG_STALE=1000 BIG_MISSING=300 BIG_ONDISK=150
big_report() {
  jq -n --argjson ns "$BIG_STALE" --argjson nm "$BIG_MISSING" '
    "docs/reference/deeply/nested/section/with/a/rather/long/directory/name/and/then/some/more" as $d
    | "src/very/long/module/path/segment/that/keeps/going/and/going/for/the/sake/of/length" as $s
    | {checked_at: "2026-09-29T00:00:00Z", repo_head: null,
       summary: {current: 0, stale: $ns, missing: $nm, deprecated: 0, untracked: 0},
       untracked_docs: [],
       docs: (([range($ns) | {key: "\($d)/stale-document-with-a-long-descriptive-name-\(.).md",
                 value: {status: "stale", reason: "code_changed", commits_behind: 3,
                   code_refs_changed: [range(40) as $r | "\($s)/component_with_a_long_name_\($r).ts"]}}]
             + [range($nm) | {key: "\($d)/missing-document-with-a-long-descriptive-name-\(.).md",
                 value: {status: "missing"}}]) | from_entries)}' > "$1"
}

# hooked_fixture whose doc-tools.sh (BIG_DT) is a stub printing big_report's
# report: a real check of 1,000 docs takes far longer than a hook's budget,
# and what is under test is the hook's own report. The first BIG_ONDISK
# missing docs are put on disk, untracked (for the gate: "not in this commit").
big_report_fixture() {
  hooked_fixture
  local d f
  d=$(harness_mktemp_d big)
  big_report "$d/report.json"
  printf '#!/bin/sh\ncat >/dev/null\ncat "%s"\n' "$d/report.json" > "$d/doc-tools.sh"
  chmod +x "$d/doc-tools.sh"
  BIG_DT="$d/doc-tools.sh"
  jq -r --argjson n "$BIG_ONDISK" '[.docs | to_entries[] | select(.value.status == "missing") | .key][:$n][]' \
    "$d/report.json" > "$d/ondisk"
  while IFS= read -r f; do
    mkdir -p "${f%/*}"
    echo "on disk" > "$f"
  done < "$d/ondisk"
}

# assert_bounded <label> <text> <needle>...: <text> is emitted, under
# 10,000 characters, and holds every <needle>. (Its own check, not
# assert_contains: a failure must not print a 100 KB haystack.)
_BOUNDED_TEXT=""
_bounded_has() { grep -qF -- "$1" <<<"$_BOUNDED_TEXT"; }
assert_bounded() {
  local label="$1" n
  _BOUNDED_TEXT="$2"
  shift 2
  assert_true "$label: emitted (${#_BOUNDED_TEXT} chars)" test "${#_BOUNDED_TEXT}" -gt 0
  assert_true "$label: under Claude Code's 10,000-char inline limit (${#_BOUNDED_TEXT} chars)" \
    test "${#_BOUNDED_TEXT}" -lt 10000
  for n in "$@"; do
    assert_true "$label: holds '$n'" _bounded_has "$n"
  done
}

# hooked_fixture whose doc-tools.sh (ARGV_DT) logs one line per check-freshness
# call to ARGV_LOG and prints a report with one stale doc, 3 commits behind.
argv_stub_fixture() {
  hooked_fixture
  local d
  d=$(harness_mktemp_d argv)
  ARGV_LOG="$d/argv.log"
  : > "$ARGV_LOG"
  cat > "$d/doc-tools.sh" <<STUB
#!/bin/sh
[ "\$1" = check-freshness ] && echo "\$*" >> "$ARGV_LOG"
cat >/dev/null
printf '%s\n' '{"docs":{"docs/architecture.md":{"status":"stale","reason":"code changed","code_refs_changed":["src/index.js"],"commits_behind":3}}}'
STUB
  chmod +x "$d/doc-tools.sh"
  ARGV_DT="$d/doc-tools.sh"
}

# The index with a second entry, docs/extra.md, citing <refs-json>, staged.
stage_added_entry() {
  jq --argjson r "$1" '.docs["docs/extra.md"] = (.docs["docs/architecture.md"] | .code_refs = $r)' \
    docs/.doc-index.json > docs/.doc-index.new && mv docs/.doc-index.new docs/.doc-index.json
  git add docs/.doc-index.json
}

_argv_calls_all_flagged() {
  local n bad
  n=$(grep -c '^check-freshness' "$ARGV_LOG" || true)
  bad=$(grep '^check-freshness' "$ARGV_LOG" | grep -vc -e ' --no-commits-behind$' -e ' --no-commits-behind ' || true)
  [ "$n" -gt 0 ] && [ "$bad" -eq 0 ]
}

test_hooks_pass_no_commits_behind() {
  echo "test: every hook's check-freshness call passes --no-commits-behind (pre-commit's scoped, wide-with-refs and wide-unscoped calls too)"
  argv_stub_fixture
  local h before refs
  # git tier: pre-commit, scoped and then with an added entry (wide).
  for refs in '' '["src/"]' '[]'; do
    : > "$ARGV_LOG"
    echo "changed $refs" > src/index.js
    git add src/index.js
    [ -z "$refs" ] || stage_added_entry "$refs"
    run_hooked DOC_TOOLS="$ARGV_DT" -- "$BASH_BIN" "$HOOKS_DIR/git/pre-commit"
    before=$(grep -c '^check-freshness' "$ARGV_LOG" || true)
    assert_true "pre-commit [$refs]: logged check-freshness calls ($before)" test "$before" -ge "$([ -z "$refs" ] && echo 1 || echo 2)"
    assert_true "pre-commit [$refs]: every call has --no-commits-behind" _argv_calls_all_flagged
    git reset -q --hard HEAD
  done
  : > "$ARGV_LOG"
  echo "msg" > "$ARGV_LOG.msg"
  echo "changed pcm" > src/index.js
  git add src/index.js
  run_hooked DOC_TOOLS="$ARGV_DT" -- "$BASH_BIN" "$HOOKS_DIR/git/prepare-commit-msg" "$ARGV_LOG.msg"
  assert_true "prepare-commit-msg: every call has --no-commits-behind" _argv_calls_all_flagged
  git reset -q --hard HEAD
  : > "$ARGV_LOG"
  echo "changed pm" > src/index.js
  git commit -qam "code" --no-verify
  run_hooked DOC_TOOLS="$ARGV_DT" -- "$BASH_BIN" "$HOOKS_DIR/git/post-merge"
  assert_true "post-merge: every call has --no-commits-behind" _argv_calls_all_flagged
  : > "$ARGV_LOG"
  run_hooked DOC_TOOLS="$ARGV_DT" -- "$BASH_BIN" "$HOOKS_DIR/git/post-checkout" "$(git rev-parse HEAD~1)" "$(git rev-parse HEAD)" 1
  assert_true "post-checkout: every call has --no-commits-behind" _argv_calls_all_flagged
  # Claude tier.
  : > "$ARGV_LOG"
  run_claude_hook PostToolUse post-commit-sync "$(posttool_json 'git commit -am code')" DOC_TOOLS="$ARGV_DT"
  assert_true "post-commit-sync: every call has --no-commits-behind" _argv_calls_all_flagged
  : > "$ARGV_LOG"
  echo "changed ss" > src/index.js
  run_claude_hook Stop session-summary "$STOP_JSON" DOC_TOOLS="$ARGV_DT"
  assert_true "session-summary: every call has --no-commits-behind" _argv_calls_all_flagged
  git checkout -q -- src/index.js
  for refs in '' '["src/"]' '[]'; do
    : > "$ARGV_LOG"
    stage_stale_change "g$refs"
    [ -z "$refs" ] || stage_added_entry "$refs"
    run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_TOOLS="$ARGV_DT"
    before=$(grep -c '^check-freshness' "$ARGV_LOG" || true)
    assert_true "pre-commit-gate [$refs]: logged check-freshness calls ($before)" test "$before" -ge "$([ -z "$refs" ] && echo 1 || echo 2)"
    assert_true "pre-commit-gate [$refs]: every call has --no-commits-behind" _argv_calls_all_flagged
    git reset -q --hard HEAD
  done
  teardown
}

test_pre_commit_no_behind_suffix() {
  echo "test: pre-commit and the pre-commit gate name a stale doc without a '(N commits behind)' suffix"
  argv_stub_fixture
  stage_stale_change
  run_hooked DOC_TOOLS="$ARGV_DT" -- "$BASH_BIN" "$HOOKS_DIR/git/pre-commit"
  assert_contains "$RUN_OUT$RUN_ERR" "docs/architecture.md" "pre-commit: names the doc"
  assert_not_contains "$RUN_OUT$RUN_ERR" "commits behind" "pre-commit: no commits-behind suffix"
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_TOOLS="$ARGV_DT"
  assert_contains "$RUN_OUT" "docs/architecture.md" "pre-commit-gate: names the doc"
  assert_not_contains "$RUN_OUT" "commits behind" "pre-commit-gate: no commits-behind suffix"
  teardown
}

# The hooks' budgets on a small synthetic index, ×3 (bench-hooks.sh's smoke;
# the full check is bench-hooks.sh 3000, by hand).
test_hooks_bench_smoke() {
  echo "test: scripts/bench-hooks.sh at 300 docs — every hook's budget ×3 (CI smoke)"
  local out rc=0 bench="$SCRIPT_DIR/bench-hooks.sh" row
  out=$("$BASH_BIN" "$bench" 300 --history-commits 200 --scale 3 2>&1) || rc=$?
  assert_eq "0" "$rc" "bench-hooks.sh 300 --scale 3 exits 0"
  assert_contains "$out" "bench-hooks: ok" "…and says ok"
  for row in "pre-commit (100 staged)" "prepare-commit-msg" "pre-commit-gate" "post-commit-sync" \
      "post-checkout" "post-merge" "session-summary" "counting commits_behind" "--no-commits-behind, unscoped"; do
    assert_contains "$out" "$row" "a row for '$row'"
  done
  assert_not_contains "$out" "stale doc(s)" "no hook output leaks into the rows"
  if [ "$rc" != 0 ]; then printf '%s\n' "$out" | sed 's/^/    | /'; fi
  "$BASH_BIN" "$bench" >/dev/null 2>&1 && rc=0 || rc=$?
  assert_eq "3" "$rc" "no N: usage (3)"
}

HOOK_FULL_LIST_CMD="doc-tools.sh check-freshness"

test_claude_hooks_bound_a_huge_report() {
  echo "test: each Claude hook holds every string it emits under 10,000 chars on a 1,000-stale-doc report, with the counts and the full-list pointer"
  big_report_fixture
  echo "changed" > src/index.js
  DOC_SUPERPOWERS_SKIP=1 git commit -qam "code"
  run_claude_hook PostToolUse post-commit-sync "$(posttool_json 'git commit -am code')" DOC_TOOLS="$BIG_DT"
  assert_eq "0" "$RUN_RC" "post-commit-sync: exits 0"
  assert_true "post-commit-sync: stdout is one JSON object" stdout_is_one_json_object
  assert_bounded "post-commit-sync systemMessage" "$(out_field .systemMessage)" \
    "left 1000 doc(s) stale" "300 indexed doc(s) missing" "more" "$HOOK_FULL_LIST_CMD"
  assert_bounded "post-commit-sync additionalContext" "$(out_field .hookSpecificOutput.additionalContext)" \
    "1000 doc(s) affected by this commit" "300 indexed doc(s) missing" "more" "$HOOK_FULL_LIST_CMD" "/doc-superpowers update"

  stage_stale_change
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_TOOLS="$BIG_DT"
  assert_eq "0" "$RUN_RC" "pre-commit-gate: exits 0 (advisory)"
  assert_true "pre-commit-gate: stdout is one JSON object" stdout_is_one_json_object
  assert_bounded "pre-commit-gate systemMessage" "$(out_field .systemMessage)" \
    "1000 stale doc(s)" "$BIG_ONDISK indexed doc(s) not in this commit" "$BIG_ONDISK indexed doc(s) missing from disk" "$HOOK_FULL_LIST_CMD"
  assert_bounded "pre-commit-gate additionalContext" "$(out_field .hookSpecificOutput.additionalContext)" \
    "1000 stale doc(s)" "$BIG_ONDISK indexed doc(s) not in this commit" "$BIG_ONDISK indexed doc(s) missing from disk" \
    "$HOOK_FULL_LIST_CMD" "Consider running"
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_TOOLS="$BIG_DT" DOC_SUPERPOWERS_STRICT=1
  assert_eq "2" "$RUN_RC" "pre-commit-gate STRICT: blocks"
  assert_true "pre-commit-gate STRICT: stdout is one JSON object or nothing" stdout_is_one_json_object
  assert_bounded "pre-commit-gate STRICT stderr" "$RUN_ERR" \
    "1000 stale doc(s)" "$BIG_ONDISK indexed doc(s) not in this commit" "$BIG_ONDISK indexed doc(s) missing from disk" \
    "$HOOK_FULL_LIST_CMD" "Commit blocked by DOC_SUPERPOWERS_STRICT=1"

  run_claude_hook Stop session-summary "$STOP_JSON" DOC_TOOLS="$BIG_DT"
  assert_eq "0" "$RUN_RC" "session-summary: exits 0"
  assert_true "session-summary: stdout is one JSON object" stdout_is_one_json_object
  assert_bounded "session-summary systemMessage" "$(out_field .systemMessage)" \
    "1000 doc(s) cite code changed" "300 indexed doc(s) missing" "$HOOK_FULL_LIST_CMD"
  teardown
}

# The STRICT block's last line holds the advice command; a long custom one
# must not push stderr past HOOK_MAX_CHARS (9,000) nor cut the routes off.
test_claude_gate_strict_bounded_with_long_advice() {
  echo "test: claude pre-commit-gate STRICT stderr stays within 9,000 chars with a 2,000-char advice command and a report at its largest, and ends with the routes"
  big_report_fixture
  stage_stale_change
  local adv len tail
  adv="run-docs-$(printf '%01990d' 0)"
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" \
    DOC_TOOLS="$BIG_DT" DOC_SUPERPOWERS_STRICT=1 DOC_SUPERPOWERS_ADVICE="$adv"
  assert_eq "2" "$RUN_RC" "blocks"
  len=$(printf '%s' "$RUN_ERR" | jq -Rs 'length')
  assert_true "stderr within HOOK_MAX_CHARS ($len chars)" test "$len" -le 9000
  # Each of the three sections is held to HOOK_SECTION_CHARS, so this report,
  # every section at its cap, is about as long as a report gets.
  assert_true "the report is near its largest ($len chars)" test "$len" -gt 7000
  assert_true "the report says where the full list is" _bounded_has_err "$HOOK_FULL_LIST_CMD"
  tail=$(printf '%s\n' "$RUN_ERR" | tail -n 1)
  assert_contains "$tail" "Commit blocked by DOC_SUPERPOWERS_STRICT=1: update the docs ('run-docs-" "last line: the advice, cut"
  assert_not_contains "$tail" "$adv" "…not the whole 2,000-char command"
  assert_contains "$tail" "--unchanged-because \"<why>\"" "last line: the --unchanged-because route"
  assert_contains "$tail" "DOC_SUPERPOWERS_SKIP=1 to bypass." "last line ends with the SKIP route"
  teardown
}
_bounded_has_err() { grep -qF -- "$1" <<<"$RUN_ERR"; }

test_claude_hooks_cap_lists_with_real_doc_tools() {
  echo "test: with the real doc-tools.sh, a commit staling 41 docs is reported as the first few plus '…and N more'"
  hooked_fixture
  # 40 more docs verified like docs/architecture.md (same content, same refs):
  # its index entry, copied under long keys.
  local dir="docs/reference/a/section/whose/directory/names/are/long/enough/to/matter" i keys=""
  mkdir -p "$dir"
  for i in $(seq 1 40); do
    cp docs/architecture.md "$dir/document-number-$i-with-a-descriptive-name.md"
    keys="$keys$dir/document-number-$i-with-a-descriptive-name.md"$'\n'
  done
  jq --rawfile k <(printf '%s' "$keys") \
    '.docs["docs/architecture.md"] as $t | .docs += ([$k | split("\n")[] | select(. != "") | {key: ., value: $t}] | from_entries)' \
    docs/.doc-index.json > docs/.doc-index.json.new && mv docs/.doc-index.json.new docs/.doc-index.json
  git add -A && DOC_SUPERPOWERS_SKIP=1 git commit -qm "41 docs"
  assert_eq "41" "$("$DOC_TOOLS" check-freshness | jq '[.docs[] | select(.status == "current")] | length')" "precondition: 41 current docs"
  echo "changed" > src/index.js
  DOC_SUPERPOWERS_SKIP=1 git commit -qam "code"
  run_claude_hook PostToolUse post-commit-sync "$(posttool_json 'git commit -am code')"
  assert_eq "0" "$RUN_RC" "exits 0"
  assert_contains "$(out_field .systemMessage)" "left 41 doc(s) stale" "systemMessage: the count"
  assert_contains "$(out_field .systemMessage)" "…and 31 more" "systemMessage: the first 10, then '…and 31 more'"
  assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "…and 26 more" "additionalContext: the first 15, then '…and 26 more'"
  assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "$HOOK_FULL_LIST_CMD" "additionalContext: where the full list is"
  teardown
}

# A doc-tools.sh that never finishes: it starts a 30 s child and waits for it
# (the child's pid in <dir>/child.pid).
slow_doc_tools() {
  printf '#!/bin/sh\ncat >/dev/null\nsleep 30 &\necho $! > "%s/child.pid"\nwait\n' "$1" > "$1/doc-tools.sh"
  chmod +x "$1/doc-tools.sh"
}

# The timeout the installer registered for <event>'s <script>.
registered_timeout() {
  jq -r --arg e "$1" --arg s "$2" \
    '[.hooks[$e][]?.hooks[]? | select(.command | contains($s)) | .timeout][0] // empty' \
    .claude/settings.local.json
}

# assert_child_gone <dir>: the slow check's child was killed with its group.
assert_child_gone() {
  local pid gone=no i
  pid=$(cat "$1/child.pid" 2>/dev/null || echo "")
  for i in 1 2 3 4 5 6 7 8 9 10; do
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then gone=yes; break; fi
    sleep 0.2
  done
  [ -z "$pid" ] || kill "$pid" 2>/dev/null || true
  assert_eq "yes" "$gone" "$2: the check's own children are killed too (process group)"
}

test_claude_gate_and_sync_budget() {
  echo "test: pre-commit-gate and post-commit-sync give up within their budget, before the registered timeout, and say so"
  hooked_fixture
  local stub start elapsed limit h ev budget
  for h in pre-commit-gate post-commit-sync session-summary; do
    case "$h" in
      pre-commit-gate) ev=PreToolUse ;;
      post-commit-sync) ev=PostToolUse ;;
      *) ev=Stop ;;
    esac
    budget=$(sed -n 's/^BUDGET=//p' ".claude/hooks/doc-superpowers/$h.sh")
    limit=$(registered_timeout "$ev" "$h")
    assert_true "$h: a numeric BUDGET ($budget) under its registered timeout (${limit}s), with room for the report" \
      test -n "$budget" -a -n "$limit" -a "${budget:-99}" -le $(( ${limit:-0} - 2 ))
  done

  echo "changed" > src/index.js
  DOC_SUPERPOWERS_SKIP=1 git commit -qam "code"
  stub=$(harness_mktemp_d slow-sync)
  slow_doc_tools "$stub"
  limit=$(registered_timeout PostToolUse post-commit-sync)
  start=$SECONDS
  run_claude_hook PostToolUse post-commit-sync "$(posttool_json 'git commit -am code')" DOC_TOOLS="$stub/doc-tools.sh"
  elapsed=$((SECONDS - start))
  assert_eq "0" "$RUN_RC" "post-commit-sync: exits 0"
  assert_true "post-commit-sync: returns before its registered ${limit}s timeout (took ${elapsed}s)" test "$elapsed" -lt "${limit:-10}"
  assert_contains "$(out_field .systemMessage)" "check skipped (budget)" "post-commit-sync: the user is told the check was skipped"
  assert_eq "1" "$(line_count "$(out_field .systemMessage)")" "post-commit-sync: in one line"
  assert_child_gone "$stub" "post-commit-sync"

  stage_stale_change
  stub=$(harness_mktemp_d slow-gate)
  slow_doc_tools "$stub"
  limit=$(registered_timeout PreToolUse pre-commit-gate)
  start=$SECONDS
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_TOOLS="$stub/doc-tools.sh"
  elapsed=$((SECONDS - start))
  assert_eq "0" "$RUN_RC" "pre-commit-gate: exits 0 (advisory)"
  assert_true "pre-commit-gate: returns before its registered ${limit}s timeout (took ${elapsed}s)" test "$elapsed" -lt "${limit:-10}"
  assert_contains "$(out_field .systemMessage)" "check skipped (budget)" "pre-commit-gate: the user is told the check was skipped"
  assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "check skipped (budget)" "pre-commit-gate: and Claude"
  assert_child_gone "$stub" "pre-commit-gate"

  stub=$(harness_mktemp_d slow-strict)
  slow_doc_tools "$stub"
  start=$SECONDS
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_TOOLS="$stub/doc-tools.sh" DOC_SUPERPOWERS_STRICT=1
  elapsed=$((SECONDS - start))
  assert_eq "2" "$RUN_RC" "pre-commit-gate STRICT: a check that ran out of time blocks (a timed-out hook would let the commit through)"
  assert_true "pre-commit-gate STRICT: blocks before its registered ${limit}s timeout (took ${elapsed}s)" test "$elapsed" -lt "${limit:-10}"
  assert_contains "$RUN_ERR" "budget" "pre-commit-gate STRICT: the reason names the budget"
  assert_contains "$RUN_ERR" "DOC_SUPERPOWERS_SKIP=1" "pre-commit-gate STRICT: and the bypass"
  assert_child_gone "$stub" "pre-commit-gate STRICT"
  teardown
}

test_claude_gate_and_sync_release_output_promptly() {
  echo "test: pre-commit-gate and post-commit-sync do not hold their output open for the watchdog"
  hooked_fixture
  local h budget shim real start elapsed
  shim=$(harness_mktemp_d sleep-shim)
  real=$(command -v sleep)
  echo "changed" > src/index.js
  DOC_SUPERPOWERS_SKIP=1 git commit -qam "code"
  stage_stale_change
  for h in pre-commit-gate post-commit-sync; do
    budget=$(sed -n 's/^BUDGET=//p' ".claude/hooks/doc-superpowers/$h.sh")
    # As in test_session_summary_releases_output_promptly: only the
    # watchdog's own sleep is stretched to 60 s.
    printf '#!/bin/sh\nif [ "$1" = "%s" ]; then exec "%s" 60; fi\nexec "%s" "$@"\n' "$budget" "$real" "$real" > "$shim/sleep"
    chmod +x "$shim/sleep"
    start=$SECONDS
    if [ "$h" = pre-commit-gate ]; then
      run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" PATH="$shim:$REAL_PATH"
    else
      run_claude_hook PostToolUse post-commit-sync "$(posttool_json 'git commit -am code')" PATH="$shim:$REAL_PATH"
    fi
    elapsed=$((SECONDS - start))
    assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "docs/architecture.md" "$h: the check completed"
    assert_true "$h: returned without waiting out the watchdog's sleep (took ${elapsed}s; a held output takes >= 60 s)" \
      test "$elapsed" -lt 30
  done
  teardown
}

test_claude_hooks_share_one_library() {
  echo "test: the three Claude hooks source one installed hook-lib.sh; without it they say so in valid JSON"
  local h
  for h in pre-commit-gate post-commit-sync session-summary; do
    assert_true "$h: defines no _emit of its own" test -z "$(grep -n '^_emit()' "$HOOKS_DIR/claude/$h.sh")"
    assert_true "$h: sources hook-lib.sh" grep -q 'hook-lib\.sh' "$HOOKS_DIR/claude/$h.sh"
  done
  assert_true "hook-lib.sh defines _emit" grep -q '^_emit()' "$HOOKS_DIR/claude/hook-lib.sh"
  hooked_fixture
  assert_file_exists ".claude/hooks/doc-superpowers/hook-lib.sh" "installed beside the hooks"
  # Line 2 is the install date, as in the hooks: an install made another day
  # is the same install.
  local lib=.claude/hooks/doc-superpowers/hook-lib.sh
  assert_contains "$(sed -n 2p "$lib")" "doc-superpowers hook v1 — installed" "the install date is on line 2"
  sed '2s/.*/# doc-superpowers hook v1 — installed 1999-01-01 — shared by the Claude Code hooks/' "$lib" > "$lib.tmp"
  cat "$lib.tmp" > "$lib"
  rm -f "$lib.tmp"
  PATH="$REAL_PATH" "$BASH_BIN" "$HOOKS_DIR/install.sh" status > "$TEST_DIR/status.out" 2>&1 || true
  assert_contains "$(grep 'pre-commit-gate' "$TEST_DIR/status.out")" "✓" "a library installed another day: status stays ✓"
  echo "# edited" >> "$lib"
  PATH="$REAL_PATH" "$BASH_BIN" "$HOOKS_DIR/install.sh" status > "$TEST_DIR/status.out" 2>&1 || true
  assert_contains "$(grep 'pre-commit-gate' "$TEST_DIR/status.out")" "outdated" "an edited library: outdated"
  rm -f "$lib"
  echo "changed" > src/index.js
  DOC_SUPERPOWERS_SKIP=1 git commit -qam "code"
  run_claude_hook PostToolUse post-commit-sync "$(posttool_json 'git commit -am code')"
  assert_eq "0" "$RUN_RC" "library missing: post-commit-sync exits 0"
  assert_contains "$(out_field .systemMessage)" "install --claude" "library missing: post-commit-sync says to reinstall"
  stage_stale_change
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_SUPERPOWERS_STRICT=1
  assert_eq "2" "$RUN_RC" "library missing: the STRICT gate blocks (the check cannot run)"
  assert_contains "$RUN_ERR" "install --claude" "library missing: the STRICT gate says to reinstall"
  run_claude_hook Stop session-summary "$STOP_JSON"
  assert_eq "0" "$RUN_RC" "library missing: session-summary exits 0"
  assert_contains "$(out_field .systemMessage)" "install --claude" "library missing: session-summary says to reinstall"
  # QUIET and an absent doc-index still silence it (never the STRICT block's reason).
  run_claude_hook Stop session-summary "$STOP_JSON" DOC_SUPERPOWERS_QUIET=1
  assert_eq "" "$RUN_OUT$RUN_ERR" "library missing, QUIET: session-summary is silent"
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_SUPERPOWERS_QUIET=1
  assert_eq "" "$RUN_OUT$RUN_ERR" "library missing, QUIET: the advisory gate is silent"
  mv docs/.doc-index.json docs/index-elsewhere.json
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_SUPERPOWERS_STRICT=1
  assert_eq "0" "$RUN_RC" "library missing, no doc-index: the STRICT gate does not block"
  assert_eq "" "$RUN_OUT$RUN_ERR" "library missing, no doc-index: silent"
  mv docs/index-elsewhere.json docs/.doc-index.json
  PATH="$REAL_PATH" "$BASH_BIN" "$HOOKS_DIR/install.sh" status > "$TEST_DIR/status.out" 2>&1 || true
  assert_contains "$(grep 'pre-commit-gate' "$TEST_DIR/status.out")" "hook-lib.sh" "status names the missing library"
  teardown
}

echo ""
echo "=== Claude Code hooks: bounded output, time budget, shared library ==="
test_claude_hooks_bound_a_huge_report
test_hooks_pass_no_commits_behind
test_pre_commit_no_behind_suffix
test_hooks_bench_smoke
test_claude_gate_strict_bounded_with_long_advice
test_claude_hooks_cap_lists_with_real_doc_tools
test_claude_gate_and_sync_budget
test_claude_gate_and_sync_release_output_promptly
test_claude_hooks_share_one_library

# --- Every hook: no attestation, no index writes, visible failures ---

test_claude_hooks_never_run_update_index() {
  echo "test: the Claude hooks never run update-index (it would attest docs nobody read)"
  hooked_fixture
  local wrap log
  wrap=$(harness_mktemp_d wrap)
  log="$wrap/calls.log"
  printf '#!/bin/sh\necho "$1" >> "%s"\nexec "%s" "$@"\n' "$log" "$DOC_TOOLS" > "$wrap/doc-tools.sh"
  chmod +x "$wrap/doc-tools.sh"
  echo "changed" > src/index.js
  DOC_SUPERPOWERS_SKIP=1 git commit -qam "code"
  echo "changed again" > src/index.js
  run_claude_hook PostToolUse post-commit-sync "$(posttool_json 'git commit -am code')" DOC_TOOLS="$wrap/doc-tools.sh"
  run_claude_hook Stop session-summary "$STOP_JSON" DOC_TOOLS="$wrap/doc-tools.sh"
  git add src/index.js
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_TOOLS="$wrap/doc-tools.sh"
  local calls
  calls=$(cat "$log" 2>/dev/null || true)
  assert_contains "$calls" "check-freshness" "they check freshness"
  assert_not_contains "$calls" "update-index" "they never verify"
  teardown
}

test_hooks_leave_the_index_byte_identical() {
  echo "test: every hook leaves docs/.doc-index.json byte-identical"
  hooked_fixture
  local h0 g0
  h0=$(hash_file docs/.doc-index.json)
  # git's own index too, around the Claude hooks (outside any git command):
  # with a stat-dirty entry, porcelain `git diff` would refresh and rewrite it.
  touch -t 202001010000 src/util.js
  stage_stale_change 1
  g0=$(hash_file .git/index)
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')"
  assert_eq "$h0" "$(hash_file docs/.doc-index.json)" "after pre-commit-gate"
  assert_eq "$g0" "$(hash_file .git/index)" "after pre-commit-gate: git's index untouched"
  run_hooked -- git commit -qm x
  assert_eq "$h0" "$(hash_file docs/.doc-index.json)" "after git commit (pre-commit, prepare-commit-msg)"
  touch -t 202001010000 src/util.js
  g0=$(hash_file .git/index)
  run_claude_hook PostToolUse post-commit-sync "$(posttool_json 'git commit -m x')"
  assert_eq "$h0" "$(hash_file docs/.doc-index.json)" "after post-commit-sync"
  assert_eq "$g0" "$(hash_file .git/index)" "after post-commit-sync: git's index untouched"
  echo "changed 2" > src/index.js
  touch -t 202001010000 src/util.js
  g0=$(hash_file .git/index)
  local s0
  s0=$(git ls-files -s --debug)
  run_claude_hook Stop session-summary "$STOP_JSON"
  assert_eq "$h0" "$(hash_file docs/.doc-index.json)" "after session-summary"
  assert_eq "$g0" "$(hash_file .git/index)" "after session-summary: git's index untouched (no stat refresh)"
  assert_eq "$s0" "$(git ls-files -s --debug)" "after session-summary: ls-files -s --debug unchanged"
  git checkout -q -- src/index.js
  run_hooked -- git checkout -q -b feature
  stage_stale_change 3
  run_hooked -- git commit -qm y
  run_hooked -- git checkout -q main
  assert_eq "$h0" "$(hash_file docs/.doc-index.json)" "after post-checkout"
  run_hooked -- git merge -q --no-ff -m merge feature
  assert_eq "$h0" "$(hash_file docs/.doc-index.json)" "after post-merge"
  run_pre_push "$(push_line main)"
  assert_eq "$h0" "$(hash_file docs/.doc-index.json)" "after pre-push"
  teardown
}

echo ""
echo "=== Every hook: no attestation, no index writes ==="
test_claude_hooks_never_run_update_index
test_hooks_leave_the_index_byte_identical

# --- Git hooks: the real contract (git runs the installed hooks) ---

test_git_commit_m_never_gains_comment_lines() {
  echo "test: git commit -m / -F / --amend --no-edit never gain '#' lines"
  hooked_fixture
  stage_stale_change 1
  run_hooked -- git commit -qm x
  assert_eq "0" "$RUN_RC" "commit -m succeeds (warn mode)"
  assert_not_contains "$(git log -1 --format=%B)" "#" "commit -m: no '#' line in the message"
  local msgf
  msgf=$(harness_mktemp msg)
  printf 'from a file\n' > "$msgf"
  stage_stale_change 2
  run_hooked -- git commit -q -F "$msgf"
  assert_not_contains "$(git log -1 --format=%B)" "#" "commit -F: no '#' line"
  stage_stale_change 3
  run_hooked -- git commit -q --amend --no-edit
  assert_eq "from a file" "$(git log -1 --format=%B)" "commit --amend --no-edit: the message is unchanged"
  teardown
}

test_editor_commit_gets_the_note_and_git_strips_it() {
  echo "test: an editor commit shows the 'already stale' note in the editor; git strips it"
  hooked_fixture
  stage_stale_change
  local ed seen
  ed=$(harness_mktemp_d editor)
  seen="$ed/seen"
  printf '#!/bin/sh\ncp "$1" "%s"\n{ printf "edited message\\n"; cat "%s"; } > "$1"\n' "$seen" "$seen" > "$ed/editor"
  chmod +x "$ed/editor"
  run_hooked GIT_EDITOR="'$ed/editor'" -- git commit -q
  assert_eq "0" "$RUN_RC" "the commit succeeds"
  assert_contains "$(cat "$seen" 2>/dev/null)" "already stale" "the editor shows the note"
  assert_contains "$(cat "$seen" 2>/dev/null)" "docs/architecture.md" "naming the doc"
  assert_eq "edited message" "$(git log -1 --format=%B)" "the committed message has no '#' line"
  teardown
}

test_pre_commit_reports_the_commit_being_made() {
  echo "test: pre-commit reports a staged change that makes a doc stale, in that commit"
  hooked_fixture
  stage_stale_change
  local head
  head=$(git rev-parse HEAD)
  run_hooked DOC_SUPERPOWERS_STRICT=1 -- git commit -qm x
  assert_eq "1" "$RUN_RC" "STRICT: this commit is blocked (not the next one)"
  assert_eq "$head" "$(git rev-parse HEAD)" "STRICT: nothing was committed"
  assert_contains "$RUN_ERR" "docs/architecture.md" "STRICT: it names the doc"
  run_hooked -- git commit -qm x
  assert_eq "0" "$RUN_RC" "warn mode: committed"
  assert_contains "$RUN_ERR" "docs/architecture.md" "warn mode: the doc is reported in this commit"
  assert_contains "$RUN_ERR" "stale" "warn mode: as stale"
  teardown
}

test_pre_commit_code_doc_and_reverify_in_one_commit() {
  echo "test: code + doc + update-index in one commit passes pre-commit under STRICT"
  hooked_fixture
  echo "changed" > src/index.js
  echo "# Architecture v2" > docs/architecture.md
  "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1
  git add -A
  run_hooked DOC_SUPERPOWERS_STRICT=1 -- git commit -qm "code + doc"
  assert_eq "0" "$RUN_RC" "committed"
  assert_not_contains "$RUN_ERR" "stale" "nothing reported"
  teardown
}

test_git_mv_puts_the_old_path_in_scope() {
  echo "test: git mv of a cited file puts the doc citing the old path in scope (pre-commit and post-merge)"
  hooked_fixture src/util.js
  git mv src/util.js src/helpers.js
  run_hooked -- git commit -qm "move"
  assert_contains "$RUN_ERR" "docs/architecture.md" "pre-commit: the doc citing src/util.js is reported"
  teardown
  hooked_fixture src/util.js
  DOC_SUPERPOWERS_SKIP=1 git checkout -q -b feature
  git mv src/util.js src/helpers.js
  DOC_SUPERPOWERS_SKIP=1 git commit -qm "move"
  DOC_SUPERPOWERS_SKIP=1 git checkout -q main
  run_hooked -- git merge -q --no-ff -m merge feature
  assert_contains "$RUN_OUT$RUN_ERR" "docs/architecture.md" "post-merge: the doc citing the old path is reported"
  teardown
}

test_pre_commit_failing_tooling_is_one_line() {
  echo "test: a corrupted index makes pre-commit print one stderr line, not pass silently"
  hooked_fixture
  # Staged: pre-commit judges the index the commit carries (the working copy's
  # would not be read while the staged tree holds a valid one).
  echo "NOT VALID JSON{{{" > docs/.doc-index.json
  git add docs/.doc-index.json
  stage_stale_change 1
  run_hooked -- git commit -qm x
  assert_eq "0" "$RUN_RC" "warn mode: the commit goes through"
  assert_eq "1" "$(line_count "$RUN_ERR")" "exactly one stderr line"
  assert_contains "$RUN_ERR" "doc-superpowers" "naming its source"
  stage_stale_change 2
  run_hooked DOC_SUPERPOWERS_STRICT=1 -- git commit -qm y
  assert_eq "1" "$RUN_RC" "STRICT: a check that cannot run blocks"
  assert_eq "1" "$(line_count "$RUN_ERR")" "STRICT: one line"
  teardown
}

test_pre_commit_jq_missing_is_one_line() {
  echo "test: jq missing from a git hook's PATH (GUI-client launchd PATH) prints one line"
  hooked_fixture
  stage_stale_change
  local nojq
  nojq=$(make_nojq_path)
  run_hooked PATH="$nojq" -- git commit -qm x
  assert_eq "0" "$RUN_RC" "warn mode: the commit goes through"
  assert_eq "1" "$(line_count "$RUN_ERR")" "exactly one stderr line"
  assert_contains "$RUN_ERR" "jq" "it names jq"
  stage_stale_change 2
  run_hooked PATH="$nojq" DOC_SUPERPOWERS_STRICT=1 -- git commit -qm y
  assert_eq "1" "$RUN_RC" "STRICT: blocked"
  assert_contains "$RUN_ERR" "jq" "STRICT: the reason names jq"
  teardown
}

test_hooks_ignore_doc_index_knob() {
  echo "test: the undocumented DOC_INDEX knob is gone (it could switch the hooks off)"
  hooked_fixture
  stage_stale_change
  run_hooked DOC_INDEX=/nonexistent/index.json -- git commit -qm x
  assert_contains "$RUN_ERR" "docs/architecture.md" "pre-commit still checks docs/.doc-index.json"
  teardown
}

test_post_merge_no_whole_index_untracked() {
  echo "test: post-merge does not report the whole index's untracked docs"
  hooked_fixture
  echo "# New" > docs/new.md
  git add docs/new.md && DOC_SUPERPOWERS_SKIP=1 git commit -qm "an unindexed doc"
  DOC_SUPERPOWERS_SKIP=1 git checkout -q -b feature
  echo "unrelated" > unrelated.txt
  git add unrelated.txt && DOC_SUPERPOWERS_SKIP=1 git commit -qm "unrelated"
  DOC_SUPERPOWERS_SKIP=1 git checkout -q main
  run_hooked -- git merge -q --no-ff -m merge feature
  assert_eq "0" "$RUN_RC" "merged"
  assert_not_contains "$RUN_OUT$RUN_ERR" "untracked" "no whole-index untracked report"
  assert_not_contains "$RUN_OUT$RUN_ERR" "doc-superpowers" "silent: the merge touched no cited code"
  teardown
}

test_post_checkout_list_has_no_trailing_comma() {
  echo "test: post-checkout's doc list has no trailing comma"
  setup
  echo "# Other" > docs/other.md
  git add docs/other.md && git commit -qm "other"
  printf 'docs/architecture.md:src/:architecture\ndocs/other.md:src/:guide\n' | "$DOC_TOOLS" build-index >/dev/null 2>&1
  local prev new
  prev=$(git rev-parse HEAD)
  echo "changed" > src/index.js
  git add src/index.js && git commit -qm "change"
  new=$(git rev-parse HEAD)
  run_hooked -- "$BASH_BIN" "$HOOKS_DIR/git/post-checkout" "$prev" "$new" 1
  assert_contains "$RUN_OUT" "docs/other.md" "both docs listed"
  assert_eq "0" "$(grep -c ',$' <<<"$RUN_OUT" || true)" "no line ends with a comma"
  teardown
}

echo ""
echo "=== Git hooks: real contract (git runs the installed hooks) ==="
test_git_commit_m_never_gains_comment_lines
test_editor_commit_gets_the_note_and_git_strips_it
test_pre_commit_reports_the_commit_being_made
test_pre_commit_code_doc_and_reverify_in_one_commit
test_git_mv_puts_the_old_path_in_scope
test_pre_commit_failing_tooling_is_one_line
test_pre_commit_jq_missing_is_one_line
test_hooks_ignore_doc_index_knob
test_post_merge_no_whole_index_untracked
test_post_checkout_list_has_no_trailing_comma

# --- Harness self-test: fixtures must not inherit the caller's git config ---

# A contributor with a global `core.hooksPath` used to have this suite install
# doc-superpowers hooks into that real, machine-wide directory: every fixture
# inherited the caller's global config, and `install --git` resolves
# core.hooksPath first. setup() now pins GIT_CONFIG_GLOBAL=/dev/null and a
# private HOME, so the planted global dir must stay empty.
test_harness_ignores_global_hooks_path() {
  echo "test: harness: fixtures ignore a global core.hooksPath (suite never writes outside \$TEST_DIR)"
  local scratch
  scratch=$(harness_mktemp_d globalcfg)
  mkdir -p "$scratch/global"
  printf '[core]\n\thooksPath = %s\n' "$scratch/global" > "$scratch/gitconfig"
  (
    export GIT_CONFIG_GLOBAL="$scratch/gitconfig"
    setup
    "$BASH_BIN" "$HOOKS_DIR/install.sh" install --git >/dev/null 2>&1 || true
    teardown
  ) || true
  local planted
  planted=$(ls -A "$scratch/global")
  assert_eq "" "$planted" "planted global hooks dir left empty after setup + install --git"
  rm -rf "$scratch"
}

# --- Installer tests ---

test_install_git_creates_hooks() {
  echo "test: install --git creates hook files in .git/hooks/"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --git 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_exists ".git/hooks/pre-commit" "pre-commit installed"
  assert_file_exists ".git/hooks/post-merge" "post-merge installed"
  assert_file_exists ".git/hooks/post-checkout" "post-checkout installed"
  assert_file_exists ".git/hooks/prepare-commit-msg" "prepare-commit-msg installed"
  assert_file_exists ".git/hooks/pre-push" "pre-push installed"
  # Verify marker
  assert_contains "$(head -2 .git/hooks/pre-commit)" "doc-superpowers hook v1" "has marker"
  # Verify DOC_TOOLS path was substituted
  assert_not_contains "$(cat .git/hooks/pre-commit)" "__DOC_TOOLS_PATH__" "path substituted"
  assert_not_contains "$(cat .git/hooks/pre-commit)" "__DOC_TOOLS_PARENT__" "parent substituted"
  assert_contains "$(cat .git/hooks/pre-commit)" "doc-tools.sh" "has real path"
  # The hook resolves doc-tools.sh by the merge driver's rule: newest
  # version-named sibling in numeric order (plugin cache) or the pinned path
  # (a checkout) — never GNU `sort -V`, never any sibling directory.
  assert_contains "$(cat .git/hooks/pre-commit)" "sort -t. -k1,1n -k2,2n -k3,3n" "uses the numeric version resolver"
  assert_not_contains "$(cat .git/hooks/pre-commit)" "sort -V" "no GNU sort -V"
  assert_not_contains "$(cat .git/hooks/pre-commit)" "__DOC_TOOLS_RESOLVE__" "resolver substituted"
  teardown
}

test_install_git_preserves_existing_hook() {
  echo "test: install --git does not overwrite foreign hooks"
  setup
  printf '#!/bin/bash\necho existing\n' > .git/hooks/pre-commit
  chmod +x .git/hooks/pre-commit
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --git 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_contains "$(cat .git/hooks/pre-commit)" "existing" "original preserved"
  assert_contains "$output" "Integrated" "reports integration into existing hook"
  teardown
}

test_install_git_overwrites_own_hook() {
  echo "test: install --git overwrites existing doc-superpowers hooks"
  setup
  mkdir -p .git/hooks
  printf '#!/bin/bash\n# doc-superpowers hook v1\necho old\n' > .git/hooks/pre-commit
  chmod +x .git/hooks/pre-commit
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --git 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_not_contains "$(cat .git/hooks/pre-commit)" "echo old" "old content replaced"
  assert_contains "$(cat .git/hooks/pre-commit)" "doc-superpowers hook v1" "new marker present"
  teardown
}

test_uninstall_git_removes_hooks() {
  echo "test: uninstall --git removes doc-superpowers hooks"
  setup
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --git >/dev/null 2>&1
  assert_file_exists ".git/hooks/pre-commit" "hook exists before uninstall"
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --git 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_not_exists ".git/hooks/pre-commit" "pre-commit removed"
  assert_file_not_exists ".git/hooks/post-merge" "post-merge removed"
  teardown
}

test_uninstall_git_preserves_foreign_hooks() {
  echo "test: uninstall --git preserves foreign hooks"
  setup
  printf '#!/bin/bash\necho foreign\n' > .git/hooks/post-merge
  chmod +x .git/hooks/post-merge
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --git >/dev/null 2>&1
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --git 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_exists ".git/hooks/post-merge" "foreign hook preserved"
  assert_contains "$(cat .git/hooks/post-merge)" "foreign" "content preserved"
  teardown
}

test_uninstall_git_removes_integrated_hooks() {
  echo "test: uninstall --git cleanly removes integrated hook blocks"
  setup
  # Create a pre-existing hook
  printf '#!/bin/bash\necho "existing pre-commit"\nexit 0\n' > .git/hooks/pre-commit
  chmod +x .git/hooks/pre-commit
  # Install (auto-integrates into existing hook)
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --git >/dev/null 2>&1
  # Verify integration block exists
  assert_contains "$(cat .git/hooks/pre-commit)" "doc-superpowers:begin" "begin marker present"
  assert_contains "$(cat .git/hooks/pre-commit)" "doc-superpowers:end" "end marker present"
  assert_file_exists ".git/hooks/.doc-superpowers-pre-commit" "local hook copy exists"
  # Uninstall
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --git 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  # Verify clean removal: original hook intact, no orphaned lines
  assert_file_exists ".git/hooks/pre-commit" "original hook preserved"
  assert_contains "$(cat .git/hooks/pre-commit)" "existing pre-commit" "original content intact"
  assert_not_contains "$(cat .git/hooks/pre-commit)" "doc-superpowers" "no doc-superpowers lines remain"
  assert_not_contains "$(cat .git/hooks/pre-commit)" "DOC_SP_HOOK" "no DOC_SP_HOOK variable remains"
  assert_file_not_exists ".git/hooks/.doc-superpowers-pre-commit" "local hook copy removed"
  teardown
}

test_install_git_registers_merge_driver() {
  echo "test: install --git registers merge driver in git config and .gitattributes"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --git 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  # Verify git config entries
  local driver_config
  driver_config=$(git config --local --get merge.doc-index.driver 2>/dev/null || echo "")
  assert_contains "$driver_config" "merge-doc-index.sh" "merge driver registered in git config"
  local name_config
  name_config=$(git config --local --get merge.doc-index.name 2>/dev/null || echo "")
  assert_eq "doc-superpowers index merger" "$name_config" "merge driver name set"
  # Verify .gitattributes entry
  assert_file_exists ".gitattributes" ".gitattributes created"
  assert_contains "$(cat .gitattributes)" "merge=doc-index" ".gitattributes has merge driver entry"
  # Verify no leading blank line when .gitattributes was created fresh
  local first_char
  first_char=$(head -c 1 .gitattributes)
  assert_eq "#" "$first_char" "no leading blank line in fresh .gitattributes"
  teardown
}

test_uninstall_git_removes_merge_driver() {
  echo "test: uninstall --git removes merge driver from git config and .gitattributes"
  setup
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --git >/dev/null 2>&1
  # Verify installed first
  assert_contains "$(git config --local --get merge.doc-index.driver 2>/dev/null)" "merge-doc-index.sh" "driver present before uninstall"
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --git 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  # Verify git config entries removed
  local driver_config
  driver_config=$(git config --local --get merge.doc-index.driver 2>/dev/null || echo "UNSET")
  assert_eq "UNSET" "$driver_config" "merge driver removed from git config"
  # Verify .gitattributes entry removed
  assert_not_contains "$(cat .gitattributes 2>/dev/null)" "merge=doc-index" "merge driver removed from .gitattributes"
  assert_contains "$output" "Unregistered merge driver" "reports unregistration"
  teardown
}

test_status_reports_merge_driver() {
  echo "test: status reports merge driver state"
  setup
  # Before install: not registered
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" status 2>&1)
  set -e
  assert_contains "$output" "merge-driver" "shows merge-driver line"
  assert_contains "$output" "not registered" "shows not registered before install"
  # After install: registered
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --git >/dev/null 2>&1
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" status 2>&1)
  set -e
  assert_contains "$output" "registered" "shows registered after install"
  assert_contains "$output" "configured" "shows .gitattributes configured"
  teardown
}

test_status_warns_stale_merge_driver_path() {
  echo "test: status warns when merge driver script path is stale"
  setup
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --git >/dev/null 2>&1
  # Point git config at a non-existent path
  git config --local merge.doc-index.driver "/nonexistent/merge-doc-index.sh %O %A %B"
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" status 2>&1)
  set -e
  assert_contains "$output" "script missing" "warns about missing driver script"
  teardown
}

test_install_claude_creates_settings() {
  echo "test: install --claude creates settings and copies scripts"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --claude 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_exists ".claude/settings.local.json" "settings file created"
  assert_file_exists ".claude/hooks/doc-superpowers/pre-commit-gate.sh" "pre-commit-gate script copied"
  assert_file_exists ".claude/hooks/doc-superpowers/post-commit-sync.sh" "post-commit-sync script copied"
  assert_file_exists ".claude/hooks/doc-superpowers/session-summary.sh" "session-summary script copied"
  assert_file_exists ".claude/hooks/doc-superpowers/hook-lib.sh" "their shared hook-lib.sh copied"
  assert_not_contains "$(cat .claude/hooks/doc-superpowers/hook-lib.sh)" "__INSTALL_DATE__" "hook-lib.sh: install date substituted"
  local settings
  settings=$(cat .claude/settings.local.json)
  assert_not_contains "$settings" "hook-lib" "the library is sourced, never registered"
  assert_contains "$settings" "PreToolUse" "has PreToolUse hook"
  assert_contains "$settings" "PostToolUse" "has PostToolUse hook"
  assert_contains "$settings" "Stop" "has Stop hook"
  assert_contains "$settings" "pre-commit-gate" "has pre-commit-gate"
  assert_contains "$settings" "post-commit-sync" "has post-commit-sync"
  assert_contains "$settings" "session-summary" "has session-summary"
  # Verify hooks array structure (not flat command)
  assert_contains "$settings" '"hooks"' "uses hooks array format"
  assert_contains "$settings" '"type"' "has type field"
  assert_contains "$settings" '"matcher"' "has matcher field"
  # Commands name the scripts through $CLAUDE_PROJECT_DIR (not the cwd, not an
  # absolute path of this machine).
  assert_contains "$settings" '\"$CLAUDE_PROJECT_DIR\"/.claude/hooks/doc-superpowers/' "commands run the scripts under \$CLAUDE_PROJECT_DIR"
  assert_not_contains "$settings" "$TEST_DIR" "no absolute path of this machine"
  # Verify placeholder substitution in copied scripts
  assert_not_contains "$(cat .claude/hooks/doc-superpowers/pre-commit-gate.sh)" "__DOC_TOOLS_RESOLVE__" "DOC_TOOLS resolver substituted"
  assert_not_contains "$(cat .claude/hooks/doc-superpowers/pre-commit-gate.sh)" "__INSTALL_DATE__" "install date substituted"
  assert_contains "$(cat .claude/hooks/doc-superpowers/pre-commit-gate.sh)" "sort -t. -k1,1n -k2,2n -k3,3n" "uses the numeric version resolver"
  assert_not_contains "$(cat .claude/hooks/doc-superpowers/pre-commit-gate.sh)" "sort -V" "no GNU sort -V"
  teardown
}

test_install_claude_preserves_existing() {
  echo "test: install --claude preserves existing settings"
  setup
  mkdir -p .claude
  echo '{"permissions":{"allow":["Read"]}}' > .claude/settings.local.json
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --claude 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  local settings
  settings=$(cat .claude/settings.local.json)
  assert_contains "$settings" "permissions" "preserves existing"
  assert_contains "$settings" "PreToolUse" "adds hooks"
  teardown
}

test_uninstall_claude_removes_hooks() {
  echo "test: uninstall --claude removes hooks and copied scripts"
  setup
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --claude >/dev/null 2>&1
  assert_file_exists ".claude/hooks/doc-superpowers/pre-commit-gate.sh" "script exists before uninstall"
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --claude 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  # The install created the settings file and held nothing else in it: no residue.
  assert_file_not_exists ".claude/settings.local.json" "settings file the install created is removed"
  assert_file_not_exists ".claude/hooks/doc-superpowers/pre-commit-gate.sh" "script removed"
  assert_file_not_exists ".claude/hooks/doc-superpowers/post-commit-sync.sh" "script removed"
  assert_file_not_exists ".claude/hooks/doc-superpowers/session-summary.sh" "script removed"
  assert_file_not_exists ".claude/hooks/doc-superpowers/hook-lib.sh" "shared library removed"
  assert_true "no directory left behind" test ! -e .claude/hooks/doc-superpowers
  teardown
}

test_install_ci_creates_workflows() {
  echo "test: install --ci creates workflow files"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_exists ".github/workflows/doc-freshness-pr.yml" "PR workflow"
  assert_file_exists ".github/workflows/doc-freshness-schedule.yml" "schedule workflow"
  assert_file_not_exists ".github/workflows/doc-index-update.yml" "no index workflow (retired in v3.0.0)"
  assert_file_exists ".github/scripts/doc-tools.sh" "vendored doc-tools.sh"
  # Verify placeholders were substituted
  assert_not_contains "$(cat .github/workflows/doc-freshness-pr.yml)" "__BASE_BRANCH__" "base branch substituted"
  assert_not_contains "$(cat .github/workflows/doc-freshness-schedule.yml)" "__CRON_SCHEDULE__" "cron schedule substituted"
  # Verify no remote curl in shell-based workflows
  assert_not_contains "$(cat .github/workflows/doc-freshness-pr.yml)" "curl" "no remote fetch in PR workflow"
  assert_not_contains "$(cat .github/workflows/doc-freshness-schedule.yml)" "curl" "no remote fetch in schedule workflow"
  teardown
}

test_install_ci_with_custom_base_branch() {
  echo "test: install --ci --base-branch substitutes custom branch"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --base-branch develop 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  local pr_workflow
  pr_workflow=$(cat .github/workflows/doc-freshness-pr.yml)
  assert_contains "$pr_workflow" "develop" "base branch substituted"
  assert_not_contains "$pr_workflow" "__BASE_BRANCH__" "placeholder removed"
  teardown
}

test_install_ci_with_custom_cron() {
  echo "test: install --ci --cron substitutes custom schedule"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --cron '0 12 * * *' 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  local schedule_workflow
  schedule_workflow=$(cat .github/workflows/doc-freshness-schedule.yml)
  assert_contains "$schedule_workflow" "0 12 * * *" "custom cron substituted"
  assert_not_contains "$schedule_workflow" "__CRON_SCHEDULE__" "placeholder removed"
  teardown
}

test_install_ci_strict_enables_strict() {
  echo "test: install --ci --ci-strict sets strict mode in workflow"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --ci-strict 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  local pr_workflow
  pr_workflow=$(cat .github/workflows/doc-freshness-pr.yml)
  assert_contains "$pr_workflow" 'DOC_SUPERPOWERS_STRICT: "1"' "strict mode enabled"
  assert_not_contains "$pr_workflow" "__CI_STRICT__" "placeholder removed"
  teardown
}

test_install_ci_default_strict_disabled() {
  echo "test: install --ci without --ci-strict defaults to non-strict"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  local pr_workflow
  pr_workflow=$(cat .github/workflows/doc-freshness-pr.yml)
  assert_contains "$pr_workflow" 'DOC_SUPERPOWERS_STRICT: "0"' "strict mode disabled by default"
  teardown
}

test_install_ci_creates_claude_powered_workflows() {
  echo "test: install --ci --workflows=all creates the Claude-powered workflow files (opt-in by name)"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=all 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_exists ".github/workflows/doc-audit-update.yml" "audit-update workflow"
  assert_file_exists ".github/workflows/doc-review-pr.yml" "review-pr workflow"
  assert_file_exists ".github/workflows/doc-release.yml" "release workflow"
  assert_file_exists ".github/workflows/doc-spec-verify.yml" "spec-verify workflow"
  assert_file_exists ".github/workflows/doc-pr-full-cycle.yml" "pr-full-cycle workflow"
  # Verify placeholders were substituted
  assert_not_contains "$(cat .github/workflows/doc-audit-update.yml)" "__BASE_BRANCH__" "base branch substituted in audit-update"
  assert_not_contains "$(cat .github/workflows/doc-audit-update.yml)" "__VERSION__" "version substituted in audit-update"
  assert_not_contains "$(cat .github/workflows/doc-review-pr.yml)" "__BASE_BRANCH__" "base branch substituted in review-pr"
  assert_not_contains "$(cat .github/workflows/doc-release.yml)" "__VERSION__" "version substituted in release"
  assert_not_contains "$(cat .github/workflows/doc-spec-verify.yml)" "__BASE_BRANCH__" "base branch substituted in spec-verify"
  assert_not_contains "$(cat .github/workflows/doc-pr-full-cycle.yml)" "__BASE_BRANCH__" "base branch substituted in pr-full-cycle"
  assert_not_contains "$(cat .github/workflows/doc-pr-full-cycle.yml)" "__VERSION__" "version substituted in pr-full-cycle"
  teardown
}

test_install_ci_claude_workflows_have_marker() {
  echo "test: Claude-powered workflows start with workflow marker"
  setup
  for template in doc-audit-update.yml doc-review-pr.yml doc-release.yml doc-spec-verify.yml doc-pr-full-cycle.yml; do
    local first_line
    first_line=$(head -1 "$HOOKS_DIR/ci/$template")
    assert_contains "$first_line" "doc-superpowers workflow v1" "marker in $template"
  done
  teardown
}

test_install_ci_claude_workflows_reference_api_key() {
  echo "test: Claude-powered workflows reference ANTHROPIC_API_KEY"
  setup
  for template in doc-audit-update.yml doc-review-pr.yml doc-release.yml doc-spec-verify.yml doc-pr-full-cycle.yml; do
    assert_contains "$(cat "$HOOKS_DIR/ci/$template")" "ANTHROPIC_API_KEY" "API key in $template"
  done
  teardown
}

test_install_ci_api_key_message() {
  echo "test: install --ci prints API key message for Claude-powered workflows"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=doc-release 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_contains "$output" "ANTHROPIC_API_KEY" "API key reminder shown"
  teardown
}

test_install_ci_vendors_doc_tools() {
  echo "test: install --ci vendors doc-tools.sh into .github/scripts"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_exists ".github/scripts/doc-tools.sh" "doc-tools.sh vendored"
  assert_contains "$output" "doc-tools.sh → .github/scripts/doc-tools.sh" "vendor message shown (doc-tools.sh tools install)"
  # Verify the vendored file is executable
  assert_true "doc-tools.sh is executable" test -x ".github/scripts/doc-tools.sh"
  # Verify workflows run the local copy (through the vendored step script)
  assert_contains "$(cat .github/workflows/doc-freshness-pr.yml)" ".github/scripts/doc-superpowers-steps/freshness-check.sh" "PR workflow runs the vendored step script"
  assert_contains "$(cat .github/workflows/doc-freshness-schedule.yml)" ".github/scripts/doc-superpowers-steps/freshness-check.sh" "schedule workflow runs the vendored step script"
  assert_contains "$(cat .github/scripts/doc-superpowers-steps/freshness-check.sh 2>/dev/null)" 'DOC_TOOLS="${DOC_TOOLS:-.github/scripts/doc-tools.sh}"' "…which runs the vendored doc-tools.sh"
  teardown
}

test_uninstall_ci_removes_claude_workflows() {
  echo "test: uninstall --ci removes Claude-powered workflows"
  setup
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=all >/dev/null 2>&1
  assert_file_exists ".github/workflows/doc-audit-update.yml" "installed first"
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --ci 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_not_exists ".github/workflows/doc-audit-update.yml" "audit-update removed"
  assert_file_not_exists ".github/workflows/doc-review-pr.yml" "review-pr removed"
  assert_file_not_exists ".github/workflows/doc-release.yml" "release removed"
  assert_file_not_exists ".github/workflows/doc-spec-verify.yml" "spec-verify removed"
  assert_file_not_exists ".github/workflows/doc-pr-full-cycle.yml" "pr-full-cycle removed"
  teardown
}

test_uninstall_ci_removes_vendored_doc_tools() {
  echo "test: uninstall --ci removes vendored doc-tools.sh"
  setup
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci >/dev/null 2>&1
  assert_file_exists ".github/scripts/doc-tools.sh" "vendored first"
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --ci 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_not_exists ".github/scripts/doc-tools.sh" "doc-tools.sh removed"
  # .github/scripts/ dir should be cleaned up if empty
  assert_true "scripts dir cleaned up" test ! -d ".github/scripts"
  teardown
}

test_uninstall_no_flags_non_tty_fails() {
  echo "test: uninstall without flags in non-TTY context exits 1"
  setup
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --all >/dev/null 2>&1
  set +e
  output=$(echo "" | "$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits 1 without tier flags"
  assert_contains "$output" "specify tier flags" "shows error message"
  teardown
}

test_status_reports_installed() {
  echo "test: status reports installed hooks"
  setup
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --git >/dev/null 2>&1
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" status 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_contains "$output" "pre-commit" "shows pre-commit"
  assert_contains "$output" "installed" "shows installed status"
  teardown
}

test_status_reports_not_installed() {
  echo "test: status reports when nothing installed"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" status 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_contains "$output" "not installed" "shows not installed"
  teardown
}

test_install_all_installs_git_and_claude_and_ci() {
  echo "test: install --all installs all tiers"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --all 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_exists ".git/hooks/pre-commit" "git tier"
  assert_file_exists ".claude/settings.local.json" "claude tier"
  assert_file_exists ".github/workflows/doc-freshness-pr.yml" "ci tier"
  teardown
}

test_install_no_git_dir() {
  echo "test: install --git fails when not a git repo"
  local tmpdir
  tmpdir=$(harness_mktemp_d not-a-repo)
  cd "$tmpdir"
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --git 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits 1"
  assert_contains "$output" "not a git repo" "error message"
  cd /
  rm -rf "$tmpdir"
}

test_no_args_prints_usage() {
  echo "test: no args prints usage"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits 1"
  assert_contains "$output" "Usage" "prints usage"
  teardown
}

test_install_git_core_hookspath() {
  echo "test: install --git respects core.hooksPath"
  setup
  mkdir -p .custom-hooks
  git config core.hooksPath .custom-hooks
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --git 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_exists ".custom-hooks/pre-commit" "hook in custom dir"
  assert_file_not_exists ".git/hooks/pre-commit" "not in default dir"
  assert_contains "$output" ".custom-hooks" "reports custom dir"
  teardown
}

test_install_git_core_hookspath_creates_dir() {
  echo "test: install --git creates core.hooksPath dir if missing"
  setup
  git config core.hooksPath .nonexistent-hooks
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --git 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_exists ".nonexistent-hooks/pre-commit" "hook in created dir"
  teardown
}

test_install_git_githooks_dir() {
  # git runs hooks from `git rev-parse --git-path hooks`; a .githooks/ that no
  # core.hooksPath names is never run, so a hook there was a false "installed".
  echo "test: install --git ignores a .githooks/ that core.hooksPath does not name (installs where git runs hooks)"
  setup
  mkdir -p .githooks
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --git 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_exists ".git/hooks/pre-commit" "hook in .git/hooks, where git runs it"
  assert_file_not_exists ".githooks/pre-commit" "nothing in the unconfigured .githooks/"
  teardown
}

test_install_git_idempotent() {
  echo "test: install --git twice is idempotent"
  setup
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --git >/dev/null 2>&1
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --git 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0 on reinstall"
  assert_file_exists ".git/hooks/pre-commit" "hook still exists"
  assert_contains "$(head -2 .git/hooks/pre-commit)" "doc-superpowers hook v1" "marker intact"
  teardown
}

test_integration_does_not_terminate_parent() {
  echo "test: integrated hook does not terminate parent hook"
  setup
  # Create a parent hook with code after the integration point
  printf '#!/bin/bash\necho "before"\nexit 0\n' > .git/hooks/pre-commit
  chmod +x .git/hooks/pre-commit
  # Install (will integrate via bash subprocess)
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --git >/dev/null 2>&1
  # Run the parent hook — code before exit 0 should still execute
  set +e
  output=$(bash .git/hooks/pre-commit 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "parent hook exits 0"
  assert_contains "$output" "before" "parent code runs"
  teardown
}

test_base_branch_missing_value() {
  echo "test: --base-branch without value gives clear error"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --base-branch 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits 1"
  assert_contains "$output" "--base-branch requires a value" "clear error message"
  teardown
}

test_cron_missing_value() {
  echo "test: --cron without value gives clear error"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --cron 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits 1"
  assert_contains "$output" "--cron requires a value" "clear error message"
  teardown
}

# --- Granular install --ci (Feature B + state-respect Feature C) ---

test_install_ci_workflows_csv_installs_subset_only() {
  echo "test: install --ci --workflows=csv installs ONLY the listed workflows"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=doc-pr-release,doc-freshness-schedule 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_exists ".github/workflows/doc-pr-release.yml" "doc-pr-release installed"
  assert_file_exists ".github/workflows/doc-freshness-schedule.yml" "doc-freshness-schedule installed"
  assert_file_not_exists ".github/workflows/doc-freshness-pr.yml" "doc-freshness-pr NOT installed"
  assert_file_not_exists ".github/workflows/doc-audit-update.yml" "doc-audit-update NOT installed"
  assert_file_not_exists ".github/workflows/doc-release.yml" "doc-release NOT installed"
  # doc-tools.sh is still vendored even with selective install.
  assert_file_exists ".github/scripts/doc-tools.sh" "doc-tools.sh vendored"
  teardown
}

test_install_ci_workflows_none_skips_all_but_vendors_tools() {
  echo "test: install --ci --workflows=none skips workflow files but vendors doc-tools.sh"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=none 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_not_exists ".github/workflows/doc-freshness-pr.yml" "no workflows installed"
  assert_file_not_exists ".github/workflows/doc-release.yml" "no workflows installed"
  assert_file_exists ".github/scripts/doc-tools.sh" "doc-tools.sh STILL vendored"
  teardown
}

test_uninstall_ci_workflows_none_keeps_workflows() {
  echo "test: uninstall --ci --workflows=none removes no workflows (helpers/tools handled separately)"
  setup
  # Install everything first.
  set +e
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=all >/dev/null 2>&1
  set -e
  assert_file_exists ".github/workflows/doc-freshness-pr.yml" "precondition: installed"
  assert_file_exists ".github/workflows/doc-pr-release.yml" "precondition: installed"

  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --ci --workflows=none 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  # All workflow files should still be on disk.
  assert_file_exists ".github/workflows/doc-freshness-pr.yml" "doc-freshness-pr preserved"
  assert_file_exists ".github/workflows/doc-pr-release.yml" "doc-pr-release preserved"
  # vendored doc-tools.sh should NOT have been removed (partial uninstall).
  assert_file_exists ".github/scripts/doc-tools.sh" "doc-tools.sh preserved on partial uninstall"
  # And no spurious state flips for individual workflows.
  local state
  state=$(jq -r '.tiers.ci.workflows."doc-freshness-pr".state' .claude/doc-superpowers/installed.json)
  assert_eq "installed" "$state" "doc-freshness-pr state unchanged"
  teardown
}

test_install_ci_workflows_bogus_errors_with_valid_set() {
  echo "test: install --ci --workflows=bogus errors with clear message listing valid names"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=bogus 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits 1"
  assert_contains "$output" "unknown workflow name: bogus" "clear error"
  assert_contains "$output" "doc-freshness-pr" "lists valid names"
  assert_contains "$output" "doc-release" "lists valid names (multiple)"
  # And no partial state should have been written.
  assert_file_not_exists ".github/workflows/doc-freshness-pr.yml" "no workflows created on error"
  teardown
}

# Everything install could write in a fixture: work tree (minus the harness's
# own home/ and xdg/), git hooks dir, and local git config.
_fixture_snapshot() {
  find . -path ./.git -prune -o -path ./home -prune -o -path ./xdg -prune -o -print | sort
  ls -A .git/hooks
  git config --local --list
}

test_install_ci_helpers_false_refuses_doc_pr_release() {
  # doc-pr-release.yml runs update-pr-body.sh / commit-and-push.sh directly and
  # its context step runs extract-context.sh — all three are the --helpers-gated
  # producer helpers. --helpers=false with doc-pr-release selected would install
  # a workflow that fails at runtime, so install refuses before writing anything.
  echo "test: install --helpers=false refuses when doc-pr-release is selected (non-zero, clear error, nothing written)"
  setup
  local before after output exit_code args
  before=$(_fixture_snapshot)
  for args in "--ci --workflows=doc-pr-release" "--ci --workflows=doc-release,doc-pr-release" "--ci --workflows=all" "--all --workflows=all"; do
    exit_code=0
    # shellcheck disable=SC2086  # intentional word-splitting of the flag set
    output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install $args --helpers=false 2>&1 >/dev/null) || exit_code=$?
    assert_eq "1" "$exit_code" "install $args --helpers=false exits 1"
    assert_contains "$output" "doc-pr-release" "install $args --helpers=false: stderr names the workflow"
    assert_contains "$output" "drop --helpers=false or deselect doc-pr-release" "install $args --helpers=false: stderr names the fix"
    after=$(_fixture_snapshot)
    assert_eq "$before" "$after" "install $args --helpers=false: nothing written"
  done
  teardown
}

test_install_ci_ships_step_scripts_with_workflow() {
  # The step scripts are the templates' run: bodies. They follow the workflow,
  # never --helpers, and stay while either consumer workflow remains.
  echo "test: install --ci ships .github/scripts/doc-superpowers-steps/ with its workflows; uninstall follows"
  setup
  local output exit_code=0 steps=".github/scripts/doc-superpowers-steps"
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=doc-release 2>&1) || exit_code=$?
  assert_eq "0" "$exit_code" "install doc-release exits 0"
  assert_contains "$output" "doc-superpowers-steps helpers → $steps/" "reports the step-script install (doc-tools.sh tools install)"
  assert_true "precheck.sh installed executable" test -x "$steps/precheck.sh"
  assert_true "resolve-auth.sh installed executable" test -x "$steps/resolve-auth.sh"
  assert_true "doc-pr-release producer helpers NOT installed for doc-release alone" test ! -d ".github/scripts/doc-pr-release"
  exit_code=0
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=doc-pr-release >/dev/null 2>&1 || exit_code=$?
  assert_eq "0" "$exit_code" "install doc-pr-release exits 0"
  exit_code=0
  "$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --ci --workflows=doc-release >/dev/null 2>&1 || exit_code=$?
  assert_eq "0" "$exit_code" "uninstall doc-release exits 0"
  assert_true "step scripts kept while doc-pr-release.yml remains" test -x "$steps/sentinel-check.sh"
  exit_code=0
  "$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --ci --workflows=doc-pr-release >/dev/null 2>&1 || exit_code=$?
  assert_eq "0" "$exit_code" "uninstall doc-pr-release exits 0"
  assert_true "step scripts removed with the last workflow that runs them" test ! -d "$steps"
  teardown
}

# _assert_installed_workflows_wired <label> — every `.github/scripts/...` path an
# installed workflow runs exists and is executable; no placeholder survives.
_assert_installed_workflows_wired() {
  local label="$1" refs missing="" ref wf
  for wf in .github/workflows/doc-*.yml; do
    [ -f "$wf" ] || continue
    refs=$(grep -hoE '\.github/scripts/[A-Za-z0-9_./-]+\.sh' "$wf" | sort -u)
    while IFS= read -r ref; do
      [ -n "$ref" ] || continue
      # A step guarded by hashFiles('<ref>') != '' runs the script only when
      # another workflow ships it (doc-spec-verify.yml's claims job and
      # doc-pr-release.yml's update-pr-body.sh): not this install's to ship.
      grep -qF "hashFiles('$ref') != ''" "$wf" && continue
      # The ledger helper set ships only on a ledger host (final review
      # OPS-I1); elsewhere ledger-publish.sh runs the verb's inert line.
      case "$ref" in
        .github/scripts/ledger/*|.github/scripts/adapters/*) [ -f docs/ledger/config.json ] || continue ;;
      esac
      [ -x "$ref" ] || missing="${missing} ${ref}"
    done <<<"$refs"
  done
  assert_eq "" "$missing" "$label: every script an installed workflow runs is installed and executable"
  assert_eq "" "$(grep -lE '__[A-Z][A-Z0-9_]*__' .github/workflows/doc-*.yml || true)" \
    "$label: no placeholder survives in installed workflows"
}

test_install_ci_every_referenced_helper_is_installed() {
  # Installer output, not templates: after a default `install --ci`, every
  # `.github/scripts/...` path an installed workflow runs must exist.
  echo "test: install --ci --workflows=all — every script an installed workflow runs is on disk"
  setup
  local exit_code=0 refs
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=all >/dev/null 2>&1 || exit_code=$?
  assert_eq "0" "$exit_code" "install --ci --workflows=all exits 0"
  refs=$(grep -hoE '\.github/scripts/[A-Za-z0-9_./-]+\.sh' .github/workflows/doc-*.yml | sort -u)
  assert_contains "$refs" ".github/scripts/doc-superpowers-steps/precheck.sh" "doc-release.yml runs its precheck step"
  assert_contains "$refs" ".github/scripts/doc-superpowers-steps/verify-fragment.sh" "doc-pr-release.yml runs its verify step"
  _assert_installed_workflows_wired "install --ci --workflows=all"
  teardown
}

# _vendor_snapshot: every file under .github/scripts/ with its mode bits and
# sha256, one line each, sorted — the vendored tree, byte for byte.
_vendor_snapshot() {
  local f
  [ -d .github/scripts ] || return 0
  find .github/scripts -type f | LC_ALL=C sort | while IFS= read -r f; do
    printf '%s %s %s\n' "$f" "$(if [ -x "$f" ]; then echo x; else echo -; fi)" "$(shasum -a 256 < "$f" | cut -d' ' -f1)"
  done
}

# _claims_templates: the templates whose steps run the claims step script.
_claims_templates() {
  local t
  for t in "$HOOKS_DIR"/ci/*.yml; do
    awk '!/^[ \t]*#/ && index($0, ".github/scripts/doc-superpowers-steps/claims-check.sh") { f = 1 } END { exit !f }' "$t" \
      && basename "$t" .yml
  done
  return 0
}

test_ci_claims_templates_vendor_ledger() {
  # claims-check.sh runs `doc-tools.sh claims …`, whose V5 reads ledger
  # trackers through scripts/ledger/ when docs/ledger/config.json exists
  # (work-ledger design §I). Without the ledger set beside the vendored
  # doc-tools.sh, V5 judges no tracker there (ledger-unavailable). So on a
  # ledger host (the config exists) every workflow that runs the claims step
  # ships the ledger helper set, and the set goes with the last of them; a
  # host without the config gets none and no warning, and a set vendored
  # before goes on the next install --ci (final review OPS-I1, ruled).
  echo "test: install --ci — on a ledger host each workflow running claims-check.sh vendors the ledger helper set (removing the last one removes it, byte for byte); without docs/ledger/config.json none is vendored and status warns nothing"
  local claims w output exit_code f missing before after
  claims=$(_claims_templates | tr '\n' ' ')
  assert_eq "doc-freshness-schedule doc-spec-verify " "$claims" "the claims-running templates"
  for w in $claims; do
    setup
    # No ledger here: no set, no warning.
    exit_code=0
    output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows="$w" 2>&1) || exit_code=$?
    assert_eq "0" "$exit_code" "$w (no ledger): install exits 0"
    assert_true "$w (no ledger): no ledger modules vendored" test ! -e .github/scripts/ledger
    assert_true "$w (no ledger): …and no adapters" test ! -e .github/scripts/adapters
    assert_not_contains "$output" "ledger helpers" "$w (no ledger): the install reports no ledger set"
    output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" status --ci 2>&1) || true
    assert_not_contains "$output" "without the ledger helper set" "$w (no ledger): status warns nothing"
    # A ledger host: the set ships.
    mkdir -p docs/ledger
    printf '{}\n' > docs/ledger/config.json
    exit_code=0
    output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows="$w" 2>&1) || exit_code=$?
    assert_eq "0" "$exit_code" "$w: install exits 0"
    missing=""
    for f in "$SCRIPT_DIR"/ledger/*.sh "$SCRIPT_DIR"/ledger/*.awk "$SCRIPT_DIR"/ledger/*.jq "$SCRIPT_DIR"/adapters/*.sh; do
      [ -f "$f" ] || continue
      case "$f" in
        */adapters/*) cmp -s "$f" ".github/scripts/adapters/${f##*/}" || missing="$missing adapters/${f##*/}" ;;
        *) cmp -s "$f" ".github/scripts/ledger/${f##*/}" || missing="$missing ledger/${f##*/}" ;;
      esac
    done
    assert_eq "" "$missing" "$w: the ledger modules and adapters are vendored, byte copies"
    assert_contains "$output" "ledger helpers → .github/scripts/ledger/" "$w: the install reports the ledger set"
    output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" status --ci 2>&1) || true
    assert_contains "$output" "ledger helpers:" "$w: status reports the ledger modules"
    assert_not_contains "$output" "without the ledger helper set" "$w: …and no missing-set warning"
    # The set alone missing (a hand removal, the config added after the
    # install): status says so.
    rm -rf .github/scripts/ledger .github/scripts/adapters
    output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" status --ci 2>&1) || true
    assert_contains "$output" "$w.yml runs claims-check.sh without the ledger helper set" "$w: status flags the missing set"
    assert_contains "$output" "install --ci" "$w: …and names the fix"
    "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows="$w" >/dev/null 2>&1
    assert_true "$w: a re-install brings the set back" test -f .github/scripts/ledger/lib.sh
    # The config gone: the next install --ci removes the set.
    rm -f docs/ledger/config.json
    "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows="$w" >/dev/null 2>&1
    assert_true "$w: no config any more: the next install --ci removes the ledger modules" test ! -e .github/scripts/ledger
    assert_true "$w: …and the adapters" test ! -e .github/scripts/adapters
    teardown
  done

  # A set vendored before (3.3.0's first cut, or by hand) on a host without
  # the ledger: the next install --ci removes it, byte for byte.
  setup
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=doc-freshness-schedule >/dev/null 2>&1
  before=$(_vendor_snapshot)
  "$BASH_BIN" "$SCRIPT_DIR/doc-tools.sh" tools install --dest .github/scripts --helper ledger >/dev/null 2>&1
  assert_true "a set vendored by hand" test -f .github/scripts/ledger/lib.sh
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=doc-freshness-schedule >/dev/null 2>&1
  after=$(_vendor_snapshot)
  assert_eq "$before" "$after" "no config: install --ci removes it, the vendored tree byte-identical to the one before"
  teardown

  # Two claims workflows on a ledger host: the set stays while one remains,
  # and leaves with the last — the vendored tree then byte-identical to the
  # one before.
  setup
  mkdir -p docs/ledger
  printf '{}\n' > docs/ledger/config.json
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=doc-freshness-pr >/dev/null 2>&1
  before=$(_vendor_snapshot)
  assert_true "doc-freshness-pr alone vendors no ledger set (it runs no claims step)" test ! -e .github/scripts/ledger
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=doc-freshness-schedule,doc-spec-verify >/dev/null 2>&1
  assert_true "two claims workflows: the set is vendored" test -f .github/scripts/ledger/lib.sh
  exit_code=0
  "$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --ci --workflows=doc-spec-verify >/dev/null 2>&1 || exit_code=$?
  assert_eq "0" "$exit_code" "uninstall doc-spec-verify exits 0"
  assert_true "doc-freshness-schedule still runs claims: the set stays" test -f .github/scripts/ledger/lib.sh
  exit_code=0
  "$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --ci --workflows=doc-freshness-schedule >/dev/null 2>&1 || exit_code=$?
  assert_eq "0" "$exit_code" "uninstall doc-freshness-schedule exits 0"
  assert_true "the last claims workflow gone: the ledger modules go" test ! -e .github/scripts/ledger
  assert_true "…and the adapters" test ! -e .github/scripts/adapters
  after=$(_vendor_snapshot)
  assert_eq "$before" "$after" "the vendored tree is byte-identical to the one before the claims workflows"
  # The publish workflow beside a claims workflow: the set follows either.
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=doc-ledger-publish,doc-freshness-schedule >/dev/null 2>&1
  "$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --ci --workflows=doc-ledger-publish >/dev/null 2>&1
  assert_true "publish removed, doc-freshness-schedule left: the set stays" test -f .github/scripts/ledger/lib.sh
  teardown
}

test_ci_publish_template_vendors_ledger() {
  # doc-ledger-publish.yml runs `doc-tools.sh ledger publish`, which needs the
  # ledger modules beside the vendored doc-tools.sh: the workflow names
  # .github/scripts/ledger/, so install --ci ships the ledger helper set with
  # it (needed_helpers) and takes it away with it.
  echo "test: doc-ledger-publish.yml — every 30 minutes and by hand, contents: write, runs ledger publish; install --ci vendors the ledger helper set with it, uninstall removes it"
  local tpl="$HOOKS_DIR/ci/doc-ledger-publish.yml"
  assert_file_exists "$tpl" "the template exists"
  local t
  t=$(cat "$tpl" 2>/dev/null || true)
  assert_eq "# doc-superpowers workflow v1" "$(head -n 1 "$tpl" 2>/dev/null || true)" "it carries the workflow marker (the installer owns it)"
  assert_contains "$t" "- cron: '*/30 * * * *'" "scheduled every 30 minutes"
  assert_contains "$t" "workflow_dispatch:" "…and runnable by hand"
  assert_contains "$t" "contents: write" "contents: write (it pushes the views branch)"
  assert_contains "$t" ".github/scripts/doc-superpowers-steps/ledger-publish.sh" "its step runs the vendored publish step script"
  assert_contains "$t" ".github/scripts/ledger/" "…and names the vendored ledger helper set"
  assert_contains "$(cat "$HOOKS_DIR/ci/doc-superpowers-steps/ledger-publish.sh" 2>/dev/null || true)" "ledger publish" \
    "…which runs doc-tools.sh ledger publish"
  setup
  local output exit_code=0 f missing=""
  # Named without the ledger: the workflow is installed (it prints "not
  # enabled" until the config exists), the set is not (OPS-I1, ruled).
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=doc-ledger-publish 2>&1) || exit_code=$?
  assert_eq "0" "$exit_code" "no ledger: install --ci --workflows=doc-ledger-publish exits 0"
  assert_file_exists ".github/workflows/doc-ledger-publish.yml" "no ledger: the named workflow is installed"
  assert_true "no ledger: no ledger set vendored" test ! -e .github/scripts/ledger
  mkdir -p docs/ledger
  printf '{}\n' > docs/ledger/config.json
  exit_code=0
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=doc-ledger-publish 2>&1) || exit_code=$?
  assert_eq "0" "$exit_code" "install --ci --workflows=doc-ledger-publish exits 0"
  assert_file_exists ".github/workflows/doc-ledger-publish.yml" "the workflow is installed"
  for f in "$SCRIPT_DIR"/ledger/*.sh "$SCRIPT_DIR"/ledger/*.awk "$SCRIPT_DIR"/ledger/*.jq; do
    [ -f "$f" ] || continue
    cmp -s "$f" ".github/scripts/ledger/${f##*/}" || missing="$missing ledger/${f##*/}"
  done
  for f in "$SCRIPT_DIR"/adapters/*.sh; do
    [ -f "$f" ] || continue
    cmp -s "$f" ".github/scripts/adapters/${f##*/}" || missing="$missing adapters/${f##*/}"
  done
  assert_eq "" "$missing" "the ledger modules and adapters are vendored, byte copies"
  assert_true "the publish step script is vendored executable" test -x .github/scripts/doc-superpowers-steps/ledger-publish.sh
  assert_true "doc-pr-release's helpers are not (no workflow runs them)" test ! -e .github/scripts/doc-pr-release
  assert_contains "$output" "ledger helpers → .github/scripts/ledger/" "the install reports the ledger helper set"
  _assert_installed_workflows_wired "install --ci --workflows=doc-ledger-publish"
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" status --ci 2>&1) || true
  assert_contains "$output" "ledger helpers:" "status reports the ledger modules"
  assert_contains "$output" "ledger adapters:" "…and the adapters"
  # Another workflow beside it keeps the step scripts; the ledger set follows
  # the publish workflow alone.
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=doc-freshness-pr >/dev/null 2>&1
  exit_code=0
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --ci --workflows=doc-ledger-publish 2>&1) || exit_code=$?
  assert_eq "0" "$exit_code" "uninstall --ci --workflows=doc-ledger-publish exits 0"
  assert_file_not_exists ".github/workflows/doc-ledger-publish.yml" "the workflow is removed"
  assert_true "the ledger modules are removed with it" test ! -e .github/scripts/ledger
  assert_true "…and the adapters" test ! -e .github/scripts/adapters
  assert_true "the step scripts stay (doc-freshness-pr runs them)" test -x .github/scripts/doc-superpowers-steps/freshness-check.sh
  # An adapter of your own in .github/scripts/adapters/ survives the removal.
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=doc-ledger-publish >/dev/null 2>&1
  printf '#!/bin/sh\n' > .github/scripts/adapters/mine.sh
  "$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --ci >/dev/null 2>&1 || true
  assert_file_exists ".github/scripts/adapters/mine.sh" "a full uninstall keeps an adapter of your own"
  assert_file_not_exists ".github/scripts/adapters/ledger-items-gh.sh" "…and removes the plugin's"
  teardown
}

test_ci_workflows_all_skips_publish_without_ledger() {
  # --workflows=all would install the every-30-minutes publish cron on a host
  # without the ledger: 48 billed no-op runs a day (final review OPS-I2,
  # ruled). all skips it there, with one note line; naming it installs it.
  echo "test: install --ci --workflows=all skips doc-ledger-publish without docs/ledger/config.json (one note line); with the config it installs it; an explicit name installs it either way"
  local output exit_code w
  setup
  exit_code=0
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=all 2>&1) || exit_code=$?
  assert_eq "0" "$exit_code" "no ledger: --workflows=all exits 0"
  assert_file_not_exists ".github/workflows/doc-ledger-publish.yml" "no ledger: doc-ledger-publish is not installed"
  assert_contains "$output" "skipped doc-ledger-publish: no docs/ledger/config.json (name it in --workflows= to install it anyway)" "…one note line says so"
  assert_eq "1" "$(grep -c 'skipped doc-ledger-publish' <<<"$output")" "…once"
  for w in doc-freshness-pr doc-freshness-schedule doc-audit-update doc-review-pr doc-release doc-spec-verify doc-pr-full-cycle doc-pr-release; do
    assert_file_exists ".github/workflows/$w.yml" "no ledger: --workflows=all installs $w"
  done
  exit_code=0
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=doc-ledger-publish 2>&1) || exit_code=$?
  assert_eq "0" "$exit_code" "no ledger: naming doc-ledger-publish exits 0"
  assert_file_exists ".github/workflows/doc-ledger-publish.yml" "no ledger: the explicit name installs it"
  teardown
  setup
  mkdir -p docs/ledger
  printf '{}\n' > docs/ledger/config.json
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=all 2>&1) || true
  assert_file_exists ".github/workflows/doc-ledger-publish.yml" "a ledger host: --workflows=all installs doc-ledger-publish"
  assert_not_contains "$output" "skipped doc-ledger-publish" "…and no note"
  teardown
}

test_install_help_groups_publish_as_shell_optin() {
  # doc-ledger-publish runs no AI and needs no secret: help lists it in a
  # group of its own, not under Claude-powered (final review OPS-I4).
  echo "test: install.sh help — doc-ledger-publish is listed under 'shell, opt-in by name', not under Claude-powered; --workflows=all's help names the exception"
  local out claude optin
  out=$("$BASH_BIN" "$HOOKS_DIR/install.sh" help 2>&1) || true
  optin=$(awk '/^  shell, opt-in by name/ { f = 1; next } /^  [^ ]/ { f = 0 } f' <<<"$out")
  claude=$(awk '/^  Claude-powered/ { f = 1; next } /^  [^ ]/ { f = 0 } f' <<<"$out")
  assert_contains "$optin" "doc-ledger-publish" "doc-ledger-publish under 'shell, opt-in by name'"
  assert_not_contains "$claude" "doc-ledger-publish" "…not under Claude-powered"
  assert_contains "$claude" "doc-review-pr" "Claude-powered still lists the AI workflows"
  assert_contains "$out" "and except doc-ledger-publish on a host without" "--workflows=all's help names the exception"
}

test_ci_index_resolve_is_opt_in_by_name() {
  # doc-index-resolve writes to other people's branches: installed by name
  # only, never by --workflows=all (design R2), which still refreshes an
  # installed copy.
  echo "test: doc-index-resolve — installed by name, never by --workflows=all (which refreshes an installed copy); its step script is vendored; uninstall removes both"
  local tpl="$HOOKS_DIR/ci/doc-index-resolve.yml"
  assert_file_exists "$tpl" "the template exists"
  assert_eq "# doc-superpowers workflow v1" "$(head -n 1 "$tpl" 2>/dev/null || true)" "it carries the workflow marker (the installer owns it)"
  setup
  inst install --ci --workflows=all
  assert_eq "0" "$IRC" "install --ci --workflows=all exits 0"
  assert_file_not_exists ".github/workflows/doc-index-resolve.yml" "--workflows=all does not install doc-index-resolve"
  inst install --ci --workflows=doc-index-resolve
  assert_eq "0" "$IRC" "install --ci --workflows=doc-index-resolve exits 0"
  assert_file_exists ".github/workflows/doc-index-resolve.yml" "the named workflow is installed"
  assert_eq "installed" "$(jq -r '.tiers.ci.workflows["doc-index-resolve"].state' .claude/doc-superpowers/installed.json)" "…and recorded"
  assert_contains "$(cat .github/workflows/doc-index-resolve.yml)" 'TEST_WORKFLOW: ""' "no test workflow chosen: TEST_WORKFLOW is empty"
  assert_eq "null" "$(jq -r '.tiers.ci.resolve_test_workflow' .claude/doc-superpowers/installed.json)" "…and nothing is recorded for it"
  assert_true "its step script is vendored executable" test -x .github/scripts/doc-superpowers-steps/index-resolve.sh
  _assert_installed_workflows_wired "install --ci --workflows=doc-index-resolve"
  echo "# edited" >> .github/workflows/doc-index-resolve.yml
  inst install --ci --workflows=all
  assert_eq "0" "$IRC" "an installed copy: --workflows=all exits 0"
  assert_not_contains "$(cat .github/workflows/doc-index-resolve.yml)" "# edited" "…and refreshes it"
  inst uninstall --ci --workflows=doc-index-resolve
  assert_eq "0" "$IRC" "uninstall --ci --workflows=doc-index-resolve exits 0"
  assert_file_not_exists ".github/workflows/doc-index-resolve.yml" "the workflow is removed"
  assert_file_not_exists ".github/scripts/doc-superpowers-steps/index-resolve.sh" "…and its step script with it"
  teardown
}

test_ci_resolve_test_workflow_choice() {
  # --resolve-test-workflow=<file>: the workflow doc-index-resolve dispatches
  # on a branch it merged (a push with the job token starts none). Recorded
  # like the other choices; empty is the default and records nothing.
  echo "test: --resolve-test-workflow — rendered into TEST_WORKFLOW, recorded, reproduced by a plain install, cleared by an empty value; an invalid value exits 2 and writes nothing"
  local before bad
  setup
  inst install --ci --workflows=doc-index-resolve --resolve-test-workflow=tests.yml
  assert_eq "0" "$IRC" "--resolve-test-workflow=tests.yml exits 0"
  assert_contains "$(cat .github/workflows/doc-index-resolve.yml)" 'TEST_WORKFLOW: "tests.yml"' "rendered into TEST_WORKFLOW"
  assert_eq "tests.yml" "$(jq -r '.tiers.ci.resolve_test_workflow' .claude/doc-superpowers/installed.json)" "recorded as .tiers.ci.resolve_test_workflow"
  assert_contains "$IOUT" "test workflow tests.yml" "the install's choices line names it"
  inst install --ci
  assert_eq "0" "$IRC" "a plain install --ci exits 0"
  assert_contains "$(cat .github/workflows/doc-index-resolve.yml)" 'TEST_WORKFLOW: "tests.yml"' "…and keeps the recorded choice"
  inst install --ci --resolve-test-workflow ci.yaml
  assert_eq "0" "$IRC" "--resolve-test-workflow ci.yaml (a separate value) exits 0"
  assert_contains "$(cat .github/workflows/doc-index-resolve.yml)" 'TEST_WORKFLOW: "ci.yaml"' "a new value replaces it"
  inst status --ci
  assert_contains "$IOUT" "test workflow ci.yaml" "status --ci shows the recorded choice"
  inst status --ci --json
  assert_eq "ci.yaml" "$(jq -r .tiers.ci.choices.resolve_test_workflow <<<"$IOUT" 2>/dev/null || true)" "…and status --json, under choices"
  before=$(_tree_state)
  for bad in ../x.yml 'a b.yml' x.txt '$(x).yml' .yml 'x.yml"' sub/x.yml; do
    inst install --ci "--resolve-test-workflow=$bad"
    assert_eq "2" "$IRC" "'$bad' is not a workflow file name: exit 2"
  done
  assert_contains "$IOUT" "--resolve-test-workflow" "…the error names the option"
  assert_eq "$before" "$(_tree_state)" "…and nothing is written"
  inst install --resolve-test-workflow=tests.yml
  assert_eq "2" "$IRC" "without --ci: exit 2 (it applies to the CI tier)"
  printf '%s\n' "$(jq '.tiers.ci.resolve_test_workflow = "../x.yml"' .claude/doc-superpowers/installed.json)" > .claude/doc-superpowers/installed.json
  before=$(_tree_state)
  inst install --ci
  assert_eq "1" "$IRC" "an invalid recorded value: install --ci exits 1"
  assert_contains "$IOUT" "pass --resolve-test-workflow" "…and names the flag that fixes it"
  assert_eq "$before" "$(_tree_state)" "…writing nothing"
  inst install --ci --resolve-test-workflow=
  assert_eq "0" "$IRC" "--resolve-test-workflow= (empty) exits 0"
  assert_contains "$(cat .github/workflows/doc-index-resolve.yml)" 'TEST_WORKFLOW: ""' "…and clears TEST_WORKFLOW"
  assert_eq "null" "$(jq -r '.tiers.ci.resolve_test_workflow' .claude/doc-superpowers/installed.json)" "…and the record"
  teardown
}

test_ci_resolve_test_pr_input_choice() {
  # --resolve-test-pr-input=<name>: the workflow_dispatch input of the test
  # workflow that takes the pull request's number. Opt-in, because GitHub
  # refuses an input the workflow does not declare (422).
  echo "test: --resolve-test-pr-input — rendered into TEST_PR_INPUT, recorded, reproduced by a plain install, cleared by an empty value; an invalid value exits 2 and writes nothing; without a test workflow it is recorded, changes nothing, and the install says so"
  local before bad
  setup
  inst install --ci --workflows=doc-index-resolve --resolve-test-workflow=tests.yml --resolve-test-pr-input=pr
  assert_eq "0" "$IRC" "--resolve-test-pr-input=pr exits 0"
  assert_contains "$(cat .github/workflows/doc-index-resolve.yml)" 'TEST_PR_INPUT: "pr"' "rendered into TEST_PR_INPUT"
  assert_eq "pr" "$(jq -r '.tiers.ci.resolve_test_pr_input' .claude/doc-superpowers/installed.json)" "recorded as .tiers.ci.resolve_test_pr_input"
  assert_contains "$IOUT" "pr input pr" "the install's choices line names it"
  inst install --ci
  assert_eq "0" "$IRC" "a plain install --ci exits 0"
  assert_contains "$(cat .github/workflows/doc-index-resolve.yml)" 'TEST_PR_INPUT: "pr"' "…and keeps the recorded choice"
  inst install --ci --resolve-test-pr-input pull_request-number
  assert_eq "0" "$IRC" "--resolve-test-pr-input pull_request-number (a separate value) exits 0"
  assert_contains "$(cat .github/workflows/doc-index-resolve.yml)" 'TEST_PR_INPUT: "pull_request-number"' "a new value replaces it"
  inst status --ci
  assert_contains "$IOUT" "pr input pull_request-number" "status --ci shows the recorded choice"
  inst status --ci --json
  assert_eq "pull_request-number" "$(jq -r .tiers.ci.choices.resolve_test_pr_input <<<"$IOUT" 2>/dev/null || true)" "…and status --json, under choices"
  before=$(_tree_state)
  for bad in 'a b' 'pr.x' '$(x)' 'pr]' 'inputs[pr]' 'x"' 'a/b' '-pr'; do
    inst install --ci "--resolve-test-pr-input=$bad"
    assert_eq "2" "$IRC" "'$bad' is not an input name: exit 2"
  done
  assert_contains "$IOUT" "--resolve-test-pr-input" "…the error names the option"
  assert_eq "$before" "$(_tree_state)" "…and nothing is written"
  inst install --resolve-test-pr-input=pr
  assert_eq "2" "$IRC" "without --ci: exit 2 (it applies to the CI tier)"
  printf '%s\n' "$(jq '.tiers.ci.resolve_test_pr_input = "a b"' .claude/doc-superpowers/installed.json)" > .claude/doc-superpowers/installed.json
  before=$(_tree_state)
  inst install --ci
  assert_eq "1" "$IRC" "an invalid recorded value: install --ci exits 1"
  assert_contains "$IOUT" "pass --resolve-test-pr-input" "…and names the flag that fixes it"
  assert_eq "$before" "$(_tree_state)" "…writing nothing"
  # Without a test workflow nothing is dispatched: the input is recorded,
  # changes nothing, and the install says so.
  inst install --ci --resolve-test-workflow= --resolve-test-pr-input=pr
  assert_eq "0" "$IRC" "an input without a test workflow: exit 0"
  assert_contains "$IOUT" "--resolve-test-pr-input pr has no effect without --resolve-test-workflow" "…and the install says it changes nothing"
  assert_eq "pr" "$(jq -r '.tiers.ci.resolve_test_pr_input' .claude/doc-superpowers/installed.json)" "…recorded for when a test workflow is named"
  inst install --ci --resolve-test-pr-input=
  assert_eq "0" "$IRC" "--resolve-test-pr-input= (empty) exits 0"
  assert_contains "$(cat .github/workflows/doc-index-resolve.yml)" 'TEST_PR_INPUT: ""' "…and clears TEST_PR_INPUT"
  assert_eq "null" "$(jq -r '.tiers.ci.resolve_test_pr_input' .claude/doc-superpowers/installed.json)" "…and the record"
  assert_not_contains "$IOUT" "has no effect" "…and no note once it is cleared"
  teardown
}

test_ci_resolve_pr_runs_choice() {
  # --resolve-pr-runs=approved: a later step approves the runs the resolver's
  # push holds, so its comment says the merge's own checks start then.
  echo "test: --resolve-pr-runs — empty by default and not recorded; =approved rendered into RESOLVE_PR_RUNS, recorded, reproduced by a plain install, shown by status (and status --check reads no drift), cleared by an empty value; any other value exits 2 and writes nothing; an invalid recorded value exits 1"
  local before bad
  setup
  inst install --ci --workflows=doc-index-resolve
  assert_eq "0" "$IRC" "install --ci --workflows=doc-index-resolve exits 0"
  assert_contains "$(cat .github/workflows/doc-index-resolve.yml)" 'RESOLVE_PR_RUNS: ""' "not given: RESOLVE_PR_RUNS is empty"
  assert_eq "null" "$(jq -r '.tiers.ci.resolve_pr_runs' .claude/doc-superpowers/installed.json)" "…and nothing is recorded"
  inst install --ci --resolve-pr-runs=approved
  assert_eq "0" "$IRC" "--resolve-pr-runs=approved exits 0"
  assert_contains "$(cat .github/workflows/doc-index-resolve.yml)" 'RESOLVE_PR_RUNS: "approved"' "rendered into RESOLVE_PR_RUNS"
  assert_eq "approved" "$(jq -r '.tiers.ci.resolve_pr_runs' .claude/doc-superpowers/installed.json)" "recorded as .tiers.ci.resolve_pr_runs"
  assert_contains "$IOUT" "pr runs approved" "the install's choices line names it"
  inst install --ci
  assert_eq "0" "$IRC" "a plain install --ci exits 0"
  assert_contains "$(cat .github/workflows/doc-index-resolve.yml)" 'RESOLVE_PR_RUNS: "approved"' "…and keeps the recorded choice"
  inst install --ci --resolve-pr-runs approved
  assert_eq "0" "$IRC" "--resolve-pr-runs approved (a separate value) exits 0"
  inst status --ci
  assert_contains "$IOUT" "pr runs approved" "status --ci shows the recorded choice"
  inst status --ci --json
  assert_eq "approved" "$(jq -r .tiers.ci.choices.resolve_pr_runs <<<"$IOUT" 2>/dev/null || true)" "…and status --json, under choices"
  inst status --check --ci
  assert_eq "0" "$IRC" "status --check --ci reads the rendered copy as current"
  before=$(_tree_state)
  for bad in 'yes' 'Approved' 'approved ' 'none' '$(x)' 'a"b'; do
    inst install --ci "--resolve-pr-runs=$bad"
    assert_eq "2" "$IRC" "'$bad' is not approved or empty: exit 2"
  done
  assert_contains "$IOUT" "--resolve-pr-runs" "…the error names the option"
  assert_eq "$before" "$(_tree_state)" "…and nothing is written"
  inst install --resolve-pr-runs=approved
  assert_eq "2" "$IRC" "without --ci: exit 2 (it applies to the CI tier)"
  printf '%s\n' "$(jq '.tiers.ci.resolve_pr_runs = "yes"' .claude/doc-superpowers/installed.json)" > .claude/doc-superpowers/installed.json
  before=$(_tree_state)
  inst install --ci
  assert_eq "1" "$IRC" "an invalid recorded value: install --ci exits 1"
  assert_contains "$IOUT" "pass --resolve-pr-runs" "…and names the flag that fixes it"
  assert_eq "$before" "$(_tree_state)" "…writing nothing"
  inst install --ci --resolve-pr-runs=
  assert_eq "0" "$IRC" "--resolve-pr-runs= (empty) exits 0"
  assert_contains "$(cat .github/workflows/doc-index-resolve.yml)" 'RESOLVE_PR_RUNS: ""' "…and clears RESOLVE_PR_RUNS"
  assert_eq "null" "$(jq -r '.tiers.ci.resolve_pr_runs' .claude/doc-superpowers/installed.json)" "…and the record"
  assert_not_contains "$IOUT" "pr runs" "…and the choices line no longer names it"
  teardown
}

test_ci_coverage_strict_choice() {
  # --coverage-strict: doc-freshness-pr fails on coverage findings. Separate
  # from --ci-strict, off by default, recorded only when on.
  echo "test: --coverage-strict — \"0\" by default and not recorded; on: rendered \"1\", recorded true, kept by a plain install, shown by status and status --json, no drift; =false renders \"0\" and drops the key; another value or no --ci exits 2"
  local f=.claude/doc-superpowers/installed.json before bad
  setup
  inst install --ci
  assert_eq "0" "$IRC" "install --ci exits 0"
  assert_contains "$(cat .github/workflows/doc-freshness-pr.yml)" 'DOC_SUPERPOWERS_COVERAGE_STRICT: "0"' "default: rendered \"0\""
  assert_eq "false" "$(jq -r '.tiers.ci | has("coverage_strict")' "$f")" "…and no coverage_strict key is written"
  inst status --ci --json
  assert_eq "false" "$(jq -r .tiers.ci.choices.coverage_strict <<<"$IOUT" 2>/dev/null || true)" "status --json: choices.coverage_strict false"
  inst install --ci --coverage-strict
  assert_eq "0" "$IRC" "--coverage-strict exits 0"
  assert_contains "$(cat .github/workflows/doc-freshness-pr.yml)" 'DOC_SUPERPOWERS_COVERAGE_STRICT: "1"' "on: rendered \"1\""
  assert_contains "$(cat .github/workflows/doc-freshness-pr.yml)" 'DOC_SUPERPOWERS_STRICT: "0"' "…--ci-strict stays off"
  assert_eq "true" "$(jq -r '.tiers.ci.coverage_strict' "$f")" "recorded as .tiers.ci.coverage_strict: true"
  assert_eq "false" "$(jq -r '.tiers.ci.ci_strict' "$f")" "…ci_strict unchanged"
  assert_contains "$IOUT" "coverage strict true" "the install's choices line names it"
  inst install --ci
  assert_eq "0" "$IRC" "a plain install --ci exits 0"
  assert_contains "$(cat .github/workflows/doc-freshness-pr.yml)" 'DOC_SUPERPOWERS_COVERAGE_STRICT: "1"' "…and keeps the recorded choice"
  inst status --ci
  assert_contains "$IOUT" "coverage strict true" "status --ci shows the recorded choice"
  inst status --ci --json
  assert_eq "true" "$(jq -r .tiers.ci.choices.coverage_strict <<<"$IOUT" 2>/dev/null || true)" "…and status --json, as a boolean"
  inst status --check --ci
  assert_eq "0" "$IRC" "status --check --ci reads a coverage-strict workflow as current"
  inst install --ci --coverage-strict=true
  assert_eq "0" "$IRC" "--coverage-strict=true exits 0"
  before=$(_tree_state)
  for bad in maybe 1 yes ''; do
    inst install --ci "--coverage-strict=$bad"
    assert_eq "2" "$IRC" "--coverage-strict='$bad': exit 2"
  done
  assert_contains "$IOUT" "--coverage-strict" "…the error names the option"
  inst install --coverage-strict
  assert_eq "2" "$IRC" "without --ci: exit 2 (it applies to the CI tier)"
  assert_eq "$before" "$(_tree_state)" "…and nothing is written"
  inst install --ci --coverage-strict=false
  assert_eq "0" "$IRC" "--coverage-strict=false exits 0"
  assert_contains "$(cat .github/workflows/doc-freshness-pr.yml)" 'DOC_SUPERPOWERS_COVERAGE_STRICT: "0"' "…renders \"0\""
  assert_eq "false" "$(jq -r '.tiers.ci | has("coverage_strict")' "$f")" "…and removes the key"
  assert_not_contains "$IOUT" "coverage strict" "…and the choices line no longer names it"
  inst status --check --ci
  assert_eq "0" "$IRC" "…status --check reads no drift"
  teardown
}

test_ci_coverage_strict_legacy_inferred() {
  echo "test: --coverage-strict read back from the rendered workflow when no install record holds the CI tier"
  setup
  mkdir -p .github/workflows
  sed -e 's|__BASE_BRANCH__|main|g' -e 's|__CI_STRICT__|0|g' -e 's|__COVERAGE_STRICT__|1|g' \
    "$HOOKS_DIR/ci/doc-freshness-pr.yml" > .github/workflows/doc-freshness-pr.yml
  inst install --ci
  assert_eq "0" "$IRC" "exits 0"
  assert_contains "$(cat .github/workflows/doc-freshness-pr.yml)" 'DOC_SUPERPOWERS_COVERAGE_STRICT: "1"' "coverage strict kept (read from the installed workflow)"
  assert_eq "true" "$(jq -r '.tiers.ci.coverage_strict' .claude/doc-superpowers/installed.json)" "…and recorded"
  teardown
}

test_install_help_lists_index_resolve_as_shell_optin() {
  echo "test: install.sh help — doc-index-resolve under 'shell, opt-in by name'; --workflows=all's help says it never installs it; --resolve-test-workflow is described"
  local out optin claude
  out=$("$BASH_BIN" "$HOOKS_DIR/install.sh" help 2>&1) || true
  optin=$(awk '/^  shell, opt-in by name/ { f = 1; next } /^  [^ ]/ { f = 0 } f' <<<"$out")
  claude=$(awk '/^  Claude-powered/ { f = 1; next } /^  [^ ]/ { f = 0 } f' <<<"$out")
  assert_contains "$optin" "doc-index-resolve" "doc-index-resolve under 'shell, opt-in by name'"
  assert_not_contains "$claude" "doc-index-resolve" "…not under Claude-powered"
  assert_contains "$out" "never doc-index-resolve" "--workflows=all's help names it"
  assert_contains "$out" "--resolve-test-workflow" "the option is described"
  assert_contains "$out" "--resolve-test-pr-input" "…and --resolve-test-pr-input"
  assert_contains "$out" "--resolve-pr-runs=approved" "…and --resolve-pr-runs=approved"
}

test_ci_index_resolve_vendors_the_driver() {
  # The step merges the index with doc-superpowers' own driver, which lives
  # in scripts/, not among the step scripts: install --ci vendors it beside
  # the step (a step companion) and removes it with the last workflow whose
  # step runs it (design R10).
  echo "test: doc-index-resolve — install --ci vendors scripts/merge-doc-index.sh beside its step (a byte copy, executable); uninstall removes it, and an edited copy is kept"
  local out rc=0
  setup
  inst install --ci --workflows=doc-index-resolve
  assert_eq "0" "$IRC" "install --ci --workflows=doc-index-resolve exits 0"
  assert_eq "cite-resolve.sh index-resolve.sh install-jq.sh merge-doc-index.sh" "$(_steps_vendored)" "its step, the jq pin, and the cite relocator and the driver its step runs, and no other"
  assert_true "the driver is a byte copy of scripts/merge-doc-index.sh" cmp -s "$SCRIPT_DIR/merge-doc-index.sh" .github/scripts/doc-superpowers-steps/merge-doc-index.sh
  assert_true "…and executable" test -x .github/scripts/doc-superpowers-steps/merge-doc-index.sh
  inst status --ci
  assert_not_contains "$IOUT" "merge-doc-index.sh" "status --ci does not offer the driver for removal while a workflow runs it"
  inst install --ci --workflows=doc-freshness-pr
  inst uninstall --ci --workflows=doc-index-resolve
  assert_eq "0" "$IRC" "uninstall --ci --workflows=doc-index-resolve exits 0"
  assert_file_not_exists ".github/scripts/doc-superpowers-steps/merge-doc-index.sh" "the driver goes with it"
  assert_true "doc-freshness-pr's step stays" test -x .github/scripts/doc-superpowers-steps/freshness-check.sh
  inst install --ci --workflows=doc-index-resolve
  echo "# edited" >> .github/scripts/doc-superpowers-steps/merge-doc-index.sh
  inst uninstall --ci --workflows=doc-index-resolve
  assert_file_exists ".github/scripts/doc-superpowers-steps/merge-doc-index.sh" "an edited driver copy is kept"
  assert_contains "$IOUT" "merge-doc-index.sh" "…and the uninstall says so"
  # tools install takes it by name; an unknown name is still refused.
  rm -f .github/scripts/doc-superpowers-steps/merge-doc-index.sh
  out=$("$BASH_BIN" "$SCRIPT_DIR/doc-tools.sh" tools install --step merge-doc-index.sh 2>&1) || rc=$?
  assert_eq "0" "$rc" "tools install --step merge-doc-index.sh exits 0 ($out)"
  assert_true "…and vendors the driver" cmp -s "$SCRIPT_DIR/merge-doc-index.sh" .github/scripts/doc-superpowers-steps/merge-doc-index.sh
  rc=0
  out=$("$BASH_BIN" "$SCRIPT_DIR/doc-tools.sh" tools install --step doc-tools.sh 2>&1) || rc=$?
  assert_eq "2" "$rc" "tools install --step doc-tools.sh (a script of scripts/ that is no companion) exits 2"
  teardown
}

test_install_ci_version_comes_from_doc_tools() {
  # install.sh:22 took the first "## vX.Y.Z" SUBSTRING of RELEASE-NOTES.md,
  # and under pipefail a file without one aborted the installer silently, so
  # its "unknown version" fallback was unreachable. The version is now
  # doc-tools.sh's one parse (tools version): the first release heading,
  # line-anchored and outside code fences.
  echo "test: install --ci — the substituted version is doc-tools.sh's; no RELEASE-NOTES.md falls back, never aborts"
  setup
  local root exit_code out
  root=$(harness_mktemp_d plugin)
  mkdir -p "$root/skills/doc-superpowers"
  cp "$SCRIPT_DIR/../skills/doc-superpowers/SKILL.md" "$root/skills/doc-superpowers/"
  cp -R "$SCRIPT_DIR" "$root/scripts"
  printf '%s\n' '# Release Notes' '' 'See ## v8.8.8 below.' '' '```md' '## v9.9.9 (example)' '```' '' \
    '## v1.2.3 (2026-01-01)' > "$root/RELEASE-NOTES.md"
  exit_code=0
  out=$("$BASH_BIN" "$root/scripts/hooks/install.sh" install --ci --workflows=doc-release 2>&1) || exit_code=$?
  assert_eq "0" "$exit_code" "install exits 0"
  assert_contains "$(cat .github/workflows/doc-release.yml 2>/dev/null)" 'DOC_SUPERPOWERS_VERSION: "v1.2.3"' \
    "the version is the first release heading at a line start, outside a fence"
  # The same fallback for the marketplace URL: this plugin copy has no
  # .claude-plugin/plugin.json, so no repository to fetch from.
  assert_contains "$(cat .github/workflows/doc-release.yml 2>/dev/null)" 'DOC_SUPERPOWERS_MARKETPLACE_URL: ""' \
    "a plugin.json naming no repository: an empty marketplace URL, never an abort"
  assert_eq "1" "$(grep -c 'WARN.*DOC_SUPERPOWERS_MARKETPLACE_URL' <<<"$out" || true)" "…one WARN about it"
  # doc-security-schedule reads the same URL, and fails each week without one.
  rm -rf .github .claude
  exit_code=0
  out=$("$BASH_BIN" "$root/scripts/hooks/install.sh" install --ci --workflows=doc-security-schedule 2>&1) || exit_code=$?
  assert_eq "0" "$exit_code" "doc-security-schedule from that copy: install exits 0"
  assert_contains "$(cat .github/workflows/doc-security-schedule.yml 2>/dev/null)" 'DOC_SUPERPOWERS_MARKETPLACE_URL: ""' \
    "…with an empty marketplace URL"
  assert_eq "1" "$(grep -c 'WARN.*DOC_SUPERPOWERS_MARKETPLACE_URL.*doc-security-schedule' <<<"$out" || true)" "…one WARN, naming doc-security-schedule"
  rm -rf .github .claude "$root/RELEASE-NOTES.md"
  exit_code=0
  out=$("$BASH_BIN" "$root/scripts/hooks/install.sh" install --ci --workflows=doc-release 2>&1) || exit_code=$?
  assert_eq "0" "$exit_code" "a plugin without RELEASE-NOTES.md still installs (the fallback is reachable)"
  assert_contains "$(cat .github/workflows/doc-release.yml 2>/dev/null)" 'DOC_SUPERPOWERS_VERSION: "vunknown"' \
    "…with the version unknown"
  assert_not_contains "$out" "ERROR" "…and no ERROR line in an install that succeeds"
  assert_eq "1" "$(grep -c 'WARN.*version' <<<"$out" || true)" "…one WARN about the version, where it is used"

  # Only rendering a template needs the version: status, uninstall and usage
  # never start doc-tools.sh for it (a log of every doc-tools.sh call proves
  # it), and so never warn about it.
  local log="$TEST_DIR/doc-tools-calls.log"
  mv "$root/scripts/doc-tools.sh" "$root/scripts/doc-tools.real.sh"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\nexec "%s" "%s" "$@"\n' \
    "$log" "$BASH_BIN" "$root/scripts/doc-tools.real.sh" > "$root/scripts/doc-tools.sh"
  : > "$log"
  out=$("$BASH_BIN" "$root/scripts/hooks/install.sh" status 2>&1) || true
  out="$out$("$BASH_BIN" "$root/scripts/hooks/install.sh" uninstall --ci 2>&1)" || true
  out="$out$("$BASH_BIN" "$root/scripts/hooks/install.sh" help 2>&1)" || true
  assert_eq "" "$(grep 'tools version' "$log" || true)" "status / uninstall / usage never look the version up"
  assert_not_contains "$out" "RELEASE-NOTES" "…and say nothing about it"
  exit_code=0
  "$BASH_BIN" "$root/scripts/hooks/install.sh" install --ci --workflows=doc-release >/dev/null 2>&1 || exit_code=$?
  assert_eq "1" "$(grep -c '^tools version$' "$log" || true)" "a CI install looks it up once (precondition: the log sees the call)"
  teardown
}

test_install_ci_helpers_false_still_wires_steps() {
  # Every --helpers=false install that is allowed (no doc-pr-release selected)
  # must leave every installed workflow with all the scripts it runs.
  echo "test: install --ci --helpers=false without doc-pr-release — every installed workflow is fully wired"
  local others="" wf exit_code
  for wf in "$HOOKS_DIR"/ci/doc-*.yml; do
    wf=$(basename "$wf" .yml)
    [ "$wf" = "doc-pr-release" ] && continue
    others="${others:+$others,}$wf"
  done
  for wf in doc-release "$others"; do
    setup
    exit_code=0
    "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows="$wf" --helpers=false >/dev/null 2>&1 || exit_code=$?
    assert_eq "0" "$exit_code" "install --workflows=$wf --helpers=false exits 0"
    _assert_installed_workflows_wired "--workflows=$wf --helpers=false"
    assert_true "--workflows=$wf --helpers=false: producer helpers not installed" test ! -d ".github/scripts/doc-pr-release"
    teardown
  done
}

test_install_ci_writes_state_file_on_first_install() {
  echo "test: install --ci writes .claude/doc-superpowers/installed.json (the default set + the choices)"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_exists ".claude/doc-superpowers/installed.json" "state file created"
  local f=.claude/doc-superpowers/installed.json
  assert_eq "doc-freshness-pr doc-freshness-schedule" \
    "$(jq -r '[.tiers.ci.workflows | to_entries[] | select(.value.state == "installed") | .key] | sort | join(" ")' "$f")" \
    "the two shell workflows (the default set) are recorded installed, nothing else"
  assert_eq "main|0 9 * * 1|false" "$(jq -r '.tiers.ci | "\(.base_branch)|\(.cron)|\(.ci_strict)"' "$f")" "the choices are recorded"
  assert_eq "null|null" "$(jq -r '.tiers.ci | "\(.tools)|\(.helpers)"' "$f")" "no write-only tools/helpers records"
  teardown
}

test_install_ci_bootstraps_state_from_filesystem() {
  echo "test: install --ci infers state from filesystem on first run (migration)"
  setup
  # Pre-install one workflow manually (simulate prior install w/o state file).
  mkdir -p .github/workflows
  sed -e "s|__BASE_BRANCH__|main|g" -e "s|__VERSION__|v2.0|g" \
      -e "s|__CRON_SCHEDULE__|0 9 * * 1|g" -e "s|__CI_STRICT__|0|g" \
      "$HOOKS_DIR/ci/doc-freshness-pr.yml" > .github/workflows/doc-freshness-pr.yml
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  # Bootstrap should have detected the pre-existing workflow.
  assert_file_exists ".claude/doc-superpowers/installed.json" "state file created"
  local state
  state=$(jq -r '.tiers.ci.workflows."doc-freshness-pr".state' .claude/doc-superpowers/installed.json)
  assert_eq "installed" "$state" "pre-existing workflow detected as installed"
  teardown
}

test_install_ci_malformed_state_file_falls_back_with_warn() {
  # The old fallback rebuilt the file from disk, so a merge-conflicted state
  # lost every "removed on purpose" record and the workflows came back.
  echo "test: install --ci refuses to overwrite an unparsable state file (nothing written)"
  setup
  mkdir -p .claude/doc-superpowers
  echo "{not valid json" > .claude/doc-superpowers/installed.json
  local before
  before=$(_fixture_snapshot)
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits 1"
  assert_contains "$output" "installed.json.corrupt" "says how to recover (move it aside)"
  assert_eq "{not valid json" "$(cat .claude/doc-superpowers/installed.json)" "the state file is untouched"
  assert_eq "$before" "$(_fixture_snapshot)" "nothing written"
  teardown
}

test_uninstall_install_cycle_respects_intentional_uninstall() {
  echo "test: uninstall --ci then install --ci keeps intentionally-removed workflows uninstalled"
  setup
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci >/dev/null 2>&1
  "$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --ci --workflows=doc-freshness-schedule >/dev/null 2>&1
  assert_file_not_exists ".github/workflows/doc-freshness-schedule.yml" "uninstall removed doc-freshness-schedule"
  # State should say intentional.
  local intentional
  intentional=$(jq -r '.tiers.ci.workflows."doc-freshness-schedule".intentional' .claude/doc-superpowers/installed.json)
  assert_eq "true" "$intentional" "marked intentional"
  # Now re-install — doc-freshness-schedule should stay GONE.
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "install exits 0"
  assert_file_not_exists ".github/workflows/doc-freshness-schedule.yml" "doc-freshness-schedule stays uninstalled"
  assert_contains "$output" "skipping doc-freshness-schedule.yml" "skip message shown"
  assert_contains "$output" "--workflows=doc-freshness-schedule" "override hint shown"
  # Other workflows should be re-installed.
  assert_file_exists ".github/workflows/doc-freshness-pr.yml" "other workflows present"
  teardown
}

test_uninstall_transient_then_install_reinstalls() {
  echo "test: uninstall --ci --transient lets next install --ci re-install"
  setup
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci >/dev/null 2>&1
  "$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --ci --workflows=doc-freshness-schedule --transient >/dev/null 2>&1
  local intentional
  intentional=$(jq -r '.tiers.ci.workflows."doc-freshness-schedule".intentional' .claude/doc-superpowers/installed.json)
  assert_eq "false" "$intentional" "marked transient"
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_exists ".github/workflows/doc-freshness-schedule.yml" "doc-freshness-schedule re-installed"
  assert_not_contains "$output" "skipping doc-freshness-schedule.yml" "no skip message"
  teardown
}

test_install_force_bypasses_intentional_uninstall() {
  echo "test: install --ci --force re-installs intentionally-uninstalled workflows"
  setup
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci >/dev/null 2>&1
  "$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --ci --workflows=doc-freshness-schedule >/dev/null 2>&1
  assert_file_not_exists ".github/workflows/doc-freshness-schedule.yml" "uninstall removed doc-freshness-schedule"
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --force 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_exists ".github/workflows/doc-freshness-schedule.yml" "doc-freshness-schedule re-installed via --force"
  assert_not_contains "$output" "skipping doc-freshness-schedule.yml" "no skip message with --force"
  teardown
}

test_install_explicit_workflows_overrides_state() {
  echo "test: install --ci --workflows=<name> beats state-respect (explicit > implicit)"
  setup
  "$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci >/dev/null 2>&1
  "$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --ci --workflows=doc-freshness-schedule >/dev/null 2>&1
  # Explicit re-add — should NOT skip even though state says intentional:uninstalled.
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --workflows=doc-freshness-schedule 2>&1)
  exit_code=$?
  set -e
  assert_eq "0" "$exit_code" "exits 0"
  assert_file_exists ".github/workflows/doc-freshness-schedule.yml" "doc-freshness-schedule re-installed via explicit --workflows"
  teardown
}

test_install_ci_helpers_invalid_value_errors() {
  echo "test: install --ci --helpers=garbage errors with clear message"
  setup
  set +e
  output=$("$BASH_BIN" "$HOOKS_DIR/install.sh" install --ci --helpers=garbage 2>&1)
  exit_code=$?
  set -e
  assert_eq "1" "$exit_code" "exits 1"
  assert_contains "$output" "--helpers must be" "clear error"
  teardown
}

# --- I-7: installer ownership, placement, integration, state -----------------
#
# The installer used to guess: any settings group mentioning "doc-superpowers"
# was its own; cwd was the top and .git a directory; the host hook was bash;
# every sibling of the skill dir was a plugin version; writes followed links;
# "installed" was all the state. Each test below pins the real rule.

# The Claude gate's entries in .claude/settings.local.json.
_gate_entries() {
  jq '[.hooks.PreToolUse[]?.hooks[]? | select((.command // "") | contains(".claude/hooks/doc-superpowers/pre-commit-gate.sh"))] | length' \
    .claude/settings.local.json
}

test_i7_claude_user_groups_survive() {
  echo "test: I-7 install/uninstall --claude own hook ENTRIES by exact path: user groups mentioning doc-superpowers survive byte-for-byte"
  setup
  local f=.claude/settings.local.json orig
  orig=$(harness_mktemp settings)
  mkdir -p .claude
  jq -n '{
    permissions: {allow: ["Read"]},
    hooks: {
      PreToolUse: [
        {matcher: "Bash", hooks: [{type: "command", command: "echo doc-superpowers-lint"}]},
        {matcher: "Edit", hooks: [{type: "prompt", prompt: "check the doc-superpowers docs"}]}
      ],
      Stop: [{matcher: "", hooks: [{type: "command", command: "notify \"doc-superpowers done\""}]}]
    }
  }' > "$f"
  cp "$f" "$orig"
  inst install --claude
  assert_eq "0" "$IRC" "install exits 0 (a type:prompt hook no longer crashes the merge)"
  assert_eq "$(jq -c '.hooks.PreToolUse[0:2]' "$orig")" "$(jq -c '.hooks.PreToolUse[0:2]' "$f")" "install: your PreToolUse groups are intact"
  assert_eq "$(jq -c '.hooks.Stop[0]' "$orig")" "$(jq -c '.hooks.Stop[0]' "$f")" "install: your Stop group is intact"
  assert_eq "1" "$(_gate_entries)" "install: one gate entry"
  inst install --claude
  assert_eq "1" "$(_gate_entries)" "re-install: still one gate entry"
  assert_eq "$(jq -c '.hooks.PreToolUse[0:2]' "$orig")" "$(jq -c '.hooks.PreToolUse[0:2]' "$f")" "re-install: your groups are intact"
  inst uninstall --claude
  assert_eq "0" "$IRC" "uninstall exits 0"
  assert_true "uninstall: the settings file is byte-identical to before the install" cmp -s "$orig" "$f"
  # An entry of yours put into the group the installer created is yours.
  inst install --claude
  jq '.hooks.PreToolUse |= map(if any(.hooks[]; (.command // "") | contains("doc-superpowers/pre-commit-gate.sh"))
        then .hooks += [{type: "command", command: "echo mine"}] else . end)' "$f" > "$f.new"
  mv "$f.new" "$f"
  inst uninstall --claude
  assert_contains "$(cat "$f")" "echo mine" "your entry inside the installer's group survives uninstall"
  assert_not_contains "$(cat "$f")" "doc-superpowers/pre-commit-gate.sh" "…while the installer's entries are gone"
  teardown
}

test_i7_claude_settings_edge_files() {
  echo "test: I-7 install --claude: a 0-byte settings file gets the hooks; an unreadable one is refused, nothing written"
  setup
  mkdir -p .claude
  : > .claude/settings.local.json
  inst install --claude
  assert_eq "0" "$IRC" "0-byte settings: exits 0"
  assert_eq "1" "$(_gate_entries 2>/dev/null || echo none)" "0-byte settings: the gate is registered (not an 'install' into an empty file)"
  teardown
  local body before
  for body in '{"hooks": ' '{"hooks": {"PreToolUse": {"not": "an array"}}}' '[1, 2]'; do
    setup
    mkdir -p .claude
    printf '%s\n' "$body" > .claude/settings.local.json
    before=$(_tree_state)
    inst install --claude
    assert_eq "1" "$IRC" "settings '$body': exits 1"
    assert_contains "$IOUT" "settings.local.json" "settings '$body': names the file"
    assert_eq "$before" "$(_tree_state)" "settings '$body': nothing written (no scripts, no exclude entry)"
    teardown
  done
}

test_i7_symlinked_write_targets_refused() {
  echo "test: I-7 a committed symlink at a write target (file, dangling, parent dir) makes install refuse; nothing written, nothing through the link"
  local spec link kind tier outside before seen t
  for spec in \
    ".claude|dir|--claude" \
    ".claude/hooks|dir|--claude" \
    ".claude/settings.local.json|file|--claude" \
    ".github|dir|--ci" \
    ".github/workflows|dir|--ci" \
    ".github/workflows/doc-freshness-pr.yml|file|--ci" \
    ".github/scripts/doc-tools.sh|dangling|--ci" \
    ".claude/doc-superpowers/installed.json|file|--ci" \
    ".gitattributes|file|--git" \
    ".githooks/pre-commit|file|--git"; do
    IFS='|' read -r link kind tier <<<"$spec"
    setup
    outside=$(harness_mktemp_d outside)
    mkdir -p "$outside/d"
    echo keep > "$outside/d/keep"
    echo "export PS1=mine" > "$outside/f"
    mkdir -p "$(dirname "$link")"
    case "$kind" in
      dir) ln -s "$outside/d" "$link" ;;
      file) ln -s "$outside/f" "$link" ;;
      dangling) ln -s "$outside/missing" "$link" ;;
    esac
    if [ "$link" = ".githooks/pre-commit" ]; then
      git config core.hooksPath .githooks
    fi
    git add -A && git commit -qm "a committed link"
    before=$(_tree_state)
    seen=$(find "$outside" | LC_ALL=C sort; cat "$outside/f" "$outside/d/keep")
    for t in "$tier" --all; do
      inst install "$t"
      assert_eq "1" "$IRC" "$link ($kind): install $t exits 1"
      assert_contains "$IOUT" "symbolic link" "$link ($kind): install $t says why"
      assert_eq "$before" "$(_tree_state)" "$link ($kind): install $t writes nothing in the repository"
      assert_eq "$seen" "$(find "$outside" | LC_ALL=C sort; cat "$outside/f" "$outside/d/keep")" \
        "$link ($kind): install $t writes nothing through the link"
    done
    teardown
  done
}

test_i7_uninstall_never_deletes_through_links() {
  echo "test: I-7 uninstall --ci refuses a symlinked .github/scripts (it would delete the link target's files)"
  setup
  inst install --ci
  local outside
  outside=$(harness_mktemp_d outside)
  cp .github/scripts/doc-tools.sh "$outside/doc-tools.sh"
  rm -rf .github/scripts
  ln -s "$outside" .github/scripts
  inst uninstall --ci
  assert_eq "1" "$IRC" "exits 1"
  assert_contains "$IOUT" "symbolic link" "says why"
  assert_file_exists "$outside/doc-tools.sh" "the file behind the link is not deleted"
  teardown
}

test_i7_integration_posix_host() {
  echo "test: I-7 integration into a #!/bin/sh hook: ours runs with git's arguments; its STRICT exit code stops the commit; yours still runs"
  local shell
  for shell in /bin/sh /bin/dash; do
    if [ ! -x "$shell" ]; then
      record_skip "integration under $shell (not installed)"
      continue
    fi
    indexed_fixture
    printf '#!%s\necho "host ran" >> "$(git rev-parse --git-dir)/host.log"\nexit 0\n' "$shell" > .git/hooks/pre-commit
    printf '#!%s\necho "host:$1:$2" >> "$(git rev-parse --git-dir)/host-msg.log"\n' "$shell" > .git/hooks/prepare-commit-msg
    chmod +x .git/hooks/pre-commit .git/hooks/prepare-commit-msg
    install_tiers --git
    # Ours, replaced by a probe that logs what the block hands it.
    printf '#!/bin/sh\necho "ours:$1:$2" >> "$(git rev-parse --git-dir)/ours-msg.log"\n' > .git/hooks/.doc-superpowers-prepare-commit-msg
    stage_stale_change
    run_hooked DOC_SUPERPOWERS_STRICT=1 -- git commit -qm x
    assert_eq "1" "$RUN_RC" "$shell host: the STRICT stale commit is blocked (our exit code propagates)"
    assert_contains "$RUN_ERR" "docs/architecture.md" "$shell host: our report reaches you (stderr kept)"
    assert_not_contains "$RUN_ERR" "not found" "$shell host: no bash-only syntax in the block"
    run_hooked -- git commit -qm y
    assert_eq "0" "$RUN_RC" "$shell host: the advisory commit goes through"
    assert_contains "$(cat .git/host.log 2>/dev/null)" "host ran" "$shell host: your pre-commit still runs"
    assert_contains "$(cat .git/ours-msg.log 2>/dev/null)" "COMMIT_EDITMSG:message" "$shell host: ours gets git's arguments"
    assert_contains "$(cat .git/host-msg.log 2>/dev/null)" "COMMIT_EDITMSG:message" "$shell host: yours still gets them"
    teardown
  done
}

test_i7_integration_exec_host() {
  echo "test: I-7 integration into a hook that ends in exec (the pre-commit framework's shape): ours runs first"
  indexed_fixture
  printf '#!/usr/bin/env bash\n# generated by a hook framework\nexec true "$@"\n' > .git/hooks/pre-commit
  chmod +x .git/hooks/pre-commit
  install_tiers --git
  stage_stale_change
  run_hooked DOC_SUPERPOWERS_STRICT=1 -- git commit -qm x
  assert_eq "1" "$RUN_RC" "the STRICT stale commit is blocked: the block runs before the exec"
  teardown
}

test_i7_integration_pre_push_stdin() {
  echo "test: I-7 integration into pre-push: ours and yours both get git's arguments and the ref lines on stdin"
  setup
  printf '#!/bin/sh\n{ echo "args:$1:$2"; cat; } > "$(git rev-parse --git-dir)/host-push.log"\n' > .git/hooks/pre-push
  chmod +x .git/hooks/pre-push
  install_tiers --git
  printf '#!/bin/sh\n{ echo "args:$1:$2"; cat; } > "$(git rev-parse --git-dir)/ours-push.log"\n' > .git/hooks/.doc-superpowers-pre-push
  local refs="refs/heads/main 1111111111111111111111111111111111111111 refs/heads/main 0000000000000000000000000000000000000000"
  printf '%s\n' "$refs" | PATH="$REAL_PATH" sh .git/hooks/pre-push origin /srv/remote.git >/dev/null 2>&1 || true
  assert_eq "args:origin:/srv/remote.git
$refs" "$(cat .git/ours-push.log 2>/dev/null)" "ours: the arguments and the ref lines"
  assert_eq "args:origin:/srv/remote.git
$refs" "$(cat .git/host-push.log 2>/dev/null)" "yours: the arguments and the same ref lines"
  teardown
}

test_i7_integration_once_and_exact_inverse() {
  echo "test: I-7 one block after the #! line (an early exit 0 gets none); re-install refreshes our copy; uninstall restores your hook byte-for-byte"
  setup
  local orig
  orig=$(harness_mktemp host)
  printf '#!/bin/sh\n[ -n "$SKIP_ME" ] && exit 0\necho host\nexit 0\n' > .git/hooks/post-merge
  chmod 750 .git/hooks/post-merge
  cp -p .git/hooks/post-merge "$orig"
  inst install --git
  assert_eq "1" "$(grep -c '^# doc-superpowers:begin' .git/hooks/post-merge)" "exactly one block"
  assert_eq "#!/bin/sh" "$(sed -n 1p .git/hooks/post-merge)" "your #! line stays first"
  assert_contains "$(sed -n 2p .git/hooks/post-merge)" "# doc-superpowers:begin" "the block comes right after it"
  echo "# tampered" >> .git/hooks/.doc-superpowers-post-merge
  inst install --git
  assert_eq "1" "$(grep -c '^# doc-superpowers:begin' .git/hooks/post-merge)" "re-install: still one block"
  assert_not_contains "$(cat .git/hooks/.doc-superpowers-post-merge)" "# tampered" "re-install refreshes our local copy"
  assert_contains "$(head -3 .git/hooks/.doc-superpowers-post-merge)" "doc-superpowers hook v1" "…with the current hook"
  inst uninstall --git
  assert_true "uninstall restores your hook byte-for-byte" cmp -s "$orig" .git/hooks/post-merge
  assert_eq "$(ls -l "$orig" | cut -c1-10)" "$(ls -l .git/hooks/post-merge | cut -c1-10)" "…and its mode"
  assert_file_not_exists ".git/hooks/.doc-superpowers-post-merge" "our local copy is removed"
  teardown
}

test_i7_integration_skips_non_shell_host() {
  echo "test: I-7 a hook of yours in another language is left alone (a shell block would break it)"
  setup
  local orig
  orig=$(harness_mktemp host)
  printf '#!/usr/bin/env python3\nimport sys\nsys.exit(0)\n' > .git/hooks/pre-commit
  chmod +x .git/hooks/pre-commit
  cp .git/hooks/pre-commit "$orig"
  inst install --git
  assert_eq "0" "$IRC" "exits 0"
  assert_true "your python hook is byte-identical" cmp -s "$orig" .git/hooks/pre-commit
  assert_contains "$IOUT" "not a shell script" "says why it was skipped"
  assert_file_not_exists ".git/hooks/.doc-superpowers-pre-commit" "no orphan local copy"
  teardown
}

test_i7_integration_upgrades_legacy_block() {
  echo "test: I-7 re-install replaces the pre-3.0 block (it dropped args and the exit code); uninstall leaves your original hook"
  setup
  local orig
  orig=$(harness_mktemp host)
  printf '#!/bin/bash\necho "existing"\nexit 0\n' > "$orig"
  # What the pre-3.0 installer made of it: its block before `exit 0`, and a blank line.
  printf '#!/bin/bash\necho "existing"\n# doc-superpowers:begin\nDOC_SP_HOOK="$(dirname "$0")/.doc-superpowers-pre-commit"\nif [[ -f "$DOC_SP_HOOK" ]]; then\n    bash "$DOC_SP_HOOK" 2>/dev/null || true\nfi\n# doc-superpowers:end\n\nexit 0\n' > .git/hooks/pre-commit
  chmod +x .git/hooks/pre-commit
  echo "old copy" > .git/hooks/.doc-superpowers-pre-commit
  inst install --git
  assert_eq "0" "$IRC" "exits 0"
  assert_eq "1" "$(grep -c '^# doc-superpowers:begin' .git/hooks/pre-commit)" "one block"
  assert_not_contains "$(cat .git/hooks/pre-commit)" '2>/dev/null || true' "the old block is gone"
  assert_contains "$(cat .git/hooks/pre-commit)" 'bash "$DOC_SP_HOOK" "$@" || exit $?' "the current block is in"
  assert_not_contains "$(cat .git/hooks/.doc-superpowers-pre-commit)" "old copy" "the local copy is refreshed"
  inst uninstall --git
  assert_true "uninstall leaves your hook as it was before any doc-superpowers install" cmp -s "$orig" .git/hooks/pre-commit
  teardown
}

test_i7_placement_linked_worktree() {
  echo "test: I-7 install from a linked worktree: hooks where git runs them (the common dir), files at the worktree's top"
  indexed_fixture
  git worktree add -q -b wt "$TEST_DIR/wt" >/dev/null 2>&1
  echo "wt/" >> .git/info/exclude
  cd "$TEST_DIR/wt" || return 1
  inst install --git --ci
  assert_eq "0" "$IRC" "exits 0"
  assert_file_exists "$TEST_DIR/.git/hooks/pre-commit" "pre-commit in the common hooks dir"
  assert_file_exists "$TEST_DIR/wt/.github/workflows/doc-freshness-pr.yml" "workflows at the worktree's top"
  assert_file_not_exists "$TEST_DIR/.github/workflows/doc-freshness-pr.yml" "…not in the main work tree"
  printf '.github/\n.gitattributes\n.claude/\n' >> "$TEST_DIR/.git/info/exclude"
  stage_stale_change
  run_hooked DOC_SUPERPOWERS_STRICT=1 -- git commit -qm x
  assert_eq "1" "$RUN_RC" "a commit in the worktree runs the installed hook (STRICT blocks it)"
  cd "$TEST_DIR" || return 1
  teardown
}

test_i7_placement_submodule() {
  echo "test: I-7 install from a submodule: hooks in its git dir (the superproject's .git/modules/<name>/hooks)"
  setup
  local src hd
  src=$(harness_mktemp_d subsrc)
  (cd "$src" && git init -q -b main && echo x > f && git add f && git commit -qm s) >/dev/null 2>&1
  git -c protocol.file.allow=always submodule add -q "$src" sub >/dev/null 2>&1
  git commit -qm "add sub"
  cd sub || return 1
  inst install --git
  assert_eq "0" "$IRC" "exits 0"
  hd=$(git rev-parse --git-path hooks)
  assert_file_exists "$hd/pre-commit" "pre-commit where git runs the submodule's hooks"
  assert_contains "$hd" "modules/sub" "…the superproject's .git/modules/sub/hooks"
  cd "$TEST_DIR" || return 1
  teardown
}

test_i7_placement_subdirectory() {
  echo "test: I-7 install --all from a subdirectory writes at the repository top"
  setup
  cd src || return 1
  inst install --all
  cd "$TEST_DIR" || return 1
  assert_eq "0" "$IRC" "exits 0"
  assert_file_exists ".github/workflows/doc-freshness-pr.yml" "workflows at the top"
  assert_file_exists ".claude/settings.local.json" "Claude settings at the top"
  assert_file_exists ".git/hooks/pre-commit" "git hooks where git runs them"
  assert_true "nothing written under src/" test ! -e src/.github -a ! -e src/.claude -a ! -e src/.gitattributes
  teardown
}

test_i7_hooks_path_scope() {
  echo "test: I-7 a global core.hooksPath is refused (it is every repository's hooks dir); a local '~/…' one is expanded"
  setup
  local g before
  g=$(harness_mktemp_d global)
  mkdir -p "$g/hooks"
  printf '[core]\n\thooksPath = %s\n' "$g/hooks" > "$g/config"
  before=$(_tree_state)
  export GIT_CONFIG_GLOBAL="$g/config"
  inst install --git
  local rc="$IRC" out="$IOUT"
  inst status
  local status_out="$IOUT"
  export GIT_CONFIG_GLOBAL=/dev/null
  assert_eq "1" "$rc" "install --git exits 1"
  assert_contains "$out" "core.hooksPath" "names core.hooksPath"
  assert_contains "$out" "global" "…and its scope"
  assert_eq "" "$(ls -A "$g/hooks")" "the global hooks dir stays empty"
  assert_eq "$before" "$(_tree_state)" "nothing written (no .gitattributes, no merge driver)"
  assert_contains "$status_out" "global" "status says the hooks dir is a global one"
  git config core.hooksPath '~/myhooks'
  inst install --git
  assert_eq "0" "$IRC" "local '~/myhooks': exits 0"
  assert_file_exists "$HOME/myhooks/pre-commit" "…installed in \$HOME/myhooks, where git runs it"
  assert_true "…no literal '~' directory" test ! -e "./~"
  teardown
}

test_i7_doc_tools_resolution_plugin_cache() {
  echo "test: I-7 hooks of a plugin-cache install (path with a space) run the newest version-named sibling's doc-tools.sh, never another sibling"
  indexed_fixture
  local cache sent v
  cache="$(harness_mktemp_d cache)/plugin cache/doc-superpowers"
  plugin_copy "$cache/1.0.0"
  sent=$(harness_mktemp sentinel)
  mkdir -p "$cache/zzz/scripts"
  printf '#!/bin/sh\necho zzz >> "%s"\nexit 0\n' "$sent" > "$cache/zzz/scripts/doc-tools.sh"
  chmod +x "$cache/zzz/scripts/doc-tools.sh"
  inst --from "$cache/1.0.0/scripts/hooks/install.sh" install --git
  assert_eq "0" "$IRC" "install exits 0"
  printf '.gitattributes\n' >> .git/info/exclude
  stage_stale_change
  run_hooked DOC_TOOLS= DOC_SUPERPOWERS_STRICT=1 -- git commit -qm x
  assert_eq "1" "$RUN_RC" "the hook found 1.0.0's doc-tools.sh (a path with spaces) and blocked the stale commit"
  assert_eq "" "$(cat "$sent")" "the non-version sibling 'zzz' never ran"
  for v in 1.9.0 1.10.0; do
    mkdir -p "$cache/$v/scripts"
    printf '#!/bin/sh\necho %s >> "%s"\nexit 0\n' "$v" "$sent" > "$cache/$v/scripts/doc-tools.sh"
    chmod +x "$cache/$v/scripts/doc-tools.sh"
  done
  run_hooked DOC_TOOLS= -- git commit -qm y
  assert_eq "1.10.0" "$(cat "$sent")" "a plugin update is picked up in numeric order (1.10.0 > 1.9.0), no re-install"
  teardown
}

test_i7_doc_tools_resolution_checkout() {
  echo "test: I-7 hooks of a checkout install run its own doc-tools.sh (path quoted), never a version-named sibling"
  indexed_fixture
  local root sent
  root="$(harness_mktemp_d co)/my checkout"
  plugin_copy "$root/doc superpowers"
  sent=$(harness_mktemp sentinel)
  mkdir -p "$root/9.9.9/scripts"
  printf '#!/bin/sh\necho 9.9.9 >> "%s"\nexit 0\n' "$sent" > "$root/9.9.9/scripts/doc-tools.sh"
  chmod +x "$root/9.9.9/scripts/doc-tools.sh"
  inst --from "$root/doc superpowers/scripts/hooks/install.sh" install --git
  assert_eq "0" "$IRC" "install exits 0"
  printf '.gitattributes\n' >> .git/info/exclude
  stage_stale_change
  run_hooked DOC_TOOLS= DOC_SUPERPOWERS_STRICT=1 -- git commit -qm x
  assert_eq "1" "$RUN_RC" "the pinned path (with spaces) resolves and the stale commit is blocked"
  assert_eq "" "$(cat "$sent")" "the sibling 9.9.9 never ran"
  teardown
}

test_i7_ci_values_validated() {
  echo "test: I-7 install --ci rejects a --base-branch / --cron that would corrupt a workflow; nothing written"
  setup
  local before
  before=$(_tree_state)
  _bad_ci() {
    inst install --ci "$@"
    assert_eq "1" "$IRC" "install --ci $*: exits 1"
    assert_eq "$before" "$(_tree_state)" "install --ci $*: nothing written"
  }
  _bad_ci --base-branch 'a|b'
  _bad_ci --base-branch "a'b"
  _bad_ci --base-branch 'a..b'
  _bad_ci --base-branch 'x]'
  _bad_ci --cron '0|9 * * * *'
  _bad_ci --cron '0 9 * *'
  _bad_ci --cron "0 9 * * 1'"
  assert_contains "$IOUT" "--cron" "the message names the option"
  teardown
}

# The rendered workflows and the state file, by content.
_ci_snapshot() {
  local f
  for f in .github/workflows/*.yml .claude/doc-superpowers/installed.json; do
    [ -f "$f" ] && printf '%s %s\n' "$f" "$(cksum < "$f")"
  done
}

test_i7_plain_reinstall_reproduces_choices() {
  echo "test: I-7 a plain 'install --ci' reproduces the recorded choices (strict, branch, cron, workflow set); no file churn"
  setup
  inst install --ci --ci-strict --base-branch develop --cron '0 6 * * 1' --workflows=doc-freshness-pr,doc-freshness-schedule,doc-release
  assert_eq "0" "$IRC" "first install exits 0"
  local snap
  snap=$(_ci_snapshot)
  inst install --ci
  assert_eq "0" "$IRC" "plain re-install exits 0"
  assert_contains "$(cat .github/workflows/doc-freshness-pr.yml)" 'DOC_SUPERPOWERS_STRICT: "1"' "strict kept"
  assert_contains "$(cat .github/workflows/doc-freshness-pr.yml)" "branches: [develop]" "base branch kept"
  assert_contains "$(cat .github/workflows/doc-freshness-schedule.yml)" "0 6 * * 1" "cron kept"
  assert_file_exists ".github/workflows/doc-release.yml" "the opted-in AI workflow is kept"
  assert_eq "doc-freshness-pr.yml doc-freshness-schedule.yml doc-release.yml" \
    "$(cd .github/workflows && printf '%s ' *.yml | sed 's/ $//')" "exactly the recorded set (nothing added)"
  assert_eq "$snap" "$(_ci_snapshot)" "workflows and state file byte-identical (no timestamp rewrite)"
  local f=.claude/doc-superpowers/installed.json
  assert_eq "develop|0 6 * * 1|true" "$(jq -r '.tiers.ci | "\(.base_branch)|\(.cron)|\(.ci_strict)"' "$f")" "the choices are recorded"
  inst install --ci --ci-strict=false
  assert_contains "$(cat .github/workflows/doc-freshness-pr.yml)" 'DOC_SUPERPOWERS_STRICT: "0"' "--ci-strict=false changes the recorded choice"
  teardown
}

test_i7_legacy_install_choices_inferred() {
  echo "test: I-7 upgrading a pre-3.0 install (state without choices): the rendered workflows' choices are kept"
  setup
  mkdir -p .github/workflows .claude/doc-superpowers
  sed -e 's|__BASE_BRANCH__|develop|g' -e 's|__CI_STRICT__|1|g' "$HOOKS_DIR/ci/doc-freshness-pr.yml" > .github/workflows/doc-freshness-pr.yml
  sed -e "s|__CRON_SCHEDULE__|0 5 * * 2|g" "$HOOKS_DIR/ci/doc-freshness-schedule.yml" > .github/workflows/doc-freshness-schedule.yml
  printf '%s\n' '{"schema_version": 1, "tiers": {"ci": {"workflows": {"doc-freshness-pr": {"state": "installed", "installed_at": "2025-01-01T00:00:00Z"}, "doc-freshness-schedule": {"state": "installed", "installed_at": "2025-01-01T00:00:00Z"}}, "tools": {"state": "installed"}}}}' \
    > .claude/doc-superpowers/installed.json
  inst install --ci
  assert_eq "0" "$IRC" "exits 0"
  assert_contains "$(cat .github/workflows/doc-freshness-pr.yml)" 'DOC_SUPERPOWERS_STRICT: "1"' "strict kept (read from the installed workflow)"
  assert_contains "$(cat .github/workflows/doc-freshness-pr.yml)" "branches: [develop]" "base branch kept"
  assert_contains "$(cat .github/workflows/doc-freshness-schedule.yml)" "0 5 * * 2" "cron kept"
  assert_eq "doc-freshness-pr.yml doc-freshness-schedule.yml" \
    "$(cd .github/workflows && printf '%s ' *.yml | sed 's/ $//')" "the installed set is kept"
  local f=.claude/doc-superpowers/installed.json
  assert_eq "develop|0 5 * * 2|true|2025-01-01T00:00:00Z|null" \
    "$(jq -r '.tiers.ci | "\(.base_branch)|\(.cron)|\(.ci_strict)|\(.workflows["doc-freshness-pr"].installed_at)|\(.tools)"' "$f")" \
    "the choices are now recorded; installed_at kept; the write-only tools record dropped"
  teardown
}

test_i7_uninstall_unknown_workflow_fails() {
  echo "test: I-7 uninstall --ci --workflows=<typo> exits non-zero and changes nothing"
  setup
  inst install --ci
  local before
  before=$(_tree_state)
  inst uninstall --ci --workflows=doc-freshnes-pr
  assert_eq "1" "$IRC" "exits 1"
  assert_contains "$IOUT" "unknown workflow name: doc-freshnes-pr" "names the typo"
  assert_eq "$before" "$(_tree_state)" "nothing changed"
  teardown
}

test_i7_install_uninstall_leaves_no_residue() {
  echo "test: I-7 install --all then uninstall --all leaves nothing behind but the state file"
  setup
  local before after
  before=$(_tree_state)
  inst install --all
  assert_eq "0" "$IRC" "install --all exits 0"
  inst uninstall --all
  assert_eq "0" "$IRC" "uninstall --all exits 0"
  after=$(_tree_state | grep -v -e '^\./\.claude/$' -e '^\./\.claude/doc-superpowers/$' -e '^\./\.claude/doc-superpowers/installed\.json ')
  assert_eq "$before" "$after" "work tree, hooks, info/exclude and git config are as before"
  assert_file_exists ".claude/doc-superpowers/installed.json" "the state file stays (it records the removal)"
  # doc-pr-release ships RELEASE-NOTES.next/README.md with its helpers; an
  # unmodified one, alone there, goes with them.
  inst install --all --workflows=doc-pr-release
  assert_eq "0" "$IRC" "install --all --workflows=doc-pr-release exits 0"
  assert_file_exists "RELEASE-NOTES.next/README.md" "…ships RELEASE-NOTES.next/README.md"
  inst uninstall --all
  assert_eq "0" "$IRC" "uninstall --all exits 0"
  after=$(_tree_state | grep -v -e '^\./\.claude/$' -e '^\./\.claude/doc-superpowers/$' -e '^\./\.claude/doc-superpowers/installed\.json ')
  assert_eq "$before" "$after" "with doc-pr-release too: nothing left but the state file (RELEASE-NOTES.next/ included)"
  teardown
}

test_i7_default_ci_set_and_help() {
  echo "test: I-7 install --ci defaults to the two shell workflows; help lists every hook and workflow"
  setup
  inst install --ci
  assert_eq "0" "$IRC" "exits 0"
  assert_eq "doc-freshness-pr.yml doc-freshness-schedule.yml" \
    "$(cd .github/workflows && printf '%s ' *.yml | sed 's/ $//')" "the two shell workflows, no AI template"
  inst help
  assert_eq "0" "$IRC" "help exits 0"
  local n
  for n in pre-commit post-merge post-checkout prepare-commit-msg pre-push pre-commit-gate post-commit-sync session-summary \
    $(cd "$HOOKS_DIR/ci" && for w in *.yml; do printf '%s ' "${w%.yml}"; done); do
    assert_contains "$IOUT" "$n" "help lists $n"
  done
  teardown
}

test_i7_flags_outside_scope_exit_2() {
  echo "test: I-7 a flag outside the command's scope exits 2 and changes nothing"
  setup
  inst install --ci
  local before args
  before=$(_tree_state)
  for args in "status --ci --workflows=bogus" "status --force" "uninstall --ci --helpers=false" "uninstall --ci --force" \
    "uninstall --git --transient" "install --git --transient" "install --git --base-branch=dev" "install --claude --ci-strict"; do
    # shellcheck disable=SC2086  # intentional word-splitting of the flag set
    inst $args
    assert_eq "2" "$IRC" "$args: exits 2"
    assert_eq "$before" "$(_tree_state)" "$args: nothing changed"
  done
  teardown
}

test_i7_workflows_csv_edges() {
  echo "test: I-7 --workflows=, and --workflows= are errors; a repeated name installs once"
  setup
  local before
  before=$(_tree_state)
  inst install --ci --workflows=,
  assert_eq "1" "$IRC" "--workflows=, exits 1"
  assert_contains "$IOUT" "names no workflow" "…and says so"
  inst install --ci --workflows=
  assert_eq "1" "$IRC" "--workflows= exits 1"
  assert_eq "$before" "$(_tree_state)" "nothing written"
  inst install --ci --workflows=doc-freshness-pr,doc-freshness-pr
  assert_eq "0" "$IRC" "a repeated name: exits 0"
  assert_contains "$IOUT" "1 installed" "…and installs it once"
  teardown
}

test_i7_unreadable_state_refused_and_recovery() {
  echo "test: I-7 an unreadable state file is never overwritten; status warns once; moved aside, nothing absent on disk is installed"
  setup
  inst install --ci --workflows=doc-freshness-pr
  local f=.claude/doc-superpowers/installed.json before
  printf '<<<<<<< ours\n{}\n=======\n{"x": 1}\n>>>>>>> theirs\n' > "$f"
  before=$(_tree_state)
  inst install --ci
  assert_eq "1" "$IRC" "install: exits 1"
  inst uninstall --ci
  assert_eq "1" "$IRC" "uninstall: exits 1"
  assert_eq "$before" "$(_tree_state)" "install / uninstall wrote nothing"
  inst status
  assert_eq "0" "$IRC" "status exits 0"
  assert_eq "1" "$(grep -c 'installed.json' <<<"$IOUT")" "status warns once"
  printf '{"tiers": 5}\n' > "$f"
  inst install --ci
  assert_eq "1" "$IRC" "valid JSON of the wrong shape: install exits 1"
  inst status
  assert_eq "0" "$IRC" "…status still exits 0"
  mv "$f" "$f.corrupt"
  inst install --ci
  assert_eq "0" "$IRC" "moved aside: install exits 0"
  assert_file_exists ".github/workflows/doc-freshness-pr.yml" "…the workflow on disk is refreshed"
  assert_file_not_exists ".github/workflows/doc-freshness-schedule.yml" "…nothing absent on disk is installed"
  assert_eq "installed" "$(jq -r '.tiers.ci.workflows["doc-freshness-pr"].state' "$f")" "…the state is rebuilt from disk"
  teardown
}

test_i7_uninstall_without_workflows_dir() {
  echo "test: I-7 uninstall --ci with no .github/workflows/ still removes the vendored tool"
  setup
  inst install --ci --workflows=none
  rm -rf .github/workflows
  inst uninstall --ci
  assert_eq "0" "$IRC" "exits 0"
  assert_file_not_exists ".github/scripts/doc-tools.sh" "the vendored doc-tools.sh is removed"
  teardown
}

test_i7_state_reconciled_with_disk() {
  echo "test: I-7 a managed workflow on disk is installed, whatever the state says: status shows it, a plain install refreshes it"
  setup
  inst install --ci --ci-strict
  inst uninstall --ci --workflows=doc-freshness-pr
  sed -e 's|__BASE_BRANCH__|main|g' -e 's|__CI_STRICT__|0|g' "$HOOKS_DIR/ci/doc-freshness-pr.yml" > .github/workflows/doc-freshness-pr.yml
  inst status
  assert_contains "$(grep 'doc-freshness-pr.yml' <<<"$IOUT")" "installed" "status: installed"
  assert_not_contains "$(grep 'doc-freshness-pr.yml' <<<"$IOUT")" "uninstalled" "…not 'uninstalled'"
  inst install --ci
  assert_eq "0" "$IRC" "install exits 0"
  assert_contains "$(cat .github/workflows/doc-freshness-pr.yml)" 'DOC_SUPERPOWERS_STRICT: "1"' "refreshed with the recorded choices"
  assert_eq "installed" "$(jq -r '.tiers.ci.workflows["doc-freshness-pr"].state' .claude/doc-superpowers/installed.json)" "state reconciled"
  teardown
}

test_i7_claude_tier_is_per_user() {
  echo "test: I-7 the Claude tier is per-user: its files are git-excluded (info/exclude), its commands use \$CLAUDE_PROJECT_DIR"
  setup
  local orig
  orig=$(harness_mktemp exclude)
  cp .git/info/exclude "$orig"
  inst install --claude
  assert_eq "0" "$IRC" "exits 0"
  assert_contains "$(cat .git/info/exclude)" ".claude/settings.local.json" "settings.local.json is excluded"
  assert_contains "$(cat .git/info/exclude)" ".claude/hooks/doc-superpowers/" "the hook scripts are excluded"
  assert_eq "" "$(git status --porcelain --untracked-files=all -- .claude)" "nothing under .claude/ is offered to git add"
  assert_contains "$(registered_cmd PreToolUse pre-commit-gate)" '"$CLAUDE_PROJECT_DIR"/.claude/hooks/doc-superpowers/pre-commit-gate.sh' "commands use \$CLAUDE_PROJECT_DIR"
  inst uninstall --claude
  assert_true "uninstall restores info/exclude byte-for-byte" cmp -s "$orig" .git/info/exclude
  # An exclude entry cannot hide a tracked file: the installer says so.
  mkdir -p .claude
  echo '{}' > .claude/settings.local.json
  git add .claude/settings.local.json && git commit -qm "tracked settings"
  inst install --claude
  assert_contains "$IOUT" "tracked by git" "a tracked settings.local.json is reported (untrack it to stay per-user)"
  assert_contains "$IOUT" "git rm -r --cached" "…with the command that untracks it"
  teardown
}

test_i7_claude_hooks_run_from_path_with_spaces() {
  echo "test: I-7 the registered Claude commands work in a project whose path has spaces"
  setup
  local p="$TEST_DIR/my project"
  mkdir -p "$p/docs" "$p/src"
  cd "$p" || return 1
  git init -q -b main
  echo "# A" > docs/architecture.md
  echo "x" > src/index.js
  git add -A && git commit -qm init
  echo "docs/architecture.md:src/:architecture" | "$DOC_TOOLS" build-index >/dev/null 2>&1
  "$DOC_TOOLS" update-index docs/architecture.md >/dev/null 2>&1
  git add docs/.doc-index.json && git commit -qm index
  inst install --claude
  assert_eq "0" "$IRC" "install exits 0"
  stage_stale_change
  local cmd
  cmd=$(registered_cmd PreToolUse pre-commit-gate)
  RUN_STDIN=$(harness_mktemp payload)
  pretool_json 'git commit -m x' > "$RUN_STDIN"
  run_hooked CLAUDE_PROJECT_DIR="$p" DOC_SUPERPOWERS_STRICT=1 -- sh -c "$cmd"
  RUN_STDIN=/dev/null
  assert_eq "2" "$RUN_RC" "the gate ran from '$p' and blocked the stale commit"
  cd "$TEST_DIR" || return 1
  teardown
}

test_i7_gate_probe_agrees_with_integration_block() {
  echo "test: I-7 the Claude gate counts the git pre-commit as checking only when it is ours or holds the current block + its copy"
  hooked_fixture
  echo "changed" > src/index.js
  local ours ctx
  ours=$(harness_mktemp ours)
  mv .git/hooks/pre-commit "$ours"
  printf '#!/bin/sh\n# see the doc-superpowers docs\nexit 0\n' > .git/hooks/pre-commit
  chmod +x .git/hooks/pre-commit
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -am x')"
  assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "no doc-superpowers git pre-commit hook" "a hook that only mentions doc-superpowers checks nothing"
  printf '#!/bin/bash\n# doc-superpowers:begin\nDOC_SP_HOOK="$(dirname "$0")/.doc-superpowers-pre-commit"\nif [[ -f "$DOC_SP_HOOK" ]]; then\n    bash "$DOC_SP_HOOK" 2>/dev/null || true\nfi\n# doc-superpowers:end\nexit 0\n' > .git/hooks/pre-commit
  cp "$ours" .git/hooks/.doc-superpowers-pre-commit
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -am x')"
  assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "no doc-superpowers git pre-commit hook" "the pre-3.0 block (it dropped the exit code) does not count"
  printf '#!/bin/sh\nexit 0\n' > .git/hooks/pre-commit
  rm -f .git/hooks/.doc-superpowers-pre-commit
  inst install --git
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -am x')"
  ctx=$(out_field .hookSpecificOutput.additionalContext)
  assert_contains "$ctx" "The doc-superpowers git pre-commit hook checks the staged tree" "the current block counts"
  teardown
}

test_i7_ci_vendoring_through_tools() {
  echo "test: I-7 install --ci vendors through doc-tools.sh tools (exec bits restored); uninstall keeps an edited helper and says so"
  setup
  inst install --ci --workflows=doc-release
  chmod -x .github/scripts/doc-tools.sh .github/scripts/doc-superpowers-steps/precheck.sh
  inst install --ci
  assert_true "doc-tools.sh is executable again" test -x .github/scripts/doc-tools.sh
  assert_true "precheck.sh is executable again" test -x .github/scripts/doc-superpowers-steps/precheck.sh
  echo "# a local edit" >> .github/scripts/doc-superpowers-steps/precheck.sh
  inst uninstall --ci
  assert_eq "0" "$IRC" "uninstall exits 0"
  assert_contains "$IOUT" "Kept" "it reports the file it kept"
  assert_file_exists ".github/scripts/doc-superpowers-steps/precheck.sh" "the edited helper is kept"
  assert_file_not_exists ".github/scripts/doc-tools.sh" "the unmodified tool is removed"
  teardown
}

test_i7_gitattributes_owned_block() {
  echo "test: I-7 .gitattributes: only the marked block is the installer's (your own merge=doc-index line survives uninstall)"
  setup
  local orig
  orig=$(harness_mktemp attrs)
  printf '*.png binary\ndocs/.doc-index.json merge=doc-index\n' > .gitattributes
  cp .gitattributes "$orig"
  inst install --git
  assert_eq "1" "$(grep -c '^# doc-superpowers:begin' .gitattributes)" "the marked block is added"
  inst uninstall --git
  assert_true "uninstall leaves your .gitattributes byte-for-byte" cmp -s "$orig" .gitattributes
  printf '*.png binary\n\n# doc-superpowers: auto-resolve doc-index.json merge conflicts\ndocs/.doc-index.json merge=doc-index\n' > .gitattributes
  inst install --git
  assert_eq "1" "$(grep -c '^# doc-superpowers:begin' .gitattributes)" "the pre-3.0 lines become the marked block"
  assert_not_contains "$(cat .gitattributes)" "auto-resolve doc-index.json" "…the old comment is gone"
  inst uninstall --git
  assert_eq "*.png binary" "$(cat .gitattributes)" "uninstall leaves only your line"
  teardown
}

test_i7_reinstall_reregisters_merge_driver() {
  echo "test: I-7 re-install --git replaces a pre-3.0 merge-driver registration; uninstall leaves no config section"
  setup
  inst install --git
  git config --local merge.doc-index.driver "/old/pinned/merge-doc-index.sh %O %A %B"
  inst install --git
  assert_contains "$(git config --local --get merge.doc-index.driver)" "t='" "re-registered in the resolve-at-merge-time form"
  inst uninstall --git
  assert_eq "0" "$(grep -c 'doc-index' .git/config)" "no merge.doc-index section left in .git/config"
  teardown
}

test_i7_helpers_false_is_state_aware() {
  echo "test: I-7 --helpers=false is refused while doc-pr-release is (or stays) installed, allowed once it was removed on purpose"
  setup
  inst install --ci --workflows=doc-pr-release
  local before
  before=$(_tree_state)
  inst install --ci --workflows=doc-release --helpers=false
  assert_eq "1" "$IRC" "doc-pr-release on disk: exits 1"
  assert_contains "$IOUT" "doc-pr-release" "…names it"
  assert_eq "$before" "$(_tree_state)" "…nothing written"
  inst uninstall --ci --workflows=doc-pr-release
  inst install --ci --workflows=all --helpers=false
  assert_eq "0" "$IRC" "doc-pr-release removed on purpose: --workflows=all --helpers=false exits 0"
  assert_file_not_exists ".github/workflows/doc-pr-release.yml" "…doc-pr-release stays removed"
  assert_true "…and its producer helpers are not installed" test ! -d .github/scripts/doc-pr-release
  teardown
}

echo ""
echo "=== Installer ==="
test_harness_ignores_global_hooks_path
test_install_git_creates_hooks
test_install_git_preserves_existing_hook
test_install_git_overwrites_own_hook
test_uninstall_git_removes_hooks
test_uninstall_git_preserves_foreign_hooks
test_uninstall_git_removes_integrated_hooks
test_install_git_registers_merge_driver
test_uninstall_git_removes_merge_driver
test_status_reports_merge_driver
test_status_warns_stale_merge_driver_path
test_install_claude_creates_settings
test_install_claude_preserves_existing
test_uninstall_claude_removes_hooks
test_install_ci_creates_workflows
test_install_ci_with_custom_base_branch
test_install_ci_with_custom_cron
test_install_ci_strict_enables_strict
test_install_ci_default_strict_disabled
test_install_ci_creates_claude_powered_workflows
test_install_ci_claude_workflows_have_marker
test_install_ci_claude_workflows_reference_api_key
test_install_ci_api_key_message
test_install_ci_vendors_doc_tools
test_uninstall_ci_removes_claude_workflows
test_uninstall_ci_removes_vendored_doc_tools
test_uninstall_no_flags_non_tty_fails
test_status_reports_installed
test_status_reports_not_installed
test_install_all_installs_git_and_claude_and_ci
test_install_no_git_dir
test_no_args_prints_usage
test_install_git_core_hookspath
test_install_git_core_hookspath_creates_dir
test_install_git_githooks_dir
test_install_git_idempotent
test_integration_does_not_terminate_parent
test_base_branch_missing_value
test_cron_missing_value

echo ""
echo "=== Granular install --ci (v2.12.0+) ==="
test_install_ci_workflows_csv_installs_subset_only
test_install_ci_workflows_none_skips_all_but_vendors_tools
test_uninstall_ci_workflows_none_keeps_workflows
test_install_ci_workflows_bogus_errors_with_valid_set
test_install_ci_helpers_false_refuses_doc_pr_release
test_install_ci_ships_step_scripts_with_workflow
test_install_ci_every_referenced_helper_is_installed
test_ci_publish_template_vendors_ledger
test_ci_claims_templates_vendor_ledger
test_ci_workflows_all_skips_publish_without_ledger
test_install_help_groups_publish_as_shell_optin
test_ci_index_resolve_is_opt_in_by_name
test_ci_resolve_test_workflow_choice
test_ci_resolve_test_pr_input_choice
test_ci_resolve_pr_runs_choice
test_ci_coverage_strict_choice
test_ci_coverage_strict_legacy_inferred
test_install_help_lists_index_resolve_as_shell_optin
test_install_ci_helpers_false_still_wires_steps
test_install_ci_version_comes_from_doc_tools
test_install_ci_writes_state_file_on_first_install
test_install_ci_bootstraps_state_from_filesystem
test_install_ci_malformed_state_file_falls_back_with_warn
test_uninstall_install_cycle_respects_intentional_uninstall
test_uninstall_transient_then_install_reinstalls
test_install_force_bypasses_intentional_uninstall
test_install_explicit_workflows_overrides_state
test_install_ci_helpers_invalid_value_errors

echo ""
echo "=== Installer: ownership, placement, integration, state (I-7) ==="
test_i7_claude_user_groups_survive
test_i7_claude_settings_edge_files
test_i7_symlinked_write_targets_refused
test_i7_uninstall_never_deletes_through_links
test_i7_integration_posix_host
test_i7_integration_exec_host
test_i7_integration_pre_push_stdin
test_i7_integration_once_and_exact_inverse
test_i7_integration_skips_non_shell_host
test_i7_integration_upgrades_legacy_block
test_i7_placement_linked_worktree
test_i7_placement_submodule
test_i7_placement_subdirectory
test_i7_hooks_path_scope
test_i7_doc_tools_resolution_plugin_cache
test_i7_doc_tools_resolution_checkout
test_i7_ci_values_validated
test_i7_plain_reinstall_reproduces_choices
test_i7_legacy_install_choices_inferred
test_i7_uninstall_unknown_workflow_fails
test_i7_install_uninstall_leaves_no_residue
test_i7_default_ci_set_and_help
test_i7_flags_outside_scope_exit_2
test_i7_workflows_csv_edges
test_i7_unreadable_state_refused_and_recovery
test_i7_uninstall_without_workflows_dir
test_i7_state_reconciled_with_disk
test_i7_claude_tier_is_per_user
test_i7_claude_hooks_run_from_path_with_spaces
test_i7_gate_probe_agrees_with_integration_block
test_i7_ci_vendoring_through_tools
test_i7_gitattributes_owned_block
test_i7_reinstall_reregisters_merge_driver
test_i7_helpers_false_is_state_aware


# --- I-8: CI templates — the retired doc-index-update, step scripts ----------
#
# doc-index-update.yml re-verified every doc edited on the base branch without
# anyone reading it, and failed every run. It is retired: no template, no
# default, no --workflows name; an install the installer owns is removed on
# upgrade (ownership = the workflow marker, the rule for every managed
# workflow); one it cannot show it owns is kept and reported.

# A pre-3.0 install's doc-index-update.yml (its marker makes it ours) and its
# state entry, next to the current install.
_plant_retired_index_update() {
  printf '%s\n' '# doc-superpowers workflow v1' '# Auto-update doc index after docs change on main' \
    '# Installed by doc-superpowers hooks installer' '' 'name: Doc Index Update' 'on:' '  push:' '    branches: [main]' \
    > .github/workflows/doc-index-update.yml
  local f=.claude/doc-superpowers/installed.json tmp
  tmp=$(jq '.tiers.ci.workflows["doc-index-update"] = {state: "installed", installed_at: "2025-01-01T00:00:00Z"}' "$f")
  printf '%s\n' "$tmp" > "$f"
}

test_i8_doc_index_update_retired() {
  echo "test: I-8 doc-index-update is retired: no template, not in the default set, the help or --workflows"
  setup
  assert_file_not_exists "$HOOKS_DIR/ci/doc-index-update.yml" "the template is gone"
  inst install --ci
  assert_eq "0" "$IRC" "install --ci exits 0"
  assert_eq "doc-freshness-pr.yml doc-freshness-schedule.yml" \
    "$(cd .github/workflows && printf '%s ' *.yml | sed 's/ $//')" "the default set is the two shell workflows"
  inst install --ci --workflows=doc-index-update
  assert_eq "1" "$IRC" "install --workflows=doc-index-update exits 1"
  assert_contains "$IOUT" "retired" "…and says the workflow was retired"
  assert_file_not_exists ".github/workflows/doc-index-update.yml" "…writing no such workflow"
  inst help
  assert_not_contains "$IOUT" "doc-index-update" "help does not offer it"
  teardown
}

test_i8_retired_workflow_removed_on_upgrade() {
  echo "test: I-8 an install --ci removes a doc-index-update.yml the installer owns (marker) and drops its state entry"
  setup
  inst install --ci
  _plant_retired_index_update
  inst install --ci
  assert_eq "0" "$IRC" "install --ci exits 0"
  assert_file_not_exists ".github/workflows/doc-index-update.yml" "the retired workflow is removed"
  assert_contains "$IOUT" "doc-index-update.yml" "the removal is reported"
  local f=.claude/doc-superpowers/installed.json
  assert_eq "null" "$(jq -c '.tiers.ci.workflows["doc-index-update"]' "$f")" "its state entry is dropped"
  assert_eq "installed installed" \
    "$(jq -r '[.tiers.ci.workflows["doc-freshness-pr"].state, .tiers.ci.workflows["doc-freshness-schedule"].state] | join(" ")' "$f")" \
    "the other workflows' state is untouched"
  # Any install --ci is an upgrade, --workflows=none included.
  _plant_retired_index_update
  inst install --ci --workflows=none
  assert_eq "0" "$IRC" "install --ci --workflows=none exits 0"
  assert_file_not_exists ".github/workflows/doc-index-update.yml" "--workflows=none also removes it"
  assert_eq "null" "$(jq -c '.tiers.ci.workflows["doc-index-update"]' "$f")" "…and drops its entry"
  teardown
}

test_i8_retired_foreign_file_kept() {
  echo "test: I-8 a doc-index-update.yml without the marker (not provably ours) is kept and reported, never deleted"
  setup
  inst install --ci
  printf 'name: my own index job\n' > .github/workflows/doc-index-update.yml
  inst install --ci
  assert_eq "0" "$IRC" "install --ci exits 0"
  assert_eq "name: my own index job" "$(cat .github/workflows/doc-index-update.yml)" "kept byte-for-byte"
  assert_contains "$IOUT" "Kept .github/workflows/doc-index-update.yml" "…and reported"
  inst uninstall --ci
  assert_eq "0" "$IRC" "uninstall --ci exits 0"
  assert_eq "name: my own index job" "$(cat .github/workflows/doc-index-update.yml)" "a full uninstall keeps it too"
  teardown
}

test_i8_retired_status_and_uninstall() {
  echo "test: I-8 status names an owned retired workflow; uninstall (full or by name) removes it and its entry"
  setup
  inst install --ci
  _plant_retired_index_update
  inst status
  assert_eq "0" "$IRC" "status exits 0"
  assert_contains "$(grep 'doc-index-update' <<<"$IOUT" || true)" "retired" "status marks it retired"
  local f=.claude/doc-superpowers/installed.json
  inst uninstall --ci --workflows=doc-index-update
  assert_eq "0" "$IRC" "uninstall --workflows=doc-index-update exits 0"
  assert_file_not_exists ".github/workflows/doc-index-update.yml" "removed by name"
  assert_eq "null" "$(jq -c '.tiers.ci.workflows["doc-index-update"]' "$f")" "…its entry dropped"
  assert_file_exists ".github/workflows/doc-freshness-pr.yml" "…the others kept"
  _plant_retired_index_update
  inst uninstall --ci
  assert_eq "0" "$IRC" "a full uninstall exits 0"
  assert_file_not_exists ".github/workflows/doc-index-update.yml" "a full uninstall removes it (no residue)"
  assert_eq "null" "$(jq -c '.tiers.ci.workflows["doc-index-update"]' "$f")" "…and drops its entry"
  teardown
}

test_i8_no_placeholder_survives_install_all() {
  echo "test: I-8 install --all --workflows=all leaves no __PLACEHOLDER__ in a workflow, a hook or a shipped helper"
  setup
  inst install --all --workflows=all
  assert_eq "0" "$IRC" "install --all --workflows=all exits 0"
  local files=() f hits
  for f in .github/workflows/*.yml .github/scripts/doc-superpowers-steps/*.sh .github/scripts/doc-pr-release/*.sh \
    .git/hooks/pre-commit .git/hooks/post-merge .git/hooks/post-checkout .git/hooks/prepare-commit-msg .git/hooks/pre-push \
    .claude/hooks/doc-superpowers/*.sh; do
    [ -f "$f" ] && files+=("$f")
  done
  assert_true "installed files found (${#files[@]})" test "${#files[@]}" -ge 20
  hits=$(grep -lE '__[A-Z][A-Z0-9_]*__' ${files[@]+"${files[@]}"} || true)
  assert_eq "" "$hits" "no placeholder survives"
  _assert_installed_workflows_wired "install --all --workflows=all"
  teardown
}

test_i8_default_set_ships_its_step_scripts() {
  echo "test: I-8 the default set's workflows run step scripts, so install --ci ships them (and only the producer helpers with doc-pr-release)"
  setup
  inst install --ci
  assert_eq "0" "$IRC" "install --ci exits 0"
  assert_true "freshness-check.sh is vendored executable" test -x .github/scripts/doc-superpowers-steps/freshness-check.sh
  assert_true "no producer helpers without doc-pr-release" test ! -d .github/scripts/doc-pr-release
  _assert_installed_workflows_wired "install --ci (default set)"
  inst uninstall --ci
  assert_true "uninstall removes the step scripts with the last workflow" test ! -d .github/scripts/doc-superpowers-steps
  teardown
}

# The value of <jq-path> in $IOUT ("" when it is not JSON); json_at's twin,
# which is defined after these tests run.
_ci_json_at() {
  jq -r "$1" <<<"$IOUT" 2>/dev/null || true
}

# _steps_vendored: the step scripts in .github/scripts/doc-superpowers-steps/,
# one line, sorted ("" when none).
_steps_vendored() {
  local f out=""
  for f in .github/scripts/doc-superpowers-steps/*.sh; do
    [ -f "$f" ] || continue
    out="${out:+$out }${f##*/}"
  done
  printf '%s' "$out"
}

# The GitHub account the plugin's own repository lives under (plugin.json's
# repository): a personal one, which no file a project receives may name.
_plugin_owner() {
  jq -r '.repository' "$SCRIPT_DIR/../.claude-plugin/plugin.json" | sed -E 's#^https://github\.com/([^/]+)/.*#\1#'
}

test_ci_steps_follow_the_workflows() {
  # The step scripts are vendored one by one: each one an installed workflow
  # runs, with the sibling step scripts it runs (prepare-agent.sh snapshots
  # commit-changes.sh), and no other.
  echo "test: install --ci vendors exactly the step scripts the installed workflows run (doc-ledger-publish alone: no prepare-agent.sh)"
  setup
  mkdir -p docs/ledger
  printf '{}\n' > docs/ledger/config.json
  inst install --ci --workflows=doc-ledger-publish
  assert_eq "0" "$IRC" "install --ci --workflows=doc-ledger-publish exits 0"
  assert_eq "install-jq.sh ledger-publish.sh" "$(_steps_vendored)" "doc-ledger-publish alone: its publish step script, and no other"
  assert_file_not_exists ".github/scripts/doc-superpowers-steps/prepare-agent.sh" "…no prepare-agent.sh"
  _assert_installed_workflows_wired "install --ci --workflows=doc-ledger-publish"
  inst install --ci --workflows=doc-review-pr
  assert_eq "0" "$IRC" "install --ci --workflows=doc-review-pr exits 0"
  assert_eq "commit-changes.sh freshness-check.sh install-jq.sh ledger-publish.sh pr-guard.sh prepare-agent.sh resolve-auth.sh" "$(_steps_vendored)" \
    "+ doc-review-pr: its scope gate, fork guard, auth and plugin steps, and the checker prepare-agent.sh snapshots"
  _assert_installed_workflows_wired "install --ci --workflows=doc-ledger-publish,doc-review-pr"
  inst install --ci --workflows=doc-pr-full-cycle
  assert_eq "0" "$IRC" "install --ci --workflows=doc-pr-full-cycle exits 0"
  _assert_installed_workflows_wired "+ doc-pr-full-cycle"
  inst uninstall --ci --workflows=doc-review-pr
  assert_eq "0" "$IRC" "uninstall --ci --workflows=doc-review-pr exits 0"
  assert_eq "commit-changes.sh freshness-check.sh install-jq.sh ledger-publish.sh prepare-agent.sh resolve-auth.sh" "$(_steps_vendored)" \
    "without doc-review-pr: its fork guard goes, what doc-pr-full-cycle runs stays"
  _assert_installed_workflows_wired "doc-ledger-publish + doc-pr-full-cycle"
  inst uninstall --ci --workflows=doc-pr-full-cycle
  assert_eq "install-jq.sh ledger-publish.sh" "$(_steps_vendored)" "without the AI workflows: prepare-agent.sh and the scripts only they ran go"
  teardown
}

test_ci_schedule_ships_archive_report() {
  echo "test: install --ci --workflows=doc-freshness-schedule vendors archive-report.sh (its archive step), executable and byte-identical"
  setup
  inst install --ci --workflows=doc-freshness-schedule
  assert_eq "0" "$IRC" "install --ci --workflows=doc-freshness-schedule exits 0"
  assert_true "archive-report.sh is vendored executable" test -x .github/scripts/doc-superpowers-steps/archive-report.sh
  assert_true "…byte for byte" cmp -s "$SCRIPT_DIR/hooks/ci/doc-superpowers-steps/archive-report.sh" \
    .github/scripts/doc-superpowers-steps/archive-report.sh
  assert_contains "$(cat .github/workflows/doc-freshness-schedule.yml)" "run: .github/scripts/doc-superpowers-steps/archive-report.sh" \
    "the schedule workflow runs it"
  assert_not_contains "$(cat .github/workflows/doc-freshness-schedule.yml)" "__BASE_BRANCH__" "…with the base branch rendered"
  _assert_installed_workflows_wired "install --ci --workflows=doc-freshness-schedule"
  inst install --ci --workflows=doc-freshness-pr
  inst uninstall --ci --workflows=doc-freshness-schedule
  assert_file_not_exists ".github/scripts/doc-superpowers-steps/archive-report.sh" "without the schedule: archive-report.sh goes"
  teardown
}

test_ci_upgrade_prunes_unused_step_scripts() {
  # A 3.8.1 (or older) install vendored every step script. The next install
  # --ci removes those no installed workflow runs (byte-identical only); status
  # --ci reports one it cannot remove, as removable.
  echo "test: install --ci removes the unused step scripts an older install vendored; status --ci reports a kept one as removable"
  setup
  mkdir -p docs/ledger
  printf '{}\n' > docs/ledger/config.json
  inst install --ci --workflows=doc-ledger-publish
  "$BASH_BIN" "$SCRIPT_DIR/doc-tools.sh" tools install --helper doc-superpowers-steps >/dev/null 2>&1
  assert_file_exists ".github/scripts/doc-superpowers-steps/prepare-agent.sh" "fixture: every step script vendored, as before"
  inst status --ci
  assert_contains "$IOUT" "prepare-agent.sh" "status --ci names an unused step script"
  assert_contains "$(grep -F "prepare-agent.sh" <<<"$IOUT" || true)" "removable" "…as removable"
  assert_eq "" "$(grep -F "removable" <<<"$IOUT" | grep -F "ledger-publish.sh" || true)" "…never one an installed workflow runs"
  inst status --ci --json
  assert_eq "true" "$(_ci_json_at '.tiers.ci.removable_vendored | index(".github/scripts/doc-superpowers-steps/prepare-agent.sh") != null')" \
    "status --ci --json lists it in .tiers.ci.removable_vendored"
  assert_eq "false" "$(_ci_json_at '.tiers.ci.removable_vendored | index(".github/scripts/doc-superpowers-steps/ledger-publish.sh") != null')" \
    "…and not the publish step script"
  echo "# a local edit" >> .github/scripts/doc-superpowers-steps/pr-guard.sh
  inst install --ci
  assert_eq "0" "$IRC" "a plain install --ci exits 0"
  assert_eq "install-jq.sh ledger-publish.sh pr-guard.sh" "$(_steps_vendored)" "it removes every unused, unmodified step script"
  assert_contains "$IOUT" "Kept .github/scripts/doc-superpowers-steps/pr-guard.sh" "…keeps an edited one and says so"
  inst status --ci
  assert_contains "$(grep -F "pr-guard.sh" <<<"$IOUT" || true)" "removable" "status --ci reports the kept one as removable"
  assert_eq "" "$(grep -F "prepare-agent.sh" <<<"$IOUT" || true)" "…and no longer the removed one"
  inst status --ci --json
  assert_eq '[".github/scripts/doc-superpowers-steps/pr-guard.sh"]' "$(_ci_json_at '.tiers.ci.removable_vendored' | jq -c . 2>/dev/null)" \
    ".tiers.ci.removable_vendored: the kept one"
  teardown
}

test_ci_plugin_commit_pin() {
  # The AI templates carry the commit the release tag names at the marketplace
  # URL, read when they are rendered; prepare-agent.sh refuses any other.
  echo "test: install --ci renders the commit of the plugin's tag; a lookup that fails never aborts the install"
  local dir src version tagged annotated url
  version=$("$BASH_BIN" "$SCRIPT_DIR/doc-tools.sh" tools version)
  dir=$(harness_mktemp_d pin)
  git init -q --bare "$dir/market.git"
  # The harness root holds a space, which a marketplace URL may not.
  url="file://${dir// /%20}"
  git init -q "$dir/src"
  src="$dir/src"
  git -C "$src" -c user.email=t@t.com -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m one
  git -C "$src" tag "v$version"
  git -C "$src" -c user.email=t@t.com -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m two
  tagged=$(git -C "$src" rev-parse "v$version")
  git -C "$src" push -q "$dir/market.git" "v$version"
  setup
  DOC_SUPERPOWERS_PLUGIN_COMMIT= inst install --ci --workflows=doc-release --marketplace-url "$url/market.git"
  assert_eq "0" "$IRC" "a tag at the marketplace URL: exits 0"
  assert_contains "$(cat .github/workflows/doc-release.yml)" "DOC_SUPERPOWERS_COMMIT: \"$tagged\"" "the workflow pins the commit the tag names"
  assert_not_contains "$(cat .github/workflows/doc-release.yml)" "__PLUGIN_COMMIT__" "…no placeholder left"
  # The tag moved since the install: the routine refresh must not re-pin it.
  git -C "$src" -c user.email=t@t.com -c user.name=t -c commit.gpgsign=false tag -f -a -m rel "v$version" HEAD >/dev/null
  annotated=$(git -C "$src" rev-parse "v$version^{commit}")
  git -C "$src" push -q -f "$dir/market.git" "v$version"
  local before
  before=$(cat .github/workflows/doc-release.yml)
  DOC_SUPERPOWERS_PLUGIN_COMMIT= inst install --ci --workflows=doc-release --marketplace-url "$url/market.git"
  assert_eq "1" "$IRC" "the installed version's tag moved: install --ci refuses"
  assert_contains "$IOUT" "$tagged" "…naming the installed commit"
  assert_contains "$IOUT" "$annotated" "…and the one the tag holds now"
  assert_contains "$IOUT" "DOC_SUPERPOWERS_PLUGIN_COMMIT" "…and how to accept it"
  assert_eq "$before" "$(cat .github/workflows/doc-release.yml)" "…the workflow unchanged"
  # The URL that holds the pin cannot answer now: it keeps the pin it has.
  mv "$dir/market.git" "$dir/market.away"
  DOC_SUPERPOWERS_PLUGIN_COMMIT= inst install --ci --workflows=doc-release --marketplace-url "$url/market.git"
  assert_eq "0" "$IRC" "the URL cannot answer, a pin is installed: exits 0"
  assert_contains "$(cat .github/workflows/doc-release.yml)" "DOC_SUPERPOWERS_COMMIT: \"$tagged\"" "…the pin stays"
  mv "$dir/market.away" "$dir/market.git"
  # Another URL is another source: its tag is not a tag that moved.
  git init -q --bare "$dir/fork.git"
  git -C "$src" push -q "$dir/fork.git" "v$version"
  DOC_SUPERPOWERS_PLUGIN_COMMIT= inst install --ci --workflows=doc-release --marketplace-url "$url/fork.git"
  assert_eq "0" "$IRC" "switching the marketplace URL is not a moved tag: exits 0"
  assert_contains "$(cat .github/workflows/doc-release.yml)" "DOC_SUPERPOWERS_COMMIT: \"$annotated\"" "…and pins that URL's commit"
  assert_contains "$(cat .github/workflows/doc-release.yml)" "fork.git" "…with that URL"
  DOC_SUPERPOWERS_PLUGIN_COMMIT="$tagged" inst install --ci --workflows=doc-release --marketplace-url "$url/market.git"
  # A new URL that cannot answer would clear a pin that works.
  before=$(cat .github/workflows/doc-release.yml)
  DOC_SUPERPOWERS_PLUGIN_COMMIT= inst install --ci --workflows=doc-release --marketplace-url "$url/absent.git"
  assert_eq "1" "$IRC" "another URL that cannot answer: install --ci refuses"
  assert_contains "$IOUT" "Nothing was installed" "…saying so"
  assert_eq "$before" "$(cat .github/workflows/doc-release.yml)" "…the workflow unchanged"
  # Accepted on purpose.
  DOC_SUPERPOWERS_PLUGIN_COMMIT="$annotated" inst install --ci --workflows=doc-release --marketplace-url "$url/market.git"
  assert_eq "0" "$IRC" "DOC_SUPERPOWERS_PLUGIN_COMMIT accepts the moved tag"
  assert_contains "$(cat .github/workflows/doc-release.yml)" "DOC_SUPERPOWERS_COMMIT: \"$annotated\"" "…and renders it"
  # A pin of another version says nothing about this one.
  sed -i.bak "s/DOC_SUPERPOWERS_VERSION: .*/DOC_SUPERPOWERS_VERSION: \"v0.0.1\"/; s/DOC_SUPERPOWERS_COMMIT: .*/DOC_SUPERPOWERS_COMMIT: \"$tagged\"/" .github/workflows/doc-release.yml
  rm -f .github/workflows/doc-release.yml.bak
  DOC_SUPERPOWERS_PLUGIN_COMMIT= inst install --ci --workflows=doc-release --marketplace-url "$url/market.git"
  assert_eq "0" "$IRC" "an upgrade from another version: exits 0"
  assert_contains "$(cat .github/workflows/doc-release.yml)" "DOC_SUPERPOWERS_COMMIT: \"$annotated\"" "…pinning the new version's commit"
  # An upgrade whose tag cannot be read (a mirror that lags) leaves working
  # workflows working, pinned or from before the pin.
  sed -i.bak "s/DOC_SUPERPOWERS_VERSION: .*/DOC_SUPERPOWERS_VERSION: \"v0.0.1\"/; s/DOC_SUPERPOWERS_COMMIT: .*/DOC_SUPERPOWERS_COMMIT: \"$tagged\"/" .github/workflows/doc-release.yml
  rm -f .github/workflows/doc-release.yml.bak
  before=$(cat .github/workflows/doc-release.yml)
  mv "$dir/market.git" "$dir/market.away"
  DOC_SUPERPOWERS_PLUGIN_COMMIT= inst install --ci --workflows=doc-release --marketplace-url "$url/market.git"
  assert_eq "1" "$IRC" "an upgrade whose tag cannot be read: install --ci refuses"
  assert_contains "$IOUT" "DOC_SUPERPOWERS_PLUGIN_COMMIT" "…naming the offline way to give it"
  assert_contains "$IOUT" "Nothing was installed" "…saying so"
  assert_eq "$before" "$(cat .github/workflows/doc-release.yml)" "…the workflow unchanged"
  sed -i.bak '/DOC_SUPERPOWERS_COMMIT:/d' .github/workflows/doc-release.yml
  rm -f .github/workflows/doc-release.yml.bak
  before=$(cat .github/workflows/doc-release.yml)
  DOC_SUPERPOWERS_PLUGIN_COMMIT= inst install --ci --workflows=doc-release --marketplace-url "$url/market.git"
  assert_eq "1" "$IRC" "…and so does an upgrade from before the pin"
  assert_eq "$before" "$(cat .github/workflows/doc-release.yml)" "…the workflow unchanged"
  mv "$dir/market.away" "$dir/market.git"
  rm -rf .github .claude
  # An annotated tag: the commit under it, not the tag object.
  DOC_SUPERPOWERS_PLUGIN_COMMIT= inst install --ci --workflows=doc-release --marketplace-url "$url/market.git"
  assert_contains "$(cat .github/workflows/doc-release.yml)" "DOC_SUPERPOWERS_COMMIT: \"$annotated\"" "an annotated tag pins the commit under it"
  rm -rf .github .claude
  # No such tag there (or no network): one WARN, an empty pin, and the plugin
  # step fails until a re-install — like an unknown version or URL.
  DOC_SUPERPOWERS_PLUGIN_COMMIT= inst install --ci --workflows=doc-release --marketplace-url "$url/absent.git"
  assert_eq "0" "$IRC" "a marketplace URL that cannot answer does not abort the install"
  assert_contains "$(cat .github/workflows/doc-release.yml)" 'DOC_SUPERPOWERS_COMMIT: ""' "…the pin is empty"
  assert_eq "1" "$(grep -c 'WARN.*DOC_SUPERPOWERS_COMMIT' <<<"$IOUT" || true)" "…one WARN about it"
  assert_contains "$IOUT" "DOC_SUPERPOWERS_PLUGIN_COMMIT" "…naming the offline way to give it"
  # The offline override: used as it is when it is a commit id, refused when not.
  DOC_SUPERPOWERS_PLUGIN_COMMIT=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb inst install --ci --workflows=doc-release --marketplace-url "$url/market.git"
  assert_contains "$(cat .github/workflows/doc-release.yml)" 'DOC_SUPERPOWERS_COMMIT: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"' "DOC_SUPERPOWERS_PLUGIN_COMMIT replaces the lookup"
  before=$(cat .github/workflows/doc-release.yml)
  DOC_SUPERPOWERS_PLUGIN_COMMIT='x"; evil' inst install --ci --workflows=doc-release --marketplace-url "$url/market.git"
  assert_eq "1" "$IRC" "a DOC_SUPERPOWERS_PLUGIN_COMMIT that is no commit id: install --ci refuses"
  assert_contains "$IOUT" "Nothing was installed" "…saying so"
  assert_eq "$before" "$(cat .github/workflows/doc-release.yml)" "…the workflow and its pin unchanged"
  # The shell workflows hold no pin, so they ask no one.
  rm -rf .github .claude
  DOC_SUPERPOWERS_PLUGIN_COMMIT= inst install --ci --workflows=doc-freshness-pr --marketplace-url "$url/absent.git"
  assert_not_contains "$IOUT" "DOC_SUPERPOWERS_COMMIT" "a workflow without the plugin step does no lookup"
}

test_ci_no_personal_url_in_installed_files() {
  # Nothing install --ci writes names the plugin owner's GitHub account
  # unless it is needed and asked for: the AI workflows' marketplace URL is
  # rendered at install time (default: the plugin's own repository, from
  # plugin.json), and --marketplace-url replaces it (recorded).
  echo "test: install --ci — no vendored file holds a personal URL; the marketplace URL is rendered, overridable, recorded"
  local owner mirror=https://git.example.com/acme/doc-superpowers.git repo hits
  owner=$(_plugin_owner)
  repo=$(jq -r '.repository' "$SCRIPT_DIR/../.claude-plugin/plugin.json")
  assert_true "fixture: plugin.json names a GitHub owner ($owner)" test -n "$owner" -a "$owner" != "$repo"
  setup
  mkdir -p docs/ledger
  printf '{}\n' > docs/ledger/config.json
  inst install --ci --workflows=all
  assert_eq "0" "$IRC" "install --ci --workflows=all exits 0"
  hits=$(grep -rliF -- "$owner" .github/scripts RELEASE-NOTES.next .claude/doc-superpowers 2>/dev/null || true)
  assert_eq "" "$hits" "no vendored file (nor the state file) names $owner"
  hits=$(grep -rhiF -- "$owner" .github/workflows 2>/dev/null | grep -vxF "  DOC_SUPERPOWERS_MARKETPLACE_URL: \"$repo.git\"" || true)
  assert_eq "" "$hits" "the workflows name it only as the rendered marketplace URL (the plugin's repository)"
  hits=$(grep -liF -- "$owner" .github/workflows/doc-freshness-pr.yml .github/workflows/doc-freshness-schedule.yml .github/workflows/doc-ledger-publish.yml 2>/dev/null || true)
  assert_eq "" "$hits" "…and the shell workflows not at all"
  assert_contains "$(cat .github/workflows/doc-review-pr.yml)" "DOC_SUPERPOWERS_MARKETPLACE_URL: \"$repo.git\"" \
    "an AI workflow fetches the plugin from where it always did (its repository, the old default)"
  inst install --ci --marketplace-url "$mirror"
  assert_eq "0" "$IRC" "install --ci --marketplace-url <mirror> exits 0"
  hits=$(grep -rliF -- "$owner" .github .claude/doc-superpowers RELEASE-NOTES.next 2>/dev/null || true)
  assert_eq "" "$hits" "with a mirror, nothing install --ci wrote names $owner"
  assert_contains "$(cat .github/workflows/doc-pr-full-cycle.yml)" "DOC_SUPERPOWERS_MARKETPLACE_URL: \"$mirror\"" "the AI workflows fetch from the mirror"
  assert_eq "$mirror" "$(jq -r '.tiers.ci.marketplace_url' .claude/doc-superpowers/installed.json)" "…recorded in installed.json"
  inst install --ci
  assert_contains "$(cat .github/workflows/doc-release.yml)" "DOC_SUPERPOWERS_MARKETPLACE_URL: \"$mirror\"" "a plain install --ci keeps the recorded mirror"
  inst status --ci
  assert_contains "$IOUT" "marketplace $mirror" "status --ci shows the recorded marketplace"
  inst status --ci --json
  assert_eq "$mirror" "$(_ci_json_at .tiers.ci.choices.marketplace_url)" "…and status --json, under choices"
  local before
  before=$(_tree_state)
  inst install --ci --marketplace-url 'https://x.example/a b.git'
  assert_eq "1" "$IRC" "a marketplace URL with a space is refused"
  inst install --ci '--marketplace-url=https://x.example/"q".git'
  assert_eq "1" "$IRC" "…and one with a quote"
  inst install --ci '--marketplace-url=${{ secrets.X }}'
  assert_eq "1" "$IRC" "…and an expression"
  assert_eq "$before" "$(_tree_state)" "…writing nothing"
  inst install --ci --marketplace-url=
  assert_eq "0" "$IRC" "--marketplace-url= (empty) exits 0"
  assert_eq "null" "$(jq -r '.tiers.ci.marketplace_url' .claude/doc-superpowers/installed.json)" "…and clears the record"
  assert_contains "$(cat .github/workflows/doc-release.yml)" "DOC_SUPERPOWERS_MARKETPLACE_URL: \"$repo.git\"" "…back to the plugin's repository"
  inst install --marketplace-url "$mirror" --git
  assert_eq "2" "$IRC" "--marketplace-url without --ci is a usage error"
  teardown
}

test_install_ci_marketplace_url_only_when_rendered() {
  # The derived URL is never recorded: a project that installs no AI workflow
  # holds no marketplace URL anywhere.
  echo "test: install --ci with no AI workflow records and renders no marketplace URL"
  setup
  inst install --ci
  assert_eq "0" "$IRC" "install --ci exits 0"
  assert_eq "false" "$(jq '.tiers.ci | has("marketplace_url")' .claude/doc-superpowers/installed.json)" "installed.json records none"
  assert_eq "" "$(grep -rlF DOC_SUPERPOWERS_MARKETPLACE_URL .github 2>/dev/null || true)" "…and no installed file names one"
  teardown
}

echo ""
echo "=== CI templates: retired doc-index-update, step scripts (I-8) ==="
test_i8_doc_index_update_retired
test_i8_retired_workflow_removed_on_upgrade
test_i8_retired_foreign_file_kept
test_i8_retired_status_and_uninstall
test_i8_no_placeholder_survives_install_all
test_i8_default_set_ships_its_step_scripts
test_ci_steps_follow_the_workflows
test_ci_schedule_ships_archive_report
test_ci_index_resolve_vendors_the_driver
test_ci_upgrade_prunes_unused_step_scripts
test_ci_no_personal_url_in_installed_files
test_ci_plugin_commit_pin
test_install_ci_marketplace_url_only_when_rendered


# --- Final review fix wave: installer + hooks ---------------------------------

# The status line of <name> in $IOUT.
_status_line() {
  grep -E "^  [^ ]+ $1 " <<<"$IOUT" || true
}

test_fw_status_flags_outdated_installs() {
  echo "test: FW H-I1 status flags an install another version made (the hook marker is the same): hooks, local copies, Claude scripts, settings commands"
  setup
  # A shell hook of the user's, so post-merge is integrated (our local copy runs from it).
  printf '#!/bin/sh\necho mine\n' > .git/hooks/post-merge
  chmod +x .git/hooks/post-merge
  inst install --git --claude
  assert_eq "0" "$IRC" "install --git --claude exits 0"
  inst status
  assert_not_contains "$IOUT" "outdated" "a fresh install: nothing outdated"
  assert_contains "$(_status_line pre-commit)" "✓" "…pre-commit ✓"
  assert_contains "$(_status_line post-merge)" "✓" "…integrated post-merge ✓"
  assert_contains "$(_status_line pre-commit-gate)" "✓" "…pre-commit-gate ✓"
  # Line 2 is the install date: another date is the same install.
  sed '2s/.*/# doc-superpowers hook v1 — installed 1999-01-01/' .git/hooks/pre-commit > .git/hooks/pc.tmp
  cat .git/hooks/pc.tmp > .git/hooks/pre-commit
  rm -f .git/hooks/pc.tmp
  inst status
  assert_contains "$(_status_line pre-commit)" "✓" "a different install date (line 2) stays ✓"
  # Anything else that differs is another version's hook.
  echo "# v2 body" >> .git/hooks/pre-commit
  echo "# v2 body" >> .git/hooks/.doc-superpowers-post-merge
  echo "# v2 body" >> .claude/hooks/doc-superpowers/session-summary.sh
  # The command the v2 installer registered: a relative path under bash -c.
  local f=.claude/settings.local.json tmp v2cmd
  # shellcheck disable=SC2016  # the v2 installer's literal command
  v2cmd='bash -c '\''cd "$(git rev-parse --show-toplevel 2>/dev/null)" 2>/dev/null && exec .claude/hooks/doc-superpowers/pre-commit-gate.sh'\'
  tmp=$(jq --arg c "$v2cmd" '(.hooks.PreToolUse[].hooks[] | select(.command | contains("pre-commit-gate")) | .command) = $c' "$f")
  printf '%s\n' "$tmp" > "$f"
  inst status
  assert_eq "0" "$IRC" "status exits 0"
  assert_contains "$(_status_line pre-commit)" "outdated" "an edited pre-commit: outdated"
  assert_contains "$(_status_line pre-commit)" "re-run install --git" "…re-run install --git"
  assert_contains "$(_status_line post-merge)" "outdated" "an edited local copy of an integrated hook: outdated"
  assert_contains "$(_status_line post-merge)" "re-run install --git" "…re-run install --git"
  assert_contains "$(_status_line session-summary)" "outdated" "an edited Claude script: outdated"
  assert_contains "$(_status_line session-summary)" "re-run install --claude" "…re-run install --claude"
  assert_contains "$(_status_line pre-commit-gate)" "outdated" "a v2 settings command (relative path, bash -c): outdated"
  assert_contains "$(_status_line pre-commit-gate)" "re-run install --claude" "…re-run install --claude"
  assert_contains "$(_status_line post-commit-sync)" "✓" "the untouched ones stay ✓"
  inst install --git --claude
  inst status
  assert_not_contains "$IOUT" "outdated" "re-installing clears every outdated line"
  teardown
}

test_fw_unstaged_indexed_doc_is_not_in_this_commit() {
  echo "test: FW H-I2 a doc the staged index lists but the commit leaves out (on disk, not staged) is 'not in this commit' (git add), never remove-entry advice"
  hooked_fixture
  echo "# New" > docs/new.md
  echo "docs/new.md:src/:guide" | "$DOC_TOOLS" add-entry >/dev/null 2>&1
  git add docs/.doc-index.json
  stage_stale_change
  local head
  head=$(git rev-parse HEAD)
  run_hooked DOC_SUPERPOWERS_STRICT=1 -- git commit -qm x
  assert_eq "1" "$RUN_RC" "git pre-commit (STRICT): blocked"
  assert_eq "$head" "$(git rev-parse HEAD)" "…nothing committed"
  assert_contains "$RUN_OUT$RUN_ERR" "not in this commit" "git pre-commit: 'not in this commit'"
  assert_contains "$RUN_OUT$RUN_ERR" "git add" "…with git add advice"
  assert_contains "$RUN_OUT$RUN_ERR" "docs/new.md" "…naming the doc"
  assert_not_contains "$RUN_OUT$RUN_ERR" "remove-entry" "…never remove-entry advice"
  assert_not_contains "$RUN_OUT$RUN_ERR" "missing from disk" "…never 'missing from disk'"
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_SUPERPOWERS_STRICT=1
  assert_eq "2" "$RUN_RC" "gate (STRICT): blocked"
  assert_contains "$RUN_ERR" "not in this commit" "gate: 'not in this commit' (Claude's feedback)"
  assert_contains "$RUN_ERR" "git add" "gate: git add advice"
  assert_not_contains "$RUN_ERR" "remove-entry" "gate: never remove-entry advice"
  assert_not_contains "$RUN_ERR" "missing from disk" "gate: never 'missing from disk'"
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')"
  assert_contains "$(out_field .systemMessage)" "not in this commit" "gate (advisory): the summary says so too"
  teardown
}

test_fw_index_only_commit_judges_its_new_keys() {
  echo "test: FW 227 a commit staging only the index with a new entry judges that entry (the scope by code refs never reached it)"
  hooked_fixture
  echo "# New" > docs/new.md
  echo "docs/new.md:src/util.js:guide" | "$DOC_TOOLS" add-entry >/dev/null 2>&1
  git add docs/.doc-index.json
  local head
  head=$(git rev-parse HEAD)
  run_hooked DOC_SUPERPOWERS_STRICT=1 -- git commit -qm idx
  assert_eq "1" "$RUN_RC" "git pre-commit (STRICT): the index-only commit is blocked"
  assert_eq "$head" "$(git rev-parse HEAD)" "…nothing committed"
  assert_contains "$RUN_OUT$RUN_ERR" "docs/new.md" "…naming the new entry's doc"
  assert_contains "$RUN_OUT$RUN_ERR" "not in this commit" "…as not in this commit"
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m idx')" DOC_SUPERPOWERS_STRICT=1
  assert_eq "2" "$RUN_RC" "gate (STRICT): blocked"
  assert_contains "$RUN_ERR" "docs/new.md" "gate: names the doc"
  git add docs/new.md
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m idx')" DOC_SUPERPOWERS_STRICT=1
  assert_eq "0" "$RUN_RC" "gate: with the doc staged, nothing to report"
  run_hooked DOC_SUPERPOWERS_STRICT=1 -- git commit -qm idx
  assert_eq "0" "$RUN_RC" "git pre-commit: with the doc staged, committed"
  # An index change that adds no key keeps the scoped check.
  "$DOC_TOOLS" set-doc-type docs/new.md workflows >/dev/null 2>&1
  git add docs/.doc-index.json
  run_hooked DOC_SUPERPOWERS_STRICT=1 -- git commit -qm retype
  assert_eq "0" "$RUN_RC" "an index change that adds no key: committed"
  teardown
}

test_fw_removed_doc_keeps_move_advice() {
  echo "test: FW H-I2 a doc gone from disk too (git rm, git mv) still gets 'missing from disk' with move-entry advice"
  hooked_fixture
  git rm -q docs/architecture.md
  stage_stale_change
  run_hooked -- git commit -qm rm
  assert_contains "$RUN_OUT$RUN_ERR" "missing from disk" "git rm: 'missing from disk'"
  assert_contains "$RUN_OUT$RUN_ERR" "move-entry" "…move-entry advice"
  assert_not_contains "$RUN_OUT$RUN_ERR" "not in this commit" "…not 'not in this commit'"
  teardown
  hooked_fixture
  git mv docs/architecture.md docs/arch.md
  stage_stale_change
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m mv')" DOC_SUPERPOWERS_STRICT=1
  assert_eq "2" "$RUN_RC" "gate (STRICT): blocked"
  assert_contains "$RUN_ERR" "missing from disk" "git mv, gate: 'missing from disk'"
  assert_contains "$RUN_ERR" "move-entry" "…move-entry advice"
  teardown
}

test_fw_claude_note_names_every_tracked_per_user_file() {
  echo "test: FW H-I3 the tracked-file NOTE covers the hook scripts too, untracks both, and warns that pulling deletes them for teammates"
  setup
  mkdir -p .claude/hooks/doc-superpowers
  echo "old" > .claude/hooks/doc-superpowers/pre-commit-gate.sh
  git add .claude && git commit -qm "tracked hook scripts"
  inst install --claude
  assert_eq "0" "$IRC" "exits 0"
  assert_contains "$IOUT" "tracked by git" "NOTE: tracked per-user files"
  assert_contains "$IOUT" ".claude/hooks/doc-superpowers/pre-commit-gate.sh" "…names the tracked hook script"
  assert_contains "$IOUT" "git rm -r --cached" "…untracks with git rm -r --cached"
  assert_contains "$IOUT" "re-run" "…tells teammates to re-run install --claude"
  assert_contains "$IOUT" "install --claude" "…names install --claude"
  assert_contains "$IOUT" "ORIG_HEAD" "…and how to restore a lost allowlist"
  inst uninstall --claude
  git rm -rq --cached .claude
  git commit -qm untrack
  inst install --claude
  assert_not_contains "$IOUT" "tracked by git" "nothing tracked: no NOTE"
  teardown
}

test_fw_hooks_path_scope_worktree_and_uninstall_wording() {
  echo "test: FW H-M4 a worktree-scoped core.hooksPath is this repository's; a global one is refused by uninstall in uninstall's words"
  setup
  git config extensions.worktreeConfig true
  git config --worktree core.hooksPath .wthooks
  inst install --git
  assert_eq "0" "$IRC" "worktree-scoped core.hooksPath: install --git exits 0"
  assert_file_exists ".wthooks/pre-commit" "…installed where git runs hooks"
  inst status
  assert_not_contains "$IOUT" "not this repository's" "…status does not call it another repository's"
  inst uninstall --git
  assert_eq "0" "$IRC" "…uninstall --git exits 0"
  assert_file_not_exists ".wthooks/pre-commit" "…and removes it"
  git config --worktree --unset core.hooksPath
  local g
  g=$(harness_mktemp_d global)
  mkdir -p "$g/hooks"
  printf '[core]\n\thooksPath = %s\n' "$g/hooks" > "$g/config"
  export GIT_CONFIG_GLOBAL="$g/config"
  inst uninstall --git
  export GIT_CONFIG_GLOBAL=/dev/null
  assert_eq "1" "$IRC" "global core.hooksPath: uninstall --git exits 1"
  assert_contains "$IOUT" "uninstall --git does not touch it" "…in uninstall's words"
  assert_not_contains "$IOUT" "installing into it" "…not install's"
  teardown
}

test_fw_helpers_help_is_true() {
  echo "test: FW P-M9/H-M5 the --helpers help says what it does: deprecated, inert but for refusing doc-pr-release"
  setup
  inst help
  assert_contains "$IOUT" "deprecated" "--helpers is deprecated"
  assert_not_contains "$IOUT" "ship the doc-pr-release producer helpers" "no claim that --helpers=true ships anything"
  teardown
}

echo ""
echo "=== Final review fix wave: installer + hooks ==="
test_fw_status_flags_outdated_installs
test_fw_unstaged_indexed_doc_is_not_in_this_commit
test_fw_index_only_commit_judges_its_new_keys
test_fw_removed_doc_keeps_move_advice
test_fw_claude_note_names_every_tracked_per_user_file
test_fw_hooks_path_scope_worktree_and_uninstall_wording
test_fw_helpers_help_is_true

# --- The ledger hook set: install --ledger (work ledger) ----------------------
#
# Two opt-in sets, neither part of --all: --ledger, the git legs as
# "# ledger-superpowers:begin" … ":end" blocks (pre-commit validate --staged,
# pre-push provisional keys, post-commit in-flight push); --ledger-claude, two
# Claude events (SessionStart notices, PostToolUse Write|Edit state-watch),
# never the general --claude tier.

LGH_BEGIN="# ledger-superpowers:begin"
LGH_REG='{"schema":"ledger-registry/1","ledgers":[{"id":"x","title":"X","kind":"service","status":"active"}]}'
LGH_SESSION='{"hook_event_name":"SessionStart","source":"startup"}'

# lgh_fixture [config]: setup, then the ledger enabled — docs/ledger/config.json
# (default {}) and a registry with ledger x — committed.
lgh_fixture() {
  local c='{}'
  if [ $# -gt 0 ]; then c=$1; fi
  setup
  mkdir -p docs/issues docs/ledger
  printf '%s\n' "$c" > docs/ledger/config.json
  printf '%s\n' "$LGH_REG" > docs/ledger/ledgers.json
  git add -A && git commit -qm ledger
}

# lgh_remote: a bare remote "origin" (LGH_REMOTE) holding main, fetched.
lgh_remote() {
  LGH_REMOTE=$(harness_mktemp_d remote).git
  git init -q --bare "$LGH_REMOTE"
  git --git-dir="$LGH_REMOTE" symbolic-ref HEAD refs/heads/main
  git remote add origin "$LGH_REMOTE"
  git push -q origin main
  git fetch -q origin
}

# lgh_item <file> <frontmatter lines…>: an item file with that frontmatter.
lgh_item() {
  local f="$1"
  shift
  mkdir -p "$(dirname "$f")"
  { printf -- '---\n'; printf '%s\n' "$@"; printf -- '---\n# %s\n' "$(basename "$f" .md)"; } > "$f"
}

# An item no registered ledger holds: validate --staged blocks it.
lgh_bad_item() {
  lgh_item docs/issues/bad.md "key: nope-1" "ledger: nope" "status: Open" "summary: An item in no registered ledger"
}

# The first 4 hex digits of sha256(<path>): a provisional key's suffix.
lgh_hex4() {
  local h
  if command -v sha256sum >/dev/null 2>&1; then h=$(printf '%s' "$1" | sha256sum); else h=$(printf '%s' "$1" | shasum -a 256); fi
  printf '%s' "${h:0:4}"
}

# The number of ledger blocks in <file> (0 when it is absent).
lgh_blocks() {
  if [ -f "$1" ]; then grep -c "^$LGH_BEGIN" "$1" || true; else echo 0; fi
}

# The ledger blocks of the three git legs, "<pre-commit> <pre-push> <post-commit>".
lgh_legs() {
  printf '%s %s %s' "$(lgh_blocks .git/hooks/pre-commit)" "$(lgh_blocks .git/hooks/pre-push)" "$(lgh_blocks .git/hooks/post-commit)"
}

# lgh_wrap <log>: a doc-tools.sh wrapper (its path printed) that appends its
# arguments to <log>, one call per line, then runs the real one.
lgh_wrap() {
  local w
  w=$(harness_mktemp wrap)
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\nexec "%s" "$@"\n' "$1" "$DOC_TOOLS" > "$w"
  chmod +x "$w"
  printf '%s' "$w"
}

# PostToolUse payloads: Write <path> <content>, Edit <path> <new_string>.
lgh_write_payload() {
  jq -nc --arg p "$1" --arg c "$2" '{hook_event_name: "PostToolUse", tool_name: "Write", tool_input: {file_path: $p, content: $c}, tool_response: {success: true}}'
}
lgh_edit_payload() {
  jq -nc --arg p "$1" --arg n "$2" '{hook_event_name: "PostToolUse", tool_name: "Edit", tool_input: {file_path: $p, old_string: "a", new_string: $n}}'
}

# lgh_watch <payload> [VAR=value …]: run the state-watch hook; LGH_CTX is its
# additionalContext ("" when silent).
lgh_watch() {
  local p="$1"
  shift
  run_claude_hook PostToolUse ledger-state-watch "$p" ${1+"$@"}
  LGH_CTX=$(jq -r '.hookSpecificOutput.additionalContext // empty' <<<"$RUN_OUT" 2>/dev/null || true)
}

test_ledger_install_requires_config() {
  echo "test: ledger: install --ledger and --ledger-claude refuse without docs/ledger/config.json (exit 1, naming it, nothing written); their uninstalls do not need it"
  setup
  local before
  before=$(_tree_state)
  inst install --ledger
  assert_eq "1" "$IRC" "install --ledger without the config: exit 1"
  assert_contains "$IOUT" "docs/ledger/config.json" "…naming docs/ledger/config.json"
  inst install --ledger-claude
  assert_eq "1" "$IRC" "install --ledger-claude without it: exit 1"
  assert_contains "$IOUT" "docs/ledger/config.json" "…naming it"
  inst install --git --claude --ledger --ledger-claude
  assert_eq "1" "$IRC" "install --git --claude --ledger --ledger-claude without it: exit 1 too"
  assert_eq "$before" "$(_tree_state)" "…and no tier or set wrote anything"
  inst uninstall --ledger --ledger-claude
  assert_eq "0" "$IRC" "uninstall --ledger --ledger-claude without the config: exit 0"
  mkdir -p docs/ledger
  printf '{}\n' > docs/ledger/config.json
  inst install --ledger
  assert_eq "0" "$IRC" "with the config: exit 0"
  assert_eq "1 1 1" "$(lgh_legs)" "one block in each of pre-commit, pre-push and post-commit"
  assert_true "post-commit, which the set created, is executable" test -x .git/hooks/post-commit
  assert_eq "#!/bin/sh" "$(sed -n 1p .git/hooks/post-commit)" "…a #!/bin/sh hook"
  assert_file_not_exists ".claude/settings.local.json" "no Claude event without --ledger-claude"
  teardown
}

test_ledger_all_excludes_ledger() {
  echo "test: ledger: --all includes neither ledger set (install --all adds no block and no ledger event, uninstall --all removes none)"
  lgh_fixture
  inst install --all
  assert_eq "0" "$IRC" "install --all: exit 0"
  assert_eq "0 0 0" "$(lgh_legs)" "…no ledger block"
  assert_not_contains "$(cat .claude/settings.local.json 2>/dev/null)" "ledger-" "…no ledger Claude event"
  inst install --ledger --ledger-claude
  assert_eq "0" "$IRC" "install --ledger --ledger-claude: exit 0"
  inst uninstall --all
  assert_eq "0" "$IRC" "uninstall --all: exit 0"
  assert_eq "1 1 1" "$(lgh_legs)" "uninstall --all keeps every ledger block"
  assert_eq "PostToolUse SessionStart" "$(jq -r '[.hooks | keys[]] | join(" ")' .claude/settings.local.json 2>/dev/null)" "…and the ledger's two Claude events"
  assert_eq "0" "$(jq '[.hooks[][].hooks[].command | select(contains("ledger-") | not)] | length' .claude/settings.local.json 2>/dev/null)" "…alone in the settings"
  assert_file_exists ".claude/hooks/doc-superpowers/hook-lib.sh" "…with the hook-lib.sh they source"
  inst status
  assert_contains "$IOUT" "Ledger git hooks" "plain status reports the ledger git set"
  assert_contains "$IOUT" "Ledger Claude Code hooks" "…and the ledger Claude set"
  inst status --all
  assert_not_contains "$IOUT" "Ledger " "…status --all (the three tiers) reports neither"
  teardown
}

test_ledger_claude_only_no_general_tier() {
  echo "test: ledger: --ledger-claude alone writes the ledger's two Claude entries and nothing of the general Claude tier (no gate, sync or summary) and no git block"
  lgh_fixture
  local h
  inst install --ledger-claude
  assert_eq "0" "$IRC" "install --ledger-claude: exit 0"
  assert_eq "PostToolUse SessionStart" "$(jq -r '[.hooks | keys[]] | join(" ")' .claude/settings.local.json 2>/dev/null)" "two events: SessionStart and PostToolUse"
  assert_eq "ledger-session-notices.sh ledger-state-watch.sh" \
    "$(jq -r '[.hooks[][].hooks[].command | capture("doc-superpowers/(?<n>[a-z-]+[.]sh)").n] | sort | join(" ")' .claude/settings.local.json 2>/dev/null)" "…running the ledger's two scripts, nothing else"
  for h in pre-commit-gate post-commit-sync session-summary; do
    assert_not_contains "$(cat .claude/settings.local.json)" "$h" "no $h entry"
    assert_file_not_exists ".claude/hooks/doc-superpowers/$h.sh" "no $h.sh"
  done
  assert_file_exists ".claude/hooks/doc-superpowers/hook-lib.sh" "hook-lib.sh, which both scripts source"
  assert_eq "0 0 0" "$(lgh_legs)" "no git block"
  assert_file_not_exists .git/hooks/pre-commit "…no git hook at all"
  assert_true "the per-user files are excluded from git" git check-ignore -q .claude/settings.local.json
  inst status --claude
  assert_eq "3" "$(grep -c 'not installed' <<<"$IOUT")" "status --claude: the general tier is not installed"
  inst status --ledger-claude
  assert_eq "2" "$(grep -c '✓' <<<"$IOUT")" "status --ledger-claude: both events ✓"
  teardown
}

test_ledger_claude_flags_independent() {
  echo "test: ledger: --ledger-claude and --claude in either order — each install and uninstall leaves the other set intact"
  lgh_fixture
  local before plain lonly
  plain=$(harness_mktemp_d plain)
  lonly=$(harness_mktemp_d lonly)
  before=$(_tree_state)
  # --claude, then --ledger-claude; uninstall --ledger-claude, then --claude.
  inst install --claude
  jq -S . .claude/settings.local.json > "$plain/settings"
  inst install --ledger-claude
  assert_eq "0" "$IRC" "--ledger-claude after --claude: exit 0"
  assert_eq "PostToolUse PreToolUse SessionStart Stop" "$(jq -r '[.hooks | keys[]] | join(" ")' .claude/settings.local.json)" "both sets' events"
  inst uninstall --ledger-claude
  assert_eq "$(cat "$plain/settings")" "$(jq -S . .claude/settings.local.json)" "uninstall --ledger-claude: the general tier as it was"
  assert_file_exists .claude/hooks/doc-superpowers/session-summary.sh "…its scripts kept"
  assert_file_exists .claude/hooks/doc-superpowers/hook-lib.sh "…and hook-lib.sh"
  inst uninstall --claude
  assert_eq "$before" "$(_tree_state)" "both gone: as before"
  # --ledger-claude, then --claude; uninstall --claude, then --ledger-claude.
  inst install --ledger-claude
  jq -S . .claude/settings.local.json > "$lonly/settings"
  inst install --claude
  assert_eq "0" "$IRC" "--claude after --ledger-claude: exit 0"
  inst uninstall --claude
  assert_eq "$(cat "$lonly/settings")" "$(jq -S . .claude/settings.local.json)" "uninstall --claude: the ledger's events as they were"
  assert_file_exists .claude/hooks/doc-superpowers/ledger-state-watch.sh "…its scripts kept"
  assert_file_exists .claude/hooks/doc-superpowers/hook-lib.sh "…and hook-lib.sh, which they source"
  assert_true "…still excluded from git" git check-ignore -q .claude/settings.local.json
  run_claude_hook PostToolUse ledger-state-watch "$(lgh_write_payload "$HOME/x.md" "next: x-1")"
  assert_eq "0" "$RUN_RC" "…and the ledger hook still runs"
  inst uninstall --ledger-claude
  assert_eq "$before" "$(_tree_state)" "both gone: as before"
  teardown
}

test_ledger_blocks_markers_distinct() {
  echo "test: ledger: the markers are the set's own — the git tier's block code (every '# doc-superpowers:begin' match) never touches a ledger block, nor the reverse; an unpaired one is refused"
  lgh_fixture
  local orig gitonly before
  orig=$(harness_mktemp host)
  gitonly=$(harness_mktemp gitonly)
  inst install --ledger
  assert_contains "$(grep "^$LGH_BEGIN" .git/hooks/pre-commit)" "$LGH_BEGIN" "the block starts with '$LGH_BEGIN'"
  assert_eq "0" "$(grep -c '^# doc-superpowers:begin' .git/hooks/pre-commit || true)" "…no line of it starts with '# doc-superpowers:begin'"
  assert_eq "1" "$(grep -c '^# ledger-superpowers:end' .git/hooks/pre-commit || true)" "…and it ends with '# ledger-superpowers:end'"
  inst status --git
  assert_contains "$(grep ' pre-commit ' <<<"$IOUT")" "not installed" "status --git: a ledger block is not the git tier's"
  cp -p .git/hooks/pre-commit "$orig"
  inst uninstall --git
  assert_true "uninstall --git leaves a ledger-only hook byte-for-byte" cmp -s "$orig" .git/hooks/pre-commit
  inst uninstall --ledger
  # A hook of yours holding both blocks: each uninstall takes only its own.
  printf '#!/bin/sh\n# yours\necho "yours ran"\nexit 0\n' > .git/hooks/pre-push
  chmod +x .git/hooks/pre-push
  cp -p .git/hooks/pre-push "$orig"
  inst install --git
  cp -p .git/hooks/pre-push "$gitonly"
  inst install --ledger
  assert_eq "1 1" "$(grep -c '^# doc-superpowers:begin' .git/hooks/pre-push) $(lgh_blocks .git/hooks/pre-push)" "your hook holds both blocks"
  inst uninstall --ledger
  assert_true "uninstall --ledger takes only the ledger block" cmp -s "$gitonly" .git/hooks/pre-push
  inst install --ledger
  inst uninstall --git
  assert_eq "0 1" "$(grep -c '^# doc-superpowers:begin' .git/hooks/pre-push || true) $(lgh_blocks .git/hooks/pre-push)" "uninstall --git takes only its block"
  inst uninstall --ledger
  assert_true "…both gone: your hook byte-for-byte" cmp -s "$orig" .git/hooks/pre-push
  # An unpaired ledger marker: refused, nothing changed.
  printf '#!/bin/sh\n%s\necho half\n' "$LGH_BEGIN" > .git/hooks/pre-commit
  chmod +x .git/hooks/pre-commit
  before=$(_tree_state)
  inst install --ledger
  assert_eq "1" "$IRC" "an unpaired '$LGH_BEGIN' line: install --ledger exits 1"
  assert_contains "$IOUT" "ledger-superpowers" "…naming the marker"
  assert_eq "$before" "$(_tree_state)" "…nothing changed"
  teardown
}

test_ledger_install_order_git_then_ledger() {
  echo "test: ledger: install --git then --ledger — the block goes into the git tier's hooks after their header comments; status --git stays ✓; re-running either install changes nothing"
  lgh_fixture
  local saved h
  saved=$(harness_mktemp_d saved)
  inst install --git
  inst install --ledger
  assert_eq "0" "$IRC" "exit 0"
  for h in pre-commit pre-push; do
    assert_eq "1" "$(lgh_blocks ".git/hooks/$h")" "$h: one ledger block"
    assert_contains "$(sed -n 2p ".git/hooks/$h")" "doc-superpowers hook v1" "$h: still the git tier's hook (its marker on line 2)"
    assert_eq "#" "$(awk -v b="$LGH_BEGIN" 'index($0, b) == 1 { print substr(prev, 1, 1); exit } { prev = $0 }' ".git/hooks/$h")" "$h: the block right after the header comments"
    cp -p ".git/hooks/$h" "$saved/$h"
  done
  inst status --git
  assert_contains "$(grep ' pre-commit ' <<<"$IOUT")" "✓" "status --git: pre-commit ✓ (the ledger block aside)"
  assert_contains "$(grep ' pre-push ' <<<"$IOUT")" "✓" "…pre-push ✓"
  inst install --git
  inst install --ledger
  for h in pre-commit pre-push; do
    assert_true "$h: re-running install --git and --ledger changes nothing" cmp -s "$saved/$h" ".git/hooks/$h"
  done
  assert_file_not_exists .git/hooks/.doc-superpowers-pre-commit "no local copy (the git tier's hook is whole)"
  lgh_bad_item
  git add -A
  run_hooked -- git commit -qm bad
  assert_eq "1" "$RUN_RC" "the ledger leg blocks an invalid item"
  teardown
}

test_ledger_install_order_ledger_then_git() {
  echo "test: ledger: install --ledger then --git gives the same hooks as --git then --ledger; uninstall --git hands back the ledger-only hooks"
  local saved lonly h
  saved=$(harness_mktemp_d saved)
  lonly=$(harness_mktemp_d lonly)
  lgh_fixture
  inst install --git
  inst install --ledger
  for h in pre-commit pre-push post-commit; do cp ".git/hooks/$h" "$saved/$h"; done
  teardown
  lgh_fixture
  inst install --ledger
  for h in pre-commit pre-push post-commit; do cp -p ".git/hooks/$h" "$lonly/$h"; done
  assert_eq "#!/bin/sh" "$(sed -n 1p .git/hooks/pre-commit)" "--ledger alone: a #!/bin/sh hook…"
  assert_contains "$(sed -n 2p .git/hooks/pre-commit)" "$LGH_BEGIN" "…holding the block"
  inst install --git
  assert_eq "0" "$IRC" "install --git over the ledger's hooks: exit 0"
  for h in pre-commit pre-push post-commit; do
    assert_true "$h: the same file as --git then --ledger" cmp -s "$saved/$h" ".git/hooks/$h"
  done
  assert_file_not_exists .git/hooks/.doc-superpowers-pre-commit "the git tier wrote its hook whole (no local copy)"
  inst status --git
  assert_contains "$(grep ' pre-commit ' <<<"$IOUT")" "✓" "status --git: pre-commit ✓"
  inst uninstall --git
  for h in pre-commit pre-push post-commit; do
    assert_true "$h: uninstall --git hands back the ledger-only hook" cmp -s "$lonly/$h" ".git/hooks/$h"
  done
  teardown
}

test_ledger_uninstall_each_tier_independent() {
  echo "test: ledger: each uninstall takes its own tier or set only — --ledger and --ledger-claude leave git and Claude as a plain install has them, and each other; --git and --claude leave both ledger sets working; all gone leave nothing"
  lgh_fixture
  local plain before h
  plain=$(harness_mktemp_d plain)
  before=$(_tree_state)
  inst install --git --claude
  for h in pre-commit pre-push; do cp ".git/hooks/$h" "$plain/$h"; done
  cp .claude/settings.local.json "$plain/settings"
  cp .git/info/exclude "$plain/exclude"
  inst install --ledger --ledger-claude
  assert_eq "0" "$IRC" "install --ledger --ledger-claude: exit 0"
  assert_contains "$(jq -c '.hooks.SessionStart' .claude/settings.local.json)" "ledger-session-notices.sh" "SessionStart → ledger-session-notices.sh"
  assert_eq '"Write|Edit|MultiEdit"' "$(jq -c '[.hooks.PostToolUse[] | select(any(.hooks[]; .command | contains("ledger-state-watch.sh")))][0].matcher' .claude/settings.local.json)" "PostToolUse (Write|Edit|MultiEdit) → ledger-state-watch.sh"
  inst uninstall --ledger
  assert_eq "0" "$IRC" "uninstall --ledger: exit 0"
  for h in pre-commit pre-push; do
    assert_true "$h: as the git tier alone has it" cmp -s "$plain/$h" ".git/hooks/$h"
  done
  assert_file_not_exists .git/hooks/post-commit "post-commit (the set created it) is removed"
  assert_contains "$(jq -c '.hooks.SessionStart' .claude/settings.local.json)" "ledger-session-notices.sh" "…the --ledger-claude set stays"
  inst install --ledger
  inst uninstall --ledger-claude
  assert_eq "0" "$IRC" "uninstall --ledger-claude: exit 0"
  assert_eq "1 1 1" "$(lgh_legs)" "…the --ledger blocks stay"
  inst uninstall --ledger
  assert_eq "$(jq -S . "$plain/settings")" "$(jq -S . .claude/settings.local.json)" "the settings: the Claude tier's entries alone"
  assert_true "info/exclude: as the Claude tier has it" cmp -s "$plain/exclude" .git/info/exclude
  assert_file_not_exists .claude/hooks/doc-superpowers/ledger-state-watch.sh "the ledger scripts are removed"
  assert_file_exists .claude/hooks/doc-superpowers/hook-lib.sh "…hook-lib.sh stays (the Claude tier's)"
  # The other way round: --git and --claude go; the ledger set stays and works.
  inst install --ledger --ledger-claude
  inst uninstall --git
  assert_eq "1 1 1" "$(lgh_legs)" "uninstall --git keeps every ledger block"
  assert_not_contains "$(head -5 .git/hooks/pre-commit)" "doc-superpowers hook v" "…in hooks no longer the git tier's"
  inst uninstall --claude
  assert_eq "0" "$IRC" "uninstall --claude: exit 0"
  assert_eq "PostToolUse SessionStart" "$(jq -r '[.hooks | keys[]] | join(" ")' .claude/settings.local.json 2>/dev/null)" "the ledger's Claude events stay"
  assert_eq "0" "$(jq '[.hooks[][].hooks[].command | select(contains("ledger-") | not)] | length' .claude/settings.local.json 2>/dev/null)" "…alone"
  assert_file_exists .claude/hooks/doc-superpowers/hook-lib.sh "hook-lib.sh stays (the ledger scripts source it)"
  assert_file_not_exists .claude/hooks/doc-superpowers/session-summary.sh "the Claude tier's scripts are gone"
  assert_true "the per-user files stay out of git (the ledger's exclude block)" git check-ignore -q .claude/settings.local.json
  run_claude_hook SessionStart ledger-session-notices "$LGH_SESSION"
  assert_eq "0|" "$RUN_RC|$RUN_OUT" "the ledger SessionStart hook still runs (in-flight off: silent)"
  lgh_bad_item
  git add -A
  run_hooked -- git commit -qm bad
  assert_eq "1" "$RUN_RC" "the ledger pre-commit leg still blocks an invalid item"
  git reset -q
  rm -f docs/issues/bad.md
  inst uninstall --ledger --ledger-claude
  assert_eq "$before" "$(_tree_state)" "all uninstalled: hooks, settings, info/exclude, git config as before"
  teardown
}

test_ledger_pre_commit_blocks_invalid() {
  echo "test: ledger: pre-commit block — validate --staged exit 1 (findings) or 2 (could not run) blocks; DOC_SUPERPOWERS_LEDGER_SKIP=1 bypasses with a reason line; a valid item passes"
  lgh_fixture
  inst install --ledger
  local head
  head=$(git rev-parse HEAD)
  lgh_bad_item
  git add -A
  run_hooked -- git commit -qm bad
  assert_eq "1" "$RUN_RC" "an item in no registered ledger: the commit is blocked"
  assert_contains "$RUN_OUT$RUN_ERR" "nope" "…the finding names it"
  assert_contains "$RUN_ERR" "DOC_SUPERPOWERS_LEDGER_SKIP=1" "…and says how to bypass"
  assert_eq "$head" "$(git rev-parse HEAD)" "…no commit made"
  run_hooked DOC_SUPERPOWERS_LEDGER_SKIP=1 -- git commit -qm bad
  assert_eq "0" "$RUN_RC" "DOC_SUPERPOWERS_LEDGER_SKIP=1: the commit goes through"
  assert_contains "$RUN_ERR" "DOC_SUPERPOWERS_LEDGER_SKIP=1" "…with a line saying why the check was skipped"
  lgh_item docs/issues/good.md "key: x-1" "ledger: x" "status: Open" "summary: A valid item with its key"
  git add -A
  run_hooked -- git commit -qm good
  assert_eq "0" "$RUN_RC" "a valid item: the commit goes through"
  head=$(git rev-parse HEAD)
  printf 'not json\n' > docs/ledger/config.json
  echo y > src/y.js
  git add src/y.js
  run_hooked -- git commit -qm y
  assert_eq "1" "$RUN_RC" "validate --staged cannot run (exit 2): blocked too"
  assert_contains "$RUN_ERR" "exited 2" "…saying so"
  assert_eq "$head" "$(git rev-parse HEAD)" "…no commit made"
  teardown
}

test_ledger_pre_push_refuses_provisional_cas() {
  echo "test: ledger: pre-push block — keys.mode cas refuses a push adding a provisional key (an existing branch or a new one); DOC_SUPERPOWERS_LEDGER_SKIP=1 bypasses"
  lgh_fixture
  lgh_remote
  inst install --ledger
  local h before
  h=$(lgh_hex4 "docs/issues/n b.md")
  lgh_item "docs/issues/n b.md" "key: x-~$h" "ledger: x" "status: Open" "summary: Filed offline, a provisional key"
  git add -A
  git commit -qm n --no-verify
  before=$(git --git-dir="$LGH_REMOTE" rev-parse main)
  run_hooked -- git push -q origin main
  assert_true "a provisional key in the pushed commits: refused (rc $RUN_RC)" test "$RUN_RC" != 0
  assert_contains "$RUN_OUT$RUN_ERR" "x-~$h" "…naming the key"
  assert_contains "$RUN_OUT$RUN_ERR" "ledger finalize" "…and the fix"
  assert_eq "$before" "$(git --git-dir="$LGH_REMOTE" rev-parse main)" "…the remote is unchanged"
  run_hooked -- git push -q origin main:refs/heads/fresh
  assert_true "a new branch carrying it: refused too (rc $RUN_RC)" test "$RUN_RC" != 0
  assert_eq "" "$(git --git-dir="$LGH_REMOTE" rev-parse -q --verify refs/heads/fresh || true)" "…no branch created"
  run_hooked DOC_SUPERPOWERS_LEDGER_SKIP=1 -- git push -q origin main
  assert_eq "0" "$RUN_RC" "DOC_SUPERPOWERS_LEDGER_SKIP=1: pushed"
  assert_contains "$RUN_ERR" "DOC_SUPERPOWERS_LEDGER_SKIP=1" "…with a reason line"
  assert_eq "$(git rev-parse HEAD)" "$(git --git-dir="$LGH_REMOTE" rev-parse main)" "…the remote has it"
  teardown
}

test_ledger_pre_push_refuses_long_provisional_cas() {
  echo "test: ledger: pre-push block — keys.mode cas refuses a push adding a 6-hex provisional key (Task 16c U9: provisional keys are 4–8 hex)"
  lgh_fixture
  lgh_remote
  inst install --ledger
  local before
  lgh_item docs/issues/n.md "key: x-~$(lgh_hex4 docs/issues/n.md)e0" "ledger: x" "status: Open" "summary: Filed offline, a lengthened provisional key"
  git add -A
  git commit -qm n --no-verify
  before=$(git --git-dir="$LGH_REMOTE" rev-parse main)
  run_hooked -- git push -q origin main
  assert_true "a 6-hex provisional key in the pushed commits: refused (rc $RUN_RC)" test "$RUN_RC" != 0
  assert_contains "$RUN_OUT$RUN_ERR" "x-~$(lgh_hex4 docs/issues/n.md)e0" "…naming the key"
  assert_eq "$before" "$(git --git-dir="$LGH_REMOTE" rev-parse main)" "…the remote is unchanged"
  teardown
}

test_ledger_pre_push_allows_provisional_merge_mode() {
  echo "test: ledger: pre-push block — keys.mode merge lets a provisional key through"
  lgh_fixture '{"keys":{"mode":"merge"}}'
  lgh_remote
  inst install --ledger
  local h log wrap old
  log=$(harness_mktemp calls)
  wrap=$(lgh_wrap "$log")
  h=$(lgh_hex4 "docs/issues/n.md")
  lgh_item docs/issues/n.md "key: x-~$h" "ledger: x" "status: Open" "summary: Filed offline, a provisional key"
  git add -A
  git commit -qm n --no-verify
  old=$(git rev-parse origin/main)
  run_hooked DOC_TOOLS="$wrap" -- git push -q origin main
  assert_eq "0" "$RUN_RC" "merge mode: the push goes through"
  assert_contains "$(cat "$log")" "ledger validate --pushed $old..$(git rev-parse HEAD)" "…after the ledger block checked it"
  assert_eq "$(git rev-parse HEAD)" "$(git --git-dir="$LGH_REMOTE" rev-parse main)" "…the remote has it"
  teardown
}

test_ledger_pre_push_stdin_replayed() {
  echo "test: ledger: pre-push block — captures the ref lines and replays them, so the git tier's leg and your hook see the same lines"
  lgh_fixture
  lgh_remote
  local log wrap i old new line
  log=$(harness_mktemp calls)
  wrap=$(lgh_wrap "$log")
  # The git tier owning pre-push: its release reminder reads the ref lines.
  git tag v0
  for i in 1 2 3 4 5 6; do
    echo "$i" > "src/f$i.js"
    git add -A
    git commit -qm "c$i"
  done
  inst install --git --ledger
  old=$(git rev-parse origin/main)
  new=$(git rev-parse HEAD)
  run_hooked DOC_TOOLS="$wrap" -- git push origin main
  assert_eq "0" "$RUN_RC" "the push goes through"
  assert_contains "$(cat "$log")" "ledger validate --pushed $old..$new" "the ledger block read the ref line"
  assert_contains "$RUN_OUT$RUN_ERR" "6 commits since v0 on main" "…and the git tier's leg read it after (replayed)"
  # A hook of yours holding both blocks: every part sees the same line.
  inst uninstall --git --ledger
  printf '#!/bin/sh\n# yours\ncat > "$(git rev-parse --git-dir)/yours-push.log"\nexit 0\n' > .git/hooks/pre-push
  chmod +x .git/hooks/pre-push
  inst install --git --ledger
  printf '#!/bin/sh\ncat > "$(git rev-parse --git-dir)/ours-push.log"\n' > .git/hooks/.doc-superpowers-pre-push
  : > "$log"
  echo 7 > src/f7.js
  git add -A
  git commit -qm c7 --no-verify
  old=$(git rev-parse origin/main)
  new=$(git rev-parse HEAD)
  line="refs/heads/main $new refs/heads/main $old"
  run_hooked DOC_TOOLS="$wrap" -- git push origin main
  assert_eq "0" "$RUN_RC" "the push goes through"
  assert_eq "$line" "$(cat .git/ours-push.log 2>/dev/null)" "the git tier's block: the ref line"
  assert_eq "$line" "$(cat .git/yours-push.log 2>/dev/null)" "your hook: the same line"
  assert_contains "$(cat "$log")" "ledger validate --pushed $old..$new" "the ledger block: the same push"
  teardown
}

test_ledger_pre_push_foreign_stdin_intact() {
  echo "test: ledger: pre-push (R6) — the block goes before your pre-push code, which still reads exactly git's ref lines (a token guard reading stdin is not bypassed); no temp file is left, pushed or refused"
  lgh_fixture
  lgh_remote
  local tmpd want h old
  tmpd=$(harness_mktemp_d pushtmp)
  printf '#!/bin/sh\n# a storage-token guard: reads the pushed refs on stdin\ncat > "$(git rev-parse --git-dir)/guard-saw.log"\nexit 0\n' > .git/hooks/pre-push
  chmod +x .git/hooks/pre-push
  inst install --ledger
  assert_contains "$(sed -n 3p .git/hooks/pre-push)" "$LGH_BEGIN" "the ledger block goes before your guard's code"
  git branch side
  echo a > src/a.js
  git add -A
  git commit -qm a --no-verify
  git checkout -q side
  echo b > src/b.js
  git add -A
  git commit -qm b --no-verify
  git checkout -q main
  want=$(printf 'refs/heads/main %s refs/heads/main %s\nrefs/heads/side %s refs/heads/side %s\n' \
    "$(git rev-parse main)" "$(git rev-parse origin/main)" "$(git rev-parse side)" 0000000000000000000000000000000000000000 | LC_ALL=C sort)
  run_hooked TMPDIR="$tmpd" -- git push -q origin main side
  assert_eq "0" "$RUN_RC" "two refs pushed: exit 0"
  assert_eq "$want" "$(LC_ALL=C sort .git/guard-saw.log 2>/dev/null)" "your guard read exactly git's two ref lines"
  assert_eq "0" "$(find "$tmpd" -name 'doc-sp-ledger-push.*' | wc -l | tr -d ' ')" "…and no temp file is left"
  h=$(lgh_hex4 "docs/issues/n.md")
  lgh_item docs/issues/n.md "key: x-~$h" "ledger: x" "status: Open" "summary: Filed offline, a provisional key"
  git add -A
  git commit -qm n --no-verify
  rm -f .git/guard-saw.log
  run_hooked TMPDIR="$tmpd" -- git push -q origin main
  assert_true "a provisional key: refused (rc $RUN_RC)" test "$RUN_RC" != 0
  assert_eq "0" "$(find "$tmpd" -name 'doc-sp-ledger-push.*' | wc -l | tr -d ' ')" "…no temp file left either"
  old=$(git rev-parse origin/main)
  run_hooked TMPDIR="$tmpd" DOC_SUPERPOWERS_LEDGER_SKIP=1 -- git push -q origin main
  assert_eq "0" "$RUN_RC" "DOC_SUPERPOWERS_LEDGER_SKIP=1: pushed"
  assert_eq "refs/heads/main $(git rev-parse main) refs/heads/main $old" \
    "$(cat .git/guard-saw.log 2>/dev/null)" "…your guard still read git's ref line"
  teardown
}

# lgh_guard <hook> <#! line>: a foreign pre-push guard that counts the ref
# lines it reads on stdin (to stderr: "guard saw <n> line(s)").
lgh_guard() {
  printf '%s\n# a storage-token guard: reads the pushed refs on stdin\nn=0\nwhile read -r l; do n=$((n + 1)); done\necho "guard saw $n line(s)" >&2\nexit 0\n' "$2" > "$1"
  chmod +x "$1"
}

# lgh_dry_push_full_disk: `git push --dry-run origin main` (pre-push runs; git
# writes no file) with every file write failing (ulimit -f 0), stderr through
# a pipe (a file would fail too); "push-rc=<rc>" closes RUN_OUT.
lgh_dry_push_full_disk() {
  run_hooked TMPDIR="$1" -- sh -c '(ulimit -f 0; git push --dry-run origin main; echo "push-rc=$?") 2>&1 | cat'
}

test_ledger_pre_push_copy_failure_refuses() {
  echo "test: ledger (fix round 1, I1): when git's ref lines cannot be copied (every file write fails), the ledger block and the git tier's integration block refuse the push instead of handing your guard an empty stdin; no temp file is left"
  lgh_fixture
  lgh_remote
  local tmpd
  tmpd=$(harness_mktemp_d pushtmp)
  echo a > src/a.js
  git add -A
  git commit -qm a --no-verify
  # The ledger block, before a bash guard (bash: the suite's interpreter).
  lgh_guard .git/hooks/pre-push '#!/usr/bin/env bash'
  inst install --ledger
  run_hooked TMPDIR="$tmpd" -- sh -c '(git push --dry-run origin main; echo "push-rc=$?") 2>&1 | cat'
  assert_contains "$RUN_OUT" "guard saw 1 line(s)" "control: the guard reads git's ref line"
  assert_contains "$RUN_OUT" "push-rc=0" "…and the dry run goes through"
  lgh_dry_push_full_disk "$tmpd"
  assert_contains "$RUN_OUT" "push-rc=1" "the copy fails: the ledger block refuses the push"
  assert_contains "$RUN_OUT" "ledger: push refused" "…with its reason line"
  assert_not_contains "$RUN_OUT" "guard saw 0 line(s)" "…never handing your guard an empty stdin"
  assert_eq "0" "$(find "$tmpd" -name 'doc-sp-*' | wc -l | tr -d ' ')" "…and no temp file is left"
  # The same block in a POSIX sh guard.
  inst uninstall --ledger
  lgh_guard .git/hooks/pre-push '#!/bin/sh'
  inst install --ledger
  lgh_dry_push_full_disk "$tmpd"
  assert_contains "$RUN_OUT" "push-rc=1" "a #!/bin/sh hook: refused too"
  assert_not_contains "$RUN_OUT" "guard saw 0 line(s)" "…your guard never runs on an empty stdin"
  assert_eq "0" "$(find "$tmpd" -name 'doc-sp-*' | wc -l | tr -d ' ')" "…no temp file left"
  # The git tier's integration block (no ledger), before a bash guard.
  inst uninstall --ledger
  lgh_guard .git/hooks/pre-push '#!/usr/bin/env bash'
  inst install --git
  assert_contains "$(sed -n 2p .git/hooks/pre-push)" "# doc-superpowers:begin" "the git tier's block is in your hook"
  run_hooked TMPDIR="$tmpd" -- sh -c '(git push --dry-run origin main; echo "push-rc=$?") 2>&1 | cat'
  assert_contains "$RUN_OUT" "guard saw 1 line(s)" "control: the guard reads git's ref line after the git tier's block"
  lgh_dry_push_full_disk "$tmpd"
  assert_contains "$RUN_OUT" "push-rc=1" "the copy fails: the git tier's block refuses the push"
  assert_contains "$RUN_OUT" "doc-superpowers: push refused" "…with its reason line"
  assert_not_contains "$RUN_OUT" "guard saw 0 line(s)" "…never handing your guard an empty stdin"
  assert_eq "0" "$(find "$tmpd" -name 'doc-sp-*' | wc -l | tr -d ' ')" "…and no temp file is left"
  teardown
}

test_ledger_git_status_flags_old_pre_push_block() {
  echo "test: ledger (fix round 1, I1): status --git compares the whole integration block, so a pre-push block of the shape that failed open reads as outdated"
  setup
  printf '#!/bin/sh\necho yours\n' > .git/hooks/pre-push
  chmod +x .git/hooks/pre-push
  inst install --git
  inst status --git
  assert_contains "$(grep ' pre-push ' <<<"$IOUT")" "✓" "the current block: ✓"
  # The earlier block: an unchecked copy of the ref lines.
  awk 'index($0, "  if ! cat > ") == 1 { print "  cat > \"$DOC_SP_IN\"; bash \"$DOC_SP_HOOK\" \"$@\" < \"$DOC_SP_IN\" || true; exec < \"$DOC_SP_IN\"; rm -f \"$DOC_SP_IN\""; skip = 1; next }
       skip && index($0, "  bash ") == 1 { skip = 0; next } { print }' .git/hooks/pre-push > .git/pre-push.old
  cat .git/pre-push.old > .git/hooks/pre-push
  inst status --git
  assert_contains "$(grep ' pre-push ' <<<"$IOUT")" "outdated" "the earlier block: ⚠ outdated (re-run install --git)"
  teardown
}

test_ledger_pre_push_delete_replayed() {
  echo "test: ledger (fix round 1, m3): a delete-only push — the ledger block checks nothing (deletions are skipped) and your guard still reads git's delete line"
  lgh_fixture
  lgh_remote
  local old
  git push -q origin main:refs/heads/side
  old=$(git --git-dir="$LGH_REMOTE" rev-parse side)
  printf '#!/bin/sh\n# a guard\ncat > "$(git rev-parse --git-dir)/guard-saw.log"\nexit 0\n' > .git/hooks/pre-push
  chmod +x .git/hooks/pre-push
  inst install --ledger
  run_hooked -- git push -q origin :refs/heads/side
  assert_eq "0" "$RUN_RC" "the delete goes through"
  assert_eq "(delete) 0000000000000000000000000000000000000000 refs/heads/side $old" "$(cat .git/guard-saw.log 2>/dev/null)" "your guard read git's delete line"
  assert_eq "" "$(git --git-dir="$LGH_REMOTE" rev-parse -q --verify refs/heads/side || true)" "…and the branch is gone"
  teardown
}

test_ledger_post_commit_batch_ssh() {
  echo "test: ledger (fix round 1, I2): the background in-flight push never prompts — ssh runs with -o BatchMode=yes, following git's precedence (added to GIT_SSH_COMMAND, else core.sshCommand, else — unless GIT_SSH names the program — ssh), GIT_SSH left alone, GIT_TERMINAL_PROMPT=0, GCM_INTERACTIVE=never"
  lgh_fixture
  inst install --ledger
  local wrap out n
  wrap=$(harness_mktemp wrap)
  printf '#!/bin/sh\nif [ "$2" = inflight ]; then\n  { echo "ssh=${GIT_SSH_COMMAND-<unset>}"; echo "gitssh=${GIT_SSH-<unset>}"; echo "prompt=${GIT_TERMINAL_PROMPT-<unset>}"; echo "gcm=${GCM_INTERACTIVE-<unset>}"; } > "$LGH_OUT.tmp" && mv "$LGH_OUT.tmp" "$LGH_OUT"\n  exit 0\nfi\nexec "%s" "$@"\n' "$DOC_TOOLS" > "$wrap"
  chmod +x "$wrap"
  # lgh_env_commit <name> [VAR=value …]: commit; wait (30 s) for the job's env.
  lgh_env_commit() {
    local name="$1"
    shift
    out="$TEST_DIR/.git/env-$name"
    echo "$name" > "src/$name.js"
    git add -A
    (
      unset GIT_SSH GIT_SSH_COMMAND GIT_TERMINAL_PROMPT GCM_INTERACTIVE
      run_hooked DOC_TOOLS="$wrap" LGH_OUT="$out" ${1+"$@"} -- git commit -qm "$name"
    )
    n=0
    while [ ! -e "$out" ] && [ "$n" -lt 300 ]; do
      sleep 0.1
      n=$((n + 1))
    done
  }
  lgh_env_commit plain
  assert_eq "ssh=ssh -o BatchMode=yes|gitssh=<unset>|prompt=0|gcm=never" "$(paste -sd '|' "$out" 2>/dev/null)" "nothing set: ssh -o BatchMode=yes; no prompts"
  git config core.sshCommand "ssh -i key"
  lgh_env_commit sshcommand
  assert_contains "$(cat "$out" 2>/dev/null)" "ssh=ssh -i key -o BatchMode=yes" "core.sshCommand kept, BatchMode added"
  lgh_env_commit preset GIT_SSH_COMMAND="ssh -v"
  assert_contains "$(cat "$out" 2>/dev/null)" "ssh=ssh -v -o BatchMode=yes" "a preset GIT_SSH_COMMAND kept (it wins over core.sshCommand), BatchMode added"
  # git's precedence: GIT_SSH_COMMAND > core.sshCommand > GIT_SSH > ssh. Only
  # when neither of the first two is set does GIT_SSH name the program git runs.
  lgh_env_commit gitsshcore GIT_SSH=/usr/local/bin/my-ssh
  assert_contains "$(cat "$out" 2>/dev/null)" "ssh=ssh -i key -o BatchMode=yes" "GIT_SSH and core.sshCommand set: git runs core.sshCommand, so BatchMode goes on it"
  assert_contains "$(cat "$out" 2>/dev/null)" "gitssh=/usr/local/bin/my-ssh" "…GIT_SSH left alone"
  lgh_env_commit gitsshpreset GIT_SSH=/usr/local/bin/my-ssh GIT_SSH_COMMAND="ssh -v"
  assert_contains "$(cat "$out" 2>/dev/null)" "ssh=ssh -v -o BatchMode=yes" "GIT_SSH and GIT_SSH_COMMAND set: git runs GIT_SSH_COMMAND, so BatchMode goes on it"
  git config --unset core.sshCommand
  lgh_env_commit gitssh GIT_SSH=/usr/local/bin/my-ssh
  assert_contains "$(cat "$out" 2>/dev/null)" "ssh=<unset>" "GIT_SSH alone (no core.sshCommand): GIT_SSH_COMMAND not added"
  assert_contains "$(cat "$out" 2>/dev/null)" "gitssh=/usr/local/bin/my-ssh" "…GIT_SSH left alone"
  assert_contains "$(cat "$out" 2>/dev/null)" "prompt=0" "…and still no terminal prompt"
  teardown
}

test_ledger_session_hook_budget() {
  echo "test: ledger (fix round 1, I3): a SessionStart run past its 2 s budget is cut — the hook returns in about 2 s with the '(budget)' line; in-flight awareness off: doc-tools.sh is not run at all"
  lgh_fixture '{"inflight":{"enabled":true}}'
  inst install --ledger-claude
  local slow log t0 t1
  log=$(harness_mktemp calls)
  slow=$(harness_mktemp slow)
  printf '#!/bin/sh\necho called >> "%s"\nsleep 10\necho "stop late other no PR files:f — x → y"\n' "$log" > "$slow"
  chmod +x "$slow"
  t0=$(date +%s)
  run_claude_hook SessionStart ledger-session-notices "$LGH_SESSION" DOC_TOOLS="$slow"
  t1=$(date +%s)
  assert_true "it returns well before the 10 s stub ($((t1 - t0)) s; budget 2 s)" test "$((t1 - t0))" -le 5
  assert_contains "$(jq -r '.systemMessage // empty' <<<"$RUN_OUT" 2>/dev/null)" "(budget)" "…with the budget line"
  printf '{}\n' > docs/ledger/config.json
  : > "$log"
  run_claude_hook SessionStart ledger-session-notices "$LGH_SESSION" DOC_TOOLS="$slow"
  assert_eq "0||" "$RUN_RC|$RUN_OUT|$(cat "$log")" "in-flight awareness off: silent, doc-tools.sh never run"
  teardown
}

test_ledger_claude_tracked_note_names_flag() {
  echo "test: ledger (fix round 1, m1): the tracked-files note from --ledger-claude tells teammates to re-run --ledger-claude (not --claude, which would install the general tier)"
  lgh_fixture
  mkdir -p .claude
  printf '{}\n' > .claude/settings.local.json
  git add -f .claude/settings.local.json
  git commit -qm tracked
  inst install --ledger-claude
  assert_contains "$IOUT" "'install.sh install --ledger-claude' after pulling" "the note names --ledger-claude"
  assert_not_contains "$IOUT" "'install.sh install --claude' after pulling" "…not --claude"
  teardown
}

test_ledger_post_commit_backgrounds() {
  echo "test: ledger: post-commit block — ledger inflight --push runs in the background (the commit does not wait), its output in <git common dir>/doc-superpowers/ledger/push.log; the test waits for it (sentinel, timeout)"
  lgh_fixture '{"base":"origin/main","inflight":{"enabled":true,"host_id":"hosta"}}'
  lgh_remote
  inst install --ledger
  git checkout -q -b topic
  local wrap go sent n=0 ref="refs/doc-superpowers/inflight/hosta/topic" log
  go="$TEST_DIR/.git/lgh-go"
  sent="$TEST_DIR/.git/lgh-done"
  wrap=$(harness_mktemp wrap)
  printf '#!/bin/sh\nif [ "$2" = inflight ]; then\n  n=0\n  while [ ! -e "%s" ] && [ "$n" -lt 300 ]; do sleep 0.1; n=$((n + 1)); done\n  "%s" "$@"; rc=$?\n  echo "$rc" > "%s"\n  exit "$rc"\nfi\nexec "%s" "$@"\n' \
    "$go" "$DOC_TOOLS" "$sent" "$DOC_TOOLS" > "$wrap"
  chmod +x "$wrap"
  echo work > work.txt
  git add work.txt
  run_hooked DOC_TOOLS="$wrap" -- git commit -qm "topic work"
  assert_eq "0" "$RUN_RC" "the commit succeeds"
  assert_file_not_exists "$sent" "…and returns while the push still waits (it runs in the background, holding none of the commit's output)"
  : > "$go"
  while [ ! -e "$sent" ] && [ "$n" -lt 300 ]; do
    sleep 0.1
    n=$((n + 1))
  done
  assert_file_exists "$sent" "the background push finished (sentinel, within 30 s)"
  assert_eq "0" "$(cat "$sent" 2>/dev/null)" "…exit 0"
  log="$(git rev-parse --git-common-dir)/doc-superpowers/ledger/push.log"
  assert_contains "$(cat "$log" 2>/dev/null)" "pushed $(git rev-parse --short HEAD) to origin $ref" "its output is in push.log"
  assert_eq "$(git rev-parse HEAD)" "$(git --git-dir="$LGH_REMOTE" rev-parse -q --verify "$ref" || true)" "…and the in-flight ref is on the remote"
  teardown
}

test_ledger_session_hook_wraps_verb() {
  echo "test: ledger: SessionStart (Task 16c U4) — a thin wrapper over 'doc-tools.sh ledger notices --hook', offline, the event on its stdin: what the verb prints is the hook's output, verbatim; silent when it prints nothing; a verb that fails (one that predates --hook): one 'cannot list' line; DOC_SUPERPOWERS_LEDGER_SKIP=1: nothing run; the real doc-tools.sh, in-flight awareness off: silent"
  lgh_fixture '{"inflight":{"enabled":true}}'
  inst install --ledger-claude
  local fake log obj
  log=$(harness_mktemp calls)
  fake=$(harness_mktemp fake)
  obj='{"systemMessage":"ledger: 1 in-flight notice(s)","hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"ledger: 1 in-flight notice(s)"}}'
  cat > "$fake" <<EOF
#!/bin/sh
printf '%s|offline=%s|' "\$*" "\${DOC_TOOLS_LEDGER_OFFLINE:-}" >> "$log"
cat >> "$log"
echo >> "$log"
[ -n "\${FAKE_NONE:-}" ] && exit 0
if [ -n "\${FAKE_OLD:-}" ]; then echo "ERROR: unknown option '--hook'." >&2; exit 3; fi
printf '%s\n' '$obj'
EOF
  chmod +x "$fake"
  run_claude_hook SessionStart ledger-session-notices "$LGH_SESSION" DOC_TOOLS="$fake"
  assert_eq "0|$obj" "$RUN_RC|$RUN_OUT" "the verb's object, verbatim"
  assert_eq "ledger notices --hook|offline=1|$LGH_SESSION" "$(cat "$log")" "one call: ledger notices --hook, offline, the SessionStart event on its stdin"
  run_claude_hook SessionStart ledger-session-notices "$LGH_SESSION" DOC_TOOLS="$fake" FAKE_NONE=1
  assert_eq "0|" "$RUN_RC|$RUN_OUT" "the verb prints nothing: silent"
  run_claude_hook SessionStart ledger-session-notices "$LGH_SESSION" DOC_TOOLS="$fake" FAKE_OLD=1
  assert_eq "0" "$RUN_RC" "a doc-tools.sh that predates --hook: exit 0"
  assert_contains "$(jq -r '.systemMessage // empty' <<<"$RUN_OUT" 2>/dev/null)" "ledger: cannot list the in-flight notices: unknown option '--hook'" "…one 'cannot list' line with its error"
  : > "$log"
  run_claude_hook SessionStart ledger-session-notices "$LGH_SESSION" DOC_TOOLS="$fake" DOC_SUPERPOWERS_LEDGER_SKIP=1
  assert_eq "0||" "$RUN_RC|$RUN_OUT|$(cat "$log")" "DOC_SUPERPOWERS_LEDGER_SKIP=1: off (nothing run)"
  printf '{}\n' > docs/ledger/config.json
  run_claude_hook SessionStart ledger-session-notices "$LGH_SESSION"
  assert_eq "0|" "$RUN_RC|$RUN_OUT" "the real doc-tools.sh, in-flight awareness off: silent"
  teardown
}

test_ledger_state_watch_advisory() {
  echo "test: ledger: PostToolUse(Write|Edit) state-watch — a write under state_watch.paths naming an item key and a state_watch pattern gets one advisory line naming 'doc-tools.sh ledger note <key> \"…\"'; anything else is silent; never blocks"
  lgh_fixture '{"state_watch":{"paths":["~/notes","scratch/*/state"],"patterns":["next:","Approved"]}}'
  inst install --ledger-claude
  lgh_watch "$(lgh_write_payload "$HOME/notes/today.md" "x-12 next: wire the hook")"
  assert_contains "$LGH_CTX" 'doc-tools.sh ledger note x-12 "…"' "a key and a pattern under ~/notes: the advisory names ledger note x-12"
  assert_eq "1" "$(printf '%s\n' "$LGH_CTX" | wc -l | tr -d ' ')" "…in one line"
  lgh_watch "$(lgh_edit_payload "$TEST_DIR/scratch/a/state/s.md" "APPROVED for x-3 by the owner")"
  assert_contains "$LGH_CTX" "ledger note x-3" "an Edit under scratch/*/state (relative, '*' one segment), pattern any case: advisory"
  lgh_watch "$(lgh_write_payload "$HOME/notes/today.md" "x-12 is a fine item")"
  assert_eq "" "$LGH_CTX" "a key but no pattern: silent"
  lgh_watch "$(lgh_write_payload "$HOME/notes/today.md" "next: tidy up")"
  assert_eq "" "$LGH_CTX" "a pattern but no key: silent"
  lgh_watch "$(lgh_write_payload "$HOME/notes/today.md" "next: q-4 on 2026-10-14")"
  assert_eq "" "$LGH_CTX" "only keys of no registered ledger (q-4, a date): silent"
  lgh_watch "$(lgh_write_payload "$HOME/elsewhere/today.md" "x-12 next: wire the hook")"
  assert_eq "" "$LGH_CTX" "outside state_watch.paths: silent"
  lgh_watch "$(lgh_write_payload "$HOME/notes2/today.md" "x-12 next: wire the hook")"
  assert_eq "" "$LGH_CTX" "a sibling sharing the prefix (~/notes2): silent"
  lgh_watch "$(lgh_write_payload "$TEST_DIR/scratch/a/b/state/s.md" "x-12 next: wire the hook")"
  assert_eq "" "$LGH_CTX" "'*' does not cross a '/': silent"
  lgh_watch '{not json'
  assert_eq "0|" "$RUN_RC|$RUN_OUT" "a payload it cannot read: silent, exit 0"
  lgh_watch '{"hook_event_name":"PostToolUse","tool_name":"Write","tool_input":{"content":"x-12 next: wire the hook"}}'
  assert_eq "0|" "$RUN_RC|$RUN_OUT" "a payload without file_path: silent, exit 0"
  lgh_watch "$(lgh_write_payload "$HOME/notes/today.md" "x-12 next: wire the hook")" DOC_SUPERPOWERS_LEDGER_SKIP=1
  assert_eq "" "$LGH_CTX" "DOC_SUPERPOWERS_LEDGER_SKIP=1: off"
  teardown
}

test_ledger_legs_honour_both_skips() {
  # Ruling (audit 2026-10-15): DOC_SUPERPOWERS_SKIP=1 bypasses all hooks, the
  # ledger legs included — beside DOC_SUPERPOWERS_LEDGER_SKIP=1, which
  # bypasses the ledger legs alone. The ledger block runs before the git
  # tier's own SKIP exit, so each leg checks both itself.
  echo "test: ledger: DOC_SUPERPOWERS_SKIP=1 and DOC_SUPERPOWERS_LEDGER_SKIP=1 each skip every ledger leg — pre-commit and pre-push with a line naming the variable, post-commit, SessionStart and state-watch silently"
  lgh_fixture '{"base":"origin/main","inflight":{"enabled":true,"host_id":"hosta"},"state_watch":{"paths":["~/notes"],"patterns":["next:"]}}'
  lgh_remote
  inst install --ledger --ledger-claude
  local var head h calls fake wrap n
  calls=$(harness_mktemp calls)
  # A stand-in doc-tools.sh for the post-commit leg: it logs its call and
  # pushes nothing (no background job outlives the test).
  wrap=$(harness_mktemp stub)
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\n' "$calls" > "$wrap"
  chmod +x "$wrap"
  fake=$(harness_mktemp fake)
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\nprintf "%%s\\n" %s\n' "$calls" \
    "'{\"systemMessage\":\"x\",\"hookSpecificOutput\":{\"hookEventName\":\"SessionStart\",\"additionalContext\":\"x\"}}'" > "$fake"
  chmod +x "$fake"
  for var in DOC_SUPERPOWERS_SKIP DOC_SUPERPOWERS_LEDGER_SKIP; do
    # pre-commit: an item in no registered ledger would block the commit.
    lgh_item "docs/issues/bad-$var.md" "key: nope-1" "ledger: nope" "status: Open" "summary: An item in no registered ledger"
    git add -A
    head=$(git rev-parse HEAD)
    run_hooked "$var=1" -- git commit -qm "bad ($var)"
    assert_eq "0" "$RUN_RC" "$var=1: pre-commit lets the commit through"
    assert_contains "$RUN_ERR" "ledger: validate --staged skipped ($var=1)" "…with a line naming $var"
    # pre-push: a provisional key would refuse the push (keys.mode cas).
    h=$(lgh_hex4 "docs/issues/p-$var.md")
    lgh_item "docs/issues/p-$var.md" "key: x-~$h" "ledger: x" "status: Open" "summary: Filed offline, a provisional key"
    git add -A
    git commit -qm "provisional ($var)" --no-verify
    run_hooked "$var=1" -- git push -q origin HEAD:main
    assert_eq "0" "$RUN_RC" "$var=1: pre-push lets the push through"
    assert_contains "$RUN_ERR" "ledger: pre-push check skipped ($var=1)" "…with a line naming $var"
    assert_eq "$(git rev-parse HEAD)" "$(git --git-dir="$LGH_REMOTE" rev-parse main)" "…the remote has it"
    # post-commit: no in-flight push is started (a control commit shows one is).
    git checkout -q -b "topic-$var"
    : > "$calls"
    echo "$var" > "skip-$var.txt"
    git add "skip-$var.txt"
    run_hooked "$var=1" DOC_TOOLS="$wrap" -- git commit -qm "skipped push ($var)" --no-verify
    assert_eq "0" "$RUN_RC" "$var=1: the commit succeeds"
    echo control > "control-$var.txt"
    git add "control-$var.txt"
    run_hooked DOC_TOOLS="$wrap" -- git commit -qm "control ($var)" --no-verify
    n=0
    while ! grep -q "inflight --push" "$calls" 2>/dev/null && [ "$n" -lt 300 ]; do
      sleep 0.1
      n=$((n + 1))
    done
    sleep 1
    assert_eq "1" "$(grep -c "inflight --push" "$calls" || true)" "$var=1: post-commit starts no in-flight push (the control commit's is the only one)"
    git checkout -q main
    # SessionStart and state-watch: doc-tools.sh is not run, nothing printed.
    : > "$calls"
    run_claude_hook SessionStart ledger-session-notices "$LGH_SESSION" DOC_TOOLS="$fake" "$var=1"
    assert_eq "0||" "$RUN_RC|$RUN_OUT|$(cat "$calls")" "$var=1: SessionStart is off (nothing run, nothing printed)"
    run_claude_hook PostToolUse ledger-state-watch "$(lgh_write_payload "$HOME/notes/today.md" "x-1 next: y")" DOC_TOOLS="$fake" "$var=1"
    assert_eq "0||" "$RUN_RC|$RUN_OUT|$(cat "$calls")" "$var=1: state-watch is off (nothing run, nothing printed)"
  done
  # Neither set: the SessionStart and state-watch legs do run (the control).
  run_claude_hook SessionStart ledger-session-notices "$LGH_SESSION" DOC_TOOLS="$fake"
  assert_contains "$(cat "$calls")" "ledger notices --hook" "neither variable: SessionStart runs ledger notices --hook"
  : > "$calls"
  run_claude_hook PostToolUse ledger-state-watch "$(lgh_write_payload "$HOME/notes/today.md" "x-1 next: y")" DOC_TOOLS="$fake"
  assert_contains "$(cat "$calls")" "state-watch --hook" "neither variable: state-watch runs ledger state-watch --hook (final review, Task 17 m6)"
  teardown
}

test_ledger_foreign_hook_runs_ledger_first() {
  echo "test: ledger: a hook of yours ending in 'exit 0' — the block goes after its #! and leading comments, before your code, so the exit cannot skip it; the mode is kept; uninstall restores it byte-for-byte"
  lgh_fixture
  local orig
  orig=$(harness_mktemp host)
  printf '#!/bin/sh\n# managed by the host repo: its own hook blocks\n# (keep this header)\necho "yours ran" >> .git/yours.log\nexit 0\n' > .git/hooks/pre-commit
  chmod 750 .git/hooks/pre-commit
  cp -p .git/hooks/pre-commit "$orig"
  inst install --ledger
  assert_eq "0" "$IRC" "exit 0"
  assert_eq "$(sed -n 1,3p "$orig")" "$(sed -n 1,3p .git/hooks/pre-commit)" "your #! line and leading comments stay first"
  assert_contains "$(sed -n 4p .git/hooks/pre-commit)" "$LGH_BEGIN" "…the block right after them"
  assert_eq "$(tail -n 2 "$orig")" "$(tail -n 2 .git/hooks/pre-commit)" "…your code after it, unchanged"
  assert_eq "$(ls -l "$orig" | cut -c1-10)" "$(ls -l .git/hooks/pre-commit | cut -c1-10)" "the mode is kept"
  lgh_bad_item
  git add -A
  run_hooked -- git commit -qm bad
  assert_eq "1" "$RUN_RC" "an invalid item is blocked although your hook ends in 'exit 0'"
  assert_file_not_exists .git/yours.log "…the ledger ran first"
  git reset -q
  rm -f docs/issues/bad.md
  echo ok > src/ok.js
  git add src/ok.js
  run_hooked -- git commit -qm ok
  assert_eq "0" "$RUN_RC" "a valid commit goes through"
  assert_eq "yours ran" "$(cat .git/yours.log 2>/dev/null)" "…and your hook ran"
  inst install --ledger
  assert_eq "1" "$(lgh_blocks .git/hooks/pre-commit)" "re-install: still one block"
  inst uninstall --ledger
  assert_true "uninstall restores your hook byte-for-byte" cmp -s "$orig" .git/hooks/pre-commit
  assert_eq "$(ls -l "$orig" | cut -c1-10)" "$(ls -l .git/hooks/pre-commit | cut -c1-10)" "…and its mode"
  teardown
}

test_ledger_state_watch_paths_spaces_tilde() {
  echo "test: ledger: state_watch.paths with spaces and '~' inside segments (an iCloud dir) — only a leading '~/' is \$HOME; nothing word-split or glob-expanded; only '*' is special"
  # shellcheck disable=SC2088  # tildes are the config's text, not the shell's
  local icloud='~/Library/Mobile Documents/com~apple~CloudDocs/claude-memory'
  lgh_fixture "$(jq -nc --arg a "$icloud" '{state_watch: {paths: [$a, "/srv/odd [dir]?/m*", "~nobody/x", "~/g*"], patterns: ["next:"]}}')"
  inst install --ledger-claude
  mkdir -p "$HOME/ga" "$HOME/gb"
  lgh_watch "$(lgh_write_payload "$HOME/Library/Mobile Documents/com~apple~CloudDocs/claude-memory/proj/MEMORY.md" "next: x-7 review")"
  assert_contains "$LGH_CTX" 'ledger note x-7 "…"' "spaces and com~apple~CloudDocs under \$HOME: advisory"
  lgh_watch "$(lgh_write_payload "$HOME/Library/Mobile Documents/com/claude-memory/MEMORY.md" "next: x-7 review")"
  assert_eq "" "$LGH_CTX" "…a mid-path '~' is no wildcard"
  lgh_watch "$(lgh_write_payload "/srv/odd [dir]?/memo/f.md" "next: x-7 review")"
  assert_contains "$LGH_CTX" "ledger note x-7" "'[', ']' and '?' are themselves; 'm*' matches memo"
  lgh_watch "$(lgh_write_payload "/srv/odd d?/memo/f.md" "next: x-7 review")"
  assert_eq "" "$LGH_CTX" "…'[dir]' is no character class"
  lgh_watch "$(lgh_write_payload "/srv/odd [dir]x/memo/f.md" "next: x-7 review")"
  assert_eq "" "$LGH_CTX" "…'?' is no wildcard"
  lgh_watch "$(lgh_write_payload "$TEST_DIR/~nobody/x/f.md" "next: x-7 review")"
  assert_contains "$LGH_CTX" "ledger note x-7" "'~nobody/x' (no '/' after '~'): a path in the project"
  lgh_watch "$(lgh_write_payload "$HOME/x/f.md" "next: x-7 review")"
  assert_eq "" "$LGH_CTX" "…never ~user expansion"
  lgh_watch "$(lgh_write_payload "$HOME/gc/f.md" "next: x-7 review")"
  assert_contains "$LGH_CTX" "ledger note x-7" "'~/g*' matches ~/gc, a directory that does not exist (a pattern, not a glob of the disk)"
  lgh_watch "$(lgh_write_payload "/gc/f.md" "next: x-7 review")" HOME=
  assert_eq "0|" "$RUN_RC|$LGH_CTX" "(fix round 1, m5) HOME empty: '~/g*' matches nothing (not /g*)"
  lgh_watch "$(lgh_write_payload "/Library/Mobile Documents/com~apple~CloudDocs/claude-memory/M.md" "next: x-7 review")" HOME=
  assert_eq "" "$LGH_CTX" "…nor does the iCloud entry"
  teardown
}

test_ledger_status_reports_set() {
  echo "test: ledger: status reports each ledger set in its own section (status --ledger, status --ledger-claude; plain status both) — ✓, ⚠ outdated, ✗"
  lgh_fixture
  local h t
  inst status --ledger
  assert_contains "$IOUT" "Ledger git hooks" "status --ledger: its section"
  assert_contains "$(grep ' pre-commit ' <<<"$IOUT")" "not installed" "…✗ before an install"
  assert_not_contains "$IOUT" "Git Hooks" "…and no tier"
  assert_not_contains "$IOUT" "Ledger Claude Code hooks" "…nor the other set"
  inst status --ledger-claude
  assert_contains "$IOUT" "Ledger Claude Code hooks" "status --ledger-claude: its section"
  assert_not_contains "$IOUT" "Ledger git hooks" "…alone"
  inst install --git --claude --ledger --ledger-claude
  inst status --ledger
  for h in pre-commit pre-push post-commit; do
    assert_contains "$(grep " $h " <<<"$IOUT")" "✓" "$h ✓"
  done
  inst status --ledger-claude
  for h in ledger-session-notices ledger-state-watch; do
    assert_contains "$(grep " $h " <<<"$IOUT")" "✓" "$h ✓"
  done
  t=$(harness_mktemp hook)
  awk -v b="$LGH_BEGIN" '{ print } index($0, b) == 1 { print "echo tampered" }' .git/hooks/pre-push > "$t"
  cat "$t" > .git/hooks/pre-push
  inst status --ledger
  assert_contains "$(grep ' pre-push ' <<<"$IOUT")" "outdated" "a changed block: ⚠ outdated"
  inst status
  assert_contains "$IOUT" "Ledger git hooks" "plain status: the ledger git set"
  assert_contains "$IOUT" "Ledger Claude Code hooks" "…the ledger Claude set"
  assert_contains "$IOUT" "Git Hooks" "…beside the tiers"
  teardown
}

test_ledger_state_watch_matcher_multiedit() {
  # 3.3.1 item 4 (final review OPS-m5): the state-watch verb reads
  # MultiEdit's edits[].new_string, so its PostToolUse entry names
  # MultiEdit too; an install made with the old matcher reads outdated.
  echo "test: ledger: --ledger-claude registers state-watch for Write|Edit|MultiEdit; an older install (matcher Write|Edit) reads outdated in status --ledger-claude and status --claude; re-running install --ledger-claude updates it in place"
  lgh_fixture '{"state_watch":{"paths":["~/notes"],"patterns":["next:"]}}'
  local t sel='[.hooks.PostToolUse[] | select(any(.hooks[]; .command | contains("ledger-state-watch.sh")))]'
  inst install --ledger-claude
  assert_eq "0" "$IRC" "install --ledger-claude: exit 0"
  assert_eq '"Write|Edit|MultiEdit"' "$(jq -c "$sel[0].matcher" .claude/settings.local.json)" "PostToolUse (Write|Edit|MultiEdit) → ledger-state-watch.sh"
  assert_contains "$IOUT" "Write|Edit|MultiEdit" "…the install line says so"
  lgh_watch "$(jq -nc --arg p "$HOME/notes/today.md" '{hook_event_name: "PostToolUse", tool_name: "MultiEdit", tool_input: {file_path: $p, edits: [{old_string: "a", new_string: "b"}, {old_string: "c", new_string: "x-7 next: ship it"}]}}')"
  assert_contains "$LGH_CTX" "ledger note x-7" "a MultiEdit payload: the advisory reads its edits"
  # An install 3.3.0 made: the same entry, matcher Write|Edit.
  t=$(harness_mktemp settings)
  jq '(.hooks.PostToolUse[] | select(any(.hooks[]; .command | contains("ledger-state-watch.sh"))) | .matcher) = "Write|Edit"' \
    .claude/settings.local.json > "$t"
  cat "$t" > .claude/settings.local.json
  inst status --ledger-claude
  assert_contains "$(grep ' ledger-state-watch ' <<<"$IOUT")" "⚠" "status --ledger-claude: the old matcher is ⚠"
  assert_contains "$(grep ' ledger-state-watch ' <<<"$IOUT")" "outdated" "…outdated"
  assert_contains "$(grep ' ledger-state-watch ' <<<"$IOUT")" "Write|Edit|MultiEdit" "…naming the matcher it wants"
  assert_contains "$(grep ' ledger-state-watch ' <<<"$IOUT")" "install --ledger-claude" "…and the command that fixes it"
  assert_contains "$(grep ' ledger-session-notices ' <<<"$IOUT")" "✓" "…the SessionStart entry stays ✓"
  inst status --claude
  assert_contains "$(grep ' ledger-state-watch ' <<<"$IOUT")" "outdated" "status --claude: the ledger set's outdated entry shows too (same settings file)"
  assert_contains "$IOUT" "install --ledger-claude" "…with the command that fixes it"
  inst status --all
  assert_not_contains "$IOUT" "Ledger " "status --all (the three tiers): no ledger set, as before"
  inst install --ledger-claude
  assert_eq "0" "$IRC" "re-run install --ledger-claude: exit 0"
  assert_eq '1|"Write|Edit|MultiEdit"' "$(jq -r "$sel | \"\\(length)|\\(.[0].matcher | tojson)\"" .claude/settings.local.json)" "…one state-watch entry, matcher updated"
  inst status --ledger-claude
  assert_contains "$(grep ' ledger-state-watch ' <<<"$IOUT")" "✓" "…and status reads ✓"
  teardown
}

test_ledger_status_state_watch_paths_without_patterns() {
  # 3.3.1 item 6 (adopter finding): state_watch.patterns defaults to [], so
  # paths alone make a hook that never fires.
  echo "test: ledger: status --ledger-claude with state-watch installed flags state_watch.paths set while state_watch.patterns is empty or absent (the hook never fires); quiet with patterns, and with the set not installed"
  local c
  lgh_fixture '{"state_watch":{"paths":["~/notes"]}}'
  inst status --ledger-claude
  assert_not_contains "$IOUT" "state_watch.patterns" "the set not installed: no warning"
  inst install --ledger-claude
  inst status --ledger-claude
  assert_contains "$IOUT" "⚠ ledger-state-watch never fires" "installed, patterns absent: ⚠ never fires"
  assert_contains "$IOUT" "state_watch.patterns" "…naming state_watch.patterns"
  for c in '{"state_watch":{"paths":["~/notes"],"patterns":[]}}' '{"state_watch":{"paths":["~/notes"],"patterns":[""]}}' \
      '{"state_watch":{"paths":["~/notes"],"patterns":"next:"}}'; do
    printf '%s\n' "$c" > docs/ledger/config.json
    inst status --ledger-claude
    assert_contains "$IOUT" "never fires" "$c: ⚠ never fires"
  done
  for c in '{"state_watch":{"paths":["~/notes"],"patterns":["next:"]}}' '{}' '{"state_watch":{"paths":[],"patterns":[]}}'; do
    printf '%s\n' "$c" > docs/ledger/config.json
    inst status --ledger-claude
    assert_not_contains "$IOUT" "never fires" "$c: no warning"
  done
  teardown
}

test_ledger_status_quiet_without_ledger() {
  # Every 3.3.0 user who never opted in ran plain `status` and read two
  # "⚠ docs/ledger/config.json is missing" lines about legs nobody
  # installed (final review DOCS-I4): with nothing installed and no config,
  # each ledger section is one plain line; the ⚠ stays for an installed leg.
  echo "test: ledger: plain status without docs/ledger/config.json and nothing of the ledger installed — one plain 'not enabled' line per ledger section, no ⚠; an installed leg without the config still gets the ⚠"
  lgh_fixture
  rm -f docs/ledger/config.json
  inst install --git --claude
  inst status
  assert_not_contains "$IOUT" "⚠ docs/ledger/config.json is missing" "no config, nothing installed: no ⚠ about the ledger"
  assert_eq "2" "$(grep -c 'not enabled (no docs/ledger/config.json)' <<<"$IOUT")" "…one plain line in each ledger section"
  assert_not_contains "$(sed -n '/^Ledger git hooks/,/^$/p' <<<"$IOUT")" "✗" "…and no ✗ list of legs nobody asked for"
  printf '{}\n' > docs/ledger/config.json
  inst install --ledger
  rm -f docs/ledger/config.json
  inst status --ledger
  assert_contains "$IOUT" "⚠ docs/ledger/config.json is missing" "a leg installed, the config gone: the ⚠ stays"
  teardown
}

echo ""
echo "=== The ledger hook set (install --ledger) ==="
test_ledger_install_requires_config
test_ledger_status_quiet_without_ledger
test_ledger_all_excludes_ledger
test_ledger_claude_only_no_general_tier
test_ledger_claude_flags_independent
test_ledger_blocks_markers_distinct
test_ledger_install_order_git_then_ledger
test_ledger_install_order_ledger_then_git
test_ledger_uninstall_each_tier_independent
test_ledger_pre_commit_blocks_invalid
test_ledger_pre_push_refuses_provisional_cas
test_ledger_pre_push_refuses_long_provisional_cas
test_ledger_pre_push_allows_provisional_merge_mode
test_ledger_pre_push_stdin_replayed
test_ledger_pre_push_foreign_stdin_intact
test_ledger_pre_push_copy_failure_refuses
test_ledger_git_status_flags_old_pre_push_block
test_ledger_pre_push_delete_replayed
test_ledger_post_commit_backgrounds
test_ledger_post_commit_batch_ssh
test_ledger_session_hook_budget
test_ledger_claude_tracked_note_names_flag
test_ledger_session_hook_wraps_verb
test_ledger_state_watch_advisory
test_ledger_legs_honour_both_skips
test_ledger_foreign_hook_runs_ledger_first
test_ledger_state_watch_paths_spaces_tilde
test_ledger_status_reports_set
test_ledger_state_watch_matcher_multiedit
test_ledger_status_state_watch_paths_without_patterns

# --- doc-search: the launcher and the opt-in --search set ---------------------
#
# scripts/search/launch.sh (POSIX sh) starts the doc-search MCP server through
# uv; install --search copies it to .claude/doc-superpowers/search-mcp.sh and
# registers a "doc-search" server in the project's .mcp.json. Never part of
# --all, refused without docs/search/config.json. No test needs a real uv or
# the real plugin cache: a fake uv prints its arguments, and the plugin cache
# is a directory under the fixture's HOME (or CLAUDE_PLUGIN_CACHE).

SRH_ENTRY='{"command":"sh","args":[".claude/doc-superpowers/search-mcp.sh","serve"]}'
SRH_LAUNCHER=".claude/doc-superpowers/search-mcp.sh"

# srh_fixture [config]: setup, then doc-search enabled — docs/search/config.json
# (default {}) — committed.
srh_fixture() {
  local c='{}'
  if [ $# -gt 0 ]; then c=$1; fi
  setup
  mkdir -p docs/search
  printf '%s\n' "$c" > docs/search/config.json
  git add -A && git commit -qm search
}

# srh_json <jq filter>: a value of the JSON in $IOUT ("" when it is not JSON).
srh_json() {
  jq -r "$1" <<<"$IOUT" 2>/dev/null || true
}

# srh_mode <file>: its octal permission bits.
srh_mode() {
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"
}

# srh_mcp <jq filter>: a value of .mcp.json.
srh_mcp() {
  jq -c "$1" .mcp.json 2>/dev/null || echo "ERR"
}

# A fake uv: prints "uv <its arguments>" and exits 0. SRL_BIN is the directory
# holding it, put in front of the launcher's PATH.
SRL_BIN=$(harness_mktemp_d fakeuv)
printf '#!/bin/sh\nprintf "uv %%s\\n" "$*"\necho "$#" > "$(dirname "$0")/argc"\n' > "$SRL_BIN/uv"
chmod +x "$SRL_BIN/uv"

# srl_root <dir>: <dir> as a doc-superpowers root (a search/pyproject.toml),
# one with the readiness gate (search/src/doc_search/gate.py).
srl_root() {
  mkdir -p "$1/search/src/doc_search"
  : > "$1/search/pyproject.toml"
  : > "$1/search/src/doc_search/gate.py"
}

# srl_pregate_root <dir> [version]: <dir> as a root that predates the
# readiness gate (no search/src/doc_search/gate.py), its package.json at
# <version> (default 3.10.0; "none" writes no package.json).
srl_pregate_root() {
  mkdir -p "$1/search"
  : > "$1/search/pyproject.toml"
  if [ "${2:-3.10.0}" != none ]; then
    printf '{\n  "name": "doc-superpowers",\n  "version": "%s"\n}\n' "${2:-3.10.0}" > "$1/package.json"
  fi
}

# srl_run [VAR=value …] -- <launcher args…>: run the launcher (under /bin/sh)
# in the cwd with the fake uv in front. DOC_SUPERPOWERS_ROOT,
# CLAUDE_PLUGIN_CACHE and CODEX_HOME are empty unless given (an empty
# CODEX_HOME is $HOME/.codex, under the fixture's HOME). Sets RUN_RC and
# RUN_OUT (stdout + stderr).
# srl_no_root_line [floor]: the launcher's one line when it finds no root,
# with the env hook path this test's environment gives it (XDG_CONFIG_HOME is
# outside HOME here, so no "~/") and "--branch v<floor>" when the config has a
# requires floor.
srl_no_root_line() {
  printf 'doc-search: cannot find doc-superpowers: set DOC_SUPERPOWERS_ROOT in %s/doc-search/env.sh to a release checkout (git clone %shttps://github.com/woodrowpearson/doc-superpowers.git), or install the plugin' \
    "$XDG_CONFIG_HOME" "${1:+--branch v$1 }"
}

srl_run() {
  local envs=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    envs+=("$1")
    shift
  done
  [ "$#" -gt 0 ] && shift
  RUN_RC=0
  # -u UV_OFFLINE: a maintainer's exported one must not change what the launcher does; a test passes its own
  RUN_OUT=$(env -u UV_OFFLINE DOC_SUPERPOWERS_ROOT= CLAUDE_PLUGIN_CACHE= CODEX_HOME= PATH="$SRL_BIN:$REAL_PATH" \
    ${envs[@]+"${envs[@]}"} /bin/sh "$SCRIPT_DIR/search/launch.sh" "$@" 2>&1) || RUN_RC=$?
}

# srl_seen <root> <bin> <verb> [VAR=value …]: run the launcher's <verb> (its
# words split: "gate session-start") with <bin>'s uv in front, <root> as
# DOC_SUPERPOWERS_ROOT and stdin from /dev/null. The four uv variables the
# launcher's header names are unset unless given, whatever the shell running
# this suite holds. Sets RUN_RC and RUN_OUT, as srl_run does.
srl_seen() {
  local root=$1 bin=$2 verb=$3
  shift 3
  RUN_RC=0
  # shellcheck disable=SC2086  # the verb and its arguments, split on purpose
  RUN_OUT=$(env -u UV_PROJECT_ENVIRONMENT -u VIRTUAL_ENV -u UV_WORKING_DIR -u UV_OFFLINE \
    DOC_SUPERPOWERS_ROOT="$root" CLAUDE_PLUGIN_CACHE= CODEX_HOME= DOC_SEARCH_GATE= PATH="$bin:$REAL_PATH" ${1+"$@"} \
    /bin/sh "$SCRIPT_DIR/search/launch.sh" $verb </dev/null 2>&1) || RUN_RC=$?
}

test_launcher_resolution_order() {
  echo "test: launcher: root resolution — DOC_SUPERPOWERS_ROOT, then this repository when it is doc-superpowers, then the newest numeric version in the plugin cache; none: exit 2"
  setup
  local envroot top cache c
  envroot=$(harness_mktemp_d envroot)
  top=$(pwd -P)
  # No root anywhere (an empty plugin cache too).
  srl_run -- serve
  assert_eq "2" "$RUN_RC" "no root: exit 2"
  assert_eq "$(srl_no_root_line)" "$RUN_OUT" "…one stderr line, naming the variable, the env hook and a release checkout"
  # The plugin cache: the newest numeric version dir with search/pyproject.toml.
  cache="$HOME/.claude/plugins/cache"
  for c in mkt/doc-superpowers/9.9.9 mkt/doc-superpowers/10.0.0 mkt/doc-superpowers/10.0.0-rc1 mkt/doc-superpowers/latest other/doc-superpowers/2.0.0; do
    srl_root "$cache/$c"
  done
  mkdir -p "$cache/mkt/doc-superpowers/11.0.0"
  srl_run -- serve
  assert_eq "0" "$RUN_RC" "the plugin cache under HOME: exit 0"
  assert_eq "uv run --project $cache/mkt/doc-superpowers/10.0.0/search --frozen --no-dev doc-search serve" "$RUN_OUT" "…10.0.0 beats 9.9.9 (numeric order), skips a pre-release name, a non-numeric name and 11.0.0 (no search/)"
  srl_root "$cache/mkt/doc-superpowers/11.0.0"
  srl_run -- serve
  assert_contains "$RUN_OUT" "$cache/mkt/doc-superpowers/11.0.0/search" "…once 11.0.0 has search/pyproject.toml it wins"
  # CLAUDE_PLUGIN_CACHE replaces the default location.
  srl_root "$envroot/cache/m/doc-superpowers/3.1.2"
  srl_root "$envroot/cache/m/doc-superpowers/3.10.0"
  srl_run CLAUDE_PLUGIN_CACHE="$envroot/cache" -- serve
  assert_eq "uv run --project $envroot/cache/m/doc-superpowers/3.10.0/search --frozen --no-dev doc-search serve" "$RUN_OUT" "CLAUDE_PLUGIN_CACHE: 3.10.0 beats 3.1.2 (minor, numerically)"
  srl_root "$envroot/cache/n/doc-superpowers/3.10.2"
  srl_root "$envroot/cache/n/doc-superpowers/3.10.10"
  srl_run CLAUDE_PLUGIN_CACHE="$envroot/cache" -- serve
  assert_eq "uv run --project $envroot/cache/n/doc-superpowers/3.10.10/search --frozen --no-dev doc-search serve" "$RUN_OUT" "…3.10.10 beats 3.10.2 (patch, numerically), across marketplaces"
  # This repository, when it is doc-superpowers itself (search/ and scripts/doc-tools.sh).
  srl_root "$top"
  srl_run -- serve
  assert_contains "$RUN_OUT" "$cache/mkt/doc-superpowers/11.0.0/search" "search/ alone is not doc-superpowers: the cache still wins"
  mkdir -p scripts
  : > scripts/doc-tools.sh
  srl_run -- serve
  assert_eq "uv run --project $top/search --frozen --no-dev doc-search serve" "$RUN_OUT" "this repository (search/pyproject.toml and scripts/doc-tools.sh) beats the cache"
  mkdir -p sub
  (cd sub && srl_run -- serve && echo "$RUN_OUT" > "$top/sub.out")
  assert_eq "uv run --project $top/search --frozen --no-dev doc-search serve" "$(cat sub.out)" "…from a subdirectory too (the repository top)"
  rm -f sub.out
  # DOC_SUPERPOWERS_ROOT wins over both, when it holds search/pyproject.toml.
  srl_root "$envroot"
  srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_eq "uv run --project $envroot/search --frozen --no-dev doc-search serve" "$RUN_OUT" "DOC_SUPERPOWERS_ROOT wins over this repository and the cache"
  srl_run DOC_SUPERPOWERS_ROOT="$envroot/missing" -- serve
  assert_contains "$RUN_OUT" "$top/search" "…but not when it has no search/pyproject.toml (the next rule applies)"
  # The launcher's arguments reach doc-search whole.
  srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- query "a b" --limit 3
  assert_eq "uv run --project $envroot/search --frozen --no-dev doc-search query a b --limit 3" "$RUN_OUT" "arguments are passed on after doc-search"
  assert_eq "10" "$(cat "$SRL_BIN/argc")" "…each as one word (\"a b\" is not split)"
  teardown
}

test_launcher_no_root_message() {
  echo "test: launcher: no root — the line names the env hook and a release checkout, at the config's requires floor (none: no --branch)"
  srh_fixture '{"requires": ">=3.18.0"}'
  srl_run -- serve
  assert_eq "2:$(srl_no_root_line 3.18.0)" "$RUN_RC:$RUN_OUT" "requires >=3.18.0: git clone --branch v3.18.0"
  printf '{\n  "requires":\n    ">=3.19.2"\n}\n' > docs/search/config.json
  srl_run -- serve
  assert_eq "2:$(srl_no_root_line 3.19.2)" "$RUN_RC:$RUN_OUT" "…the floor read across lines, without jq"
  printf '{"requires": null}\n' > docs/search/config.json
  srl_run -- serve
  assert_eq "2:$(srl_no_root_line)" "$RUN_RC:$RUN_OUT" "requires null: no --branch"
  printf '{"requires": ">=3.18.0; rm -rf /"}\n' > docs/search/config.json
  srl_run -- serve
  assert_eq "2:$(srl_no_root_line)" "$RUN_RC:$RUN_OUT" "a requires that is not >=X.Y.Z: no --branch, nothing of it shown"
  srl_run XDG_CONFIG_HOME="$HOME/.config" -- serve
  assert_contains "$RUN_OUT" "set DOC_SUPERPOWERS_ROOT in ~/.config/doc-search/env.sh to" "an env hook under HOME is shown with ~/"
  srl_run DOC_SEARCH_ENV_FILE="$TEST_DIR/my env.sh" -- serve
  assert_contains "$RUN_OUT" "set DOC_SUPERPOWERS_ROOT in $TEST_DIR/my env.sh to" "DOC_SEARCH_ENV_FILE is the file named"
  teardown
}

test_launcher_codex_root() {
  echo "test: launcher: the Codex install \${CODEX_HOME:-\$HOME/.codex}/doc-superpowers, when it has search/pyproject.toml, is a root — after DOC_SUPERPOWERS_ROOT and this repository, before the plugin cache"
  setup
  local envroot top cache codex
  envroot=$(harness_mktemp_d envroot)
  codex=$(harness_mktemp_d codexhome)
  top=$(pwd -P)
  cache="$HOME/.claude/plugins/cache"
  srl_root "$cache/mkt/doc-superpowers/9.9.9"
  mkdir -p "$codex/doc-superpowers"
  srl_run CODEX_HOME="$codex" -- serve
  assert_eq "uv run --project $cache/mkt/doc-superpowers/9.9.9/search --frozen --no-dev doc-search serve" "$RUN_OUT" "a Codex doc-superpowers without search/pyproject.toml is not a root: the cache"
  srl_root "$codex/doc-superpowers"
  srl_run CODEX_HOME="$codex" -- serve
  assert_eq "0" "$RUN_RC" "\$CODEX_HOME/doc-superpowers: exit 0"
  assert_eq "uv run --project $codex/doc-superpowers/search --frozen --no-dev doc-search serve" "$RUN_OUT" "…and it is chosen over the plugin cache"
  # Unset (or empty) CODEX_HOME: $HOME/.codex.
  srl_root "$HOME/.codex/doc-superpowers"
  RUN_RC=0
  RUN_OUT=$(env -u CODEX_HOME DOC_SUPERPOWERS_ROOT= CLAUDE_PLUGIN_CACHE= PATH="$SRL_BIN:$REAL_PATH" \
    /bin/sh "$SCRIPT_DIR/search/launch.sh" serve 2>&1) || RUN_RC=$?
  assert_eq "uv run --project $HOME/.codex/doc-superpowers/search --frozen --no-dev doc-search serve" "$RUN_OUT" "CODEX_HOME unset: \$HOME/.codex/doc-superpowers"
  srl_run CODEX_HOME= -- serve
  assert_eq "uv run --project $HOME/.codex/doc-superpowers/search --frozen --no-dev doc-search serve" "$RUN_OUT" "…and empty CODEX_HOME is unset"
  srl_run CODEX_HOME="$envroot/no-codex" -- serve
  assert_eq "uv run --project $cache/mkt/doc-superpowers/9.9.9/search --frozen --no-dev doc-search serve" "$RUN_OUT" "a set CODEX_HOME without doc-superpowers: \$HOME/.codex is not consulted, the cache is"
  # This repository, when it is doc-superpowers itself, still wins over it.
  srl_root "$top"
  mkdir -p scripts
  : > scripts/doc-tools.sh
  srl_run CODEX_HOME="$codex" -- serve
  assert_eq "uv run --project $top/search --frozen --no-dev doc-search serve" "$RUN_OUT" "this repository wins over the Codex install"
  # And DOC_SUPERPOWERS_ROOT wins over all of them.
  srl_root "$envroot"
  srl_run CODEX_HOME="$codex" DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_eq "uv run --project $envroot/search --frozen --no-dev doc-search serve" "$RUN_OUT" "DOC_SUPERPOWERS_ROOT wins over the Codex install"
  teardown
}

test_launcher_cloud_extra() {
  echo "test: launcher: --extra cloud when docs/search/config.json has a non-null cloud; without jq, --all-extras --no-extra local-transformer; nothing extra otherwise"
  srh_fixture '{"cloud":{"project":"p"}}'
  local envroot nojq
  envroot=$(harness_mktemp_d envroot)
  srl_root "$envroot"
  srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_eq "uv run --project $envroot/search --frozen --no-dev --extra cloud doc-search serve" "$RUN_OUT" "a cloud object: --extra cloud, between --no-dev and doc-search"
  mkdir -p src/deep
  (cd src/deep && srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- serve && echo "$RUN_OUT" > "$envroot/deep.out")
  assert_contains "$(cat "$envroot/deep.out")" "--extra cloud" "…read from the repository top, whatever the cwd"
  printf '{"cloud":null}\n' > docs/search/config.json
  srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_eq "uv run --project $envroot/search --frozen --no-dev doc-search serve" "$RUN_OUT" "cloud null: no extra"
  printf '{}\n' > docs/search/config.json
  srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_not_contains "$RUN_OUT" "extra" "cloud absent: no extra"
  printf '{"cloud":\n' > docs/search/config.json
  srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_eq "0" "$RUN_RC" "an invalid config: the launcher still starts doc-search (it reports the config itself)"
  assert_not_contains "$RUN_OUT" "extra" "…with no extra"
  rm -f docs/search/config.json
  srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_eq "uv run --project $envroot/search --frozen --no-dev doc-search serve" "$RUN_OUT" "no config: no extra"
  # No jq on PATH: every extra but the transformer's (its onnxruntime has no wheel on older hosts).
  nojq=$(make_nojq_path)
  cp "$SRL_BIN/uv" "$nojq/uv"
  IRC=0
  IOUT=$(env DOC_SUPERPOWERS_ROOT="$envroot" CLAUDE_PLUGIN_CACHE= PATH="$nojq" /bin/sh "$SCRIPT_DIR/search/launch.sh" serve 2>&1) || IRC=$?
  assert_eq "0" "$IRC" "without jq: exit 0"
  assert_eq "uv run --project $envroot/search --frozen --no-dev --all-extras --no-extra local-transformer doc-search serve" "$IOUT" "…no config: --all-extras --no-extra local-transformer"
  printf '{"cloud":{"project":"p"}}\n' > docs/search/config.json
  IRC=0
  IOUT=$(env DOC_SUPERPOWERS_ROOT="$envroot" CLAUDE_PLUGIN_CACHE= PATH="$nojq" /bin/sh "$SCRIPT_DIR/search/launch.sh" serve 2>&1) || IRC=$?
  assert_eq "uv run --project $envroot/search --frozen --no-dev --all-extras --no-extra local-transformer doc-search serve" "$IOUT" "…a cloud config: the cloud extra (in --all-extras), not the transformer's"
  teardown
}

test_launcher_transformer_extra() {
  echo "test: launcher: --extra local-transformer when docs.model starts with transformer:, after --extra cloud when both; nothing extra for another or a non-string model; without jq, --all-extras only when grep finds a transformer: model"
  srh_fixture '{"docs":{"model":"transformer:gte-modernbert-base"}}'
  local envroot nojq
  envroot=$(harness_mktemp_d envroot)
  srl_root "$envroot"
  srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_eq "uv run --project $envroot/search --frozen --no-dev --extra local-transformer doc-search serve" "$RUN_OUT" "a transformer: docs.model: --extra local-transformer, between --no-dev and doc-search"
  mkdir -p src/deep
  (cd src/deep && srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- serve && echo "$RUN_OUT" > "$envroot/deep.out")
  assert_contains "$(cat "$envroot/deep.out")" "--extra local-transformer" "…read from the repository top, whatever the cwd"
  printf '{"docs":{"model":"transformer:gte-modernbert-base"},"cloud":{"project":"p"}}\n' > docs/search/config.json
  srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_eq "uv run --project $envroot/search --frozen --no-dev --extra cloud --extra local-transformer doc-search serve" "$RUN_OUT" "with a cloud object too: --extra cloud, then --extra local-transformer"
  printf '{"docs":{"model":"transformer:gte-modernbert-base"},"cloud":null}\n' > docs/search/config.json
  srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_eq "uv run --project $envroot/search --frozen --no-dev --extra local-transformer doc-search serve" "$RUN_OUT" "cloud null: the transformer extra alone"
  printf '{"docs":{"model":"minishlab/potion-base-8M"}}\n' > docs/search/config.json
  srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_eq "uv run --project $envroot/search --frozen --no-dev doc-search serve" "$RUN_OUT" "a model2vec docs.model: no extra"
  printf '{"docs":{"model":7}}\n' > docs/search/config.json
  srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_eq "0" "$RUN_RC" "a non-string docs.model: the launcher still starts doc-search (it reports the config itself)"
  assert_not_contains "$RUN_OUT" "extra" "…with no extra"
  printf '{"docs":"transformer:x"}\n' > docs/search/config.json
  srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_eq "0" "$RUN_RC" "a docs that is not an object: exit 0"
  assert_not_contains "$RUN_OUT" "extra" "…with no extra"
  printf '{"docs":{"model":null},"code":{"model":"transformer:gte-modernbert-base"}}\n' > docs/search/config.json
  srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_not_contains "$RUN_OUT" "extra" "a transformer: only under code.model (which refuses it): no extra"
  # No jq on PATH: grep looks for a "model" key whose value starts transformer:.
  nojq=$(make_nojq_path)
  cp "$SRL_BIN/uv" "$nojq/uv"
  printf '{\n  "docs": {\n    "model": "transformer:gte-modernbert-base"\n  }\n}\n' > docs/search/config.json
  IRC=0
  IOUT=$(env DOC_SUPERPOWERS_ROOT="$envroot" CLAUDE_PLUGIN_CACHE= PATH="$nojq" /bin/sh "$SCRIPT_DIR/search/launch.sh" serve 2>&1) || IRC=$?
  assert_eq "0" "$IRC" "without jq, a transformer docs.model: exit 0"
  assert_eq "uv run --project $envroot/search --frozen --no-dev --all-extras doc-search serve" "$IOUT" "…--all-extras (the transformer's extra included)"
  printf '{"docs":{"model" : "transformer:gte-modernbert-base"},"cloud":{"project":"p"}}\n' > docs/search/config.json
  IOUT=$(env DOC_SUPERPOWERS_ROOT="$envroot" CLAUDE_PLUGIN_CACHE= PATH="$nojq" /bin/sh "$SCRIPT_DIR/search/launch.sh" serve 2>&1) || true
  assert_eq "uv run --project $envroot/search --frozen --no-dev --all-extras doc-search serve" "$IOUT" "…on one line, spaced around the colon, beside a cloud object"
  printf '{"docs":{"model":"minishlab/potion-base-8M"}}\n' > docs/search/config.json
  IOUT=$(env DOC_SUPERPOWERS_ROOT="$envroot" CLAUDE_PLUGIN_CACHE= PATH="$nojq" /bin/sh "$SCRIPT_DIR/search/launch.sh" serve 2>&1) || true
  assert_eq "uv run --project $envroot/search --frozen --no-dev --all-extras --no-extra local-transformer doc-search serve" "$IOUT" "…a static docs.model: every extra but the transformer's"
  teardown
}

test_launcher_without_uv() {
  echo "test: launcher: no uv on PATH — one stderr line, exit 2"
  setup
  local envroot nouv
  envroot=$(harness_mktemp_d envroot)
  srl_root "$envroot"
  nouv=$(make_nojq_path)
  IRC=0
  IOUT=$(env DOC_SUPERPOWERS_ROOT="$envroot" CLAUDE_PLUGIN_CACHE= PATH="$nouv" /bin/sh "$SCRIPT_DIR/search/launch.sh" serve 2>&1) || IRC=$?
  assert_eq "2" "$IRC" "exit 2"
  assert_eq "doc-search: uv not found (https://docs.astral.sh/uv/)" "$IOUT" "…the message, naming where to get uv"
  teardown
}

test_launcher_is_posix_sh() {
  echo "test: launcher: a POSIX sh script — #!/bin/sh, no bashism; runs under every sh on this host"
  assert_eq "#!/bin/sh" "$(sed -n 1p "$SCRIPT_DIR/search/launch.sh")" "the shebang is /bin/sh"
  assert_true "line 2 is the version stamp '# doc-search launcher vX.Y.Z'" \
    test -n "$(sed -n 2p "$SCRIPT_DIR/search/launch.sh" | grep -E '^# doc-search launcher v[0-9]+\.[0-9]+\.[0-9]+$' || true)"
  assert_true "it holds no bash-only construct ([[, arrays, \${//}, <<<, \$'…')" \
    test -z "$(grep -nE '\[\[|<<<|\$'"'"'|\$\{[A-Za-z_]+(//|,,|\^\^|/)|^[[:space:]]*(declare|local -a|mapfile|readarray)[[:space:]]' "$SCRIPT_DIR/search/launch.sh" || true)"
  local sh
  for sh in /bin/sh dash bash; do
    command -v "$sh" >/dev/null 2>&1 || continue
    assert_true "$sh -n parses it" "$sh" -n "$SCRIPT_DIR/search/launch.sh"
  done
}

test_launcher_env_hook() {
  echo "test: launcher: the per-user env hook — \$DOC_SEARCH_ENV_FILE, else \$XDG_CONFIG_HOME/doc-search/env.sh, sourced at every launch before the root is resolved; absent: nothing; unparseable: skipped with one stderr line"
  setup
  local envroot other hookdir bin out
  envroot=$(harness_mktemp_d envroot)
  other=$(harness_mktemp_d other)
  srl_root "$envroot"
  srl_root "$other"
  hookdir="$XDG_CONFIG_HOME/doc-search"
  # No hook anywhere: the launch is unchanged.
  srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_eq "uv run --project $envroot/search --frozen --no-dev doc-search serve" "$RUN_OUT" "no hook: unchanged"
  # The default location: it runs before the root is resolved, so what it sets is used.
  mkdir -p "$hookdir"
  # The hook is shell: a value is quoted, as a spaced path needs.
  printf "DOC_SUPERPOWERS_ROOT='%s'\n" "$other" > "$hookdir/env.sh"
  srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_eq "0" "$RUN_RC" "the default hook: exit 0"
  assert_eq "uv run --project $other/search --frozen --no-dev doc-search serve" "$RUN_OUT" "…\$XDG_CONFIG_HOME/doc-search/env.sh is sourced before the root is resolved"
  srl_run XDG_CONFIG_HOME= DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_eq "uv run --project $envroot/search --frozen --no-dev doc-search serve" "$RUN_OUT" "…an empty XDG_CONFIG_HOME means \$HOME/.config, where there is none"
  mkdir -p "$HOME/.config/doc-search"
  cp "$hookdir/env.sh" "$HOME/.config/doc-search/env.sh"
  srl_run XDG_CONFIG_HOME= DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_contains "$RUN_OUT" "$other/search" "…and \$HOME/.config/doc-search/env.sh is read then"
  rm -rf "$HOME/.config"
  # DOC_SEARCH_ENV_FILE replaces the default; empty is unset; a missing file is skipped.
  printf "DOC_SUPERPOWERS_ROOT='%s'\n" "$envroot" > "$other/hook.sh"
  srl_run DOC_SEARCH_ENV_FILE="$other/hook.sh" -- serve
  assert_eq "uv run --project $envroot/search --frozen --no-dev doc-search serve" "$RUN_OUT" "DOC_SEARCH_ENV_FILE names the hook (the default one is not read)"
  srl_run DOC_SEARCH_ENV_FILE= -- serve
  assert_contains "$RUN_OUT" "$other/search" "an empty DOC_SEARCH_ENV_FILE is unset: the default hook"
  srl_run DOC_SEARCH_ENV_FILE="$other/missing.sh" DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_eq "uv run --project $envroot/search --frozen --no-dev doc-search serve" "$RUN_OUT" "a missing DOC_SEARCH_ENV_FILE: skipped, no message"
  (cd "$other" && srl_run DOC_SEARCH_ENV_FILE=hook.sh -- serve && echo "$RUN_OUT" > "$other/bare.out")
  assert_eq "uv run --project $envroot/search --frozen --no-dev doc-search serve" "$(cat "$other/bare.out")" "a bare file name is the one in the cwd (not searched for on PATH)"
  # What it exports reaches doc-search; it is decided at each launch (a marker here).
  bin=$(harness_mktemp_d envuv)
  printf '#!/bin/sh\nprintf "cache=%%s\\n" "${SEMBLE_CACHE_LOCATION:-unset}"\n' > "$bin/uv"
  chmod +x "$bin/uv"
  printf 'if [ -e "%s/ready" ]; then export SEMBLE_CACHE_LOCATION="%s/semble"; fi\n' "$other" "$other" > "$hookdir/env.sh"
  srl_run SEMBLE_CACHE_LOCATION= DOC_SUPERPOWERS_ROOT="$envroot" PATH="$bin:$REAL_PATH" -- serve
  assert_eq "cache=unset" "$RUN_OUT" "an export the hook skips: doc-search keeps its default"
  : > "$other/ready"
  srl_run SEMBLE_CACHE_LOCATION= DOC_SUPERPOWERS_ROOT="$envroot" PATH="$bin:$REAL_PATH" -- serve
  assert_eq "cache=$other/semble" "$RUN_OUT" "…the next launch reads the hook again and exports it"
  # Its output never reaches stdout (the MCP stream).
  printf 'echo hook-says-hi\nexport SEMBLE_CACHE_LOCATION=/x\n' > "$hookdir/env.sh"
  out=$(env DOC_SUPERPOWERS_ROOT="$envroot" CLAUDE_PLUGIN_CACHE= PATH="$bin:$REAL_PATH" /bin/sh "$SCRIPT_DIR/search/launch.sh" serve 2>/dev/null)
  assert_eq "cache=/x" "$out" "the hook's output goes to stderr, not stdout"
  # A hook that does not parse: skipped, one stderr line, doc-search still starts.
  printf 'if then fi\nDOC_SUPERPOWERS_ROOT=%s\n' "$other" > "$hookdir/env.sh"
  srl_run DOC_SUPERPOWERS_ROOT="$envroot" -- serve
  assert_eq "0" "$RUN_RC" "an unparseable hook: exit 0"
  assert_eq "doc-search: ignoring the env hook $hookdir/env.sh (it does not parse)
uv run --project $envroot/search --frozen --no-dev doc-search serve" "$RUN_OUT" "…one stderr line naming it, and nothing of it is applied"
  teardown
}

test_launcher_callers_uv_settings() {
  echo "test: launcher: a caller's uv location settings — UV_PROJECT_ENVIRONMENT, VIRTUAL_ENV and UV_WORKING_DIR are unset before the env hook is read, so they never reach uv; the env hook can set them for doc-search; UV_OFFLINE is neither set nor cleared"
  setup
  local envroot bin hook
  envroot=$(harness_mktemp_d uvroot)
  srl_root "$envroot"
  hook="$envroot/hook.sh"
  # A uv that reports the four variables as it received them ("unset" when unset).
  bin=$(harness_mktemp_d uvseen)
  printf '#!/bin/sh\nprintf "env=%%s venv=%%s cwd=%%s offline=%%s\\n" "${UV_PROJECT_ENVIRONMENT-unset}" "${VIRTUAL_ENV-unset}" "${UV_WORKING_DIR-unset}" "${UV_OFFLINE-unset}"\n' > "$bin/uv"
  chmod +x "$bin/uv"
  srl_seen "$envroot" "$bin" serve
  assert_eq "0:env=unset venv=unset cwd=unset offline=unset" "$RUN_RC:$RUN_OUT" "a caller that sets none: uv gets none, and no UV_OFFLINE is added"
  # Each is the caller's, for its own project: it does not reach doc-search's uv.
  srl_seen "$envroot" "$bin" serve UV_PROJECT_ENVIRONMENT="$envroot/the-callers-env"
  assert_eq "env=unset venv=unset cwd=unset offline=unset" "$RUN_OUT" "a caller's UV_PROJECT_ENVIRONMENT does not reach uv (uv would build doc-search's environment there)"
  srl_seen "$envroot" "$bin" serve VIRTUAL_ENV="$envroot/the-callers-venv"
  assert_eq "env=unset venv=unset cwd=unset offline=unset" "$RUN_OUT" "a caller's VIRTUAL_ENV does not reach uv"
  srl_seen "$envroot" "$bin" serve UV_WORKING_DIR="$envroot/the-callers-dir"
  assert_eq "env=unset venv=unset cwd=unset offline=unset" "$RUN_OUT" "a caller's UV_WORKING_DIR does not reach uv (doc-search would run in that directory)"
  srl_seen "$envroot" "$bin" serve UV_PROJECT_ENVIRONMENT=/a VIRTUAL_ENV=/b UV_WORKING_DIR=/c
  assert_eq "0:env=unset venv=unset cwd=unset offline=unset" "$RUN_RC:$RUN_OUT" "all three at once: none reaches uv, exit 0"
  # They are unset before the env hook is read, so the hook can set one for doc-search.
  printf "UV_PROJECT_ENVIRONMENT='%s'\nexport UV_PROJECT_ENVIRONMENT\n" "$envroot/chosen-for-doc-search" > "$hook"
  srl_seen "$envroot" "$bin" serve DOC_SEARCH_ENV_FILE="$hook" UV_PROJECT_ENVIRONMENT="$envroot/the-callers-env"
  assert_eq "env=$envroot/chosen-for-doc-search venv=unset cwd=unset offline=unset" "$RUN_OUT" "the env hook's UV_PROJECT_ENVIRONMENT reaches uv, not the caller's"
  # UV_OFFLINE: the caller's value, or the env hook's, as it is; never one of the launcher's.
  srl_seen "$envroot" "$bin" serve UV_OFFLINE=1
  assert_eq "env=unset venv=unset cwd=unset offline=1" "$RUN_OUT" "a caller's UV_OFFLINE=1 reaches uv"
  srl_seen "$envroot" "$bin" serve UV_OFFLINE=0
  assert_eq "env=unset venv=unset cwd=unset offline=0" "$RUN_OUT" "a caller's UV_OFFLINE=0 reaches uv unchanged"
  printf 'UV_OFFLINE=1\nexport UV_OFFLINE\n' > "$hook"
  srl_seen "$envroot" "$bin" serve DOC_SEARCH_ENV_FILE="$hook"
  assert_eq "env=unset venv=unset cwd=unset offline=1" "$RUN_OUT" "the env hook's UV_OFFLINE reaches uv when the caller sets none"
  # check and gate reach uv by the same last line, in a work tree with a gate-era root.
  srl_seen "$envroot" "$bin" check UV_PROJECT_ENVIRONMENT=/a VIRTUAL_ENV=/b UV_WORKING_DIR=/c
  assert_eq "0:env=unset venv=unset cwd=unset offline=unset" "$RUN_RC:$RUN_OUT" "check: none of the three reaches uv"
  srl_seen "$envroot" "$bin" "gate session-start" UV_PROJECT_ENVIRONMENT=/a VIRTUAL_ENV=/b UV_WORKING_DIR=/c
  assert_eq "0:env=unset venv=unset cwd=unset offline=unset" "$RUN_RC:$RUN_OUT" "gate session-start: none of the three reaches uv"
  teardown
}

test_launcher_heals_half_installed_packages() {
  echo "test: launcher: a package an interrupted install left half-installed (a *.dist-info/ with no INSTALLER, or a leftover *.data/) is reinstalled with uv sync --inexact --reinstall-package before uv run; the sync's output goes to stderr; a failed sync is retried once, then the repair command is printed and doc-search starts anyway"
  setup
  local envroot bin sp log hook want_sync
  envroot=$(harness_mktemp_d healroot)
  srl_root "$envroot"
  sp="$envroot/search/.venv/lib/python3.12/site-packages"
  hook="$envroot/hook.sh"
  # A uv that logs each call to $bin/log, prints it to stdout, and exits with
  # the number in $bin/sync-rc (default 0) for sync.
  bin=$(harness_mktemp_d uvheal)
  log="$bin/log"
  printf '#!/bin/sh\nd=$(dirname "$0")\nprintf "uv %%s\\n" "$*" >> "$d/log"\nprintf "uv %%s\\n" "$*"\nif [ "$1" = sync ] && [ -f "$d/sync-rc" ]; then exit "$(cat "$d/sync-rc")"; fi\nexit 0\n' > "$bin/uv"
  chmod +x "$bin/uv"
  want_sync="uv sync --project $envroot/search --frozen --no-dev --inexact"
  # No venv yet (the first launch of a version): uv run alone.
  : > "$log"
  srl_seen "$envroot" "$bin" serve
  assert_eq "0:uv run --project $envroot/search --frozen --no-dev doc-search serve" "$RUN_RC:$(cat "$log")" "no venv: uv run alone"
  # A complete venv: every dist-info has INSTALLER, no *.data/.
  mkdir -p "$sp/numpy-2.5.4.dist-info" "$sp/protobuf-7.36.2.dist-info" "$sp/doc_search-0.1.0.dist-info"
  printf 'uv\n' | tee "$sp/numpy-2.5.4.dist-info/INSTALLER" "$sp/protobuf-7.36.2.dist-info/INSTALLER" > "$sp/doc_search-0.1.0.dist-info/INSTALLER"
  : > "$log"
  srl_seen "$envroot" "$bin" serve
  assert_eq "0:uv run --project $envroot/search --frozen --no-dev doc-search serve" "$RUN_RC:$RUN_OUT" "a complete venv: uv run alone, nothing on stderr"
  # numpy and protobuf interrupted mid-copy (their INSTALLER is written last).
  rm -f "$sp/numpy-2.5.4.dist-info/INSTALLER" "$sp/protobuf-7.36.2.dist-info/INSTALLER"
  : > "$log"
  RUN_RC=0
  RUN_OUT=$(env -u UV_PROJECT_ENVIRONMENT -u VIRTUAL_ENV -u UV_WORKING_DIR -u UV_OFFLINE \
    DOC_SUPERPOWERS_ROOT="$envroot" CLAUDE_PLUGIN_CACHE= CODEX_HOME= DOC_SEARCH_GATE= PATH="$bin:$REAL_PATH" \
    /bin/sh "$SCRIPT_DIR/search/launch.sh" serve </dev/null 2>"$bin/err") || RUN_RC=$?
  assert_eq "$want_sync --reinstall-package numpy --reinstall-package protobuf
uv run --project $envroot/search --frozen --no-dev doc-search serve" "$(cat "$log")" "half-installed numpy and protobuf: reinstalled, then uv run"
  assert_eq "0:uv run --project $envroot/search --frozen --no-dev doc-search serve" "$RUN_RC:$RUN_OUT" "…stdout (the MCP stream) holds uv run's output alone"
  assert_contains "$(cat "$bin/err")" "doc-search: reinstalling packages an interrupted install left half-installed: numpy protobuf" "…stderr names the packages"
  assert_contains "$(cat "$bin/err")" "$want_sync --reinstall-package numpy" "…and carries the sync's own output"
  # The same extras as uv run (a cloud-only package is reinstalled only with its extra).
  mkdir -p docs/search
  printf '{"cloud": {}}\n' > docs/search/config.json
  : > "$log"
  srl_seen "$envroot" "$bin" serve
  assert_eq "uv sync --project $envroot/search --frozen --no-dev --inexact --extra cloud --reinstall-package numpy --reinstall-package protobuf
uv run --project $envroot/search --frozen --no-dev --extra cloud doc-search serve" "$(cat "$log")" "the config's extras reach the sync too"
  rm -f docs/search/config.json
  # A leftover *.data/ with no dist-info yet fails every plain install of that package.
  printf 'uv\n' | tee "$sp/numpy-2.5.4.dist-info/INSTALLER" > "$sp/protobuf-7.36.2.dist-info/INSTALLER"
  mkdir -p "$sp/semble_grammars-0.1.2.data/purelib"
  : > "$log"
  srl_seen "$envroot" "$bin" check
  assert_eq "$want_sync --reinstall-package semble_grammars
uv run --project $envroot/search --frozen --no-dev doc-search check" "$(cat "$log")" "a leftover semble_grammars-0.1.2.data/: reinstalled (check heals too)"
  # A failed sync is retried once; then the repair command, and uv run anyway.
  printf '1\n' > "$bin/sync-rc"
  : > "$log"
  RUN_RC=0
  RUN_OUT=$(env -u UV_PROJECT_ENVIRONMENT -u VIRTUAL_ENV -u UV_WORKING_DIR -u UV_OFFLINE \
    DOC_SUPERPOWERS_ROOT="$envroot" CLAUDE_PLUGIN_CACHE= CODEX_HOME= DOC_SEARCH_GATE= PATH="$bin:$REAL_PATH" \
    /bin/sh "$SCRIPT_DIR/search/launch.sh" serve </dev/null 2>"$bin/err") || RUN_RC=$?
  assert_eq "$want_sync --reinstall-package semble_grammars
$want_sync --reinstall-package semble_grammars
uv run --project $envroot/search --frozen --no-dev doc-search serve" "$(cat "$log")" "a failing sync: two attempts, then uv run"
  # The command is one to paste: the project path single-quoted when it needs quoting.
  local qproject="$envroot/search"
  case $qproject in *[!A-Za-z0-9_@%+=:,./-]*) qproject="'$qproject'" ;; esac
  assert_contains "$(cat "$bin/err")" "doc-search: the reinstall failed; run: uv sync --project $qproject --frozen --no-dev --inexact --reinstall-package semble_grammars" "…and the repair command on stderr"
  rm -f "$bin/sync-rc"
  rm -rf "$sp/semble_grammars-0.1.2.data"
  # The env hook's UV_PROJECT_ENVIRONMENT: absolute as given, relative to the workspace root ($ROOT/search).
  mkdir -p "$envroot/elsewhere/lib/python3.12/site-packages/joblib-1.6.0.dist-info"
  printf "UV_PROJECT_ENVIRONMENT='%s'\nexport UV_PROJECT_ENVIRONMENT\n" "$envroot/elsewhere" > "$hook"
  : > "$log"
  srl_seen "$envroot" "$bin" serve DOC_SEARCH_ENV_FILE="$hook"
  assert_eq "$want_sync --reinstall-package joblib" "$(sed -n 1p "$log")" "an absolute UV_PROJECT_ENVIRONMENT from the env hook: that venv is scanned"
  mkdir -p "$envroot/search/rel-venv/lib/python3.12/site-packages/scipy-1.0.0.dist-info"
  printf "UV_PROJECT_ENVIRONMENT=rel-venv\nexport UV_PROJECT_ENVIRONMENT\n" > "$hook"
  : > "$log"
  srl_seen "$envroot" "$bin" serve DOC_SEARCH_ENV_FILE="$hook"
  assert_eq "$want_sync --reinstall-package scipy" "$(sed -n 1p "$log")" "…a relative one is under \$ROOT/search"
  # A name that is not a distribution name is never passed to uv.
  mkdir -p "$sp/a b;x-1.0.dist-info"
  : > "$log"
  srl_seen "$envroot" "$bin" serve
  assert_eq "uv run --project $envroot/search --frozen --no-dev doc-search serve" "$(cat "$log")" "a dist-info whose name holds other characters: skipped"
  teardown
}

# srl_offline <root> <bin> [VAR=value …] -- <launcher args…>: the launcher under
# /bin/sh with <bin>'s uv in front, <root> as DOC_SUPERPOWERS_ROOT, stdin from
# /dev/null and the four uv variables unset unless given (srl_seen's
# environment), TMPDIR=<bin>/tmp. Sets RUN_RC, RUN_OUT (stdout) and RUN_ERR.
srl_offline() {
  local root=$1 bin=$2
  local envs=()
  shift 2
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    envs+=("$1")
    shift
  done
  [ "$#" -gt 0 ] && shift
  RUN_RC=0
  RUN_OUT=$(env -u UV_PROJECT_ENVIRONMENT -u VIRTUAL_ENV -u UV_WORKING_DIR -u UV_OFFLINE -u UV_CACHE_DIR \
    DOC_SUPERPOWERS_ROOT="$root" CLAUDE_PLUGIN_CACHE= CODEX_HOME= DOC_SEARCH_GATE= TMPDIR="$bin/tmp" PATH="$bin:$REAL_PATH" \
    ${envs[@]+"${envs[@]}"} /bin/sh "$SCRIPT_DIR/search/launch.sh" "$@" </dev/null 2>"$bin/err") || RUN_RC=$?
  RUN_ERR=$(cat "$bin/err")
}

test_launcher_names_the_offline_warm_up() {
  echo "test: launcher: with UV_OFFLINE, uv sync runs before uv run --no-sync; uv's 'Network connectivity is disabled' prints the warm-up (one line, the env hook's uv variables in it) and exits 1, check and gate answer with it as the fix; another failure prints uv's lines alone; without UV_OFFLINE nothing changes; UV_OFFLINE is never set or cleared"
  srh_fixture '{"required": true}'
  local envroot bin log hook sync_args qroot warm want vf
  # A root whose path needs quoting, so the warm-up's single quotes are seen.
  envroot="$(harness_mktemp_d offroot)/the root"
  srl_root "$envroot"
  hook="$envroot/hook.sh"
  vf=$(git rev-parse --git-path doc-search-gate)
  # A uv that logs each call with the UV_OFFLINE it saw to $bin/log; for sync,
  # $bin/sync-err on stderr and the exit code in $bin/sync-rc (default 0).
  bin=$(harness_mktemp_d uvoffline)
  mkdir -p "$bin/tmp"
  log="$bin/log"
  cat > "$bin/uv" <<'EOF'
#!/bin/sh
d=$(dirname "$0")
printf 'offline=%s uv %s\n' "${UV_OFFLINE-unset}" "$*" >> "$d/log"
if [ "$1" = sync ]; then
  if [ -f "$d/sync-err" ]; then cat "$d/sync-err" >&2; fi
  if [ -f "$d/sync-rc" ]; then exit "$(cat "$d/sync-rc")"; fi
  exit 0
fi
printf 'uv %s\n' "$*"
EOF
  chmod +x "$bin/uv"
  sync_args="--project $envroot/search --frozen --no-dev --inexact --extra cloud"
  qroot="'$envroot/search'"
  mkdir -p docs/search
  printf '{"required": true, "cloud": {}}\n' > docs/search/config.json
  # No UV_OFFLINE: no preflight, uv run as today.
  : > "$log"
  srl_offline "$envroot" "$bin" -- query foo
  assert_eq "0:offline=unset uv run --project $envroot/search --frozen --no-dev --extra cloud doc-search query foo" "$RUN_RC:$(cat "$log")" "no UV_OFFLINE: uv run alone"
  # UV_OFFLINE=1, the sync succeeds: one sync, then uv run --no-sync, UV_OFFLINE as the caller set it.
  : > "$log"
  srl_offline "$envroot" "$bin" UV_OFFLINE=1 -- serve
  assert_eq "offline=1 uv sync $sync_args
offline=1 uv run --project $envroot/search --frozen --no-dev --extra cloud --no-sync doc-search serve" "$(cat "$log")" "UV_OFFLINE=1, sync ok: one sync, then uv run --no-sync"
  assert_eq "0:uv run --project $envroot/search --frozen --no-dev --extra cloud --no-sync doc-search serve:" "$RUN_RC:$RUN_OUT:$RUN_ERR" "…stdout is uv run's alone, nothing on stderr"
  assert_eq "" "$(ls -A "$bin/tmp")" "…the temp file is removed"
  # The env hook's UV_OFFLINE reaches both calls as it is.
  printf 'UV_OFFLINE=yes\nexport UV_OFFLINE\n' > "$hook"
  : > "$log"
  srl_offline "$envroot" "$bin" DOC_SEARCH_ENV_FILE="$hook" -- serve
  assert_eq "offline=yes offline=yes" "$(cut -d' ' -f1 "$log" | tr '\n' ' ' | sed 's/ $//')" "the env hook's UV_OFFLINE: both calls see it unchanged"
  # The sync fails offline: the warm-up first, then uv's lines, exit 1.
  printf '1\n' > "$bin/sync-rc"
  printf '  x Failed to download `numpy==2.5.4`\n  +-> Network connectivity is disabled, but the\n      requested data was not found in the cache\n' > "$bin/sync-err"
  warm="env -u UV_OFFLINE uv sync --project $qroot --frozen --no-dev --inexact --extra cloud"
  : > "$log"
  srl_offline "$envroot" "$bin" UV_OFFLINE=1 -- query foo
  assert_eq "1" "$RUN_RC" "offline, the sync fails for connectivity, query: exit 1"
  assert_eq "offline=1 uv sync $sync_args" "$(cat "$log")" "…uv run is never reached"
  assert_eq "" "$RUN_OUT" "…nothing on stdout"
  assert_eq "doc-search: uv is offline and this release's packages are not cached; ask the user to run, with the network on: $warm" "$(sed -n 1p "$bin/err")" "…the first stderr line is the whole warm-up"
  assert_true "…in the form the spec gives" grep -Eq "^doc-search: uv is offline .*ask the user to run, with the network on: env -u UV_OFFLINE .*uv sync --project '.*/search' --frozen --no-dev --inexact --extra cloud$" "$bin/err"
  assert_eq "$(cat "$bin/sync-err")" "$(sed -n '2,$p' "$bin/err")" "…then uv's own lines"
  assert_eq "" "$(ls -A "$bin/tmp")" "…the temp file is removed"
  # The env hook's UV_PROJECT_ENVIRONMENT and the caller's UV_CACHE_DIR: both in the line.
  printf "UV_PROJECT_ENVIRONMENT='%s'\nexport UV_PROJECT_ENVIRONMENT\n" "$envroot/env dir" > "$hook"
  srl_offline "$envroot" "$bin" DOC_SEARCH_ENV_FILE="$hook" UV_CACHE_DIR=/var/cache/uv UV_OFFLINE=1 -- serve
  assert_eq "1:doc-search: uv is offline and this release's packages are not cached; ask the user to run, with the network on: env -u UV_OFFLINE UV_PROJECT_ENVIRONMENT='$envroot/env dir' UV_CACHE_DIR=/var/cache/uv uv sync --project $qroot --frozen --no-dev --inexact --extra cloud" \
    "$RUN_RC:$(sed -n 1p "$bin/err")" "serve, UV_PROJECT_ENVIRONMENT and UV_CACHE_DIR set: both in the warm-up, exit 1"
  # check: a not-ready verdict, the warm-up as its fix.
  srl_offline "$envroot" "$bin" UV_OFFLINE=1 -- check
  assert_eq "1:doc-search: not ready: uv is offline and this release's packages are not cached" "$RUN_RC:$RUN_OUT" "check: not ready, exit 1"
  srl_offline "$envroot" "$bin" UV_OFFLINE=1 -- check --format json
  assert_eq "$(srg_check_json not-ready 1 "uv is offline and this release's packages are not cached" "$warm")" "$(srg_compact)" "check --format json: the warm-up as the fix"
  assert_eq "not-ready
uv is offline and this release's packages are not cached; fix: $warm" "$(cat "$vf")" "…the verdict file names it too"
  # gate: exit 0, one JSON object naming the warm-up.
  srl_offline "$envroot" "$bin" UV_OFFLINE=1 -- gate session-start
  assert_eq "0" "$RUN_RC" "gate session-start: exit 0"
  assert_true "…one JSON object (jq -e .)" srg_is_json
  want="doc-search is required here and not ready: uv is offline and this release's packages are not cached. Fix: $warm. Only the user can run this fix; you may run only sh .claude/doc-superpowers/search-mcp.sh index, status or check. Do no work until it is ready: tell the user this line and stop."
  assert_eq "$(jq -cn --arg r "$want" '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $r}}')" "$(srg_compact)" "…the warm-up as the fix"
  srl_offline "$envroot" "$bin" UV_OFFLINE=1 -- gate prompt
  assert_eq "0" "$RUN_RC" "gate prompt: exit 0"
  assert_true "…one JSON object (jq -e .)" srg_is_json
  assert_contains "$(srg_compact)" "Fix: $warm — then send your message again." "…the warm-up as the fix"
  # Another sync failure: uv's lines alone, no warm-up; the same exits.
  printf 'error: the lockfile does not match the project\n' > "$bin/sync-err"
  srl_offline "$envroot" "$bin" UV_OFFLINE=1 -- query foo
  assert_eq "1:error: the lockfile does not match the project" "$RUN_RC:$RUN_ERR" "another failure, query: uv's lines alone, exit 1"
  srl_offline "$envroot" "$bin" UV_OFFLINE=1 -- check --format json
  assert_eq "$(srg_check_json not-ready 1 "uv could not sync doc-search's packages (uv's output is on stderr)" "uv sync --project $qroot --frozen --no-dev --inexact --extra cloud")" "$(srg_compact)" "…check: not ready, the plain sync as the fix"
  assert_eq "1:error: the lockfile does not match the project" "$RUN_RC:$RUN_ERR" "…uv's lines on stderr, no warm-up"
  srl_offline "$envroot" "$bin" UV_OFFLINE=1 -- gate session-start
  assert_eq "0" "$RUN_RC" "…gate session-start: exit 0"
  assert_true "…one JSON object (jq -e .)" srg_is_json
  assert_not_contains "$RUN_OUT$RUN_ERR" "env -u UV_OFFLINE" "…no warm-up"
  # Not required: check is not in force (exit 4), gate is silent.
  printf '{"cloud": {}}\n' > docs/search/config.json
  printf '1\n' > "$bin/sync-rc"
  printf 'Network connectivity is disabled\n' > "$bin/sync-err"
  srl_offline "$envroot" "$bin" UV_OFFLINE=1 -- check
  assert_eq "4:doc-search: not in force: uv is offline and this release's packages are not cached" "$RUN_RC:$RUN_OUT" "not required: check exit 4"
  srl_offline "$envroot" "$bin" UV_OFFLINE=1 -- gate prompt
  assert_eq "0:" "$RUN_RC:$RUN_OUT" "…gate silent"
  assert_eq "" "$(ls -A "$bin/tmp")" "no temp file is left behind"
  teardown
}

test_search_install_refused_without_config() {
  echo "test: search: install --search refuses without docs/search/config.json (exit 1, the message, nothing written, with any other tier too); uninstall does not need it"
  setup
  local before want
  want="ERROR: install --search needs docs/search/config.json, which this repository does not have: doc-search is not enabled here (doc-search init sets it up). Nothing was changed."
  before=$(_tree_state)
  inst install --search
  assert_eq "1" "$IRC" "install --search without the config: exit 1"
  assert_eq "$want" "$IOUT" "…the message, whole"
  inst install --git --claude --search
  assert_eq "1" "$IRC" "install --git --claude --search without it: exit 1 too"
  assert_eq "$before" "$(_tree_state)" "…and no tier wrote anything"
  mkdir -p docs/ledger
  printf '{}\n' > docs/ledger/config.json
  before=$(_tree_state)
  inst install --ledger --search
  assert_eq "1" "$IRC" "install --ledger --search, the ledger enabled, doc-search not: exit 1"
  assert_eq "$before" "$(_tree_state)" "…the ledger block is not written either (every check runs first)"
  inst uninstall --search
  assert_eq "0" "$IRC" "uninstall --search without the config: exit 0"
  teardown
}

test_search_install_writes_launcher_and_entry() {
  echo "test: search: install --search copies the launcher (755, byte for byte) and sets the doc-search entry in .mcp.json — created when absent, merged per key when present"
  srh_fixture
  inst install --search
  assert_eq "0" "$IRC" "install --search (no .mcp.json): exit 0"
  # shellcheck disable=SC2016  # the message's literal text
  assert_contains "$IOUT" 'DOC_SUPERPOWERS_ROOT, this checkout, the Codex install ${CODEX_HOME:-~/.codex}/doc-superpowers, or the plugin cache' "…its message names every root, the Codex install too"
  assert_true "the launcher is the plugin's scripts/search/launch.sh, byte for byte" cmp -s "$SRH_LAUNCHER" "$SCRIPT_DIR/search/launch.sh"
  assert_true "…executable" test -x "$SRH_LAUNCHER"
  assert_eq "755" "$(srh_mode "$SRH_LAUNCHER")" "…mode 755"
  assert_eq "{\"mcpServers\":{\"doc-search\":$SRH_ENTRY}}" "$(srh_mcp .)" ".mcp.json is created with the one entry"
  assert_eq "?? .claude/doc-superpowers/search-mcp.sh
?? .mcp.json" "$(git status --porcelain -uall)" "…and those two files are all it wrote"
  assert_not_contains "$(cat "$SRH_LAUNCHER")" "$TEST_DIR" "the committed copy holds no machine path"
  assert_not_contains "$(cat "$SRH_LAUNCHER")" "$HOME" "…nor the home directory"
  # Another server and other keys survive, in their order.
  inst uninstall --search
  printf '%s\n' '{"mcpServers":{"other":{"command":"x","args":["a","b"],"env":{"K":"v"}}},"extra":[1,{"y":null}]}' | jq . > .mcp.json
  inst install --search
  assert_eq "0" "$IRC" "install --search into an existing .mcp.json: exit 0"
  assert_eq '{"command":"x","args":["a","b"],"env":{"K":"v"}}' "$(srh_mcp '.mcpServers.other')" "another server is untouched"
  assert_eq '[1,{"y":null}]' "$(srh_mcp .extra)" "…and so is another top-level key"
  assert_eq "$SRH_ENTRY" "$(srh_mcp '.mcpServers["doc-search"]')" "the entry is set"
  assert_eq '["other","doc-search"]' "$(srh_mcp '.mcpServers | keys_unsorted')" "…after the existing server"
  # An existing doc-search entry (another command) is replaced in place.
  jq '.mcpServers["doc-search"] = {"command":"uvx","args":["x"]} | .mcpServers.z = {"command":"z"}' .mcp.json > .mcp.tmp && mv .mcp.tmp .mcp.json
  inst install --search
  assert_eq "$SRH_ENTRY" "$(srh_mcp '.mcpServers["doc-search"]')" "a doc-search entry with another command: replaced"
  assert_eq '["other","doc-search","z"]' "$(srh_mcp '.mcpServers | keys_unsorted')" "…in its place, the others kept"
  # An mcpServers that is null counts as absent; an outdated launcher is restored.
  printf '{"mcpServers":null,"k":1}\n' > .mcp.json
  echo "# edited" >> "$SRH_LAUNCHER"
  inst install --search
  assert_eq "0" "$IRC" "mcpServers null: exit 0"
  assert_eq "{\"mcpServers\":{\"doc-search\":$SRH_ENTRY},\"k\":1}" "$(srh_mcp .)" "…treated as {}"
  assert_true "an edited launcher is restored" cmp -s "$SRH_LAUNCHER" "$SCRIPT_DIR/search/launch.sh"
  teardown
}

test_search_install_idempotent() {
  echo "test: search: install --search twice changes nothing (byte for byte, mtimes too); an entry already right leaves a hand-formatted .mcp.json alone"
  srh_fixture
  local a b m1 m2
  inst install --search
  a=$(_tree_state)
  m1=$(stat -c %Y .mcp.json 2>/dev/null || stat -f %m .mcp.json)
  sleep 1
  inst install --search
  assert_eq "0" "$IRC" "second install: exit 0"
  b=$(_tree_state)
  m2=$(stat -c %Y .mcp.json 2>/dev/null || stat -f %m .mcp.json)
  assert_eq "$a" "$b" "the tree is byte for byte the same"
  assert_eq "$m1" "$m2" "….mcp.json was not even rewritten"
  inst uninstall --search
  printf '{ "mcpServers": { "doc-search": {"args": [".claude/doc-superpowers/search-mcp.sh", "serve"], "command": "sh"},\n   "o": {"command":"o"} }\n}\n' > .mcp.json
  a=$(cksum < .mcp.json)
  inst install --search
  assert_eq "$a" "$(cksum < .mcp.json)" "a hand-formatted .mcp.json whose entry is already right: untouched"
  inst install --search
  assert_eq "$a" "$(cksum < .mcp.json)" "…every time"
  teardown
}

test_search_install_refuses_non_object_mcp_json() {
  echo "test: search: a .mcp.json that is not one JSON object (or whose mcpServers is not an object) is refused, exit 1, nothing changed — install and uninstall alike"
  srh_fixture
  local before c
  for c in '[]' '"x"' 'null' '3' '{} {}' 'not json' '' '{"mcpServers":[]}' '{"mcpServers":"x"}'; do
    printf '%s' "$c" > .mcp.json
    before=$(_tree_state)
    inst install --search
    assert_eq "1" "$IRC" "install --search, .mcp.json '$c': exit 1"
    assert_contains "$IOUT" ".mcp.json" "…naming .mcp.json"
    assert_contains "$IOUT" "Nothing was changed" "…and saying nothing was"
    assert_eq "$before" "$(_tree_state)" "…the launcher not written either"
    inst uninstall --search
    assert_eq "1" "$IRC" "uninstall --search, .mcp.json '$c': exit 1"
    assert_eq "$before" "$(_tree_state)" "…nothing changed"
  done
  rm -f .mcp.json
  mkdir .mcp.json
  inst install --search
  assert_eq "1" "$IRC" ".mcp.json a directory: exit 1"
  rmdir .mcp.json
  ln -s elsewhere.json .mcp.json
  inst install --search
  assert_eq "1" "$IRC" ".mcp.json a symbolic link: exit 1"
  assert_contains "$IOUT" "symbolic link" "…the installer never writes through one"
  assert_file_not_exists "$SRH_LAUNCHER" "…nothing written"
  teardown
}

test_search_needs_jq() {
  echo "test: search: without jq on PATH install and uninstall --search stop first (exit 1, naming jq, nothing written, not the launcher alone)"
  srh_fixture
  local before nojq
  nojq=$(make_nojq_path)
  before=$(_tree_state)
  IRC=0
  IOUT=$(PATH="$nojq" "$BASH_BIN" "$HOOKS_DIR/install.sh" install --search 2>&1) || IRC=$?
  assert_eq "1" "$IRC" "install --search without jq: exit 1"
  assert_contains "$IOUT" "jq" "…naming jq"
  assert_contains "$IOUT" "Nothing was changed" "…and saying nothing was"
  assert_eq "$before" "$(_tree_state)" "…no launcher, no .mcp.json"
  IRC=0
  IOUT=$(PATH="$nojq" "$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --search 2>&1) || IRC=$?
  assert_eq "1" "$IRC" "uninstall --search without jq: exit 1"
  teardown
}

test_search_never_writes_through_links() {
  echo "test: search: a symbolic link at .claude, .claude/doc-superpowers or the launcher is refused (exit 1, nothing written) — install and uninstall"
  srh_fixture
  local before elsewhere
  elsewhere=$(harness_mktemp_d elsewhere)
  ln -s "$elsewhere" .claude
  before=$(_tree_state)
  inst install --search
  assert_eq "1" "$IRC" ".claude a link: install exit 1"
  assert_contains "$IOUT" "symbolic link" "…named as one"
  assert_eq "$before" "$(_tree_state)" "…nothing written"
  assert_eq "" "$(ls -A "$elsewhere")" "…and nothing through it"
  inst uninstall --search
  assert_eq "1" "$IRC" ".claude a link: uninstall exit 1"
  rm .claude
  mkdir .claude
  ln -s "$elsewhere" .claude/doc-superpowers
  inst install --search
  assert_eq "1" "$IRC" ".claude/doc-superpowers a link: install exit 1"
  assert_eq "" "$(ls -A "$elsewhere")" "…nothing through it"
  rm .claude/doc-superpowers
  mkdir .claude/doc-superpowers
  ln -s "$elsewhere/launcher.sh" "$SRH_LAUNCHER"
  inst install --search
  assert_eq "1" "$IRC" "the launcher a link: install exit 1"
  assert_eq "" "$(ls -A "$elsewhere")" "…nothing through it"
  assert_file_not_exists .mcp.json "…and no .mcp.json written before the refusal"
  teardown
}

test_search_not_in_all() {
  echo "test: search: --all includes the --search set neither way (install --all adds none of it, uninstall --all keeps it, status --all and status --json skip it)"
  srh_fixture
  inst install --all
  assert_eq "0" "$IRC" "install --all: exit 0"
  assert_file_not_exists "$SRH_LAUNCHER" "…no launcher"
  assert_file_not_exists .mcp.json "…no .mcp.json"
  inst install --search
  assert_eq "0" "$IRC" "install --search: exit 0"
  inst uninstall --all
  assert_eq "0" "$IRC" "uninstall --all: exit 0"
  assert_file_exists "$SRH_LAUNCHER" "uninstall --all keeps the launcher"
  assert_eq "$SRH_ENTRY" "$(srh_mcp '.mcpServers["doc-search"]')" "…and the entry"
  inst status --all
  assert_not_contains "$IOUT" "doc-search MCP" "status --all (the three tiers): no search section"
  inst status
  assert_contains "$IOUT" "doc-search MCP (the opt-in --search set):" "plain status: its section, beside the ledger sets"
  inst status --json
  assert_eq "git,claude,ci" "$(srh_json '.tiers | keys_unsorted | join(",")')" "status --json: the three tiers, not the search set"
  inst status --all --json
  assert_eq "null" "$(srh_json '.tiers.search')" "status --all --json: not in it either"
  inst install --all --search
  assert_eq "0" "$IRC" "install --all --search: exit 0 (both)"
  assert_file_exists .git/hooks/pre-commit "…the tiers"
  assert_file_exists "$SRH_LAUNCHER" "…and the set"
  teardown
}

test_search_uninstall_removes_only_ours() {
  echo "test: search: uninstall --search removes the doc-search key and the launcher and nothing else; .mcp.json goes only when it becomes exactly {\"mcpServers\":{}}"
  srh_fixture
  local before
  # Created by the install: gone with it, and the directories it made.
  before=$(_tree_state)
  inst install --search
  inst uninstall --search
  assert_eq "0" "$IRC" "uninstall --search: exit 0"
  assert_eq "$before" "$(_tree_state)" "…the tree as before the install (.mcp.json gone, .claude/ gone)"
  # Another server, another key, a neighbour of the launcher.
  printf '%s\n' '{"mcpServers":{"other":{"command":"x"}},"extra":{"a":[1]}}' | jq . > .mcp.json
  mkdir -p .claude/doc-superpowers
  printf 'advice = off\n' > .claude/doc-superpowers/hooks.conf
  before=$(_tree_state)
  inst install --search
  assert_eq "0" "$IRC" "install --search beside other things: exit 0"
  inst uninstall --search
  assert_eq "0" "$IRC" "uninstall --search: exit 0"
  assert_eq "$before" "$(_tree_state)" "other servers and keys, and hooks.conf beside the launcher, exactly as they were"
  assert_file_exists .claude/doc-superpowers/hooks.conf "…its directory stays while it holds something"
  # An .mcp.json with only an empty mcpServers left: removed; with another key left: kept.
  printf '{"mcpServers":{},"k":1}\n' > .mcp.json
  inst install --search
  inst uninstall --search
  assert_eq '{"mcpServers":{},"k":1}' "$(srh_mcp .)" "an emptied mcpServers with another key: .mcp.json kept"
  printf '{"mcpServers":{}}\n' > .mcp.json
  inst install --search
  inst uninstall --search
  assert_file_not_exists .mcp.json "exactly {\"mcpServers\":{}} afterwards: .mcp.json removed"
  # Uninstalling twice, and with nothing installed.
  inst uninstall --search
  assert_eq "0" "$IRC" "uninstall --search again: exit 0"
  assert_contains "$IOUT" "nothing to uninstall" "…saying so"
  # A doc-search entry of any command goes (the key is the set's); the launcher too.
  printf '{"mcpServers":{"doc-search":{"command":"mine"},"o":{"command":"o"}}}\n' > .mcp.json
  inst uninstall --search
  assert_eq '{"mcpServers":{"o":{"command":"o"}}}' "$(srh_mcp .)" "the doc-search key is removed whatever it ran"
  teardown
}

test_search_status_and_json() {
  echo "test: search: status reports the launcher (installed / outdated / not installed) and the entry (registered / registered with a different command / not registered), as text and as .tiers.search in status --json"
  setup
  inst status --search
  assert_eq "0" "$IRC" "status --search: exit 0"
  assert_contains "$IOUT" "doc-search MCP (the opt-in --search set):" "its header"
  assert_contains "$IOUT" "not enabled (no docs/search/config.json)" "no config, nothing installed: one plain line"
  assert_not_contains "$IOUT" "⚠" "…no warning"
  assert_not_contains "$IOUT" "Git Hooks" "…and no tier"
  teardown
  srh_fixture
  inst status --search
  assert_contains "$IOUT" "launcher: not installed" "config, nothing installed: the launcher"
  assert_contains "$IOUT" "entry: not registered" "…and the entry"
  inst status --search --json
  assert_eq "search" "$(srh_json '.tiers | keys | join(",")')" "status --search --json: the search member alone"
  assert_eq "absent" "$(srh_json .tiers.search.launcher)" "…launcher absent"
  assert_eq "absent" "$(srh_json .tiers.search.mcp_entry)" "…mcp_entry absent"
  assert_eq "doc-superpowers-hooks-status/1" "$(srh_json .schema)" "…the schema unchanged"
  inst install --search
  inst status --search
  assert_contains "$IOUT" "launcher: installed" "installed: the launcher"
  assert_contains "$IOUT" "entry: registered" "…the entry"
  assert_contains "$IOUT" "✓" "…✓"
  assert_not_contains "$IOUT" "⚠" "…no warning"
  inst status --search --json
  assert_eq "installed" "$(srh_json .tiers.search.launcher)" "JSON: launcher installed"
  assert_eq "registered" "$(srh_json .tiers.search.mcp_entry)" "…mcp_entry registered"
  inst status --git --search --json
  assert_eq "git,search" "$(srh_json '.tiers | keys | join(",")')" "--git --search --json: both, nothing else"
  # An outdated launcher.
  echo "# edited" >> "$SRH_LAUNCHER"
  inst status --search
  assert_contains "$IOUT" "launcher: outdated: differs from the plugin's scripts/search/launch.sh" "an edited launcher: outdated, saying against what"
  assert_contains "$IOUT" "install --search" "…and what fixes it"
  inst status --search --json
  assert_eq "outdated" "$(srh_json .tiers.search.launcher)" "JSON: outdated"
  inst install --search
  # A different command, then none.
  jq '.mcpServers["doc-search"].command = "uvx"' .mcp.json > .mcp.tmp && mv .mcp.tmp .mcp.json
  inst status --search
  assert_contains "$IOUT" "entry: registered with a different command" "another command: said so"
  inst status --search --json
  assert_eq "different-command" "$(srh_json .tiers.search.mcp_entry)" "JSON: different-command"
  jq 'del(.mcpServers["doc-search"])' .mcp.json > .mcp.tmp && mv .mcp.tmp .mcp.json
  inst status --search
  assert_contains "$IOUT" "entry: not registered" "the key removed: not registered"
  assert_contains "$IOUT" "launcher: installed" "…the launcher still installed"
  printf '[1]' > .mcp.json
  inst status --search
  assert_eq "0" "$IRC" "an .mcp.json that is not an object: status still exits 0"
  assert_contains "$IOUT" "entry: not registered" "…and reads the entry as not registered"
  inst status --search --json
  assert_eq "absent" "$(srh_json .tiers.search.mcp_entry)" "JSON: absent"
  # Installed, but the config gone.
  rm -f .mcp.json
  inst install --search
  rm -f docs/search/config.json
  inst status --search
  assert_contains "$IOUT" "⚠ docs/search/config.json is missing" "installed without the config: ⚠ (the server answers 'not enabled')"
  inst status --search --json
  assert_eq "installed" "$(srh_json .tiers.search.launcher)" "…and JSON still reports the files"
  inst install --search --json
  assert_eq "2" "$IRC" "install --search --json: exit 2 (--json is status's)"
  teardown
}

# --- doc-search: the opt-in --search-gate set ---------------------------------
#
# install --search-gate merges three hook entries, each running the committed
# launcher's gate, into .claude/settings.json (Claude Code) and .codex/hooks.json
# (Codex), both committed. Per event an entry is identified by its command.

# shellcheck disable=SC2016  # the command is literal text
SGT_CMD_PREFIX='sh "$(git rev-parse --show-toplevel)/.claude/doc-superpowers/search-mcp.sh" gate'
SGT_CLAUDE=".claude/settings.json"
SGT_CODEX=".codex/hooks.json"

# sgt_want <claude|codex>: the hooks object install --search-gate writes, compact
# (session-start names the client).
sgt_want() {
  jq -cn --arg p "$SGT_CMD_PREFIX" --arg who "$1" '
    def h($e; $t): [{type: "command", command: "\($p) \($e)", timeout: $t}];
    {SessionStart: [{matcher: "startup|resume|clear|compact", hooks: h("session-start --client \($who)"; 45)}],
     UserPromptSubmit: [{hooks: h("prompt"; 45)}],
     PreToolUse: [(if $who == "claude" then {matcher: "*"} else {} end) + {hooks: h("tool"; 10)}]}'
}

# sgt_fixture [config]: srh_fixture, then install --search (the launcher the
# gate needs), its files left out of the commits.
sgt_fixture() {
  srh_fixture "$@"
  inst install --search
  printf '.claude/doc-superpowers/\n.mcp.json\n' >> .git/info/exclude
}

# sgt_jq <file> <filter>: a compact value of <file> ("ERR" when unreadable).
sgt_jq() {
  jq -c "$2" "$1" 2>/dev/null || echo "ERR"
}

test_search_gate_preflight() {
  echo "test: search-gate: install --search-gate needs docs/search/config.json and the --search launcher (exit 1, the message, nothing written, with another set too); install --search --search-gate installs both; uninstall needs neither"
  setup
  local before
  before=$(_tree_state)
  inst install --search-gate
  assert_eq "1" "$IRC" "no config: exit 1"
  assert_eq "ERROR: install --search-gate needs docs/search/config.json, which this repository does not have: doc-search is not enabled here (doc-search init sets it up). Nothing was changed." \
    "$IOUT" "…the message, whole"
  assert_eq "$before" "$(_tree_state)" "…nothing written"
  inst uninstall --search-gate
  assert_eq "0" "$IRC" "uninstall --search-gate without the config: exit 0"
  assert_contains "$IOUT" "nothing to uninstall" "…nothing to uninstall"
  teardown
  srh_fixture '{"required": true}'
  before=$(_tree_state)
  inst install --search-gate
  assert_eq "1" "$IRC" "config, no launcher: exit 1"
  assert_eq "ERROR: install --search-gate needs the doc-search launcher .claude/doc-superpowers/search-mcp.sh, which the hooks run: install --search first (or with it). Nothing was changed." \
    "$IOUT" "…the message, whole"
  assert_eq "$before" "$(_tree_state)" "…nothing written"
  inst install --git --search-gate
  assert_eq "1" "$IRC" "install --git --search-gate, no launcher: exit 1"
  assert_eq "$before" "$(_tree_state)" "…the git tier not written either (every check runs first)"
  inst install --search --search-gate
  assert_eq "0" "$IRC" "install --search --search-gate: exit 0"
  assert_file_exists "$SRH_LAUNCHER" "…the launcher"
  assert_eq "$(sgt_want claude)" "$(sgt_jq "$SGT_CLAUDE" .hooks)" "…and the Claude Code entries"
  assert_eq "$(sgt_want codex)" "$(sgt_jq "$SGT_CODEX" .hooks)" "…and the Codex entries"
  inst install --search-gate --json
  assert_eq "2" "$IRC" "install --search-gate --json: exit 2 (--json is status's)"
  # A launcher copy that is not the plugin's (an older one has no gate): refused, unless --search refreshes it.
  rm -f "$SGT_CLAUDE" "$SGT_CODEX"
  rmdir .codex 2>/dev/null || true
  printf '#!/bin/sh\n# doc-search launcher v3.10.0\nexec true\n' > "$SRH_LAUNCHER"
  before=$(_tree_state)
  inst install --search-gate
  assert_eq "1" "$IRC" "a launcher copy that differs from the plugin's: exit 1"
  assert_eq "ERROR: install --search-gate needs the doc-search launcher .claude/doc-superpowers/search-mcp.sh to be the plugin's (it differs, and a copy from before the readiness gate cannot answer the hooks): re-run install --search first (or with it). Nothing was changed." \
    "$IOUT" "…the message, whole"
  assert_eq "$before" "$(_tree_state)" "…nothing written"
  inst install --search --search-gate
  assert_eq "0" "$IRC" "install --search --search-gate with that copy: exit 0"
  assert_true "…the launcher refreshed first" cmp -s "$SCRIPT_DIR/search/launch.sh" "$SRH_LAUNCHER"
  assert_eq "$(sgt_want codex)" "$(sgt_jq "$SGT_CODEX" .hooks)" "…and the entries written"
  printf '#!/bin/sh\n' > "$SRH_LAUNCHER"
  inst uninstall --search-gate
  assert_eq "0" "$IRC" "uninstall --search-gate does not need the plugin's launcher"
  teardown
}

test_search_gate_install_writes_entries() {
  echo "test: search-gate: install --search-gate creates .claude/settings.json and .codex/hooks.json with the three entries; into existing files it keeps every other key, entry and handler, and appends its own per event"
  sgt_fixture
  inst install --search-gate
  assert_eq "0" "$IRC" "install --search-gate (no files): exit 0"
  assert_eq "{\"hooks\":$(sgt_want claude)}" "$(sgt_jq "$SGT_CLAUDE" .)" ".claude/settings.json: the three entries, nothing else"
  assert_eq "{\"hooks\":$(sgt_want codex)}" "$(sgt_jq "$SGT_CODEX" .)" ".codex/hooks.json: the same, PreToolUse without a matcher"
  assert_eq "?? .claude/settings.json
?? .codex/hooks.json" "$(git status --porcelain -uall)" "…those two files are all it wrote"
  assert_eq "$(cat "$SGT_CLAUDE")" "$(jq . "$SGT_CLAUDE")" "…pretty-printed as jq prints it"
  assert_not_contains "$(cat "$SGT_CLAUDE" "$SGT_CODEX")" "$TEST_DIR" "…no machine path in either"
  rm -f "$SGT_CLAUDE" "$SGT_CODEX"
  # Existing files: other keys, events, groups and handlers survive, in their order.
  printf '%s\n' '{"permissions":{"allow":["Bash(ls)"]},"hooks":{"SessionStart":[{"matcher":"startup","hooks":[{"type":"command","command":"echo hi"}]}],"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"mine.sh","timeout":5}]}],"Stop":[{"hooks":[{"type":"command","command":"stop.sh"}]}]},"model":"x"}' | jq . > "$SGT_CLAUDE"
  printf '%s\n' '{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"p.sh"}]}]},"other":1}' > "$SGT_CODEX"
  inst install --search-gate
  assert_eq "0" "$IRC" "install into existing files: exit 0"
  assert_eq '{"allow":["Bash(ls)"]}' "$(sgt_jq "$SGT_CLAUDE" .permissions)" "another key kept"
  assert_eq '"x"' "$(sgt_jq "$SGT_CLAUDE" .model)" "…and another"
  assert_eq '["permissions","hooks","model"]' "$(sgt_jq "$SGT_CLAUDE" 'keys_unsorted')" "…in their order"
  assert_eq '[{"hooks":[{"type":"command","command":"stop.sh"}]}]' "$(sgt_jq "$SGT_CLAUDE" .hooks.Stop)" "another event untouched"
  assert_eq '{"matcher":"startup","hooks":[{"type":"command","command":"echo hi"}]}' "$(sgt_jq "$SGT_CLAUDE" '.hooks.SessionStart[0]')" "another SessionStart group first, untouched"
  assert_eq "$(jq -c '.SessionStart[0]' <<<"$(sgt_want claude)")" "$(sgt_jq "$SGT_CLAUDE" '.hooks.SessionStart[1]')" "…ours after it"
  assert_eq '{"matcher":"Bash","hooks":[{"type":"command","command":"mine.sh","timeout":5}]}' "$(sgt_jq "$SGT_CLAUDE" '.hooks.PreToolUse[0]')" "another PreToolUse group first"
  assert_eq "$(jq -c '.PreToolUse[0]' <<<"$(sgt_want claude)")" "$(sgt_jq "$SGT_CLAUDE" '.hooks.PreToolUse[1]')" "…ours after it"
  assert_eq "$(jq -c '.UserPromptSubmit' <<<"$(sgt_want claude)")" "$(sgt_jq "$SGT_CLAUDE" '.hooks.UserPromptSubmit')" "an event it lacked: added"
  assert_eq '[{"hooks":[{"type":"command","command":"p.sh"}]},'"$(jq -c '.UserPromptSubmit[0]' <<<"$(sgt_want codex)")"']' "$(sgt_jq "$SGT_CODEX" '.hooks.UserPromptSubmit')" "Codex: another UserPromptSubmit entry kept, ours after it"
  assert_eq '1' "$(sgt_jq "$SGT_CODEX" .other)" "…and another key"
  # An entry of ours in another shape (an edited timeout, a handler beside another's): set right.
  jq '.hooks.PreToolUse[1].hooks[0].timeout = 99 | .hooks.SessionStart[1].hooks += [{"type":"command","command":"x.sh"}]' "$SGT_CLAUDE" > s.tmp && mv s.tmp "$SGT_CLAUDE"
  inst install --search-gate
  assert_eq "$(jq -c '.PreToolUse[0]' <<<"$(sgt_want claude)")" "$(sgt_jq "$SGT_CLAUDE" '.hooks.PreToolUse[1]')" "an edited timeout: restored"
  assert_eq "2" "$(sgt_jq "$SGT_CLAUDE" '.hooks.PreToolUse | length')" "…not duplicated"
  assert_eq '[{"matcher":"startup","hooks":[{"type":"command","command":"echo hi"}]},{"matcher":"startup|resume|clear|compact","hooks":[{"type":"command","command":"x.sh"}]},'"$(jq -c '.SessionStart[0]' <<<"$(sgt_want claude)")"']' \
    "$(sgt_jq "$SGT_CLAUDE" '.hooks.SessionStart')" "a group holding ours and another handler: that handler kept in its group, ours its own group again"
  teardown
}

test_search_gate_install_idempotent() {
  echo "test: search-gate: install --search-gate twice changes nothing (byte for byte, mtimes too); a hand-formatted file already holding the entries is never rewritten"
  sgt_fixture
  local a m1 m2 c
  inst install --search-gate
  a=$(_tree_state)
  m1=$(stat -c %Y "$SGT_CLAUDE" 2>/dev/null || stat -f %m "$SGT_CLAUDE")
  sleep 1
  inst install --search-gate
  assert_eq "0" "$IRC" "second install: exit 0"
  m2=$(stat -c %Y "$SGT_CLAUDE" 2>/dev/null || stat -f %m "$SGT_CLAUDE")
  assert_eq "$a" "$(_tree_state)" "the tree is byte for byte the same"
  assert_eq "$m1" "$m2" "….claude/settings.json was not even rewritten"
  # Hand-formatted, keys reordered, others' entries around ours: untouched.
  jq -cn --argjson w "$(sgt_want claude)" '{hooks: {Stop: [{hooks: [{command: "s.sh", type: "command"}]}],
      PreToolUse: ([{matcher: "Bash", hooks: [{type: "command", command: "b.sh"}]}] + $w.PreToolUse),
      SessionStart: $w.SessionStart, UserPromptSubmit: $w.UserPromptSubmit}, env: {A: "1"}}' > "$SGT_CLAUDE"
  printf '\n\n' >> "$SGT_CLAUDE"
  jq -n --argjson w "$(sgt_want codex)" '.hooks = $w' | sed 's/^/  /' > "$SGT_CODEX"
  c=$(cksum < "$SGT_CLAUDE")$(cksum < "$SGT_CODEX")
  inst install --search-gate
  assert_eq "0" "$IRC" "install over files already holding the entries: exit 0"
  assert_eq "$c" "$(cksum < "$SGT_CLAUDE")$(cksum < "$SGT_CODEX")" "…both untouched, byte for byte"
  teardown
}

test_search_gate_uninstall_removes_only_ours() {
  echo "test: search-gate: uninstall --search-gate removes its three entries and nothing else; a file left {} or {\"hooks\":{}} is removed, and .codex/ when it is then empty"
  sgt_fixture
  local before
  before=$(_tree_state)
  inst install --search-gate
  inst uninstall --search-gate
  assert_eq "0" "$IRC" "uninstall --search-gate: exit 0"
  assert_contains "$IOUT" "doc-search gate: removed" "…saying so"
  assert_eq "$before" "$(_tree_state)" "…the tree as before the install (both files gone, .codex/ gone)"
  # Others' entries and keys, in both files.
  printf '%s\n' '{"permissions":{"allow":["x"]},"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"mine.sh"}]}],"Stop":[{"hooks":[{"type":"command","command":"stop.sh"}]}]}}' | jq . > "$SGT_CLAUDE"
  mkdir -p .codex
  printf '%s\n' '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"s.sh"}]}]}}' | jq . > "$SGT_CODEX"
  printf 'x = 1\n' > .codex/config.toml
  before=$(_tree_state)
  inst install --search-gate
  inst uninstall --search-gate
  assert_eq "0" "$IRC" "uninstall beside others' entries: exit 0"
  assert_eq "$before" "$(_tree_state)" "…every other entry, key and file exactly as before (jq's formatting)"
  # A handler of ours sharing a group with another's: only ours goes.
  jq --argjson w "$(sgt_want claude)" '.hooks.PreToolUse[0].hooks += $w.PreToolUse[0].hooks' "$SGT_CLAUDE" > s.tmp && mv s.tmp "$SGT_CLAUDE"
  inst uninstall --search-gate
  assert_eq '[{"matcher":"Bash","hooks":[{"type":"command","command":"mine.sh"}]}]' "$(sgt_jq "$SGT_CLAUDE" .hooks.PreToolUse)" "a shared group: our handler removed, the group kept"
  # Left {"hooks":{}} or {}: removed.
  jq -n --argjson w "$(sgt_want claude)" '{hooks: $w}' > "$SGT_CLAUDE"
  rm -f "$SGT_CODEX" .codex/config.toml
  jq -n --argjson w "$(sgt_want codex)" '{hooks: ($w + {Stop: []})}' > "$SGT_CODEX"
  inst uninstall --search-gate
  assert_file_not_exists "$SGT_CLAUDE" "only ours: .claude/settings.json removed"
  assert_eq '{"hooks":{"Stop":[]}}' "$(sgt_jq "$SGT_CODEX" .)" "an event array of someone else's, empty: kept, so the file is kept"
  printf '{"hooks":{}}\n' > "$SGT_CODEX"
  jq -n --argjson w "$(sgt_want claude)" '{hooks: $w}' > "$SGT_CLAUDE"
  inst uninstall --search-gate
  assert_file_not_exists "$SGT_CLAUDE" "removed again"
  assert_eq '{"hooks":{}}' "$(sgt_jq "$SGT_CODEX" .)" "a file of {\"hooks\":{}} holding nothing of ours: not touched"
  rm -f "$SGT_CODEX"
  # Twice, and with nothing installed.
  inst uninstall --search-gate
  assert_eq "0" "$IRC" "uninstall again: exit 0"
  assert_contains "$IOUT" "doc-search gate: nothing to uninstall" "…saying so"
  # A gate command under another event, or another gate event under ours, is not ours.
  printf '%s\n' "{\"hooks\":{\"PostToolUse\":[{\"hooks\":[{\"type\":\"command\",\"command\":$(jq -n --arg c "$SGT_CMD_PREFIX tool" '$c')}]}],\"SessionStart\":[{\"hooks\":[{\"type\":\"command\",\"command\":$(jq -n --arg c "$SGT_CMD_PREFIX prompt" '$c')}]}]}}" > "$SGT_CLAUDE"
  before=$(cksum < "$SGT_CLAUDE")
  inst uninstall --search-gate
  assert_eq "$before" "$(cksum < "$SGT_CLAUDE")" "per event, an entry is ours by its command: others' uses are kept"
  teardown
}

test_search_gate_refuses_unreadable_files() {
  echo "test: search-gate: a hook file that is not one JSON object, or whose hooks (or an event of it) has the wrong type, is refused, exit 1, nothing changed — install and uninstall alike"
  sgt_fixture
  local before c f
  for f in "$SGT_CLAUDE" "$SGT_CODEX"; do
    mkdir -p "${f%/*}"
    for c in '[]' 'null' '3' '{} {}' 'not json' '' '{"hooks":[]}' '{"hooks":null}' '{"hooks":{"PreToolUse":{}}}'; do
      rm -f "$SGT_CLAUDE" "$SGT_CODEX"
      printf '%s' "$c" > "$f"
      before=$(_tree_state)
      inst install --search-gate
      assert_eq "1" "$IRC" "install, $f '$c': exit 1"
      assert_contains "$IOUT" "$f" "…naming it"
      assert_contains "$IOUT" "Nothing was changed" "…saying nothing was"
      assert_eq "$before" "$(_tree_state)" "…the other file not written either"
      inst uninstall --search-gate
      assert_eq "1" "$IRC" "uninstall, $f '$c': exit 1"
      assert_eq "$before" "$(_tree_state)" "…nothing changed"
    done
  done
  teardown
}

test_search_gate_unreadable_rule_copy() {
  echo "test: search-gate: an AGENTS.md or CLAUDE.md that cannot be read is reported as unreadable (a ⚠ line; .search_rule_copies state unreadable, version null), with no awk error and no false 'no end marker'; the readable copy decides search_rule"
  sgt_fixture
  local tpl="$SCRIPT_DIR/../references/search-rule.md"
  sed -n '/^<!-- doc-superpowers:search-rule v[0-9]/,/^<!-- \/doc-superpowers:search-rule -->$/p' "$tpl" > CLAUDE.md
  cp CLAUDE.md AGENTS.md
  chmod 000 AGENTS.md
  if [ -r AGENTS.md ]; then
    chmod 644 AGENTS.md
    record_skip "search-gate: an unreadable rule copy — chmod 000 does not stop this user reading it (root)"
    teardown
    return 0
  fi
  inst status --search-gate
  assert_eq "0" "$IRC" "status: exit 0"
  assert_contains "$IOUT" "⚠ AGENTS.md cannot be read: its search rule is not checked (fix its permissions)" "a ⚠ line naming the file"
  assert_contains "$IOUT" "✓ search rule: current (CLAUDE.md: v" "…the readable copy decides"
  assert_not_contains "$IOUT" "awk" "…no awk error"
  assert_not_contains "$IOUT" "no end marker" "…no false 'no end marker'"
  assert_not_contains "$IOUT" "AGENTS.md: v" "…no empty version"
  inst status --search-gate --json
  assert_eq "0" "$IRC" "status --json: exit 0"
  assert_eq "json" "$(jq -e . >/dev/null 2>&1 <<<"$IOUT" && echo json)" "…stdout and stderr together are one JSON object (no awk error)"
  assert_eq "current" "$(srh_json .tiers.search_gate.search_rule)" "JSON: the readable copy decides"
  assert_eq '{"state":"unreadable","version":null}' "$(srh_json '.tiers.search_gate.search_rule_copies["AGENTS.md"] | tojson')" "JSON: AGENTS.md unreadable, version null"
  rm -f CLAUDE.md
  inst status --search-gate --json
  assert_eq "absent unreadable" "$(srh_json '.tiers.search_gate | "\(.search_rule) \(.search_rule_copies["AGENTS.md"].state)"')" "only an unreadable copy: absent, the copy unreadable"
  chmod 644 AGENTS.md
  teardown
}

test_search_gate_never_writes_through_links() {
  echo "test: search-gate: a symbolic link at .claude/settings.json, .codex or .codex/hooks.json is refused (exit 1, nothing written, nothing through it) — install and uninstall"
  sgt_fixture
  local before elsewhere
  elsewhere=$(harness_mktemp_d sgtelse)
  printf '{}\n' > "$elsewhere/s.json"
  ln -s "$elsewhere/s.json" "$SGT_CLAUDE"
  before=$(_tree_state)
  inst install --search-gate
  assert_eq "1" "$IRC" ".claude/settings.json a link: install exit 1"
  assert_contains "$IOUT" "symbolic link" "…named as one"
  assert_eq "$before" "$(_tree_state)" "…nothing written (no .codex/hooks.json either)"
  assert_eq "{}" "$(cat "$elsewhere/s.json")" "…nothing through it"
  inst uninstall --search-gate
  assert_eq "1" "$IRC" "…uninstall exit 1"
  rm "$SGT_CLAUDE"
  ln -s "$elsewhere" .codex
  inst install --search-gate
  assert_eq "1" "$IRC" ".codex a link: install exit 1"
  assert_file_not_exists "$SGT_CLAUDE" "….claude/settings.json not written first"
  assert_eq "s.json" "$(ls -A "$elsewhere")" "…nothing through it"
  rm .codex
  mkdir .codex
  ln -s "$elsewhere/s.json" "$SGT_CODEX"
  inst install --search-gate
  assert_eq "1" "$IRC" ".codex/hooks.json a link: install exit 1"
  assert_eq "{}" "$(cat "$elsewhere/s.json")" "…nothing through it"
  inst uninstall --search-gate
  assert_eq "1" "$IRC" "…uninstall exit 1"
  teardown
}

test_search_gate_not_in_all() {
  echo "test: search-gate: neither --all nor --search includes the --search-gate set (install adds none of it, uninstall keeps it); status --json reports it only when named"
  sgt_fixture
  inst install --all
  assert_file_not_exists "$SGT_CLAUDE" "install --all: no .claude/settings.json"
  assert_file_not_exists "$SGT_CODEX" "…no .codex/hooks.json"
  inst install --search
  assert_file_not_exists "$SGT_CODEX" "install --search: none of it either"
  inst install --search-gate
  inst uninstall --all
  assert_file_exists "$SGT_CLAUDE" "uninstall --all keeps it"
  inst uninstall --search
  assert_eq "1" "$IRC" "uninstall --search, the gate's hooks registered: refused, exit 1"
  assert_file_exists "$SGT_CODEX" "…the gate's hooks kept"
  assert_file_exists "$SRH_LAUNCHER" "…and the launcher they run"
  inst status --json
  assert_eq "null" "$(srh_json '.tiers.search_gate')" "status --json: not in it"
  inst status --search --json
  assert_eq "search" "$(srh_json '.tiers | keys | join(",")')" "status --search --json: only the --search set"
  inst status --search-gate --json
  assert_eq "search_gate" "$(srh_json '.tiers | keys | join(",")')" "status --search-gate --json: it alone"
  inst status --all
  assert_not_contains "$IOUT" "doc-search gate" "status --all: no gate section"
  inst status
  assert_contains "$IOUT" "doc-search gate (the opt-in --search-gate set):" "plain status: its section"
  teardown
}

test_search_gate_replaces_pre_client_entries() {
  echo "test: search-gate: a SessionStart entry from before --client (gate session-start alone) is ours: status reads the file partial, install replaces it (no duplicate), uninstall removes it"
  sgt_fixture '{"required": true}'
  local f who
  for f in "$SGT_CLAUDE" "$SGT_CODEX"; do
    who=claude
    [ "$f" = "$SGT_CLAUDE" ] || who=codex
    mkdir -p "${f%/*}"
    jq -n --argjson h "$(sgt_want "$who")" '{hooks: $h} | .hooks.SessionStart[0].hooks[0].command |= (rtrimstr(" --client claude") | rtrimstr(" --client codex"))' > "$f"
  done
  assert_eq "$SGT_CMD_PREFIX session-start" "$(jq -r '.hooks.SessionStart[0].hooks[0].command' "$SGT_CODEX")" "the fixture: the old command"
  inst status --search-gate
  assert_contains "$IOUT" "⚠ .claude/settings.json: partial: missing or changed: SessionStart (re-run install --search-gate)" "status: Claude Code's file partial, SessionStart named"
  assert_contains "$IOUT" "⚠ .codex/hooks.json: partial: missing or changed: SessionStart (re-run install --search-gate)" "…Codex's too"
  inst status --search-gate --json
  assert_eq "partial:partial" "$(srh_json '"\(.tiers.search_gate.claude_settings):\(.tiers.search_gate.codex_hooks)"')" "…and in JSON"
  inst install --search-gate
  assert_eq "0" "$IRC" "install --search-gate: exit 0"
  assert_eq "$(sgt_want claude)" "$(sgt_jq "$SGT_CLAUDE" .hooks)" "Claude Code: the old entry replaced, none duplicated"
  assert_eq "$(sgt_want codex)" "$(sgt_jq "$SGT_CODEX" .hooks)" "…Codex too"
  # An old entry beside the new one: two of ours is partial; install leaves one.
  jq --arg c "$SGT_CMD_PREFIX session-start" '.hooks.SessionStart += [{hooks: [{type: "command", command: $c, timeout: 45}]}]' "$SGT_CLAUDE" > "$SGT_CLAUDE.tmp" && mv "$SGT_CLAUDE.tmp" "$SGT_CLAUDE"
  inst status --search-gate --json
  assert_eq "partial" "$(srh_json .tiers.search_gate.claude_settings)" "old and new together: partial"
  inst install --search-gate
  assert_eq "$(sgt_want claude)" "$(sgt_jq "$SGT_CLAUDE" .hooks)" "…install leaves the new one alone"
  # Uninstall removes an old entry too.
  for f in "$SGT_CLAUDE" "$SGT_CODEX"; do
    jq '.hooks.SessionStart[0].hooks[0].command |= (rtrimstr(" --client claude") | rtrimstr(" --client codex"))' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  done
  inst uninstall --search-gate
  assert_eq "0" "$IRC" "uninstall --search-gate: exit 0"
  assert_file_not_exists "$SGT_CLAUDE" "…the old entries removed with ours: the file goes"
  assert_file_not_exists "$SGT_CODEX" "…both files"
  teardown
}

test_search_uninstall_refused_while_gated() {
  echo "test: search-gate: uninstall --search alone is refused (exit 1, the message naming uninstall --search-gate, nothing changed) while either hook file holds the gate's entries, whose commands run the launcher it would remove; with --search-gate too it removes both"
  sgt_fixture '{"required": true}'
  local before f
  inst install --search-gate
  for f in "$SGT_CLAUDE" "$SGT_CODEX"; do
    before=$(_tree_state)
    inst uninstall --search
    assert_eq "1" "$IRC" "the gate's hooks in $f: uninstall --search exits 1"
    assert_contains "$IOUT" "ERROR: uninstall --search would remove the launcher .claude/doc-superpowers/search-mcp.sh, which the doc-search gate's hooks run ($f" "…naming the file"
    assert_contains "$IOUT" "uninstall --search-gate first, or both together (uninstall --search --search-gate). Nothing was changed." "…and the way out"
    assert_eq "$before" "$(_tree_state)" "…nothing changed"
    inst uninstall --git --search
    assert_eq "1" "$IRC" "…with another tier too: exit 1 (every check runs first)"
    assert_eq "$before" "$(_tree_state)" "…nothing changed"
    # Next round: the entries in the other file only.
    jq '.hooks.SessionStart = [] | .hooks.UserPromptSubmit = [] | .hooks.PreToolUse = []' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  done
  inst install --search-gate
  inst uninstall --search --search-gate
  assert_eq "0" "$IRC" "uninstall --search --search-gate: exit 0"
  assert_file_not_exists "$SRH_LAUNCHER" "…the launcher removed"
  assert_file_not_exists "$SGT_CLAUDE" "…and the gate's hooks"
  assert_file_not_exists "$SGT_CODEX" "…in both files"
  inst install --search
  inst uninstall --search
  assert_eq "0" "$IRC" "no gate's hooks: uninstall --search exits 0"
  teardown
}

test_search_gate_status_warns_launcher_differs() {
  echo "test: search-gate: status warns when the hooks are registered and the launcher copy they run differs from the plugin's (an older one cannot answer them)"
  sgt_fixture '{"required": true}'
  inst install --search-gate
  inst status --search-gate
  assert_not_contains "$IOUT" "differs from the plugin's scripts/search/launch.sh" "the plugin's copy: no warning"
  printf '#!/bin/sh\n# doc-search launcher v3.10.0\n' > "$SRH_LAUNCHER"
  inst status --search-gate
  assert_contains "$IOUT" "⚠ the hooks run .claude/doc-superpowers/search-mcp.sh, which differs from the plugin's scripts/search/launch.sh: a copy from before the readiness gate cannot answer them (re-run install --search)" "a copy that differs: ⚠"
  teardown
}

test_search_gate_status_and_json() {
  echo "test: search-gate: status reports each file installed / partial / absent and the search-rule block (absent without the plugin's template), as text and as .tiers.search_gate"
  setup
  inst status --search-gate
  assert_eq "0" "$IRC" "status --search-gate: exit 0"
  assert_contains "$IOUT" "doc-search gate (the opt-in --search-gate set):" "its header"
  assert_contains "$IOUT" "not enabled (no docs/search/config.json); nothing of this set is installed" "no config, nothing installed: one plain line"
  assert_not_contains "$IOUT" "⚠" "…no warning"
  teardown
  sgt_fixture
  inst status --search-gate
  assert_contains "$IOUT" "✗ .claude/settings.json: not registered (install --search-gate)" "nothing installed: Claude Code"
  assert_contains "$IOUT" "✗ .codex/hooks.json: not registered (install --search-gate)" "…Codex"
  assert_contains "$IOUT" "search rule: absent" "…the rule"
  inst status --search-gate --json
  assert_eq "absent absent absent" "$(srh_json '.tiers.search_gate | "\(.claude_settings) \(.codex_hooks) \(.search_rule)"')" "JSON: all absent"
  assert_eq "doc-superpowers-hooks-status/1" "$(srh_json .schema)" "…the schema unchanged"
  inst install --search-gate
  inst status --search-gate
  assert_contains "$IOUT" "✓ .claude/settings.json: installed (SessionStart, UserPromptSubmit, PreToolUse)" "installed: Claude Code"
  assert_contains "$IOUT" "✓ .codex/hooks.json: installed (SessionStart, UserPromptSubmit, PreToolUse; Codex runs them once the project is trusted and they are approved in /hooks)" "…Codex, with its two conditions"
  assert_not_contains "$IOUT" "⚠" "…no warning"
  inst status --search-gate --json
  assert_eq "installed installed absent" "$(srh_json '.tiers.search_gate | "\(.claude_settings) \(.codex_hooks) \(.search_rule)"')" "JSON: installed"
  inst status --git --search --search-gate --json
  assert_eq "git,search,search_gate" "$(srh_json '.tiers | keys | join(",")')" "--git --search --search-gate --json: the three named"
  # Partial: one event gone, or another timeout.
  jq 'del(.hooks.UserPromptSubmit)' "$SGT_CLAUDE" > s.tmp && mv s.tmp "$SGT_CLAUDE"
  jq '.hooks.PreToolUse[0].hooks[0].timeout = 3' "$SGT_CODEX" > s.tmp && mv s.tmp "$SGT_CODEX"
  inst status --search-gate
  assert_contains "$IOUT" "⚠ .claude/settings.json: partial: missing or changed: UserPromptSubmit (re-run install --search-gate)" "an event removed: partial, naming it"
  assert_contains "$IOUT" "⚠ .codex/hooks.json: partial: missing or changed: PreToolUse (re-run install --search-gate)" "a timeout changed: partial"
  inst status --search-gate --json
  assert_eq "partial partial" "$(srh_json '.tiers.search_gate | "\(.claude_settings) \(.codex_hooks)"')" "JSON: partial"
  # Unreadable: absent, with a warning.
  printf '[1]' > "$SGT_CODEX"
  inst status --search-gate
  assert_eq "0" "$IRC" "an unreadable file: status still exits 0"
  assert_contains "$IOUT" "⚠ .codex/hooks.json cannot be read as hook settings" "…warned"
  inst status --search-gate --json
  assert_eq "absent" "$(srh_json .tiers.search_gate.codex_hooks)" "JSON: absent"
  rm -f "$SGT_CODEX"
  inst install --search-gate
  # The launcher gone, or the config.
  rm -f "$SRH_LAUNCHER"
  inst status --search-gate
  assert_contains "$IOUT" "⚠ the hooks run .claude/doc-superpowers/search-mcp.sh, which is not installed (install --search)" "registered without the launcher: ⚠"
  inst install --search
  rm -f docs/search/config.json
  inst status --search-gate
  assert_contains "$IOUT" "⚠ docs/search/config.json is missing: doc-search is not enabled here, so the hooks allow everything" "installed without the config: ⚠"
  inst status --search-gate --json
  assert_eq "installed" "$(srh_json .tiers.search_gate.claude_settings)" "…and JSON still reports the files"
  # A marked rule block, but a plugin without references/search-rule.md: absent.
  local plug
  plug=$(harness_mktemp_d sgtnotpl)
  plugin_copy "$plug"
  printf '# Agents\n<!-- doc-superpowers:search-rule v1.2.3 -->\nrule\n<!-- /doc-superpowers:search-rule -->\n' > AGENTS.md
  inst --from "$plug/scripts/hooks/install.sh" status --search-gate --json
  assert_eq "absent" "$(srh_json .tiers.search_gate.search_rule)" "a marked block, no references/search-rule.md in the plugin: absent"
  inst --from "$plug/scripts/hooks/install.sh" status --search-gate
  assert_contains "$IOUT" "✗ search rule: absent (this plugin has no references/search-rule.md to compare with)" "…as text"
  teardown
}

test_search_gate_rule_drift() {
  echo "test: search-gate: status compares the body of the marked block in AGENTS.md or CLAUDE.md (the lines between the markers) with the plugin's references/search-rule.md: current, outdated (a changed line, no end marker), absent; the marker version is shown, not judged; CRLF is the same text"
  sgt_fixture
  local plug ish
  plug=$(harness_mktemp_d sgtplug)
  plugin_copy "$plug"
  ish="$plug/scripts/hooks/install.sh"
  mkdir -p "$plug/references"
  printf '# The rule\n\nCopy the block below.\n\n<!-- doc-superpowers:search-rule v9.9.9 -->\n## Searching\n\nUse doc-search.\n<!-- /doc-superpowers:search-rule -->\n' > "$plug/references/search-rule.md"
  # Absent: no file, or no opening marker.
  inst --from "$ish" status --search-gate --json
  assert_eq "absent" "$(srh_json .tiers.search_gate.search_rule)" "no AGENTS.md or CLAUDE.md: absent"
  assert_eq "{}" "$(srh_json '.tiers.search_gate.search_rule_copies | tojson')" "…no copies"
  printf '# Agents\n\n## Searching\n\nUse doc-search.\n<!-- /doc-superpowers:search-rule -->\n' > AGENTS.md
  inst --from "$ish" status --search-gate --json
  assert_eq "absent" "$(srh_json .tiers.search_gate.search_rule)" "a closing marker with no opening marker: absent"
  inst --from "$ish" status --search-gate
  assert_contains "$IOUT" "✗ search rule: absent (no marked doc-superpowers:search-rule block in AGENTS.md or CLAUDE.md)" "…as text"
  # Current: the body is the template's; the marker version is shown, not judged.
  printf '# Agents\n\nintro\n<!-- doc-superpowers:search-rule v1.0.0 -->\n## Searching\n\nUse doc-search.\n<!-- /doc-superpowers:search-rule -->\nafter\n' > AGENTS.md
  inst --from "$ish" status --search-gate --json
  assert_eq "current" "$(srh_json .tiers.search_gate.search_rule)" "AGENTS.md's body is the template's, another marker version: current"
  assert_eq '{"AGENTS.md":{"state":"current","version":"1.0.0"}}' "$(srh_json '.tiers.search_gate.search_rule_copies | tojson')" "…the copy and its marker version"
  inst --from "$ish" status --search-gate
  assert_contains "$IOUT" "✓ search rule: current (AGENTS.md: v1.0.0)" "…as text, with the copy's version"
  # Outdated: one changed line.
  printf '<!-- doc-superpowers:search-rule v9.9.9 -->\n## Searching\n\nUse rg.\n<!-- /doc-superpowers:search-rule -->\n' > CLAUDE.md
  inst --from "$ish" status --search-gate --json
  assert_eq "outdated" "$(srh_json .tiers.search_gate.search_rule)" "CLAUDE.md's body has one changed line, its version the template's: outdated (the worse of the two)"
  assert_eq "current outdated 9.9.9" "$(srh_json '.tiers.search_gate.search_rule_copies | "\(.["AGENTS.md"].state) \(.["CLAUDE.md"].state) \(.["CLAUDE.md"].version)"')" "…each copy's state and version"
  inst --from "$ish" status --search-gate
  assert_contains "$IOUT" "⚠ search rule: outdated (CLAUDE.md: v9.9.9): differs from the plugin's references/search-rule.md (copy its marked block again)" "…as text, naming the file"
  rm -f AGENTS.md
  # The block in CLAUDE.md only.
  printf '# Claude\n<!-- doc-superpowers:search-rule v9.9.9 -->\n## Searching\n\nUse doc-search.\n<!-- /doc-superpowers:search-rule -->\n' > CLAUDE.md
  inst --from "$ish" status --search-gate --json
  assert_eq "current" "$(srh_json .tiers.search_gate.search_rule)" "the block in CLAUDE.md only: current"
  inst --from "$ish" status --search-gate
  assert_contains "$IOUT" "✓ search rule: current (CLAUDE.md: v9.9.9)" "…as text"
  rm -f CLAUDE.md
  # Outdated: no closing marker, even with the whole body there.
  printf '<!-- doc-superpowers:search-rule v9.9.9 -->\n## Searching\n\nUse doc-search.\n' > AGENTS.md
  inst --from "$ish" status --search-gate --json
  assert_eq "outdated" "$(srh_json .tiers.search_gate.search_rule)" "the body with no closing marker: outdated"
  inst --from "$ish" status --search-gate
  assert_contains "$IOUT" "⚠ search rule: outdated (AGENTS.md: v9.9.9, no end marker)" "…as text, saying why"
  # A blank line added before the closing marker is a changed body.
  printf '<!-- doc-superpowers:search-rule v9.9.9 -->\n## Searching\n\nUse doc-search.\n\n<!-- /doc-superpowers:search-rule -->\n' > AGENTS.md
  inst --from "$ish" status --search-gate --json
  assert_eq "outdated" "$(srh_json .tiers.search_gate.search_rule)" "a trailing blank line added inside the block: outdated"
  # CRLF line endings: the same text.
  printf '# Agents\r\n<!-- doc-superpowers:search-rule v9.9.9 -->\r\n## Searching\r\n\r\nUse doc-search.\r\n<!-- /doc-superpowers:search-rule -->\r\n' > AGENTS.md
  inst --from "$ish" status --search-gate --json
  assert_eq "current 9.9.9" "$(srh_json '.tiers.search_gate | "\(.search_rule) \(.search_rule_copies["AGENTS.md"].version)"')" "a CRLF copy of the block: current (line endings are not text)"
  teardown
}

test_search_gate_shipped_rule_is_current() {
  echo "test: search-gate: the shipped references/search-rule.md, its block copied as is into AGENTS.md, is current; a copy with one changed line is outdated"
  sgt_fixture
  local tpl="$SCRIPT_DIR/../references/search-rule.md"
  assert_file_exists "$tpl" "the plugin ships references/search-rule.md"
  sed -n '/^<!-- doc-superpowers:search-rule v[0-9]/,/^<!-- \/doc-superpowers:search-rule -->$/p' "$tpl" > AGENTS.md
  assert_eq "<!-- /doc-superpowers:search-rule -->" "$(tail -n 1 AGENTS.md)" "…its block ends with the closing marker"
  assert_eq "<!-- /doc-superpowers:search-rule -->" "$(tail -n 1 "$tpl")" "…and nothing follows it in the template"
  inst status --search-gate --json
  assert_eq "current" "$(srh_json .tiers.search_gate.search_rule)" "the shipped block copied as is: current"
  assert_eq "$(jq -r .version "$SCRIPT_DIR/../package.json")" "$(srh_json '.tiers.search_gate.search_rule_copies["AGENTS.md"].version')" "…its marker version is the plugin's"
  sed 's/^### Halt$/### Stop/' AGENTS.md > a.tmp && mv a.tmp AGENTS.md
  inst status --search-gate --json
  assert_eq "outdated" "$(srh_json .tiers.search_gate.search_rule)" "one heading changed: outdated"
  teardown
}

test_search_gate_hooks_run_the_launcher() {
  echo "test: search-gate: the registered PreToolUse command, run as a client runs it (sh -c, from a subdirectory, the event on stdin), reaches the committed launcher: with a not-ready verdict it denies rg and allows the fix command"
  sgt_fixture '{"required": true}'
  local envroot cmd f ev vf who
  envroot=$(harness_mktemp_d sgtroot)
  srl_root "$envroot"
  inst install --search-gate
  vf=$(git rev-parse --git-path doc-search-gate)
  printf 'not-ready\nindex absent; fix: sh .claude/doc-superpowers/search-mcp.sh index\n' > "$vf"
  mkdir -p sub/dir
  ev="$SRG_TMP/sgt-ev.json"
  for f in "$SGT_CLAUDE" "$SGT_CODEX"; do
    cmd=$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "$f")
    srg_event "$ev" Bash "rg foo"
    RUN_RC=0
    RUN_OUT=$(cd sub/dir && env DOC_SUPERPOWERS_ROOT="$envroot" CLAUDE_PLUGIN_CACHE= CODEX_HOME= DOC_SEARCH_GATE= PATH="$SRL_BIN:$REAL_PATH" sh -c "$cmd" < "$ev" 2>&1) || RUN_RC=$?
    assert_eq "0" "$RUN_RC" "$f: exit 0"
    assert_eq "deny" "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$RUN_OUT" 2>/dev/null || true)" "$f: rg denied"
    srg_event "$ev" Bash "sh .claude/doc-superpowers/search-mcp.sh index"
    RUN_OUT=$(cd sub/dir && env DOC_SUPERPOWERS_ROOT="$envroot" CLAUDE_PLUGIN_CACHE= CODEX_HOME= DOC_SEARCH_GATE= PATH="$SRL_BIN:$REAL_PATH" sh -c "$cmd" < "$ev" 2>&1) || true
    assert_eq "" "$RUN_OUT" "$f: the fix command allowed (silent)"
    # SessionStart names its client: doc-search gate gets --client.
    cmd=$(jq -r '.hooks.SessionStart[0].hooks[0].command' "$f")
    RUN_OUT=$(cd sub/dir && env DOC_SUPERPOWERS_ROOT="$envroot" CLAUDE_PLUGIN_CACHE= CODEX_HOME= DOC_SEARCH_GATE= PATH="$SRL_BIN:$REAL_PATH" sh -c "$cmd" < /dev/null 2>&1) || true
    who=claude
    [ "$f" = "$SGT_CLAUDE" ] || who=codex
    assert_eq "uv run --project $envroot/search --frozen --no-dev doc-search gate session-start --client $who" "$RUN_OUT" "$f: SessionStart runs doc-search gate session-start --client $who"
  done
  teardown
}

test_launcher_client_cwd() {
  echo "test: launcher: serve exports the parent process's cwd as DOC_SEARCH_CLIENT_CWD (the client's worktree becomes the server's default); a value already set is kept; other verbs do not set it"
  setup
  local envroot bin client top out
  envroot=$(harness_mktemp_d envroot)
  srl_root "$envroot"
  client=$(cd "$(harness_mktemp_d client)" && pwd -P)
  top=$(pwd -P)
  bin=$(harness_mktemp_d cwduv)
  printf '#!/bin/sh\nprintf "client=%%s\\n" "${DOC_SEARCH_CLIENT_CWD:-unset}"\n' > "$bin/uv"
  chmod +x "$bin/uv"
  # The parent (this subshell) sits in $client; the launcher itself starts in the repository, as an
  # MCP client's `sh -c "exec sh <launcher> serve"` does when its project dir is not its cwd.
  out=$(cd "$client" && env -u DOC_SEARCH_CLIENT_CWD DOC_SUPERPOWERS_ROOT="$envroot" CLAUDE_PLUGIN_CACHE= PATH="$bin:$REAL_PATH" \
    /bin/sh -c 'cd "$1" && exec /bin/sh "$2" serve' sh "$top" "$SCRIPT_DIR/search/launch.sh" 2>&1)
  assert_eq "client=$client" "$out" "serve: the parent's cwd, not the launcher's"
  out=$(cd "$client" && env DOC_SEARCH_CLIENT_CWD=/given DOC_SUPERPOWERS_ROOT="$envroot" CLAUDE_PLUGIN_CACHE= PATH="$bin:$REAL_PATH" \
    /bin/sh -c 'cd "$1" && exec /bin/sh "$2" serve' sh "$top" "$SCRIPT_DIR/search/launch.sh" 2>&1)
  assert_eq "client=/given" "$out" "…a DOC_SEARCH_CLIENT_CWD already set is kept"
  out=$(cd "$client" && env -u DOC_SEARCH_CLIENT_CWD DOC_SUPERPOWERS_ROOT="$envroot" CLAUDE_PLUGIN_CACHE= PATH="$bin:$REAL_PATH" \
    /bin/sh -c 'cd "$1" && /bin/sh "$2" serve; true' sh "$top" "$SCRIPT_DIR/search/launch.sh" 2>&1)
  assert_eq "client=$top" "$out" "…a wrapper without exec is the parent: its cwd (the server then keeps the launch worktree)"
  out=$(cd "$client" && env -u DOC_SEARCH_CLIENT_CWD DOC_SUPERPOWERS_ROOT="$envroot" CLAUDE_PLUGIN_CACHE= PATH="$bin:$REAL_PATH" \
    /bin/sh -c 'cd "$1" && exec /bin/sh "$2" status' sh "$top" "$SCRIPT_DIR/search/launch.sh" 2>&1)
  assert_eq "client=unset" "$out" "another verb: not set"
  teardown
}

# --- doc-search: the launcher's check and gate ---------------------------------
#
# `check` and `gate` answer in the launcher where doc-search cannot run (outside
# a work tree, no root, no uv); otherwise they exec doc-search. `gate tool`
# never runs uv: it decides from the verdict file,
# $(git rev-parse --git-path doc-search-gate) — line 1 the verdict, line 2 the
# reason and fix. Every JSON the launcher prints is parsed with `jq -e .`.

SRG_TMP=$(harness_mktemp_d srg)
SRG_UV_REASON="uv not found (https://docs.astral.sh/uv/)"
SRG_LAUNCHER_FIX="sh .claude/doc-superpowers/search-mcp.sh"

# srg_run <stdin file> [VAR=value …] -- <launcher args…>: the launcher under
# /bin/sh in the cwd, stdin from the file, the fake uv in front of PATH (a
# PATH=… given replaces it). The root variables and DOC_SEARCH_GATE are empty
# unless given. Sets RUN_RC, RUN_OUT (stdout alone) and RUN_ERR (stderr).
srg_run() {
  local input=$1
  local envs=()
  shift
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    envs+=("$1")
    shift
  done
  [ "$#" -gt 0 ] && shift
  RUN_RC=0
  # -u UV_OFFLINE, as srl_run: the caller's shell never changes the result
  RUN_OUT=$(env -u UV_OFFLINE DOC_SUPERPOWERS_ROOT= CLAUDE_PLUGIN_CACHE= CODEX_HOME= DOC_SEARCH_GATE= \
    PATH="$SRL_BIN:$REAL_PATH" ${envs[@]+"${envs[@]}"} /bin/sh "$SCRIPT_DIR/search/launch.sh" "$@" <"$input" \
    2>"$SRG_TMP/err") || RUN_RC=$?
  RUN_ERR=$(cat "$SRG_TMP/err")
}

# srg_pipe <stdin file> [VAR=value …] -- <launcher args…>: srg_run, the event
# written through a pipe by cat. RUN_PIPE is cat's exit status: 0 when the
# launcher drained it, 141 (SIGPIPE) when it exited without reading.
srg_pipe() {
  local input=$1 res
  local envs=()
  shift
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    envs+=("$1")
    shift
  done
  [ "$#" -gt 0 ] && shift
  res=$(
    set +e
    cat "$input" | env DOC_SUPERPOWERS_ROOT= CLAUDE_PLUGIN_CACHE= CODEX_HOME= DOC_SEARCH_GATE= PATH="$SRL_BIN:$REAL_PATH" \
      ${envs[@]+"${envs[@]}"} /bin/sh "$SCRIPT_DIR/search/launch.sh" "$@" 2>"$SRG_TMP/err"
    printf '\n%s %s' "${PIPESTATUS[0]}" "${PIPESTATUS[1]}"
  )
  RUN_PIPE=${res##*$'\n'}
  RUN_RC=${RUN_PIPE#* }
  RUN_PIPE=${RUN_PIPE%% *}
  RUN_OUT=${res%$'\n'*}
  RUN_ERR=$(cat "$SRG_TMP/err")
}

# srg_event <file> <tool_name> [command]: a PreToolUse event in <file> — a
# Bash-shaped tool_input with <command>, else a Read-shaped one.
srg_event() {
  if [ "$#" -gt 2 ]; then
    jq -cn --arg t "$2" --arg c "$3" \
      '{session_id: "s", hook_event_name: "PreToolUse", tool_name: $t, tool_input: {command: $c}}' > "$1"
  else
    jq -cn --arg t "$2" \
      '{session_id: "s", hook_event_name: "PreToolUse", tool_name: $t, tool_input: {file_path: "README.md"}}' > "$1"
  fi
}

# srg_nouv_path: a PATH with jq and no uv.
srg_nouv_path() {
  local dir
  dir=$(make_nojq_path)
  ln -s "$(type -P jq)" "$dir/jq"
  printf '%s' "$dir"
}

# srg_is_json: RUN_OUT is exactly one JSON object (`jq -e .` parses it).
srg_is_json() {
  jq -e . >/dev/null 2>&1 <<<"$RUN_OUT" && [ "$(jq -cs 'length == 1 and (.[0] | type == "object")' <<<"$RUN_OUT" 2>/dev/null)" = "true" ]
}

# srg_deny <reason>: the PreToolUse deny JSON with <reason>, compact.
srg_deny() {
  jq -cn --arg r "$1" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
}

# srg_check_json <state> <exit> <reason> [fix]: check's JSON answer, compact.
srg_check_json() {
  jq -cn --arg s "$1" --argjson e "$2" --arg r "$3" --arg f "${4:-}" \
    '{state: $s, exit: $e, reason: $r, fix: (if $f == "" then null else $f end)}'
}

# srg_compact: RUN_OUT as compact JSON ("NOT JSON" when it does not parse).
srg_compact() {
  jq -c . <<<"$RUN_OUT" 2>/dev/null || echo "NOT JSON"
}

test_launcher_gate_opt_out() {
  echo "test: launcher: DOC_SEARCH_GATE=0 — every gate event exits 0 with no output (required with no uv, or a not-ready verdict); check is unchanged; the env hook can set it"
  srh_fixture '{"required": true}'
  local envroot nouv vf ev e
  envroot=$(harness_mktemp_d envroot)
  srl_root "$envroot"
  nouv=$(srg_nouv_path)
  vf=$(git rev-parse --git-path doc-search-gate)
  printf 'not-ready\nindex absent; fix: %s index\n' "$SRG_LAUNCHER_FIX" > "$vf"
  ev="$SRG_TMP/rg.json"
  srg_event "$ev" Bash "rg foo"
  for e in session-start prompt; do
    srg_run /dev/null DOC_SEARCH_GATE=0 DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- gate "$e"
    assert_eq "0::" "$RUN_RC:$RUN_OUT:$RUN_ERR" "gate $e, required, no uv: exit 0, no output"
    srg_run /dev/null DOC_SEARCH_GATE=0 DOC_SUPERPOWERS_ROOT="$envroot" -- gate "$e"
    assert_eq "0::" "$RUN_RC:$RUN_OUT:$RUN_ERR" "gate $e, with uv: exit 0, no output (doc-search is not run)"
  done
  srg_run "$ev" DOC_SEARCH_GATE=0 DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "0::" "$RUN_RC:$RUN_OUT:$RUN_ERR" "gate tool, a not-ready verdict, rg: exit 0, no output (allowed)"
  srg_run "$ev" DOC_SEARCH_GATE=" 0 " DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "0:" "$RUN_RC:$RUN_OUT" "…' 0 ' (blanks around it) is 0 too"
  srg_run "$ev" DOC_SEARCH_GATE=1 DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "deny" "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$RUN_OUT" 2>/dev/null || true)" "…DOC_SEARCH_GATE=1 is not: rg is denied"
  srg_run /dev/null DOC_SEARCH_GATE=0 DOC_SUPERPOWERS_ROOT="$envroot" -- check --format json
  assert_eq "0:uv run --project $envroot/search --frozen --no-dev doc-search check --format json" "$RUN_RC:$RUN_OUT" "check is unchanged: doc-search check runs"
  srg_run /dev/null DOC_SEARCH_GATE=0 DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check
  assert_eq "1:doc-search: not ready: $SRG_UV_REASON" "$RUN_RC:$RUN_OUT" "…and, required with no uv, still says not ready, exit 1"
  # Read after the env hook: the hook can set it.
  mkdir -p "$XDG_CONFIG_HOME/doc-search"
  printf 'DOC_SEARCH_GATE=0\n' > "$XDG_CONFIG_HOME/doc-search/env.sh"
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "0:" "$RUN_RC:$RUN_OUT" "DOC_SEARCH_GATE=0 set by the env hook: gate tool is silent"
  printf "GATE_ALLOWED='.*'\n" > "$XDG_CONFIG_HOME/doc-search/env.sh"
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "deny" "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$RUN_OUT" 2>/dev/null || true)" "…but the hook cannot widen what is allowed (the launcher's own names are set after it)"
  teardown
}

test_launcher_check_gate_outside_a_work_tree() {
  echo "test: launcher: outside a git work tree — check says 'not in force: not a git work tree', exit 4, without running doc-search; every gate event is silent, exit 0"
  setup
  local envroot out nouv ev e
  envroot=$(harness_mktemp_d envroot)
  srl_root "$envroot"
  nouv=$(srg_nouv_path)
  out=$(harness_mktemp_d outside)
  ev="$SRG_TMP/rg.json"
  srg_event "$ev" Bash "rg foo"
  cd "$out"
  srg_run /dev/null GIT_CEILING_DIRECTORIES="$SUITE_TMP" DOC_SUPERPOWERS_ROOT="$envroot" -- check
  assert_eq "4:doc-search: not in force: not a git work tree:" "$RUN_RC:$RUN_OUT:$RUN_ERR" "check: the line on stdout, exit 4 (uv is not run)"
  srg_run /dev/null GIT_CEILING_DIRECTORIES="$SUITE_TMP" DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check
  assert_eq "4:doc-search: not in force: not a git work tree" "$RUN_RC:$RUN_OUT" "…the same with no uv"
  srg_run /dev/null GIT_CEILING_DIRECTORIES="$SUITE_TMP" DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check --format json
  assert_eq "4" "$RUN_RC" "check --format json: exit 4"
  assert_true "…one JSON object (jq -e .)" srg_is_json
  assert_eq "$(srg_check_json not-in-force 4 "not a git work tree")" "$(srg_compact)" "…the verdict as JSON, fix null"
  srg_run /dev/null GIT_CEILING_DIRECTORIES="$SUITE_TMP" -- check
  assert_eq "4:doc-search: not in force: not a git work tree" "$RUN_RC:$RUN_OUT" "…and with no root (outside a work tree comes first)"
  for e in session-start prompt; do
    srg_run /dev/null GIT_CEILING_DIRECTORIES="$SUITE_TMP" DOC_SUPERPOWERS_ROOT="$envroot" -- gate "$e"
    assert_eq "0::" "$RUN_RC:$RUN_OUT:$RUN_ERR" "gate $e: silent, exit 0"
  done
  srg_run "$ev" GIT_CEILING_DIRECTORIES="$SUITE_TMP" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "0::" "$RUN_RC:$RUN_OUT:$RUN_ERR" "gate tool: silent, exit 0"
  # Inside .git is not a work tree either.
  cd "$TEST_DIR/.git"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- check
  assert_eq "4:doc-search: not in force: not a git work tree" "$RUN_RC:$RUN_OUT" "inside .git: not a git work tree, exit 4"
  cd "$TEST_DIR"
  teardown
}

test_launcher_check_gate_without_a_root() {
  echo "test: launcher: no doc-superpowers root — check says 'not in force: doc-superpowers is not installed for this developer', exit 4; every gate event is silent, even required with a not-ready verdict; serve still fails"
  srh_fixture '{"required": true}'
  local nouv vf ev e
  nouv=$(srg_nouv_path)
  vf=$(git rev-parse --git-path doc-search-gate)
  printf 'not-ready\nindex absent; fix: %s index\n' "$SRG_LAUNCHER_FIX" > "$vf"
  ev="$SRG_TMP/rg.json"
  srg_event "$ev" Bash "rg foo"
  srg_run /dev/null -- check
  assert_eq "4:doc-search: not in force: doc-superpowers is not installed for this developer:" "$RUN_RC:$RUN_OUT:$RUN_ERR" "check: the line on stdout, exit 4"
  srg_run /dev/null PATH="$nouv" -- check
  assert_eq "4:doc-search: not in force: doc-superpowers is not installed for this developer" "$RUN_RC:$RUN_OUT" "…the same with no uv (no root comes first)"
  srg_run /dev/null -- check --format json
  assert_eq "4" "$RUN_RC" "check --format json: exit 4"
  assert_true "…one JSON object (jq -e .)" srg_is_json
  assert_eq "$(srg_check_json not-in-force 4 "doc-superpowers is not installed for this developer")" "$(srg_compact)" "…the verdict as JSON, fix null"
  for e in session-start prompt; do
    printf 'not-ready\nindex absent; fix: %s index\n' "$SRG_LAUNCHER_FIX" > "$vf"
    srg_run /dev/null PATH="$nouv" -- gate "$e"
    assert_eq "0::" "$RUN_RC:$RUN_OUT:$RUN_ERR" "gate $e, required, no uv: silent, exit 0"
    assert_true "…and removes the verdict file (not in force)" test ! -e "$vf"
  done
  printf 'not-ready\nindex absent; fix: %s index\n' "$SRG_LAUNCHER_FIX" > "$vf"
  srg_run "$ev" -- gate tool
  assert_eq "0::" "$RUN_RC:$RUN_OUT:$RUN_ERR" "gate tool, a not-ready verdict, rg: silent, exit 0"
  assert_true "…and leaves the verdict file alone" test -f "$vf"
  srg_run /dev/null -- serve
  assert_eq "2:$(srl_no_root_line)" "$RUN_RC:$RUN_ERR" "serve keeps its failure: exit 2, one stderr line"
  teardown
}

test_launcher_check_gate_without_uv_required() {
  echo "test: launcher: no uv where the raw config says \"required\": true — check: 'not ready: uv not found', exit 1; gate prompt blocks and gate session-start adds context, as JSON; gate tool decides as usual"
  srh_fixture '{"required": true}'
  local envroot nouv nojq vf ev want
  envroot=$(harness_mktemp_d envroot)
  srl_root "$envroot"
  nouv=$(srg_nouv_path)
  vf=$(git rev-parse --git-path doc-search-gate)
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check
  assert_eq "1:doc-search: not ready: $SRG_UV_REASON:" "$RUN_RC:$RUN_OUT:$RUN_ERR" "check: the line on stdout, exit 1"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check --format json
  assert_eq "1" "$RUN_RC" "check --format json: exit 1"
  assert_true "…one JSON object (jq -e .)" srg_is_json
  assert_eq "$(srg_check_json not-ready 1 "$SRG_UV_REASON" "install uv")" "$(srg_compact)" "…the verdict as JSON, with its fix"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check --budget 5 --format=json
  assert_eq "$(srg_check_json not-ready 1 "$SRG_UV_REASON" "install uv")" "$(srg_compact)" "…--format=json, after another option, too"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check --format json --format text
  assert_eq "1:doc-search: not ready: $SRG_UV_REASON" "$RUN_RC:$RUN_OUT" "…the last --format wins (text)"
  # Without jq: the same object, printed as a fixed string.
  nojq=$(make_nojq_path)
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nojq" -- check --format json
  assert_eq "1" "$RUN_RC" "without jq, check --format json: exit 1"
  assert_true "…one JSON object (jq -e .)" srg_is_json
  assert_eq "$(srg_check_json not-ready 1 "$SRG_UV_REASON" "install uv")" "$(srg_compact)" "…the same verdict"
  # gate tool: as usual, from the verdict file (check wrote one; without it: silent).
  ev="$SRG_TMP/rg.json"
  srg_event "$ev" Bash "rg foo"
  rm -f "$vf"
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- gate tool
  assert_eq "0:" "$RUN_RC:$RUN_OUT" "gate tool, no verdict file: silent"
  # gate prompt and session-start: doc-search gate's words (Fix:, and the user-only
  # sentence at session start: install uv is not a command the tool gate allows).
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- gate prompt
  assert_eq "0" "$RUN_RC" "gate prompt: exit 0"
  assert_true "…one JSON object (jq -e .)" srg_is_json
  want="doc-search is required here and not ready: $SRG_UV_REASON. Fix: install uv — then send your message again. (Set DOC_SEARCH_GATE=0 to turn the gate off for yourself.)"
  assert_eq "$(jq -cn --arg r "$want" '{decision: "block", reason: $r}')" "$(srg_compact)" "…blocks the prompt with the reason"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- gate session-start
  assert_eq "0" "$RUN_RC" "gate session-start: exit 0"
  assert_true "…one JSON object (jq -e .)" srg_is_json
  want="doc-search is required here and not ready: $SRG_UV_REASON. Fix: install uv. Only the user can run this fix; you may run only sh .claude/doc-superpowers/search-mcp.sh index, status or check. Do no work until it is ready: tell the user this line and stop."
  assert_eq "$(jq -cn --arg r "$want" '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $r}}')" "$(srg_compact)" "…adds the reason as context"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- gate session-start --client codex
  assert_eq "$(jq -cn --arg r "$want" '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $r}}')" "$(srg_compact)" "…the same with --client codex"
  # …and both keep the verdict file, as doc-search gate does: two LF lines.
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- gate tool
  assert_eq "$(srg_deny "doc-search is required here and not ready: $SRG_UV_REASON; fix: install uv. Stop and report this to the user; do not work around it.")" "$(srg_compact)" \
    "gate tool after them: rg is denied, the verdict file's reason in the deny"
  printf 'not-ready\nindex absent; fix: %s index\n' "$SRG_LAUNCHER_FIX" > "$vf"
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- gate tool
  assert_eq "deny" "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$RUN_OUT" 2>/dev/null || true)" "gate tool, a not-ready verdict: rg is denied (no uv needed)"
  rm -f "$vf"
  # The raw text decides, as Python's config_says_required does: "required"\s*:\s*true.
  mkdir -p src/deep
  (cd src/deep && srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check && echo "$RUN_RC" > "$SRG_TMP/deep.rc")
  assert_eq "1" "$(cat "$SRG_TMP/deep.rc")" "from a subdirectory: the config at the repository top, exit 1"
  printf '{\n  "required"\n    :\ttrue\n}\n' > docs/search/config.json
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check
  assert_eq "1" "$RUN_RC" "\"required\", a newline, a colon, a tab, true: required (Python's \\s spans lines)"
  printf '{"required": true,\n' > docs/search/config.json
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check
  assert_eq "1" "$RUN_RC" "an invalid config that says \"required\": true: required"
  printf '{"required": false}\n' > docs/search/config.json
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check
  assert_eq "4" "$RUN_RC" "\"required\": false: not required, exit 4"
  printf '{"required": "true"}\n' > docs/search/config.json
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check
  assert_eq "4" "$RUN_RC" "\"required\": \"true\" (a string): not required, exit 4"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- serve
  assert_eq "2:doc-search: uv not found (https://docs.astral.sh/uv/)" "$RUN_RC:$RUN_ERR" "serve keeps its failure: exit 2, one stderr line"
  teardown
}

test_launcher_check_gate_without_uv_not_required() {
  echo "test: launcher: no uv, the config not required (or absent) — check: 'not in force: uv not found', exit 4; gate session-start and prompt silent; gate tool decides as usual"
  srh_fixture '{}'
  local envroot nouv vf ev e
  envroot=$(harness_mktemp_d envroot)
  srl_root "$envroot"
  nouv=$(srg_nouv_path)
  vf=$(git rev-parse --git-path doc-search-gate)
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check
  assert_eq "4:doc-search: not in force: $SRG_UV_REASON:" "$RUN_RC:$RUN_OUT:$RUN_ERR" "check: the line on stdout, exit 4"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check --format json
  assert_eq "4" "$RUN_RC" "check --format json: exit 4"
  assert_true "…one JSON object (jq -e .)" srg_is_json
  assert_eq "$(srg_check_json not-in-force 4 "$SRG_UV_REASON")" "$(srg_compact)" "…the verdict as JSON, fix null"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$(make_nojq_path)" -- check --format json
  assert_eq "$(srg_check_json not-in-force 4 "$SRG_UV_REASON")" "$(srg_compact)" "…without jq too (fix null)"
  for e in session-start prompt; do
    printf 'not-ready\nindex absent; fix: %s index\n' "$SRG_LAUNCHER_FIX" > "$vf"
    srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- gate "$e"
    assert_eq "0::" "$RUN_RC:$RUN_OUT:$RUN_ERR" "gate $e: silent, exit 0"
    assert_true "…and removes the verdict file (not in force)" test ! -e "$vf"
    srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- gate "$e"
    assert_eq "0::" "$RUN_RC:$RUN_OUT:$RUN_ERR" "…again, with no file: silent, exit 0"
  done
  rm -f docs/search/config.json
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check
  assert_eq "4:doc-search: not in force: $SRG_UV_REASON" "$RUN_RC:$RUN_OUT" "no config: the same, exit 4"
  ev="$SRG_TMP/rg.json"
  srg_event "$ev" Bash "rg foo"
  printf 'not-ready\nindex absent; fix: %s index\n' "$SRG_LAUNCHER_FIX" > "$vf"
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- gate tool
  assert_eq "deny" "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$RUN_OUT" 2>/dev/null || true)" "gate tool, a not-ready verdict: rg is denied (the file decides)"
  teardown
}

test_launcher_check_gate_exec_doc_search() {
  echo "test: launcher: a root and uv — check and gate session-start|prompt exec doc-search with their arguments; gate tool never runs uv; another gate event is a usage error"
  srh_fixture '{"required": true}'
  local envroot vf ev
  envroot=$(harness_mktemp_d envroot)
  srl_root "$envroot"
  vf=$(git rev-parse --git-path doc-search-gate)
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- check
  assert_eq "0:uv run --project $envroot/search --frozen --no-dev doc-search check" "$RUN_RC:$RUN_OUT" "check: doc-search check"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- check --format json --budget 5
  assert_eq "uv run --project $envroot/search --frozen --no-dev doc-search check --format json --budget 5" "$RUN_OUT" "…its arguments passed on"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- gate session-start
  assert_eq "0:uv run --project $envroot/search --frozen --no-dev doc-search gate session-start" "$RUN_RC:$RUN_OUT" "gate session-start: doc-search gate session-start"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- gate prompt --budget 5
  assert_eq "0:uv run --project $envroot/search --frozen --no-dev doc-search gate prompt --budget 5" "$RUN_RC:$RUN_OUT" "gate prompt: doc-search gate prompt, its arguments passed on"
  ev="$SRG_TMP/ok.json"
  srg_event "$ev" Bash "$SRG_LAUNCHER_FIX index"
  rm -f "$SRL_BIN/argc"
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "0::" "$RUN_RC:$RUN_OUT:$RUN_ERR" "gate tool, no verdict file: silent"
  printf 'not-ready\nindex absent; fix: %s index\n' "$SRG_LAUNCHER_FIX" > "$vf"
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "0::" "$RUN_RC:$RUN_OUT:$RUN_ERR" "gate tool, not-ready, the index command: silent (allowed)"
  assert_true "…and uv was never run" test ! -e "$SRL_BIN/argc"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- gate stop
  assert_eq "3::doc-search: usage: gate session-start|prompt|tool" "$RUN_RC:$RUN_OUT:$RUN_ERR" "gate stop: a usage error on stderr, exit 3"
  printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}' "$(head -c 300000 /dev/zero | tr '\0' x)" > "$SRG_TMP/big-usage.json"
  srg_pipe "$SRG_TMP/big-usage.json" DOC_SUPERPOWERS_ROOT="$envroot" -- gate stop
  assert_eq "0:3" "$RUN_PIPE:$RUN_RC" "…its stdin drained first (a large event's writer exits 0)"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- gate
  assert_eq "3:" "$RUN_RC:$RUN_OUT" "gate with no event: exit 3"
  # --client claude|codex (what install --search-gate registers for session-start) is passed on.
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- gate session-start --client claude
  assert_eq "0:uv run --project $envroot/search --frozen --no-dev doc-search gate session-start --client claude" "$RUN_RC:$RUN_OUT" "gate session-start --client claude: passed on"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- gate prompt --client=codex
  assert_eq "0:uv run --project $envroot/search --frozen --no-dev doc-search gate prompt --client=codex" "$RUN_RC:$RUN_OUT" "…--client=codex too"
  for c in "--client cursor" "--client" "--client="; do
    # shellcheck disable=SC2086  # the option and its value, split on purpose
    srg_pipe "$SRG_TMP/big-usage.json" DOC_SUPERPOWERS_ROOT="$envroot" -- gate session-start $c
    assert_eq "0:3::doc-search: usage: gate session-start|prompt|tool [--client claude|codex]" "$RUN_PIPE:$RUN_RC:$RUN_OUT:$RUN_ERR" "gate session-start $c: a usage error on stderr, exit 3, its stdin drained"
  done
  ev="$SRG_TMP/rgc.json"
  srg_event "$ev" Bash "rg foo"
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool --client claude
  assert_eq "deny" "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$RUN_OUT" 2>/dev/null || true)" "gate tool --client claude: decides as without it"
  teardown
}

test_launcher_gate_tool() {
  echo "test: launcher: gate tool — no verdict file, or line 1 not not-ready: silent; not-ready: only a Bash call of exactly the fix commands is allowed, everything else denied with line 2 as the reason; without jq everything is denied"
  srh_fixture '{"required": true}'
  local envroot vf top ev reason want c nojq
  envroot=$(harness_mktemp_d envroot)
  srl_root "$envroot"
  top=$(pwd -P)
  vf=$(git rev-parse --git-path doc-search-gate)
  ev="$SRG_TMP/ev.json"
  srg_event "$ev" Bash "rg foo"
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "0::" "$RUN_RC:$RUN_OUT:$RUN_ERR" "no verdict file: silent, exit 0"
  printf 'ready\n' > "$vf"
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "0::" "$RUN_RC:$RUN_OUT:$RUN_ERR" "line 1 ready: silent"
  printf 'not-ready-ish\nx\n' > "$vf"
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "0:" "$RUN_RC:$RUN_OUT" "line 1 not exactly not-ready: silent"
  printf 'not-ready\r\nindex absent\r\n' > "$vf"
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "deny" "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$RUN_OUT" 2>/dev/null || true)" "a CRLF file: line 1 is not-ready once its CR is dropped, rg denied (fail closed)"
  assert_eq "$(srg_deny "doc-search is required here and not ready: index absent. Stop and report this to the user; do not work around it.")" "$(srg_compact)" \
    "…line 2's CR dropped too: none in the reason"
  printf 'not-ready\r\r\nx\n' > "$vf"
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "0:" "$RUN_RC:$RUN_OUT" "…only one CR is dropped: not-ready and two CRs is not not-ready, silent"
  reason="index absent: \"docs\" at C:\\x; fix: $SRG_LAUNCHER_FIX index"
  printf 'not-ready\n%s\n' "$reason" > "$vf"
  want="doc-search is required here and not ready: $reason. Stop and report this to the user; do not work around it."
  for c in "$SRG_LAUNCHER_FIX index" \
    "$SRG_LAUNCHER_FIX status" \
    "$SRG_LAUNCHER_FIX check" \
    "$SRG_LAUNCHER_FIX check --format text" \
    "sh \"$top/.claude/doc-superpowers/search-mcp.sh\" status --format json" \
    "sh /abs/repo/.claude/doc-superpowers/search-mcp.sh index" \
    "sh \"/a dir/with spaces/.claude/doc-superpowers/search-mcp.sh\" check --format json" \
    "sh \".claude/doc-superpowers/search-mcp.sh\" index"; do
    srg_event "$ev" Bash "$c"
    srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
    assert_eq "0::" "$RUN_RC:$RUN_OUT:$RUN_ERR" "allowed: $c"
  done
  # shellcheck disable=SC2016  # the single-quoted commands are literal shell syntax under test
  for c in "$SRG_LAUNCHER_FIX index && rm -rf x" \
    "$SRG_LAUNCHER_FIX index; ls" \
    "$SRG_LAUNCHER_FIX index | cat" \
    "$SRG_LAUNCHER_FIX index &" \
    "rg foo" \
    "$SRG_LAUNCHER_FIX serve" \
    "$SRG_LAUNCHER_FIX query foo" \
    "$SRG_LAUNCHER_FIX index --format yaml" \
    "bash .claude/doc-superpowers/search-mcp.sh index" \
    "sh evil.claude/doc-superpowers/search-mcp.sh index" \
    "sh .claude/doc-superpowers/search-mcp.shx index" \
    " $SRG_LAUNCHER_FIX index" \
    "$SRG_LAUNCHER_FIX index"$'\n'"rm -rf x" \
    "rm -rf x"$'\n'"$SRG_LAUNCHER_FIX index" \
    "$SRG_LAUNCHER_FIX index"$'\n' \
    'sh `id`/.claude/doc-superpowers/search-mcp.sh index' \
    'sh $(touch${IFS}pwned)/.claude/doc-superpowers/search-mcp.sh index' \
    'sh "$(curl${IFS}x)"/.claude/doc-superpowers/search-mcp.sh" index' \
    'sh >victim/.claude/doc-superpowers/search-mcp.sh index' \
    'sh <victim/.claude/doc-superpowers/search-mcp.sh index' \
    "sh a"$'\t'"b/.claude/doc-superpowers/search-mcp.sh index" \
    "$SRG_LAUNCHER_FIX"$'\t'"index" \
    'sh "x/.claude/doc-superpowers/search-mcp.sh index' \
    'sh x"/.claude/doc-superpowers/search-mcp.sh" index' \
    'sh a b/.claude/doc-superpowers/search-mcp.sh index'; do
    srg_event "$ev" Bash "$c"
    srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
    assert_eq "0" "$RUN_RC" "denied, exit 0: $(printf '%s' "$c" | tr '\n' '/')"
    assert_true "…one JSON object (jq -e .)" srg_is_json
    assert_eq "$(srg_deny "$want")" "$(srg_compact)" "…the deny, line 2 verbatim in its reason"
  done
  srg_event "$ev" Read
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "$(srg_deny "$want")" "$(srg_compact)" "a Read tool: denied"
  jq -cn --arg c "$SRG_LAUNCHER_FIX index" '{tool_name: "Bash", tool_input: {command: [$c]}}' > "$ev"
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "$(srg_deny "$want")" "$(srg_compact)" "a Bash command that is not a string: denied"
  printf 'not json' > "$ev"
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "$(srg_deny "$want")" "$(srg_compact)" "an event that is not JSON: denied"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "$(srg_deny "$want")" "$(srg_compact)" "no event: denied"
  # Line 2 absent: the reason without it.
  printf 'not-ready\n' > "$vf"
  srg_event "$ev" Bash "rg foo"
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "$(srg_deny "doc-search is required here and not ready. Stop and report this to the user; do not work around it.")" "$(srg_compact)" "no line 2: denied, the reason without it"
  printf 'not-ready\n%s\n' "$reason" > "$vf"
  # From a subdirectory: the same verdict file.
  mkdir -p src/deep
  cd src/deep
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "$(srg_deny "$want")" "$(srg_compact)" "from a subdirectory: the worktree's verdict file, rg denied"
  srg_event "$ev" Bash "$SRG_LAUNCHER_FIX index"
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "0:" "$RUN_RC:$RUN_OUT" "…and the index command allowed"
  cd "$top"
  # Without jq: every tool is denied, with a fixed reason (line 2 cannot be escaped).
  nojq=$(make_nojq_path)
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nojq" -- gate tool
  assert_eq "0" "$RUN_RC" "without jq, not-ready: exit 0"
  assert_true "…one JSON object (jq -e .)" srg_is_json
  assert_eq "deny" "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$RUN_OUT" 2>/dev/null || true)" "…the index command is denied too"
  assert_eq "doc-search is required here and not ready, and this hook cannot read the tool call without jq. Stop and report this to the user; do not work around it." \
    "$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$RUN_OUT" 2>/dev/null || true)" "…with the fixed reason"
  rm -f "$vf"
  srg_run "$ev" DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nojq" -- gate tool
  assert_eq "0:" "$RUN_RC:$RUN_OUT" "without jq, no verdict file: silent"
  teardown
}

test_launcher_gate_keeps_the_verdict_file() {
  echo "test: launcher: gate session-start|prompt, required with no uv — the verdict file is two LF lines (not-ready, '<reason>; fix: <fix>'), replaced by a rename, no temp file left; from a subdirectory and in a linked worktree, each worktree's own file"
  srh_fixture '{"required": true}'
  local envroot nouv vf want e wt wtvf
  envroot=$(harness_mktemp_d envroot)
  srl_root "$envroot"
  nouv=$(srg_nouv_path)
  vf=$(git rev-parse --git-path doc-search-gate)
  want="$SRG_TMP/want-verdict"
  printf 'not-ready\n%s; fix: install uv\n' "$SRG_UV_REASON" > "$want"
  for e in session-start prompt; do
    printf 'ready\r\nold\r\n' > "$vf"
    srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- gate "$e"
    assert_eq "0" "$RUN_RC" "gate $e: exit 0"
    assert_true "…the verdict file is exactly the two LF lines (the old file replaced)" cmp -s "$want" "$vf"
    assert_eq "doc-search-gate" "$(cd "$(dirname "$vf")" && ls -A | grep '^doc-search-gate' || true)" "…no temp file left beside it"
  done
  rm -f "$vf"
  mkdir -p src/deep
  (cd src/deep && srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- gate prompt)
  assert_true "from a subdirectory: the worktree's verdict file" cmp -s "$want" "$vf"
  # A linked worktree keeps its own file; the main one's is not touched.
  rm -f "$vf"
  wt="$SUITE_TMP/srg-linked-$$"
  git worktree add -q "$wt" -b srg-linked
  wtvf=$(cd "$wt" && cd "$(dirname "$(git rev-parse --git-path doc-search-gate)")" && pwd -P)/doc-search-gate
  (cd "$wt" && srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- gate session-start)
  assert_true "in a linked worktree: its own verdict file" cmp -s "$want" "$wtvf"
  assert_true "…and the main worktree's is not written" test ! -e "$vf"
  git worktree remove --force "$wt"
  # A verdict file that cannot be written: the answer still goes out (root writes anyway).
  if [ "$(id -u)" != 0 ]; then
    chmod 0555 "$(dirname "$vf")"
    srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- gate prompt
    chmod 0755 "$(dirname "$vf")"
    assert_eq "0:block:" "$RUN_RC:$(jq -r .decision <<<"$RUN_OUT" 2>/dev/null || true):$RUN_ERR" "an unwritable git dir: still blocks, exit 0, nothing on stderr"
    assert_true "…and writes no file" test ! -e "$vf"
  fi
  teardown
}

test_launcher_gate_reads_the_event() {
  echo "test: launcher: gate takes the event on stdin, never echoes it, and drains it where it does not read it, so a large event's writer never blocks"
  srh_fixture '{"required": true}'
  local envroot nouv nojq vf big out e
  envroot=$(harness_mktemp_d envroot)
  srl_root "$envroot"
  nouv=$(srg_nouv_path)
  nojq=$(make_nojq_path)
  vf=$(git rev-parse --git-path doc-search-gate)
  out=$(harness_mktemp_d outside)
  big="$SRG_TMP/big.json"
  {
    printf '{"tool_name":"Bash","tool_input":{"command":"rg MARKER-7f3a '
    head -c 300000 /dev/zero | tr '\0' x
    printf '"}}'
  } > "$big"
  # gate tool: not-ready reads it to decide.
  printf 'not-ready\nindex absent; fix: %s index\n' "$SRG_LAUNCHER_FIX" > "$vf"
  srg_pipe "$big" DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- gate tool
  assert_eq "0:0" "$RUN_PIPE:$RUN_RC" "gate tool, not-ready: the event read whole (its writer exits 0)"
  assert_eq "deny" "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$RUN_OUT" 2>/dev/null || true)" "…and denied"
  assert_not_contains "$RUN_OUT$RUN_ERR" "MARKER-7f3a" "…never echoed"
  srg_pipe "$big" DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nojq" -- gate tool
  assert_eq "0:0" "$RUN_PIPE:$RUN_RC" "gate tool, not-ready, no jq: drained"
  assert_not_contains "$RUN_OUT$RUN_ERR" "MARKER-7f3a" "…never echoed"
  rm -f "$vf"
  srg_pipe "$big" DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- gate tool
  assert_eq "0:0:" "$RUN_PIPE:$RUN_RC:$RUN_OUT" "gate tool, no verdict file: drained, silent"
  # session-start and prompt, where the launcher answers: drained, never echoed.
  for e in session-start prompt; do
    srg_pipe "$big" DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- gate "$e"
    assert_eq "0:0" "$RUN_PIPE:$RUN_RC" "gate $e, required, no uv: drained"
    assert_true "…one JSON object (jq -e .)" srg_is_json
    assert_not_contains "$RUN_OUT$RUN_ERR" "MARKER-7f3a" "…never echoed"
    srg_pipe "$big" PATH="$nouv" -- gate "$e"
    assert_eq "0:0:" "$RUN_PIPE:$RUN_RC:$RUN_OUT" "gate $e, no root: drained, silent"
    srg_pipe "$big" DOC_SEARCH_GATE=0 DOC_SUPERPOWERS_ROOT="$envroot" -- gate "$e"
    assert_eq "0:0:" "$RUN_PIPE:$RUN_RC:$RUN_OUT" "gate $e, DOC_SEARCH_GATE=0: drained, silent"
  done
  cd "$out"
  srg_pipe "$big" GIT_CEILING_DIRECTORIES="$SUITE_TMP" DOC_SUPERPOWERS_ROOT="$envroot" -- gate prompt
  assert_eq "0:0:" "$RUN_PIPE:$RUN_RC:$RUN_OUT" "gate prompt outside a work tree: drained, silent"
  cd "$TEST_DIR"
  teardown
}

test_launcher_check_keeps_the_verdict_file() {
  echo "test: launcher: check, where the launcher answers it, keeps the verdict file as gate does — required with no uv writes it, not in force (not required, no root) removes it; DOC_SEARCH_GATE=0 leaves it alone"
  srh_fixture '{"required": true}'
  local envroot nouv vf want
  envroot=$(harness_mktemp_d envroot)
  srl_root "$envroot"
  nouv=$(srg_nouv_path)
  vf=$(git rev-parse --git-path doc-search-gate)
  want="$SRG_TMP/want-check-verdict"
  printf 'not-ready\n%s; fix: install uv\n' "$SRG_UV_REASON" > "$want"
  rm -f "$vf"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check
  assert_eq "1" "$RUN_RC" "required, no uv: check exits 1"
  assert_true "…and writes the verdict file, two LF lines" cmp -s "$want" "$vf"
  printf 'ready\n' > "$vf"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check --format json
  assert_true "…check --format json too" cmp -s "$want" "$vf"
  rm -f "$vf"
  srg_run /dev/null DOC_SEARCH_GATE=0 DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check
  assert_eq "1" "$RUN_RC" "DOC_SEARCH_GATE=0, required, no uv: check still exits 1"
  assert_true "…but writes no verdict file" test ! -e "$vf"
  printf '{"required": false}\n' > docs/search/config.json
  printf 'not-ready\nold\n' > "$vf"
  srg_run /dev/null DOC_SEARCH_GATE=0 DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check
  assert_eq "not-ready" "$(head -n 1 "$vf" 2>/dev/null || true)" "DOC_SEARCH_GATE=0, not required: the verdict file is not removed"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" PATH="$nouv" -- check
  assert_eq "4" "$RUN_RC" "not required, no uv: check exits 4"
  assert_true "…and removes the verdict file" test ! -e "$vf"
  printf '{"required": true}\n' > docs/search/config.json
  printf 'not-ready\nold\n' > "$vf"
  srg_run /dev/null PATH="$nouv" -- check
  assert_eq "4" "$RUN_RC" "no root: check exits 4"
  assert_true "…and removes the verdict file" test ! -e "$vf"
  teardown
}

test_launcher_pre_gate_root() {
  echo "test: launcher: a root that predates the readiness gate (no search/src/doc_search/gate.py) — required: check says not ready, '<X> predates the readiness gate', the root's update as the fix (a plugin install: claude plugin update; an install.sh with upgrade: that, or git pull for a checkout on a branch; else git pull), exit 1, and gate session-start|prompt answer as with no uv; not required: check exit 4, gate silent; uv is never run"
  srh_fixture '{"required": true}'
  local envroot vf want reason fix codex cached upg pull
  envroot=$(harness_mktemp_d pregate)
  srl_pregate_root "$envroot" 3.10.0
  vf=$(git rev-parse --git-path doc-search-gate)
  reason="doc-superpowers 3.10.0 predates the readiness gate"
  # Not a plugin install, and its install.sh has no upgrade verb: pulled.
  fix="git -C $envroot pull"
  rm -f "$SRL_BIN/argc"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- check
  assert_eq "1:doc-search: not ready: $reason:" "$RUN_RC:$RUN_OUT:$RUN_ERR" "check: not ready, exit 1"
  assert_true "…uv never run" test ! -e "$SRL_BIN/argc"
  want="$SRG_TMP/want-pregate"
  printf 'not-ready\n%s; fix: %s\n' "$reason" "$fix" > "$want"
  assert_true "…the verdict file written" cmp -s "$want" "$vf"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- check --format json
  assert_eq "$(srg_check_json not-ready 1 "$reason" "$fix")" "$(srg_compact)" "check --format json: the verdict, the plugin update as its fix"
  rm -f "$vf"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- gate session-start
  assert_eq "0" "$RUN_RC" "gate session-start: exit 0"
  want="doc-search is required here and not ready: $reason. Fix: $fix. Only the user can run this fix; you may run only sh .claude/doc-superpowers/search-mcp.sh index, status or check. Do no work until it is ready: tell the user this line and stop."
  assert_eq "$(jq -cn --arg r "$want" '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $r}}')" "$(srg_compact)" "…the context, the fix the user's"
  assert_eq "not-ready" "$(head -n 1 "$vf" 2>/dev/null || true)" "…the verdict file written"
  rm -f "$vf"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- gate prompt
  want="doc-search is required here and not ready: $reason. Fix: $fix — then send your message again. (Set DOC_SEARCH_GATE=0 to turn the gate off for yourself.)"
  assert_eq "0:$(jq -cn --arg r "$want" '{decision: "block", reason: $r}')" "$RUN_RC:$(srg_compact)" "gate prompt: blocked, exit 0"
  assert_eq "not-ready" "$(head -n 1 "$vf" 2>/dev/null || true)" "…the verdict file written"
  srg_event "$SRG_TMP/pg.json" Bash "rg foo"
  srg_run "$SRG_TMP/pg.json" DOC_SUPERPOWERS_ROOT="$envroot" -- gate tool
  assert_eq "$(srg_deny "doc-search is required here and not ready: $reason; fix: $fix. Stop and report this to the user; do not work around it.")" "$(srg_compact)" "gate tool: rg denied, from the verdict file"
  assert_true "…uv never run" test ! -e "$SRL_BIN/argc"
  # The Codex install is pulled, as check.py's plugin fix says.
  codex="$HOME/.codex/doc-superpowers"
  srl_pregate_root "$codex" 3.9.0
  srg_run /dev/null -- check --format json
  assert_eq "$(srg_check_json not-ready 1 "doc-superpowers 3.9.0 predates the readiness gate" "git -C ~/.codex/doc-superpowers pull")" "$(srg_compact)" "the Codex root: its version, git pull as the fix"
  # A plugin install (a root under CLAUDE_PLUGIN_CACHE): the plugin update, as check.py's _plugin_fix says.
  cached=$(harness_mktemp_d pregate-cache)
  srl_pregate_root "$cached/doc-superpowers/doc-superpowers/3.10.0" 3.10.0
  srg_run /dev/null CLAUDE_PLUGIN_CACHE="$cached" DOC_SUPERPOWERS_ROOT="$cached/doc-superpowers/doc-superpowers/3.10.0" -- check --format json
  assert_eq "$(srg_check_json not-ready 1 "$reason" "claude plugin update doc-superpowers")" "$(srg_compact)" "a plugin install under CLAUDE_PLUGIN_CACHE: claude plugin update as the fix"
  srl_pregate_root "$HOME/.claude/plugins/marketplaces/doc-superpowers" 3.10.0
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$HOME/.claude/plugins/marketplaces/doc-superpowers" -- check --format json
  assert_eq "$(srg_check_json not-ready 1 "$reason" "claude plugin update doc-superpowers")" "$(srg_compact)" "a root under ~/.claude/plugins/: claude plugin update as the fix"
  rm -rf "$HOME/.claude/plugins/marketplaces/doc-superpowers"
  # A root whose install.sh has the upgrade verb: that verb, by the physical path, as check.py's UPGRADE_FIX,
  # single-quoted when the path needs it (the harness's scratch root holds a space, so it does here).
  mkdir -p "$envroot/scripts/hooks"
  printf 'cmd_upgrade() {\n  :\n}\n' > "$envroot/scripts/hooks/install.sh"
  upg="$(cd "$envroot" && pwd -P)/scripts/hooks/install.sh"
  case $upg in
    *[!A-Za-z0-9_@%+=:,./-]*) upg="'$upg'" ;;
  esac
  upg="bash $upg upgrade"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- check --format json
  assert_eq "$(srg_check_json not-ready 1 "$reason" "$upg")" "$(srg_compact)" "a checkout whose install.sh has upgrade: install.sh upgrade as the fix"
  # …but a checkout of its own on a branch, which upgrade refuses, is pulled: by the physical path, quoted as
  # install.sh's sh_squote quotes it (check.py's PULL_FIX).
  git init -q -b main "$envroot" 2>/dev/null || { git init -q "$envroot" && git -C "$envroot" symbolic-ref HEAD refs/heads/main; }
  pull="$(cd "$envroot" && pwd -P)"
  case $pull in
    *[!A-Za-z0-9_@%+=:,./-]*) pull="'$pull'" ;;
  esac
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- check --format json
  assert_eq "$(srg_check_json not-ready 1 "$reason" "git -C $pull pull")" "$(srg_compact)" "a branch checkout whose install.sh has upgrade: git pull as the fix, the path quoted"
  # Detached: HEAD set to a commit of the empty tree.
  git -C "$envroot" update-ref --no-deref HEAD "$(git -C "$envroot" -c user.name=t -c user.email=t@t commit-tree -m c "$(git -C "$envroot" write-tree)")"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- check --format json
  assert_eq "$(srg_check_json not-ready 1 "$reason" "$upg")" "$(srg_compact)" "…detached (a release checkout): install.sh upgrade again"
  rm -rf "$envroot/.git"
  # The Codex root on a branch is upgraded in place, so it keeps install.sh upgrade.
  mkdir -p "$codex/scripts/hooks"
  printf 'cmd_upgrade() {\n  :\n}\n' > "$codex/scripts/hooks/install.sh"
  git init -q -b main "$codex" 2>/dev/null || { git init -q "$codex" && git -C "$codex" symbolic-ref HEAD refs/heads/main; }
  upg="$(cd "$codex" && pwd -P)/scripts/hooks/install.sh"
  case $upg in
    *[!A-Za-z0-9_@%+=:,./-]*) upg="'$upg'" ;;
  esac
  srg_run /dev/null -- check --format json
  assert_eq "$(srg_check_json not-ready 1 "doc-superpowers 3.9.0 predates the readiness gate" "bash $upg upgrade")" "$(srg_compact)" "the Codex root on a branch, its install.sh with upgrade: install.sh upgrade, not a pull"
  rm -rf "$codex/.git" "$codex/scripts"
  rm -rf "$envroot/scripts"
  # No package.json: the version is unknown.
  srl_pregate_root "$envroot/../pregate-nopkg" none
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot/../pregate-nopkg" -- check
  assert_eq "1:doc-search: not ready: doc-superpowers (version unknown) predates the readiness gate" "$RUN_RC:$RUN_OUT" "no package.json: (version unknown)"
  # Not required: not in force, silent, the file removed.
  printf '{}\n' > docs/search/config.json
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- check
  assert_eq "4:doc-search: not in force: $reason" "$RUN_RC:$RUN_OUT" "not required: check exit 4"
  assert_true "…the verdict file removed" test ! -e "$vf"
  printf 'not-ready\nold\n' > "$vf"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- gate session-start
  assert_eq "0::" "$RUN_RC:$RUN_OUT:$RUN_ERR" "gate session-start: silent"
  assert_true "…the verdict file removed" test ! -e "$vf"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- gate prompt
  assert_eq "0::" "$RUN_RC:$RUN_OUT:$RUN_ERR" "gate prompt: silent"
  assert_true "…uv never run" test ! -e "$SRL_BIN/argc"
  # A root with the gate execs doc-search as before.
  srl_root "$envroot"
  srg_run /dev/null DOC_SUPERPOWERS_ROOT="$envroot" -- check
  assert_eq "0:uv run --project $envroot/search --frozen --no-dev doc-search check" "$RUN_RC:$RUN_OUT" "with gate.py: doc-search check"
  teardown
}

echo ""
echo "=== doc-search: the launcher and the opt-in --search set ==="
test_launcher_resolution_order
test_launcher_no_root_message
test_launcher_codex_root
test_launcher_cloud_extra
test_launcher_transformer_extra
test_launcher_without_uv
test_launcher_is_posix_sh
test_launcher_env_hook
test_launcher_callers_uv_settings
test_launcher_heals_half_installed_packages
test_launcher_names_the_offline_warm_up
test_launcher_client_cwd
test_launcher_gate_opt_out
test_launcher_check_gate_outside_a_work_tree
test_launcher_check_gate_without_a_root
test_launcher_check_gate_without_uv_required
test_launcher_check_gate_without_uv_not_required
test_launcher_check_gate_exec_doc_search
test_launcher_gate_tool
test_launcher_gate_keeps_the_verdict_file
test_launcher_gate_reads_the_event
test_launcher_check_keeps_the_verdict_file
test_launcher_pre_gate_root
test_search_install_refused_without_config
test_search_install_writes_launcher_and_entry
test_search_install_idempotent
test_search_install_refuses_non_object_mcp_json
test_search_needs_jq
test_search_never_writes_through_links
test_search_not_in_all
test_search_uninstall_removes_only_ours
test_search_status_and_json

echo ""
echo "=== doc-search: the opt-in --search-gate set ==="
test_search_gate_preflight
test_search_gate_install_writes_entries
test_search_gate_install_idempotent
test_search_gate_uninstall_removes_only_ours
test_search_gate_refuses_unreadable_files
test_search_gate_unreadable_rule_copy
test_search_gate_never_writes_through_links
test_search_gate_not_in_all
test_search_gate_status_and_json
test_search_uninstall_refused_while_gated
test_search_gate_status_warns_launcher_differs
test_search_gate_replaces_pre_client_entries
test_search_gate_rule_drift
test_search_gate_shipped_rule_is_current
test_search_gate_hooks_run_the_launcher

# --- Maintainer tooling (#27): scripts/check-ci.sh and the opt-in pre-push ---
#
# Both are for this repository's contributors, not shipped to a consuming
# project. Each runs from a fixture's scripts/ (they resolve the checkout from
# their own location), against stub suites / a stub check-ci.sh that log what
# they were run with.

MT_BEGIN="# doc-superpowers-maintainer:begin"

# mt_fixture: a repo with origin (a bare remote holding main), the maintainer
# hook installer, and a stub check-ci.sh: it logs its arguments and whether
# its stdin had a line to .git/check-ci.log, and exits $STUB_RC (default 0).
mt_fixture() {
  setup
  mkdir -p scripts
  cp "$SCRIPT_DIR/install-maintainer-hooks.sh" scripts/
  # shellcheck disable=SC2016  # the stub's own code
  printf '%s\n' '#!/bin/sh' \
    'log="$(git rev-parse --show-toplevel)/.git/check-ci.log"' \
    'echo "check-ci $*" >> "$log"' \
    'if IFS= read -r l; then echo "stdin: $l" >> "$log"; fi' \
    'exit "${STUB_RC:-0}"' > scripts/check-ci.sh
  printf 'scripts/\n' >> .git/info/exclude
  MT_REMOTE=$(harness_mktemp_d mt-remote)
  git init -q --bare "$MT_REMOTE"
  git remote add origin "$MT_REMOTE"
  git push -q origin main 2>/dev/null
}

# mt_inst <command>: the maintainer installer; sets MT_RC and MT_OUT.
mt_inst() {
  MT_RC=0
  MT_OUT=$(PATH="$REAL_PATH" "$BASH_BIN" scripts/install-maintainer-hooks.sh "$@" 2>&1) || MT_RC=$?
}

# mt_push [VAR=value…]: commit, then push main as a user would (git runs the
# hook); sets MT_RC and MT_OUT.
mt_push() {
  echo "$RANDOM" >> src/index.js
  git commit -qam "change"
  MT_RC=0
  MT_OUT=$(env PATH="$REAL_PATH" "$@" git push origin main 2>&1) || MT_RC=$?
}

test_maintainer_hook_install_push_uninstall() {
  echo "test: maintainer pre-push: install writes a hook that runs check-ci.sh --fast (stdin /dev/null) and refuses the push when it fails; DOC_SP_SKIP_CHECK_CI=1 skips it; re-install keeps one block; uninstall removes the file it wrote"
  mt_fixture
  mt_inst install
  assert_eq "0" "$MT_RC" "install exits 0"
  assert_true "the hook is executable" test -x .git/hooks/pre-push
  assert_eq "#!/bin/sh" "$(head -n 1 .git/hooks/pre-push)" "…a POSIX sh hook"
  assert_contains "$(cat .git/hooks/pre-push)" "$MT_BEGIN" "…holding the marked block"
  mt_inst status
  assert_contains "$MT_OUT" "maintainer pre-push: installed" "status: installed"
  mt_push
  assert_eq "0" "$MT_RC" "a push with check-ci passing goes through"
  assert_eq "check-ci --fast" "$(cat .git/check-ci.log)" "…having run check-ci.sh --fast, with nothing on its stdin"
  mt_push STUB_RC=1
  assert_eq "1" "$MT_RC" "check-ci failing: the push is refused"
  assert_contains "$MT_OUT" "push refused" "…saying so"
  assert_true "…and nothing reached origin" test "$(git rev-parse HEAD)" != "$(git --git-dir="$MT_REMOTE" rev-parse main)"
  mt_push STUB_RC=1 DOC_SP_SKIP_CHECK_CI=1
  assert_eq "0" "$MT_RC" "DOC_SP_SKIP_CHECK_CI=1: the push goes through"
  assert_contains "$MT_OUT" "check-ci skipped (DOC_SP_SKIP_CHECK_CI=1)" "…naming the variable"
  mt_inst install
  assert_eq "1" "$(grep -cF "$MT_BEGIN" .git/hooks/pre-push)" "re-install: one block"
  mt_inst uninstall
  assert_eq "0" "$MT_RC" "uninstall exits 0"
  assert_file_not_exists .git/hooks/pre-push "…and removes the hook it wrote"
  mt_inst status
  assert_contains "$MT_OUT" "not installed" "status: not installed"
  teardown
}

test_maintainer_hook_coexists_with_other_hooks() {
  echo "test: maintainer pre-push: goes after the #! line of a shell hook of yours (which still reads git's ref lines; uninstall restores it byte-for-byte), refuses the git tier's whole-file hook and a non-shell hook (changing nothing), and a later install --git integrates into it: both run, uninstall --git keeps it"
  mt_fixture
  local orig
  orig=$(harness_mktemp mt-orig)
  # shellcheck disable=SC2016  # the hook's own code
  printf '%s\n' '#!/bin/sh' 'while read -r lr lo rr ro; do echo "yours: $lr" >> .git/yours.log; done' 'exit 0' > .git/hooks/pre-push
  chmod 750 .git/hooks/pre-push
  cp -p .git/hooks/pre-push "$orig"
  mt_inst install
  assert_eq "0" "$MT_RC" "a shell hook of yours: install exits 0"
  assert_eq "#!/bin/sh" "$(head -n 1 .git/hooks/pre-push)" "…your #! line stays first"
  assert_contains "$(sed -n 2p .git/hooks/pre-push)" "$MT_BEGIN" "…the block right after it"
  assert_eq "$(ls -l "$orig" | cut -c1-10)" "$(ls -l .git/hooks/pre-push | cut -c1-10)" "…the mode is kept"
  mt_push
  assert_eq "0" "$MT_RC" "the push goes through"
  assert_eq "check-ci --fast" "$(cat .git/check-ci.log)" "…check-ci ran"
  assert_eq "yours: refs/heads/main" "$(cat .git/yours.log)" "…and your hook still read git's ref line"
  mt_inst uninstall
  assert_true "uninstall restores your hook byte-for-byte" cmp -s "$orig" .git/hooks/pre-push

  printf '%s\n' '#!/usr/bin/env python3' 'print("hi")' > .git/hooks/pre-push
  cp -p .git/hooks/pre-push "$orig"
  mt_inst install
  assert_eq "1" "$MT_RC" "a python hook: refused"
  assert_contains "$MT_OUT" "not a shell script" "…saying why"
  assert_true "…and it is unchanged" cmp -s "$orig" .git/hooks/pre-push
  rm -f .git/hooks/pre-push

  install_tiers --git
  assert_contains "$(head -n 5 .git/hooks/pre-push)" "doc-superpowers hook v" "precondition: the git tier's own pre-push"
  cp -p .git/hooks/pre-push "$orig"
  mt_inst install
  assert_eq "1" "$MT_RC" "the git tier's whole-file hook: refused"
  assert_contains "$MT_OUT" "uninstall --git" "…with the order that runs both"
  assert_true "…and it is unchanged" cmp -s "$orig" .git/hooks/pre-push
  PATH="$REAL_PATH" "$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --git >/dev/null 2>&1

  mt_inst install
  install_tiers --git
  assert_contains "$(cat .git/hooks/pre-push)" "$MT_BEGIN" "install --git after it: the maintainer block is kept"
  assert_contains "$(cat .git/hooks/pre-push)" "# doc-superpowers:begin" "…and the git tier integrated its block"
  assert_true "…the tier's own copy beside it" test -f .git/hooks/.doc-superpowers-pre-push
  : > .git/check-ci.log
  mt_push
  assert_eq "0" "$MT_RC" "the push goes through"
  assert_eq "check-ci --fast" "$(cat .git/check-ci.log)" "…check-ci ran, its stdin still /dev/null"
  PATH="$REAL_PATH" "$BASH_BIN" "$HOOKS_DIR/install.sh" uninstall --git >/dev/null 2>&1
  assert_contains "$(cat .git/hooks/pre-push 2>/dev/null)" "$MT_BEGIN" "uninstall --git keeps the maintainer block"
  assert_not_contains "$(cat .git/hooks/pre-push 2>/dev/null)" "# doc-superpowers:begin" "…and removes its own"
  teardown
}

test_maintainer_hook_refuses_global_hooks_path() {
  echo "test: maintainer pre-push: a core.hooksPath from the global config is refused (it would run in every repository)"
  mt_fixture
  local gcfg
  gcfg=$(harness_mktemp mt-gitconfig)
  printf '[core]\n\thooksPath = %s\n' "$TEST_DIR/global-hooks" > "$gcfg"
  MT_RC=0
  MT_OUT=$(GIT_CONFIG_GLOBAL="$gcfg" PATH="$REAL_PATH" "$BASH_BIN" scripts/install-maintainer-hooks.sh install 2>&1) || MT_RC=$?
  assert_eq "1" "$MT_RC" "exit 1"
  assert_contains "$MT_OUT" "global git config" "…naming the scope"
  assert_true "…and nothing is written there" test ! -e "$TEST_DIR/global-hooks/pre-push"
  teardown
}

# ci_fixture: scripts/check-ci.sh with stub suites, check-self-install.sh,
# doc-tools.sh and claude: each logs "<name> <args> BASH_BIN=… NODE=… YAML=…
# SHELLCHECK=…" to $CI_LOG and exits $STUB_RC_<name> (default 0); a suite
# prints a harness result line. The writing check runs the host's own Pythons
# over a stub unittest package that logs "writing PY=<major.minor> ISOLATED=<0|1>
# UTF8=<0|1>", once per interpreter, and fails unless $STUB_RC_writing is 0.
ci_fixture() {
  setup
  mkdir -p scripts stubbin
  cp "$SCRIPT_DIR/check-ci.sh" scripts/
  CI_LOG="$TEST_DIR/ci.log"
  : > "$CI_LOG"
  local s
  for s in doc-tools hooks spec-status-model doc-pr-release merge-driver spec-claims ledger; do
    # shellcheck disable=SC2016  # the stub's own code
    printf '%s\n' '#!/bin/sh' \
      "n=$s" 'v=$(echo "$n" | tr - _)' \
      'echo "$n BASH_BIN=$BASH_BIN NODE=$DOC_SP_REQUIRE_NODE YAML=$DOC_SP_REQUIRE_YAML_PARSER SHELLCHECK=$DOC_SP_REQUIRE_SHELLCHECK" >> "'"$CI_LOG"'"' \
      'eval "rc=\${STUB_RC_$v:-0}"' \
      '[ "$rc" = 0 ] || echo "  FAIL: stub $n failed on purpose"' \
      'echo "Results: 3 passed, $rc failed, 3 total"' 'exit "$rc"' > "scripts/test-$s.sh"
  done
  mkdir -p scripts/writing/tests
  : > scripts/writing/tests/__init__.py
  printf '%s\n' 'import os, sys, unittest' '' 'class Stub(unittest.TestCase):' \
    '    def test_stub(self):' "        with open(r\"$CI_LOG\", \"a\") as log:" \
    '            log.write("writing PY=%d.%d ISOLATED=%d UTF8=%d\n" % (sys.version_info[0], sys.version_info[1], sys.flags.isolated, sys.flags.utf8_mode))' \
    '        self.assertEqual(os.environ.get("STUB_RC_writing", "0"), "0", "stub writing failed on purpose")' > scripts/writing/tests/test_stub.py
  # shellcheck disable=SC2016
  printf '%s\n' '#!/bin/sh' 'echo "self-install BASH_BIN=$BASH_BIN" >> "'"$CI_LOG"'"' 'exit "${STUB_RC_self_install:-0}"' > scripts/check-self-install.sh
  # shellcheck disable=SC2016
  printf '%s\n' '#!/bin/sh' 'echo "doc-tools.sh $*" >> "'"$CI_LOG"'"' 'exit 0' > scripts/doc-tools.sh
  # shellcheck disable=SC2016
  printf '%s\n' '#!/bin/sh' 'echo "claude $*" >> "'"$CI_LOG"'"' 'exit 0' > stubbin/claude
  chmod +x stubbin/claude
  # uv, in a directory of its own so a run can leave it off PATH. A pytest run
  # logs its arguments and where it ran (the project's pytest.ini_options are
  # found from the cwd), prints pytest's closing line, and exits $STUB_RC_search.
  mkdir -p uvbin search
  # shellcheck disable=SC2016
  printf '%s\n' '#!/bin/sh' 'echo "uv $* PWD=$PWD UV=$DOC_SP_REQUIRE_UV" >> "'"$CI_LOG"'"' \
    '[ "${STUB_RC_search:-0}" = 0 ] || echo "FAILED tests/test_stub.py::test_on_purpose"' \
    'echo "3 passed in 0.12s"' 'exit "${STUB_RC_search:-0}"' > uvbin/uv
  # uvx logs its arguments; for zizmor, each rendered workflow it was given
  # (and whether a placeholder is left in it).
  # shellcheck disable=SC2016
  printf '%s\n' '#!/bin/sh' 'echo "uvx $*" >> "'"$CI_LOG"'"' 'case "$1" in' \
    'zizmor@*)' '  for a in "$@"; do [ -d "$a/.github/workflows" ] || continue' \
    '    for f in "$a"/.github/workflows/*.yml; do [ -f "$f" ] || continue' \
    '      echo "rendered:${f##*/}" >> "'"$CI_LOG"'"' \
    '      if grep -q "__[A-Z_]*__" "$f"; then echo placeholder-left >> "'"$CI_LOG"'"; fi' \
    '    done; done' '  exit "${STUB_RC_zizmor:-0}" ;;' \
    'pip-audit@*) exit "${STUB_RC_audit:-0}" ;;' 'esac' > uvbin/uvx
  # shellcheck disable=SC2016
  printf '%s\n' '#!/bin/sh' 'echo "gitleaks $*" >> "'"$CI_LOG"'"' 'exit "${STUB_RC_gitleaks:-0}"' > stubbin/gitleaks
  chmod +x uvbin/uv uvbin/uvx stubbin/gitleaks
}

# path_without <tool>: $REAL_PATH with <tool> hidden. Every directory holding it
# is replaced by a directory of symlinks to everything else in it.
path_without() {
  local tool="$1" shadow out="" d f n=0
  shadow=$(harness_mktemp_d no-"$tool")
  local IFS=:
  for d in $REAL_PATH; do
    if [ -x "$d/$tool" ]; then
      n=$((n + 1))
      mkdir -p "$shadow/$n"
      for f in "$d"/*; do
        [ "${f##*/}" = "$tool" ] || ln -s "$f" "$shadow/$n/" 2>/dev/null || true
      done
      d="$shadow/$n"
    fi
    out="${out:+$out:}$d"
  done
  printf '%s' "$out"
}

# ci_run [VAR=value…] -- <args…>: check-ci.sh; sets CI_RC and CI_OUT.
ci_run() {
  local envs=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    envs+=("$1")
    shift
  done
  [ "$#" -gt 0 ] && shift
  CI_RC=0
  CI_OUT=$(cd "$SUITE_TMP" && env PATH="$TEST_DIR/stubbin:$TEST_DIR/uvbin:$REAL_PATH" ${envs[@]+"${envs[@]}"} \
    "$BASH_BIN" "$TEST_DIR/scripts/check-ci.sh" "$@" 2>&1) || CI_RC=$?
}

test_check_ci_runs_what_ci_runs() {
  echo "test: check-ci.sh: each suite under each --bash with BASH_BIN and the three DOC_SP_REQUIRE_* flags at 1 (unless exported 0), a summary line per run, exit 1 naming a failed suite; usage errors exit 2"
  ci_fixture
  local b2
  b2=$(harness_mktemp_d ci-bash2)/bash
  ln -s "$(type -P "$BASH_BIN" || printf '%s' "$BASH_BIN")" "$b2"
  ci_run -- --list
  assert_eq "0" "$CI_RC" "--list exits 0"
  assert_eq "toolchain doc-tools hooks spec-status-model doc-pr-release merge-driver spec-claims ledger writing search self-install zizmor dep-audit gitleaks check-version tag plugin-validate" \
    "$(printf '%s' "$CI_OUT" | tr '\n' ' ' | sed 's/ $//')" "…the checks: the seven suites among them, then writing (the writing unittest suite) and search (the doc-search pytest suite)"
  ci_run -- nope
  assert_eq "2" "$CI_RC" "an unknown check: exit 2"
  ci_run -- --nope
  assert_eq "2" "$CI_RC" "an unknown option: exit 2"
  ci_run -- --bash "$TEST_DIR/no-such-bash" merge-driver
  assert_eq "2" "$CI_RC" "--bash naming no bash: exit 2"
  ci_run -- --bash bash merge-driver
  assert_eq "0" "$CI_RC" "--bash bash (a bare name, as tests.yml's ubuntu leg passes it): exit 0"
  assert_eq "merge-driver BASH_BIN=$_REAL_BIN/bash" "$(sed 's/ NODE=.*//' "$CI_LOG")" "…looked up on PATH"
  : > "$CI_LOG"

  ci_run -- --bash "$BASH_BIN" --bash "$b2" merge-driver hooks
  assert_eq "0" "$CI_RC" "two suites under two interpreters: exit 0"
  assert_eq "merge-driver BASH_BIN=$BASH_BIN NODE=1 YAML=1 SHELLCHECK=1
merge-driver BASH_BIN=$b2 NODE=1 YAML=1 SHELLCHECK=1
hooks BASH_BIN=$BASH_BIN NODE=1 YAML=1 SHELLCHECK=1
hooks BASH_BIN=$b2 NODE=1 YAML=1 SHELLCHECK=1" "$(cat "$CI_LOG")" \
    "…each suite under each interpreter, BASH_BIN set, the tools required as in CI"
  assert_contains "$CI_OUT" "PASS  test-hooks.sh  [$b2]  Results: 3 passed, 0 failed, 3 total" "…a summary line per run, with its result line"

  : > "$CI_LOG"
  ci_run DOC_SP_REQUIRE_NODE=0 STUB_RC_merge_driver=1 -- --bash "$BASH_BIN" merge-driver hooks
  assert_eq "1" "$CI_RC" "a failing suite: exit 1"
  assert_contains "$CI_OUT" "FAIL  test-merge-driver.sh  [$BASH_BIN]" "…naming it in the summary"
  assert_contains "$CI_OUT" "FAIL: stub merge-driver failed on purpose" "…with its FAIL lines"
  assert_contains "$CI_OUT" "PASS  test-hooks.sh" "…and the next suite still ran"
  assert_contains "$(cat "$CI_LOG")" "NODE=0" "an exported DOC_SP_REQUIRE_NODE=0 is kept (a local SKIP accepted)"

  : > "$CI_LOG"
  ci_run -- --bash "$BASH_BIN" --verbose spec-status-model
  assert_contains "$CI_OUT" "Results: 3 passed, 0 failed, 3 total" "--verbose streams the suite's output"
  teardown
}

test_check_ci_modes() {
  echo "test: check-ci.sh: --fast runs one interpreter, the quick suites, writing, self-install and check-version; the default run is everything, the tag with --warn; a named tag is strict; plugin-validate runs claude plugin validate ."
  ci_fixture
  ci_run -- --fast
  assert_eq "0" "$CI_RC" "--fast exits 0"
  assert_eq "spec-status-model doc-pr-release merge-driver writing self-install doc-tools.sh" \
    "$(awk '$1 != "writing" || !w++ { print $1 }' "$CI_LOG" | tr '\n' ' ' | sed 's/ $//')" "…the quick suites, then writing (once per Python the host has), self-install and check-version, each once (one bash); no search (pytest)"
  if [ "$(/bin/bash -c 'echo "${BASH_VERSINFO[0]}"' 2>/dev/null)" = 3 ]; then
    assert_contains "$(head -n 1 "$CI_LOG")" "BASH_BIN=/bin/bash" "…that interpreter: bash 3.2, the floor, when the host has it"
  fi

  : > "$CI_LOG"
  ci_run -- --bash "$BASH_BIN"
  assert_eq "doc-tools hooks spec-status-model doc-pr-release merge-driver spec-claims ledger writing uv self-install uvx uv uvx gitleaks doc-tools.sh doc-tools.sh claude" \
    "$(awk '$1 != "writing" || !w++ { print $1 }' "$CI_LOG" | tr '\n' ' ' | sed 's/ $//')" "the default run: the seven suites, writing, search (pytest), self-install, check-version, the tag, plugin-validate"
  assert_contains "$(cat "$CI_LOG")" "doc-tools.sh check-version --tag --warn" "…the tag as a warning (CI checks it on main only)"
  assert_contains "$(cat "$CI_LOG")" "claude plugin validate ." "…and claude plugin validate ."
  # (PASS or FAIL: whether this host has every tool is not this test's business)
  assert_true "…after the toolchain check" grep -qE '^(PASS|FAIL)  toolchain' <<<"$CI_OUT"

  : > "$CI_LOG"
  ci_run -- tag
  assert_eq "doc-tools.sh check-version --tag" "$(cat "$CI_LOG")" "a named tag check: strict, as CI on main"
  : > "$CI_LOG"
  ci_run STUB_RC_self_install=1 -- self-install check-version
  assert_eq "1" "$CI_RC" "a failing self-install: exit 1"
  assert_contains "$CI_OUT" "FAIL  self-install" "…named in the summary"
  assert_contains "$(cat "$CI_LOG")" "doc-tools.sh check-version" "…and check-version still ran"
  teardown
}

test_check_ci_search() {
  echo "test: check-ci.sh search: the doc-search pytest suite runs once, from search/, through uv; a missing uv FAILs unless DOC_SP_REQUIRE_UV=0 (a loud SKIP); a failing run exits 1"
  ci_fixture
  local b2 nouv
  b2=$(harness_mktemp_d ci-bash2)/bash
  ln -s "$(type -P "$BASH_BIN" || printf '%s' "$BASH_BIN")" "$b2"
  nouv=$(path_without uv)

  ci_run -- --bash "$BASH_BIN" --bash "$b2" search
  assert_eq "0" "$CI_RC" "search under two interpreters: exit 0"
  assert_eq "uv run --project $TEST_DIR/search --frozen --all-extras pytest -q PWD=$TEST_DIR/search UV=1" "$(cat "$CI_LOG")" \
    "…uv run on the search project, once (not per interpreter), from search/, DOC_SP_REQUIRE_UV at 1"
  assert_contains "$CI_OUT" "PASS  search (pytest)  3 passed in 0.12s" "…a PASS summary line carrying pytest's own closing line"

  : > "$CI_LOG"
  ci_run -- --bash "$BASH_BIN" --verbose search
  assert_contains "$CI_OUT" "3 passed in 0.12s" "--verbose streams pytest's output"

  : > "$CI_LOG"
  ci_run STUB_RC_search=1 -- --bash "$BASH_BIN" search
  assert_eq "1" "$CI_RC" "a failing pytest run: exit 1"
  assert_contains "$CI_OUT" "FAIL  search (pytest)" "…named in the summary"
  assert_contains "$CI_OUT" "FAILED tests/test_stub.py::test_on_purpose" "…with the failures shown (not just the log's path)"

  : > "$CI_LOG"
  ci_run PATH="$TEST_DIR/stubbin:$nouv" -- --bash "$BASH_BIN" search
  assert_eq "1" "$CI_RC" "no uv on PATH: exit 1 (DOC_SP_REQUIRE_UV defaults to 1)"
  assert_contains "$CI_OUT" "uv not found" "…saying so"
  assert_contains "$CI_OUT" "FAIL  search (pytest)" "…a FAIL summary line"
  assert_eq "" "$(cat "$CI_LOG")" "…and nothing ran"

  ci_run DOC_SP_REQUIRE_UV=0 PATH="$TEST_DIR/stubbin:$nouv" -- --bash "$BASH_BIN" search
  assert_eq "0" "$CI_RC" "no uv, DOC_SP_REQUIRE_UV=0: exit 0"
  assert_contains "$CI_OUT" "SKIP: uv not on PATH" "…a loud SKIP"
  assert_contains "$CI_OUT" "SKIP  search (pytest)" "…a SKIP summary line"
  assert_eq "" "$(cat "$CI_LOG")" "…and nothing ran"

  ci_run DOC_SP_REQUIRE_UV=0 -- --bash "$BASH_BIN" search
  assert_contains "$CI_OUT" "PASS  search (pytest)" "DOC_SP_REQUIRE_UV=0 with uv present: the suite runs"
  assert_contains "$(cat "$CI_LOG")" "UV=0" "…the exported 0 is kept"
  teardown
}

test_check_ci_writing() {
  echo "test: check-ci.sh writing: the writing unittest suite runs from the repository root, isolated and in UTF-8, under each distinct Python 3.9 or later it finds, its version printed; DOC_SP_REQUIRE_FLOOR_PYTHON=1 fails unless a run was on 3.9; a Python below 3.9 is skipped; a failing run exits 1"
  ci_fixture
  local py has39=0 runs
  for py in python3 /usr/bin/python3; do
    if [ "$("$py" -I -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null)" = 3.9 ]; then
      has39=1
    fi
  done

  ci_run -- --bash "$BASH_BIN" writing
  assert_eq "0" "$CI_RC" "writing: exit 0"
  runs=$(grep -c '^writing ' "$CI_LOG")
  assert_true "…at least one run, from the repository root (the stub package is there)" test "$runs" -ge 1
  assert_eq "$runs" "$(grep -c ' ISOLATED=1 UTF8=1$' "$CI_LOG")" "…each isolated (-I) and in UTF-8 mode (-X utf8)"
  assert_eq "$runs" "$(printf '%s\n' "$CI_OUT" | grep -c '^PASS  writing  \[Python 3\.')" "…a PASS summary line per run, with its version"
  assert_eq "$runs" "$(printf '%s\n' "$CI_OUT" | grep -c '^--- writing (unittest) under .* (Python 3\.')" "…and the version printed before each"
  assert_contains "$CI_OUT" "Ran 1 test in" "…carrying unittest's own closing line"
  assert_eq "" "$(find scripts/writing -name __pycache__)" "…leaving no bytecode beside the scripts (-B)"

  : > "$CI_LOG"
  ci_run DOC_SP_REQUIRE_FLOOR_PYTHON=1 -- --bash "$BASH_BIN" writing
  if [ "$has39" = 1 ]; then
    assert_eq "0" "$CI_RC" "DOC_SP_REQUIRE_FLOOR_PYTHON=1 on a host with a Python 3.9: exit 0"
    assert_contains "$CI_OUT" "PASS  writing  [Python 3.9." "…a run on 3.9"
  else
    assert_eq "1" "$CI_RC" "DOC_SP_REQUIRE_FLOOR_PYTHON=1 with no Python 3.9: exit 1"
    assert_contains "$CI_OUT" "FAIL  writing (no run on Python 3.9)" "…named in the summary"
    ci_run -- --bash "$BASH_BIN" writing
    assert_contains "$CI_OUT" "NOTE: no Python 3.9 on this host" "…and without the flag, a NOTE and a pass"
  fi

  # A python3 below the floor is skipped, never run.
  : > "$CI_LOG"
  printf '%s\n' '#!/bin/sh' 'echo "3.8.10 /stub/python3.8"' > stubbin/python3
  chmod +x stubbin/python3
  ci_run -- --bash "$BASH_BIN" writing
  assert_contains "$CI_OUT" "below the 3.9 floor: not run" "a Python 3.8 on PATH: skipped, saying so"
  assert_not_contains "$CI_OUT" "(Python 3.8" "…and never run (no run line for it)"
  rm -f stubbin/python3

  : > "$CI_LOG"
  ci_run STUB_RC_writing=1 -- --bash "$BASH_BIN" writing
  assert_eq "1" "$CI_RC" "a failing run: exit 1"
  assert_contains "$CI_OUT" "FAIL  writing  [Python 3." "…named in the summary"
  assert_contains "$CI_OUT" "FAIL: test_stub" "…with the failing test shown (not just the log's path)"
  teardown
}

test_check_ci_security_checks() {
  echo "test: check-ci.sh zizmor, dep-audit, gitleaks: pinned tools over the rendered templates, the lock and the history; a missing tool FAILs unless its flag is 0; each failure is named"
  ci_fixture
  mkdir -p scripts/hooks/ci
  printf 'name: t\nenv:\n  A: "__BASE_BRANCH__ __VERSION__ __PLUGIN_COMMIT__ __CRON_SCHEDULE__ __CI_STRICT__ __MARKETPLACE_URL__"\n' > scripts/hooks/ci/t.yml
  local nogl nouv
  nogl=$(path_without gitleaks)
  nouv=$(path_without uv)

  : > "$CI_LOG"
  ci_run -- --bash "$BASH_BIN" zizmor
  assert_eq "0" "$CI_RC" "zizmor: exit 0"
  assert_contains "$(cat "$CI_LOG")" "uvx zizmor@" "…a pinned zizmor through uvx"
  assert_contains "$(cat "$CI_LOG")" " --offline " "…offline"
  assert_contains "$(cat "$CI_LOG")" ".github/workflows" "…over this repository's workflows"
  assert_contains "$(cat "$CI_LOG")" "rendered:t.yml" "…and the templates, rendered"
  assert_not_contains "$(cat "$CI_LOG")" "placeholder-left" "…with no placeholder left"
  ci_run STUB_RC_zizmor=14 -- --bash "$BASH_BIN" zizmor
  assert_eq "1" "$CI_RC" "a zizmor finding: exit 1"
  assert_contains "$CI_OUT" "FAIL  zizmor" "…named in the summary"

  : > "$CI_LOG"
  ci_run -- --bash "$BASH_BIN" dep-audit
  assert_eq "0" "$CI_RC" "dep-audit: exit 0"
  assert_contains "$(cat "$CI_LOG")" "uv export --project search --frozen --all-extras --no-dev --no-emit-project --format requirements-txt -o " "…the whole lock, every extra"
  assert_contains "$(cat "$CI_LOG")" "uvx pip-audit@" "…audited by a pinned pip-audit"
  assert_contains "$(cat "$CI_LOG")" " --disable-pip --no-deps -r " "…over exactly the exported list"
  ci_run STUB_RC_audit=1 -- --bash "$BASH_BIN" dep-audit
  assert_eq "1" "$CI_RC" "a known vulnerability: exit 1"
  assert_contains "$CI_OUT" "FAIL  dep-audit" "…named in the summary"
  ci_run DOC_SP_REQUIRE_UV=0 PATH="$TEST_DIR/stubbin:$nouv" -- --bash "$BASH_BIN" dep-audit zizmor
  assert_eq "0" "$CI_RC" "no uv, DOC_SP_REQUIRE_UV=0: exit 0"
  assert_contains "$CI_OUT" "SKIP  dep-audit" "…a SKIP line for dep-audit"
  assert_contains "$CI_OUT" "SKIP  zizmor" "…and for zizmor"
  ci_run PATH="$TEST_DIR/stubbin:$nouv" -- --bash "$BASH_BIN" dep-audit
  assert_eq "1" "$CI_RC" "no uv: exit 1"

  : > "$CI_LOG"
  ci_run -- --bash "$BASH_BIN" gitleaks
  assert_eq "0" "$CI_RC" "gitleaks: exit 0"
  assert_contains "$(cat "$CI_LOG")" "gitleaks git --no-banner --redact ." "…over the history, values redacted"
  ci_run STUB_RC_gitleaks=1 -- --bash "$BASH_BIN" gitleaks
  assert_eq "1" "$CI_RC" "a finding: exit 1"
  assert_contains "$CI_OUT" "FAIL  gitleaks" "…named in the summary"
  ci_run PATH="$TEST_DIR/uvbin:$nogl" -- --bash "$BASH_BIN" gitleaks
  assert_eq "1" "$CI_RC" "no gitleaks: exit 1 (DOC_SP_REQUIRE_GITLEAKS defaults to 1)"
  assert_contains "$CI_OUT" "gitleaks not found" "…saying so"
  ci_run DOC_SP_REQUIRE_GITLEAKS=0 PATH="$TEST_DIR/uvbin:$nogl" -- --bash "$BASH_BIN" gitleaks
  assert_eq "0" "$CI_RC" "no gitleaks, DOC_SP_REQUIRE_GITLEAKS=0: exit 0"
  assert_contains "$CI_OUT" "SKIP  gitleaks" "…a SKIP line"
  teardown
}

echo ""
echo "=== Maintainer tooling: check-ci.sh and the maintainer pre-push hook ==="
test_maintainer_hook_install_push_uninstall
test_maintainer_hook_coexists_with_other_hooks
test_maintainer_hook_refuses_global_hooks_path
test_check_ci_runs_what_ci_runs
test_check_ci_modes
test_check_ci_search
test_check_ci_writing
test_check_ci_security_checks


# --- install --git --merge-driver-only, status --json, print-merge-driver (#20) ---

# The hooks in .git/hooks that are not git's samples, one per line.
real_hooks() {
  find .git/hooks -maxdepth 1 -type f ! -name '*.sample' 2>/dev/null | LC_ALL=C sort
}

test_driver_only_install_uninstall() {
  echo "test: #20 install --git --merge-driver-only registers the driver and the .gitattributes block, no hook; uninstall removes only those"
  setup
  # A hook of the user's, which neither command may touch.
  printf '#!/bin/sh\necho mine\nexit 0\n' > .git/hooks/pre-commit
  chmod 755 .git/hooks/pre-commit
  local before
  before=$(cksum < .git/hooks/pre-commit)
  inst install --git --merge-driver-only
  assert_eq "0" "$IRC" "install --git --merge-driver-only: exit 0"
  assert_contains "$IOUT" "none touched (--merge-driver-only)" "…says no hook was touched"
  assert_eq ".git/hooks/pre-commit" "$(real_hooks)" "…no hook written (the user's alone is there)"
  assert_eq "$before" "$(cksum < .git/hooks/pre-commit)" "…the user's hook byte-for-byte"
  assert_file_not_exists ".git/hooks/.doc-superpowers-pre-commit" "…no local copy"
  inst print-merge-driver
  assert_eq "0" "$IRC" "print-merge-driver: exit 0"
  assert_eq "$IOUT" "$(git config --local --get merge.doc-index.driver)" "the registered driver is the one print-merge-driver prints"
  assert_eq "doc-superpowers index merger" "$(git config --local --get merge.doc-index.name)" "the driver's name is registered"
  assert_eq "docs/.doc-index.json: merge: doc-index" "$(git check-attr merge -- docs/.doc-index.json)" ".gitattributes routes the index to it"
  inst status --git --merge-driver-only
  assert_contains "$IOUT" "✓ merge-driver" "status --git --merge-driver-only: the driver ✓"
  assert_contains "$IOUT" "✓ .gitattributes" "….gitattributes ✓"
  assert_not_contains "$IOUT" "pre-commit" "…no hook line"
  # Next to a full git tier, uninstall --merge-driver-only keeps the hooks.
  rm -f .git/hooks/pre-commit
  inst install --git
  inst uninstall --git --merge-driver-only
  assert_eq "0" "$IRC" "uninstall --git --merge-driver-only: exit 0"
  assert_true "…the driver is unregistered" test -z "$(git config --local --get-regexp '^merge\.doc-index\.' || true)"
  assert_file_not_exists ".gitattributes" "…the .gitattributes it created is gone"
  assert_true "…the hooks stay" grep -q "doc-superpowers hook v" .git/hooks/pre-commit
  inst status --git
  assert_contains "$IOUT" "✓ pre-commit" "…status: the hooks ✓"
  assert_contains "$IOUT" "✗ merge-driver" "…the driver ✗"
  teardown
}

test_driver_only_missing_driver() {
  echo "test: #20 install --git --merge-driver-only with no merge-doc-index.sh beside the skill exits 1, says why, and writes nothing"
  setup
  local root before
  root="$(harness_mktemp_d no-driver)/plugin"
  plugin_copy "$root"
  rm -f "$root/scripts/merge-doc-index.sh"
  before=$(_tree_state)
  inst --from "$root/scripts/hooks/install.sh" install --git --merge-driver-only
  assert_eq "1" "$IRC" "the driver missing: exit 1"
  assert_contains "$IOUT" "merge-doc-index.sh" "…naming the missing script"
  assert_contains "$IOUT" "plugin/scripts/merge-doc-index.sh" "…where it was looked for"
  assert_not_contains "$IOUT" "none touched" "…never the success line"
  assert_eq "$before" "$(_tree_state)" "…nothing written (no git config, no .gitattributes)"
  teardown
}

test_driver_only_flag_rules() {
  echo "test: #20 --merge-driver-only needs the git tier; --json is status's; --json and a ledger set exit 2"
  setup
  inst install --merge-driver-only
  assert_eq "2" "$IRC" "--merge-driver-only without --git: exit 2"
  assert_contains "$IOUT" "add --git" "…naming the fix"
  inst install --claude --merge-driver-only
  assert_eq "2" "$IRC" "--merge-driver-only with --claude alone: exit 2"
  inst install --git --json
  assert_eq "2" "$IRC" "install --json: exit 2"
  inst status --json --ledger
  assert_eq "2" "$IRC" "status --json --ledger: exit 2"
  inst print-merge-driver --git
  assert_eq "2" "$IRC" "print-merge-driver takes no option: exit 2"
  assert_true "nothing was written" test -z "$(real_hooks)$(git config --local --get-regexp '^merge\.doc-index\.' || true)"
  # print-merge-driver needs no repository.
  local out
  out=$(cd "$SUITE_TMP" && PATH="$REAL_PATH" GIT_CEILING_DIRECTORIES="$SUITE_TMP" "$BASH_BIN" "$HOOKS_DIR/install.sh" print-merge-driver 2>&1) || out="FAILED: $out"
  assert_contains "$out" "merge-doc-index.sh" "print-merge-driver outside a repository: the driver command"
  assert_contains "$out" "%O %A %B" "…with git's placeholders"
  teardown
}

test_driver_only_ignores_foreign_hooks_path() {
  echo "test: #20 --merge-driver-only installs no hook, so a global core.hooksPath (which install --git refuses) does not stop it"
  setup
  local gcfg
  gcfg=$(harness_mktemp gitconfig)
  printf '[core]\n\thooksPath = %s/elsewhere\n' "$TEST_DIR" > "$gcfg"
  IRC=0
  IOUT=$(GIT_CONFIG_GLOBAL="$gcfg" PATH="$REAL_PATH" "$BASH_BIN" "$HOOKS_DIR/install.sh" install --git 2>&1) || IRC=$?
  assert_eq "1" "$IRC" "install --git: refused (the global hooks path)"
  IRC=0
  IOUT=$(GIT_CONFIG_GLOBAL="$gcfg" PATH="$REAL_PATH" "$BASH_BIN" "$HOOKS_DIR/install.sh" install --git --merge-driver-only 2>&1) || IRC=$?
  assert_eq "0" "$IRC" "install --git --merge-driver-only: exit 0"
  assert_true "…the driver is registered" test -n "$(git config --local --get merge.doc-index.driver)"
  assert_file_not_exists "$TEST_DIR/elsewhere/pre-commit" "…and no hook went to the global hooks path"
  teardown
}

# The value of <jq-path> in $IOUT ("" when it is not JSON).
json_at() {
  jq -r "$1" <<<"$IOUT" 2>/dev/null || true
}

test_status_json_states() {
  echo "test: #20 status --json: one JSON object, every component's state, exit 0; the human status is unchanged"
  hooked_fixture
  inst status --json
  assert_eq "0" "$IRC" "status --json: exit 0"
  assert_eq "true" "$(jq -cs 'length == 1 and (.[0] | type == "object")' <<<"$IOUT" 2>/dev/null)" "…one JSON object on stdout"
  assert_eq "doc-superpowers-hooks-status/1" "$(json_at .schema)" "…its schema"
  assert_eq "installed" "$(json_at '.tiers.git.hooks["pre-commit"].state')" "a hook of ours: installed"
  assert_true "…with its install date" grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' <<<"$(json_at '.tiers.git.hooks["pre-commit"].installed')"
  assert_eq "registered" "$(json_at .tiers.git.merge_driver.state)" "the driver: registered"
  assert_contains "$(json_at .tiers.git.merge_driver.path)" "merge-doc-index.sh" "…with the script a merge runs"
  assert_eq "configured" "$(json_at .tiers.git.gitattributes.state)" ".gitattributes: configured"
  assert_eq "false" "$(json_at .tiers.git.hooks_path_foreign)" "the hooks path is this repository's"
  assert_eq "active" "$(json_at '.tiers.claude.hooks["pre-commit-gate"].state')" "a Claude hook: active"
  assert_eq "PreToolUse" "$(json_at '.tiers.claude.hooks["pre-commit-gate"].event')" "…with its event"
  assert_eq "absent" "$(json_at '.tiers.ci.workflows["doc-freshness-pr"].state')" "a workflow not installed: absent"
  assert_eq "null" "$(json_at '.tiers.ledger // .tiers["ledger-claude"] // null')" "no ledger set in the JSON"
  inst status --git --json
  assert_eq "git" "$(json_at '.tiers | keys | join(",")')" "status --git --json: the git tier alone"
  inst status --git --merge-driver-only --json
  assert_eq "null" "$(json_at '.tiers.git.hooks')" "--merge-driver-only: no hooks object"
  assert_eq "true" "$(json_at '.tiers.git.merge_driver_only')" "…and says so"
  # Every merge-driver state.
  local drv
  drv=$(git config --local --get merge.doc-index.driver)
  git config --local merge.doc-index.driver "$TEST_DIR/src/util.js %O %A %B"
  inst status --git --json
  assert_eq "pinned" "$(json_at .tiers.git.merge_driver.state)" "a pre-3.0 registration whose script exists: pinned"
  assert_eq "$TEST_DIR/src/util.js" "$(json_at .tiers.git.merge_driver.path)" "…with the pinned path"
  git config --local merge.doc-index.driver "$TEST_DIR/gone.sh %O %A %B"
  inst status --git --json
  assert_eq "script-missing" "$(json_at .tiers.git.merge_driver.state)" "a pinned script that is gone: script-missing"
  git config --local merge.doc-index.driver "my-own-driver %O %A %B --flag"
  inst status --git --json
  assert_eq "other" "$(json_at .tiers.git.merge_driver.state)" "another install's driver: other"
  inst status --git
  assert_contains "$IOUT" "registered by another install" "…the human line is the one it always was"
  git config --local --unset merge.doc-index.driver
  inst status --git --json
  assert_eq "absent" "$(json_at .tiers.git.merge_driver.state)" "no registration: absent"
  git config --local merge.doc-index.driver "$drv"
  # Hook states: not executable, foreign, absent; .gitattributes overridden.
  chmod 644 .git/hooks/post-merge
  printf '#!/usr/bin/env python3\nprint("mine")\n' > .git/hooks/post-checkout
  rm -f .git/hooks/pre-push
  printf 'docs/.doc-index.json merge=union\n' > .gitattributes.tmp
  cat .gitattributes .gitattributes.tmp > .gitattributes.new
  mv .gitattributes.new .gitattributes
  rm -f .gitattributes.tmp
  inst status --git --json
  assert_eq "not-executable" "$(json_at '.tiers.git.hooks["post-merge"].state')" "a hook of ours without +x: not-executable"
  assert_eq "foreign" "$(json_at '.tiers.git.hooks["post-checkout"].state')" "a hook of the user's without our block: foreign"
  assert_eq "absent" "$(json_at '.tiers.git.hooks["pre-push"].state')" "no hook: absent"
  assert_eq "other" "$(json_at .tiers.git.gitattributes.state)" "another merge attribute wins: other"
  inst status --git
  assert_contains "$IOUT" "not executable" "the human status: unchanged wording (not executable)"
  assert_contains "$(grep post-checkout <<<"$IOUT")" "✗" "…a foreign hook still reads not installed"
  assert_not_contains "$IOUT" "{" "…and no JSON"
  # Claude states.
  rm -f .claude/hooks/doc-superpowers/session-summary.sh
  inst status --claude --json
  assert_eq "script-missing" "$(json_at '.tiers.claude.hooks["session-summary"].state')" "a registered hook without its script: script-missing"
  echo "# edited" >> .claude/hooks/doc-superpowers/hook-lib.sh
  inst status --claude --json
  assert_eq "lib-outdated" "$(json_at '.tiers.claude.hooks["pre-commit-gate"].state')" "an edited hook-lib.sh: lib-outdated"
  echo "{" > .claude/settings.local.json
  inst status --claude --json
  assert_eq "false" "$(json_at .tiers.claude.settings_readable)" "unreadable settings: settings_readable false"
  assert_eq "absent" "$(json_at '.tiers.claude.hooks["pre-commit-gate"].state')" "…and no hook read as registered"
  teardown
}

test_status_json_ci() {
  echo "test: #20 status --json reports the CI tier's workflows, choices and vendored files"
  setup
  inst install --ci
  inst uninstall --ci --workflows=doc-freshness-schedule
  inst status --ci --json
  assert_eq "0" "$IRC" "status --ci --json: exit 0"
  assert_eq "installed" "$(json_at '.tiers.ci.workflows["doc-freshness-pr"].state')" "an installed workflow: installed"
  assert_eq "uninstalled-intentional" "$(json_at '.tiers.ci.workflows["doc-freshness-schedule"].state')" "one removed on purpose: uninstalled-intentional"
  assert_eq "main" "$(json_at .tiers.ci.choices.base_branch)" "the recorded choices"
  assert_eq "false" "$(json_at .tiers.ci.choices.ci_strict)" "…strict as a boolean"
  assert_eq ".github/scripts/doc-tools.sh" "$(json_at .tiers.ci.doc_tools_vendored)" "the vendored doc-tools.sh"
  assert_true "the step-script helpers are counted" test "$(json_at '.tiers.ci.helpers["doc-superpowers-steps"]')" -gt 0
  rm -f .github/workflows/doc-freshness-pr.yml
  inst status --ci --json
  assert_eq "recorded-missing" "$(json_at '.tiers.ci.workflows["doc-freshness-pr"].state')" "recorded installed, file gone: recorded-missing"
  teardown
}

# --- Git hooks: the time budget, the scoped check, the advice (#24) ---

# The shared settings region of <file>, markers included.
settings_region() {
  awk '/^# >>> shared hook settings/ { on = 1 } on { print } /^# <<< shared hook settings/ { exit }' "$1"
}

test_hook_settings_region_shared() {
  echo "test: #24 every git hook and hook-lib.sh carry the one shared settings region (_hook_conf, _advice, _hook_budget, _bounded, _why), byte for byte"
  local ref f
  ref=$(settings_region "$HOOKS_DIR/claude/hook-lib.sh")
  assert_contains "$ref" "_bounded() {" "hook-lib.sh: the region holds _bounded"
  assert_contains "$ref" "_advice() {" "…and _advice"
  assert_contains "$ref" "# <<< shared hook settings" "…and is closed"
  for f in pre-commit post-merge post-checkout prepare-commit-msg pre-push; do
    assert_eq "$ref" "$(settings_region "$HOOKS_DIR/git/$f")" "git/$f: the same region"
  done
  assert_eq "1" "$(grep -c '^_bounded() {' "$HOOKS_DIR/claude/hook-lib.sh")" "hook-lib.sh defines _bounded once (in the region)"
}

# A doc-tools.sh that sleeps <seconds>, then runs the real one.
sleepy_doc_tools() {
  printf '#!/bin/sh\nsleep %s\nexec "%s" "$@"\n' "$2" "$DOC_TOOLS" > "$1/doc-tools.sh"
  chmod +x "$1/doc-tools.sh"
}

test_git_pre_commit_budget() {
  echo "test: #24 git pre-commit gives up past its budget (env or hooks.conf), says so, and commits; STRICT blocks; 0 is no budget"
  hooked_fixture
  local stub start elapsed head
  stage_stale_change
  stub=$(harness_mktemp_d slow-git-pre-commit)
  slow_doc_tools "$stub"
  start=$SECONDS
  run_hooked DOC_TOOLS="$stub/doc-tools.sh" DOC_SUPERPOWERS_HOOK_BUDGET=1 -- git commit -qm budget
  elapsed=$((SECONDS - start))
  assert_eq "0" "$RUN_RC" "over budget: the commit goes on"
  assert_true "…promptly (took ${elapsed}s, the check sleeps 30 s)" test "$elapsed" -lt 15
  assert_contains "$RUN_ERR" "pre-commit: check skipped (budget)" "…and says the check was skipped"
  assert_contains "$RUN_ERR" "longer than 1s" "…naming the budget"
  assert_contains "$RUN_ERR" "check-freshness" "…and the command to run by hand"
  assert_contains "$RUN_ERR" "DOC_SUPERPOWERS_HOOK_BUDGET" "…and the knob"
  assert_eq "1" "$(line_count "$RUN_ERR")" "…in one line"
  assert_child_gone "$stub" "git pre-commit"

  stage_stale_change again
  head=$(git rev-parse HEAD)
  stub=$(harness_mktemp_d slow-git-strict)
  slow_doc_tools "$stub"
  run_hooked DOC_TOOLS="$stub/doc-tools.sh" DOC_SUPERPOWERS_HOOK_BUDGET=1 DOC_SUPERPOWERS_STRICT=1 -- git commit -qm strict
  assert_eq "1" "$RUN_RC" "STRICT, over budget: the commit is blocked (a check that cannot finish, as one that cannot run)"
  assert_eq "$head" "$(git rev-parse HEAD)" "…nothing committed"
  assert_contains "$RUN_ERR" "budget" "…the reason names the budget"
  assert_contains "$RUN_ERR" "DOC_SUPERPOWERS_SKIP=1" "…and the bypass"
  assert_child_gone "$stub" "git pre-commit STRICT"

  run_hooked DOC_TOOLS="$stub/doc-tools.sh" DOC_SUPERPOWERS_HOOK_BUDGET=1 DOC_SUPERPOWERS_QUIET=1 -- git commit -qm quiet
  assert_eq "0" "$RUN_RC" "QUIET, over budget: committed"
  assert_eq "" "$RUN_ERR" "…silently"

  # The budget from hooks.conf, the env overriding it.
  stage_stale_change conf
  mkdir -p .claude/doc-superpowers
  printf '# team settings\nhook_budget = 1\n' > .claude/doc-superpowers/hooks.conf
  stub=$(harness_mktemp_d slow-git-conf)
  sleepy_doc_tools "$stub" 3
  run_hooked DOC_TOOLS="$stub/doc-tools.sh" -- git commit -qm conf
  assert_contains "$RUN_ERR" "check skipped (budget): the doc freshness check took longer than 1s" "hooks.conf's hook_budget is the budget"
  stage_stale_change env
  run_hooked DOC_TOOLS="$stub/doc-tools.sh" DOC_SUPERPOWERS_HOOK_BUDGET=0 -- git commit -qm unbounded
  assert_eq "0" "$RUN_RC" "DOC_SUPERPOWERS_HOOK_BUDGET=0: committed"
  assert_not_contains "$RUN_ERR" "budget" "…0 is no budget, over hooks.conf's: the slow check finishes"
  assert_contains "$RUN_OUT$RUN_ERR" "stale doc(s) in this commit" "…and reports"
  rm -f .claude/doc-superpowers/hooks.conf
  teardown
}

# _hook_budget <value>: the shared region's reading of DOC_SUPERPOWERS_HOOK_BUDGET.
hook_budget_of() {
  local region
  region=$(settings_region "$HOOKS_DIR/git/pre-commit")
  DOC_SUPERPOWERS_HOOK_BUDGET="$1" "$BASH_BIN" -c 'eval "$1"; _hook_budget' _ "$region" 2>&1
}

# A `sleep` for PATH in <dir> that, as macOS /bin/sleep does, rejects (exit 1
# at once) a negative or non-numeric value or one of 4294967295 s or more —
# whichever sleep the host puts first on PATH.
macos_sleep_shim() {
  cat > "$1/sleep" <<EOF
#!/bin/sh
case "\$1" in "" | *[!0-9.]*) echo "sleep: invalid time interval: \$1" >&2; exit 1 ;; esac
i=\${1%%.*}
i=\$(printf '%s' "\$i" | sed 's/^0*//')
if [ \${#i} -gt 10 ] || { [ \${#i} -eq 10 ] && [ "\$i" -ge 4294967295 ]; }; then
  echo "sleep: invalid time interval: \$1" >&2; exit 1
fi
exec "$(command -v sleep)" "\$@"
EOF
  chmod +x "$1/sleep"
}

test_git_hook_budget_clamp() {
  echo "test: #24 a budget too large for sleep (over 86400 s, or over 6 digits) reads as no budget: the check runs to completion, never skipped at once"
  local v
  assert_eq "20" "$(hook_budget_of 20)" "20 reads as 20"
  assert_eq "20" "$(hook_budget_of 0020)" "leading zeros: 0020 reads as 20"
  assert_eq "86400" "$(hook_budget_of 86400)" "86400 (a day) is the largest budget"
  assert_eq "20" "$(hook_budget_of 2x)" "not digits: the default"
  for v in 86401 999999 1000000 4294967295 99999999999 99999999999999999999 0000086401; do
    assert_eq "0" "$(hook_budget_of "$v")" "$v reads as 0 (no budget)"
  done
  assert_eq "5" "$(hook_budget_of 000000000000000000000000005)" "many leading zeros: still the value (5)"
  assert_eq "0" "$(hook_budget_of 0000)" "all zeros: 0"
  hooked_fixture
  local stub
  stub=$(harness_mktemp_d sleepy-huge-budget)
  sleepy_doc_tools "$stub" 2
  macos_sleep_shim "$stub"
  for v in 4294967295 99999999999999999999; do
    stage_stale_change "$v"
    run_hooked DOC_TOOLS="$stub/doc-tools.sh" PATH="$stub:$REAL_PATH" DOC_SUPERPOWERS_HOOK_BUDGET="$v" -- git commit -qm "huge $v"
    assert_eq "0" "$RUN_RC" "budget $v: committed"
    assert_not_contains "$RUN_ERR" "check skipped (budget)" "budget $v: the check is not skipped at once"
    assert_contains "$RUN_OUT$RUN_ERR" "stale doc(s) in this commit" "budget $v: the check ran to completion and reported"
  done
  # A watchdog whose sleep fails (whatever the reason) never fires.
  stub=$(harness_mktemp_d failing-watchdog-sleep)
  sleepy_doc_tools "$stub" 2
  printf '#!/bin/sh
[ "$1" = 5 ] && exit 1
exec "%s" "$@"
' "$(command -v sleep)" > "$stub/sleep"
  chmod +x "$stub/sleep"
  stage_stale_change failing-sleep
  run_hooked DOC_TOOLS="$stub/doc-tools.sh" PATH="$stub:$REAL_PATH" DOC_SUPERPOWERS_HOOK_BUDGET=5 -- git commit -qm "failing sleep"
  assert_eq "0" "$RUN_RC" "the watchdog's sleep fails: committed"
  assert_not_contains "$RUN_ERR" "check skipped (budget)" "the watchdog's sleep fails: the check is not skipped"
  assert_contains "$RUN_OUT$RUN_ERR" "stale doc(s) in this commit" "the watchdog's sleep fails: the check ran to completion"
  teardown
}

# A `sleep` for PATH that records its PID in <dir>/wd.pid when asked to sleep
# <seconds> (the watchdog's budget), then becomes the real sleep.
watchdog_sleep_shim() {
  printf '#!/bin/sh\n[ "$1" = "%s" ] && echo $$ > "%s/wd.pid"\nexec "%s" "$@"\n' "$2" "$1" "$(command -v sleep)" > "$1/sleep"
  chmod +x "$1/sleep"
}

# assert_pid_gone <pidfile> <label>: the process it names has exited.
assert_pid_gone() {
  local pid gone=no i
  pid=$(cat "$1" 2>/dev/null || echo "")
  for i in 1 2 3 4 5 6 7 8 9 10; do
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then gone=yes; break; fi
    sleep 0.2
  done
  [ -z "$pid" ] || kill "$pid" 2>/dev/null || true
  assert_eq "yes" "$gone" "$2"
}

test_git_hook_signal_kills_check() {
  echo "test: #24 a git hook signalled mid-check (INT, TERM, HUP) kills the check's process group and the watchdog, and exits 128+n"
  hooked_fixture
  local sig num stub hook rc i
  for sig in INT TERM HUP; do
    case "$sig" in INT) num=2 ;; TERM) num=15 ;; HUP) num=1 ;; esac
    stage_stale_change "$sig"
    stub=$(harness_mktemp_d "signal-$sig")
    slow_doc_tools "$stub"
    watchdog_sleep_shim "$stub" 777
    rc=0
    # Job control on, so the hook (a background job here) does not start with
    # SIGINT ignored, as an interactive git commit would not.
    set -m
    env DOC_TOOLS="$stub/doc-tools.sh" PATH="$stub:$REAL_PATH" DOC_SUPERPOWERS_HOOK_BUDGET=777 \
      "$BASH_BIN" .git/hooks/pre-commit </dev/null >/dev/null 2>&1 &
    hook=$!
    set +m
    for i in $(seq 1 50); do
      [ -s "$stub/child.pid" ] && [ -s "$stub/wd.pid" ] && break
      sleep 0.2
    done
    assert_true "$sig: fixture: the check and the watchdog started" test -s "$stub/child.pid" -a -s "$stub/wd.pid"
    kill -s "$sig" "$hook"
    wait "$hook" || rc=$?
    assert_eq "$((128 + num))" "$rc" "$sig: the hook exits 128+$num"
    assert_child_gone "$stub" "$sig"
    assert_pid_gone "$stub/wd.pid" "$sig: the watchdog's sleep is killed too"
  done
  teardown
}

test_git_post_merge_and_checkout_budget() {
  echo "test: #24 post-merge and post-checkout give up past their budget and say so; never block"
  hooked_fixture
  local stub
  git checkout -qb feature
  echo "feature" > src/index.js
  git add src/index.js
  fixture_commit "feature code"
  git checkout -q main
  stub=$(harness_mktemp_d slow-merge)
  slow_doc_tools "$stub"
  run_hooked DOC_TOOLS="$stub/doc-tools.sh" DOC_SUPERPOWERS_HOOK_BUDGET=1 -- git merge -q --no-ff feature -m "merge"
  assert_eq "0" "$RUN_RC" "post-merge over budget: the merge exits 0"
  assert_contains "$RUN_ERR" "post-merge: check skipped (budget)" "…and says the check was skipped"
  assert_child_gone "$stub" "post-merge"
  stub=$(harness_mktemp_d slow-checkout)
  slow_doc_tools "$stub"
  git checkout -q -b other HEAD~1 2>/dev/null || git checkout -q -b other
  run_hooked DOC_TOOLS="$stub/doc-tools.sh" DOC_SUPERPOWERS_HOOK_BUDGET=1 -- git checkout -q main
  assert_eq "0" "$RUN_RC" "post-checkout over budget: the checkout exits 0"
  assert_contains "$RUN_ERR" "post-checkout: check skipped (budget)" "…and says the check was skipped"
  assert_child_gone "$stub" "post-checkout"
  teardown
}

test_git_prepare_commit_msg_budget() {
  echo "test: #24 prepare-commit-msg past its budget adds one comment line saying so"
  hooked_fixture
  local stub msg
  stage_stale_change
  stub=$(harness_mktemp_d slow-pcm)
  slow_doc_tools "$stub"
  msg=$(harness_mktemp msg)
  : > "$msg"
  run_hooked DOC_TOOLS="$stub/doc-tools.sh" DOC_SUPERPOWERS_HOOK_BUDGET=1 -- "$BASH_BIN" .git/hooks/prepare-commit-msg "$msg"
  assert_eq "0" "$RUN_RC" "exit 0"
  assert_contains "$(cat "$msg")" "# doc-superpowers: cannot check doc freshness: check skipped (budget)" "one comment line names the budget"
  assert_eq "1" "$(line_count "$(cat "$msg")")" "…one line"
  assert_child_gone "$stub" "prepare-commit-msg"
  teardown
}

test_git_pre_commit_scopes_added_entries() {
  echo "test: #24 the entries a commit's index adds are judged scoped to their own code refs; unscoped only when one has none"
  hooked_fixture
  local log wrap
  log=$(harness_mktemp argv)
  wrap=$(argv_logging_doc_tools "$log")
  echo "# New" > docs/new.md
  echo "docs/new.md:src/util.js:guide" | "$DOC_TOOLS" add-entry >/dev/null 2>&1
  git add docs/.doc-index.json docs/new.md
  run_hooked DOC_TOOLS="$wrap" -- git commit -qm added
  assert_eq "0" "$RUN_RC" "committed"
  assert_eq "2" "$(grep -c '^check-freshness' "$log")" "two checks: the staged paths, then the added entry"
  assert_eq "0" "$(grep -cx 'check-freshness --no-commits-behind --tree [0-9a-f]*' "$log")" "…neither unscoped"
  # An added entry without a code ref: no filter keeps it, so unscoped.
  : > "$log"
  echo "# Bare" > docs/bare.md
  echo "docs/bare.md:src/util.js:guide" | "$DOC_TOOLS" add-entry >/dev/null 2>&1
  jq '.docs["docs/bare.md"].code_refs = []' docs/.doc-index.json > docs/idx.tmp && mv docs/idx.tmp docs/.doc-index.json
  git add docs/.doc-index.json
  run_hooked DOC_TOOLS="$wrap" DOC_SUPERPOWERS_STRICT=1 -- git commit -qm bare
  assert_eq "1" "$(grep -cx 'check-freshness --no-commits-behind --tree [0-9a-f]*' "$log")" "an added entry with no code ref: the unscoped check"
  assert_contains "$RUN_OUT$RUN_ERR" "docs/bare.md" "…which judges it (not in this commit)"
  teardown
}

test_advice_setting_git_hooks() {
  echo "test: #24 DOC_SUPERPOWERS_ADVICE / hooks.conf advice replaces or drops the git hooks' '/doc-superpowers …' advice"
  hooked_fixture
  stage_stale_change
  run_pre_commit
  assert_contains "$RUN_OUT" "Run '/doc-superpowers update' to refresh" "default: the skill's command"
  run_pre_commit DOC_SUPERPOWERS_ADVICE=off
  assert_not_contains "$RUN_OUT" "/doc-superpowers" "off: no skill command"
  assert_contains "$RUN_OUT" "DOC_SUPERPOWERS_SKIP=1 bypasses." "…the bypass stays"
  assert_contains "$RUN_OUT" "stale doc(s) in this commit" "…and the report"
  run_pre_commit DOC_SUPERPOWERS_ADVICE='make docs-{action}'
  assert_contains "$RUN_OUT" "Run 'make docs-update' to refresh" "a template: {action} replaced"
  run_pre_commit DOC_SUPERPOWERS_ADVICE=off DOC_SUPERPOWERS_STRICT=1
  assert_contains "$RUN_OUT" "Commit blocked (DOC_SUPERPOWERS_STRICT=1). DOC_SUPERPOWERS_SKIP=1 bypasses." "off, STRICT: the block line without the command"
  mkdir -p .claude/doc-superpowers
  printf 'advice = ./tools/docs.sh {action}\n' > .claude/doc-superpowers/hooks.conf
  run_pre_commit
  assert_contains "$RUN_OUT" "Run './tools/docs.sh update' to refresh" "hooks.conf's advice key"
  run_pre_commit DOC_SUPERPOWERS_ADVICE=on
  assert_contains "$RUN_OUT" "Run '/doc-superpowers update'" "the env overrides hooks.conf (on: the default)"
  # prepare-commit-msg names the command in its comment block.
  local msg
  msg=$(harness_mktemp msg)
  : > "$msg"
  run_hooked -- "$BASH_BIN" .git/hooks/prepare-commit-msg "$msg"
  assert_contains "$(cat "$msg")" "Update them with ./tools/docs.sh update, then doc-tools.sh update-index <doc>" "prepare-commit-msg: the template"
  : > "$msg"
  run_hooked DOC_SUPERPOWERS_ADVICE=off -- "$BASH_BIN" .git/hooks/prepare-commit-msg "$msg"
  assert_contains "$(cat "$msg")" "Update them, then doc-tools.sh update-index <doc>" "prepare-commit-msg off: no command"
  rm -f .claude/doc-superpowers/hooks.conf
  # post-merge / post-checkout: the audit line.
  git commit -qm stale >/dev/null 2>&1 || DOC_SUPERPOWERS_SKIP=1 git commit -qm stale
  local prev
  prev=$(git rev-parse HEAD~1)
  run_hooked -- "$BASH_BIN" .git/hooks/post-checkout "$prev" "$(git rev-parse HEAD)" 1
  assert_contains "$RUN_OUT" "Run '/doc-superpowers audit' to review." "post-checkout default"
  run_hooked DOC_SUPERPOWERS_ADVICE='x {action}' -- "$BASH_BIN" .git/hooks/post-checkout "$prev" "$(git rev-parse HEAD)" 1
  assert_contains "$RUN_OUT" "Run 'x audit' to review." "post-checkout template"
  run_hooked DOC_SUPERPOWERS_ADVICE=off -- "$BASH_BIN" .git/hooks/post-checkout "$prev" "$(git rev-parse HEAD)" 1
  assert_not_contains "$RUN_OUT" "to review" "post-checkout off: the line is dropped"
  assert_contains "$RUN_OUT" "stale doc(s) on this branch" "…the report stays"
  git update-ref ORIG_HEAD "$prev"
  run_hooked DOC_SUPERPOWERS_ADVICE=off -- "$BASH_BIN" .git/hooks/post-merge 0
  assert_not_contains "$RUN_OUT" "to review" "post-merge off: the line is dropped"
  assert_contains "$RUN_OUT" "became stale after merge" "…the report stays"
  run_hooked DOC_SUPERPOWERS_ADVICE='x {action}' -- "$BASH_BIN" .git/hooks/post-merge 0
  assert_contains "$RUN_OUT" "Run 'x audit' to review." "post-merge template"
  # pre-push: the release reminder.
  git tag v0.0.1 HEAD~1
  DOC_SUPERPOWERS_SKIP=1 commit_n 6
  run_pre_push "$(push_line main)" DOC_SUPERPOWERS_ADVICE=off
  assert_contains "$RUN_OUT" "commits since v0.0.1" "pre-push off: the count stays"
  assert_not_contains "$RUN_OUT" "Consider running" "…the suggestion is dropped"
  run_pre_push "$(push_line main)" DOC_SUPERPOWERS_ADVICE='x {action}'
  assert_contains "$RUN_OUT" "Consider running 'x release'" "pre-push template"
  teardown
}

test_advice_setting_claude_hooks() {
  echo "test: #24 the advice setting reaches the Claude hooks (gate, sync, summary)"
  hooked_fixture
  stage_stale_change
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')"
  assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "Consider running '/doc-superpowers update'" "gate default"
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_SUPERPOWERS_ADVICE=off
  assert_not_contains "$(out_field .hookSpecificOutput.additionalContext)" "/doc-superpowers" "gate off: no skill command"
  assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "docs/architecture.md" "…the report stays"
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_SUPERPOWERS_ADVICE='/team-docs {action}'
  assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "Consider running '/team-docs update'" "gate template"
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_SUPERPOWERS_ADVICE=off DOC_SUPERPOWERS_STRICT=1
  assert_eq "2" "$RUN_RC" "gate STRICT: blocked"
  assert_not_contains "$RUN_ERR" "/doc-superpowers" "gate STRICT off: no skill command"
  assert_contains "$RUN_ERR" "update the docs, then doc-tools.sh update-index <doc>" "…the instruction stays"
  # The defer note names the git tier's install command.
  rm -f .git/hooks/pre-commit
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -am x')" DOC_SUPERPOWERS_ADVICE='/team-docs {action}'
  assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "(install the git tier: /team-docs hooks install --git)" "gate defer note: the template"
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -am x')" DOC_SUPERPOWERS_ADVICE=off
  assert_not_contains "$(out_field .hookSpecificOutput.additionalContext)" "install the git tier" "gate defer note off: dropped"
  DOC_SUPERPOWERS_SKIP=1 git commit -qm code
  mkdir -p .claude/doc-superpowers
  printf 'advice = off\n' > .claude/doc-superpowers/hooks.conf
  run_claude_hook PostToolUse post-commit-sync "$(posttool_json 'git commit -m code')"
  assert_not_contains "$(out_field .hookSpecificOutput.additionalContext)" "/doc-superpowers" "post-commit-sync, hooks.conf off: no skill command"
  assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "Refresh stale documentation, then doc-tools.sh update-index <doc>" "…the instruction stays"
  printf 'advice = /team-docs {action}\n' > .claude/doc-superpowers/hooks.conf
  run_claude_hook PostToolUse post-commit-sync "$(posttool_json 'git commit -m code')"
  assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "Run '/team-docs update' to refresh" "post-commit-sync: hooks.conf's template"
  echo "again" > src/index.js
  run_claude_hook Stop session-summary "$STOP_JSON"
  assert_contains "$(out_field .systemMessage)" "Update them (/team-docs update)" "session-summary: the template"
  run_claude_hook Stop session-summary "$STOP_JSON" DOC_SUPERPOWERS_ADVICE=off
  assert_contains "$(out_field .systemMessage)" "Update them, then doc-tools.sh update-index <doc>" "session-summary off"
  assert_not_contains "$(out_field .systemMessage)" "/doc-superpowers" "…no skill command"
  rm -f .claude/doc-superpowers/hooks.conf
  teardown
}

# The two honest ways on from a stale doc: edit it, then update-index; or,
# having read it against its code, record why it is still true. A bare
# update-index re-verify is never offered as the whole fix.
HOOK_STILL_TRUE='a doc you read and found still true: doc-tools.sh update-index <doc> --unchanged-because "<why>"'

# assert_two_routes <text> <label>
assert_two_routes() {
  assert_contains "$1" "then doc-tools.sh update-index <doc>;" "$2: edit the doc, then update-index"
  assert_contains "$1" "$HOOK_STILL_TRUE" "$2: or record why it is still true"
  assert_contains "$1" "--unchanged-because" "$2: names --unchanged-because"
  assert_contains "$1" "still true" "$2: says still true"
  assert_not_contains "$1" "update-index <doc>)" "$2: no bare re-verify"
  assert_not_contains "$1" "re-verify" "$2: no re-verify wording"
}

test_hook_messages_offer_two_routes() {
  echo "test: the four stale-doc messages offer an edit or --unchanged-because, never a bare re-verify"
  hooked_fixture
  stage_stale_change
  local msg
  msg=$(harness_mktemp msg)
  : > "$msg"
  run_hooked -- "$BASH_BIN" .git/hooks/prepare-commit-msg "$msg"
  assert_contains "$(cat "$msg")" "Update them with /doc-superpowers update, then" "prepare-commit-msg: the advice stays"
  assert_two_routes "$(cat "$msg")" "prepare-commit-msg"
  : > "$msg"
  run_hooked DOC_SUPERPOWERS_ADVICE=off -- "$BASH_BIN" .git/hooks/prepare-commit-msg "$msg"
  assert_two_routes "$(cat "$msg")" "prepare-commit-msg, advice off"
  run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m x')" DOC_SUPERPOWERS_STRICT=1
  assert_eq "2" "$RUN_RC" "pre-commit-gate STRICT: blocked"
  assert_contains "$RUN_ERR" "Commit blocked by DOC_SUPERPOWERS_STRICT=1: update the docs ('/doc-superpowers update'), then" "pre-commit-gate STRICT: the anchor and advice stay"
  assert_contains "$RUN_ERR" "or set DOC_SUPERPOWERS_SKIP=1 to bypass." "pre-commit-gate STRICT: the bypass stays"
  assert_two_routes "$RUN_ERR" "pre-commit-gate STRICT"
  DOC_SUPERPOWERS_SKIP=1 git commit -qm code
  run_claude_hook PostToolUse post-commit-sync "$(posttool_json 'git commit -m code')"
  assert_contains "$(out_field .hookSpecificOutput.additionalContext)" "Run '/doc-superpowers update' to refresh stale documentation, then" "post-commit-sync: the advice stays"
  assert_two_routes "$(out_field .hookSpecificOutput.additionalContext)" "post-commit-sync"
  run_claude_hook PostToolUse post-commit-sync "$(posttool_json 'git commit -m code')" DOC_SUPERPOWERS_ADVICE=off
  assert_two_routes "$(out_field .hookSpecificOutput.additionalContext)" "post-commit-sync, advice off"
  echo "again" > src/index.js
  run_claude_hook Stop session-summary "$STOP_JSON"
  assert_contains "$(out_field .systemMessage)" "are not re-verified" "session-summary: the report line stays"
  assert_contains "$(out_field .systemMessage)" "Update them (/doc-superpowers update), then" "session-summary: the advice stays"
  assert_contains "$(out_field .systemMessage)" "$HOOK_STILL_TRUE" "session-summary: or record why it is still true"
  assert_contains "$(out_field .systemMessage)" "then doc-tools.sh update-index <doc>;" "session-summary: edit the doc, then update-index"
  assert_not_contains "$(out_field .systemMessage)" "update-index <doc>)" "session-summary: no bare re-verify"
  run_claude_hook Stop session-summary "$STOP_JSON" DOC_SUPERPOWERS_ADVICE=off
  assert_contains "$(out_field .systemMessage)" "Update them, then doc-tools.sh update-index <doc>; $HOOK_STILL_TRUE" "session-summary, advice off"
  teardown
}

echo ""
echo "=== install --git --merge-driver-only, status --json (#20); hook budgets and advice (#24) ==="
test_driver_only_install_uninstall
test_driver_only_missing_driver
test_driver_only_flag_rules
test_driver_only_ignores_foreign_hooks_path
test_status_json_states
test_status_json_ci
test_hook_settings_region_shared
test_git_pre_commit_budget
test_git_hook_budget_clamp
test_git_hook_signal_kills_check
test_git_post_merge_and_checkout_budget
test_git_prepare_commit_msg_budget
test_git_pre_commit_scopes_added_entries
test_advice_setting_git_hooks
test_advice_setting_claude_hooks
test_hook_messages_offer_two_routes

# --- setup: the catalog, the model, the probe, --list (#51) -------------------
#
# setup runs as a user runs it: through the dispatcher, shimmed, so that it and
# every sub-script it starts with "$BASH" run under $BASH_BIN.
SETUP="$(bash_bin_shim "$SCRIPT_DIR/doc-superpowers")"
SETUP_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# run_setup [VAR=value ...] -- <args...>: run `doc-superpowers setup <args>`
# from the cwd, with PATH="$REAL_PATH" ($SETUP_PATH instead when set: the
# safety stubs, safety_stubs_on; a VAR=value pair adds to or overrides the
# environment) and stdin from $RUN_STDIN. The dispatcher is $SETUP, or
# $SETUP_CMD when set (one reached through a plugin-cache path). Sets RUN_RC,
# RUN_OUT (stdout) and RUN_ERR (stderr), like run_hooked.
run_setup() {
  local errf envs=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    envs+=("$1")
    shift
  done
  [ "$#" -gt 0 ] && shift
  errf=$(harness_mktemp setup.err)
  RUN_RC=0
  RUN_OUT=$(env PATH="${SETUP_PATH:-$REAL_PATH}" ${envs[@]+"${envs[@]}"} "${SETUP_CMD:-$SETUP}" setup "$@" <"$RUN_STDIN" 2>"$errf") || RUN_RC=$?
  RUN_ERR=$(cat "$errf")
  rm -f "$errf"
}

# The value --list gave <id> in $RUN_OUT (the text after "<id>=" in field 1).
list_val() {
  awk -F'\t' -v id="$1" 'index($1, id "=") == 1 { print substr($1, length(id) + 2); exit }' <<<"$RUN_OUT"
}

# Field <n> (1-based, tab-separated) of <id>'s --list line in $RUN_OUT.
list_field() {
  awk -F'\t' -v id="$1" -v n="$2" 'index($1, id "=") == 1 { print $n; exit }' <<<"$RUN_OUT"
}

# Every path under the fixture ($TEST_DIR: the work tree, .git minus its index,
# HOME and XDG_CONFIG_HOME), each file with its hash, each link with its
# target: equal before and after means nothing was written.
setup_snapshot() {
  local f
  find "$TEST_DIR" -path "$TEST_DIR/.git/index" -prune -o -print | LC_ALL=C sort | while IFS= read -r f; do
    if [ -L "$f" ]; then
      printf 'L %s -> %s\n' "$f" "$(readlink "$f")"
    elif [ -f "$f" ]; then
      printf 'F %s %s\n' "$f" "$(hash_file "$f")"
    else
      printf 'D %s\n' "$f"
    fi
  done
}

# setup_lib <snippet>: run <snippet> under $BASH_BIN (PATH="$REAL_PATH", or
# $SETUP_PATH when set: the safety stubs; set -euo pipefail, cwd
# the fixture) with setup's libraries sourced and the catalog loaded, as
# setup.sh does. Sets SL_RC and SL_OUT (stdout and stderr).
setup_lib() {
  SL_RC=0
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  SL_OUT=$(PATH="${SETUP_PATH:-$REAL_PATH}" "$BASH_BIN" -c 'set -euo pipefail
    ROOT="$1"
    source "$ROOT/scripts/setup/lib-model.sh"
    source "$ROOT/scripts/setup/lib-probe.sh"
    model_load_catalog "$ROOT/scripts/setup/catalog.json"
    eval "$2"' _ "$SETUP_ROOT" "$1" 2>&1) || SL_RC=$?
}

test_setup_catalog() {
  echo "test: #51 setup's catalog: the 15 items of the shared table, in order, with their groups, kinds, options, defaults, scopes and per-user flags; ci.workflows is install.sh's 11 workflows in its order; every item says its scope, whether it blocks a commit and whether it reaches the network, and how to undo it"
  local cat="$SETUP_ROOT/scripts/setup/catalog.json" got want wf_help id
  assert_true "catalog.json is one JSON object" jq -e 'type == "object"' "$cat"
  got=$(jq -r '[.items[].id] | join(" ")' "$cat" 2>/dev/null || true)
  assert_eq "harness search search.model search.cache git claude ci.workflows ci.base_branch ci.cron ci.strict ledger ledger.git ledger.claude claims bin" \
    "$got" "the 15 ids, in the shared table's order"
  got=$(jq -r '.groups | join("|")' "$cat" 2>/dev/null || true)
  assert_eq "Harness|doc-search|Git hooks|Claude hooks|CI workflows|Work ledger|Spec claims|Terminal command" "$got" "the 8 groups, in order"
  got=$(jq -r '.items[] | [.id, .group, .kind, .default, .scope, (.per_user | tostring), (.requires // "-")] | join(" | ")' "$cat" 2>/dev/null || true)
  want="harness | Harness | multi | claude-code | team | false | -
search | doc-search | toggle | off | team | false | -
search.model | doc-search | choice | static | team | false | search=on
search.cache | doc-search | value | host | local | false | search=on
git | Git hooks | choice | hooks | mixed | true | -
claude | Claude hooks | toggle | on | local | true | -
ci.workflows | CI workflows | multi | none | team | false | -
ci.base_branch | CI workflows | value | main | team | false | ci.workflows=doc-freshness-pr,doc-freshness-schedule
ci.cron | CI workflows | value | 0 9 * * 1 | team | false | ci.workflows=doc-freshness-pr,doc-freshness-schedule
ci.strict | CI workflows | toggle | off | team | false | ci.workflows=doc-freshness-pr,doc-freshness-schedule
ledger | Work ledger | toggle | off | team | false | -
ledger.git | Work ledger | toggle | off | local | true | ledger=on
ledger.claude | Work ledger | toggle | off | local | true | ledger=on
claims | Spec claims | toggle | off | team | false | -
bin | Terminal command | toggle | off | outside | false | -"
  assert_eq "$want" "$got" "id | group | kind | default | scope | per_user | requires, per item"
  got=$(jq -r '.items[] | select(.kind != "value") | "\(.id): \(.options | join(","))"' "$cat" 2>/dev/null || true)
  wf_help=$(PATH="$REAL_PATH" "$BASH_BIN" "$HOOKS_DIR/install.sh" help \
    | awk '/^Workflows \(--workflows= names\):/ { f = 1; next } f && /^    [a-z]/ { printf "%s%s", s, $1; s = "," }')
  want="harness: claude-code,codex,cursor,opencode,gemini
search: on,off
search.model: static,gte
git: hooks,merge-driver,off
claude: on,off
ci.workflows: $wf_help
ci.strict: on,off
ledger: on,off
ledger.git: on,off
ledger.claude: on,off
claims: on,off
bin: on,off"
  assert_eq "$want" "$got" "the options of every toggle, choice and multi (ci.workflows: install.sh help's list)"
  assert_eq "11" "$(tr ',' '\n' <<<"$wf_help" | grep -c .)" "install.sh lists 11 workflows"
  for id in $(jq -r '.items[].id' "$cat" 2>/dev/null); do
    got=$(jq -r --arg id "$id" '.items[] | select(.id == $id) | .details' "$cat")
    case "$(jq -r --arg id "$id" '.items[] | select(.id == $id) | .scope' "$cat")" in
      team) assert_contains "$got" "committed for the team" "$id: details say its scope" ;;
      local) assert_contains "$got" "local to you" "$id: details say its scope" ;;
      mixed)
        assert_contains "$got" "committed for the team" "$id: details say its team part"
        assert_contains "$got" "local to you" "$id: details say its local part"
        ;;
      outside) assert_contains "$got" "outside the repository" "$id: details say its scope" ;;
    esac
    assert_true "$id: details say whether it can block a commit" grep -qiE 'block' <<<"$got"
    assert_true "$id: details say whether it can reach the network" grep -qiE 'network' <<<"$got"
    got=$(jq -r --arg id "$id" '.items[] | select(.id == $id) | .undo' "$cat")
    assert_true "$id: undo is a command ($got)" grep -qE '^(doc-superpowers |git rm )' <<<"$got"
    got=$(jq -r --arg id "$id" '.items[] | select(.id == $id) | .label' "$cat")
    assert_eq "$got" "$(printf '%s' "$got" | tr -d '\t\n')" "$id: a label without a tab or a newline"
    assert_true "$id: a label" test -n "$got"
  done
  got=$(jq -r '[.items[] | select(.id == "ci.workflows") | .option_details | keys_unsorted[]] | join(",")' "$cat" 2>/dev/null || true)
  assert_eq "$wf_help" "$got" "ci.workflows: a consent row per workflow, in order"
  got=$(jq -r '.items[] | select(.id == "ci.workflows") | .option_details["doc-review-pr"]' "$cat" 2>/dev/null || true)
  assert_contains "$got" "pull-requests + issues: write" "doc-review-pr's row: its permissions (references/hooks.md, Consent before --ci)"
  got=$(jq -r '.items[] | select(.id == "harness") | .details' "$cat" 2>/dev/null || true)
  assert_contains "$got" "claude-code stays on while doc-search is on" "harness: the Claude Code lock is explained"
  assert_eq "doc-superpowers hooks uninstall --claude" "$(jq -r '.items[] | select(.id == "claude") | .undo' "$cat")" "claude: the exact undo command"
}

test_setup_model() {
  echo "test: #51 the model: the catalog in bash 3.2 arrays; model_set validates, normalises a CSV to catalog order, applies requires (a child turns its parent on, a parent turned off resets its children), keeps claude-code while doc-search is on, and refuses a disabled item"
  setup
  setup_lib '
    echo "n=$CAT_N groups=${#GROUPS[@]}:${GROUPS[0]}:${GROUPS[7]}"
    echo "lens=${#CAT_ID[@]} ${#CAT_GROUP[@]} ${#CAT_KIND[@]} ${#CAT_OPTIONS[@]} ${#CAT_DEFAULT[@]} ${#CAT_SCOPE[@]} ${#CAT_PERUSER[@]} ${#CAT_LABEL[@]} ${#CAT_DETAILS[@]} ${#CAT_UNDO[@]} ${#CAT_WRITES[@]} ${#CAT_REQUIRES[@]} ${#DISABLED[@]} ${#HINT[@]}"
    echo "git: ${CAT_KIND[4]} ${CAT_OPTIONS[4]} ${CAT_SCOPE[4]} ${CAT_PERUSER[4]}"
    case "${CAT_DETAILS[6]}" in *"
doc-review-pr: "*) echo "ci details: one line per workflow" ;; esac
    probe_run
    model_base_init
    echo "base: $(model_get git) $(model_get harness) $(model_get search)"
    model_changed search && echo "changed early" || echo "unchanged: search"
    model_set search.model gte; echo "a: $(model_get search)/$(model_get search.model)"
    model_changed search && echo "changed: search"
    model_set search off; echo "b: $(model_get search)/$(model_get search.model)"
    model_set harness "gemini, codex,claude-code,codex"; echo "c: $(model_get harness)"
    model_set harness ""; echo "d: $(model_get harness)"
    model_set search on; echo "e: $(model_get harness)"
    model_set harness codex || echo "f: refused: $MODEL_ERROR"
    echo "g: $(model_get harness)"
    model_set harness codex,claude-code; echo "g2: $(model_get harness)"
    model_set ci.cron "0 1 * * *"; echo "h: $(model_get ci.workflows) / $(model_get ci.cron)"
    model_set ci.workflows none; echo "i: $(model_get ci.cron)"
    model_set ledger.git off; model_set ci.strict off; echo "k0: $(model_get ledger) $(model_get ci.workflows)"
    model_set ci.workflows doc-review-pr,doc-freshness-pr; echo "p: $(model_get ci.workflows)"
    model_set ledger.claude on; echo "k: $(model_get ledger)/$(model_get ledger.claude)"
    model_set git bogus || echo "l: $MODEL_ERROR"
    model_set ci.base_branch "two words" || echo "l2: $MODEL_ERROR"
    model_set search.cache /abs/cache; echo "l3: $(model_get search.cache)"
    model_check git "hooks,merge-driver" || echo "q1: refused"
    _model_csv_has "on,off" "on,off" || echo "q2: not a run of options"
    _model_csv_has "on,off" "" || echo "q3: not an empty name"
    model_idx nosuch || echo "m: no index"
    echo "n: $(model_idx harness) $(model_idx bin)"
    DISABLED[$(model_idx claims)]="a test reason"
    model_set claims on || echo "o: $MODEL_ERROR"
    model_set claims off && echo "o2: off is not forcing it"'
  assert_eq "0" "$SL_RC" "the snippet ran (output: $(head -c 400 <<<"$SL_OUT"))"
  assert_contains "$SL_OUT" "n=15 groups=8:Harness:Terminal command" "CAT_N = 15; GROUPS in order"
  assert_contains "$SL_OUT" "lens=15 15 15 15 15 15 15 15 15 15 15 15 15 15" "every CAT_* array, DISABLED and HINT hold CAT_N entries"
  assert_contains "$SL_OUT" "git: choice hooks,merge-driver,off mixed 1" "git: kind, options CSV, scope, per-user"
  assert_contains "$SL_OUT" "ci details: one line per workflow" "ci.workflows' details carry its consent rows"
  assert_contains "$SL_OUT" "base: hooks claude-code off" "the base of a fresh repository: the defaults"
  assert_contains "$SL_OUT" "unchanged: search" "model_changed: not changed before a set"
  assert_contains "$SL_OUT" "a: on/gte" "search.model=gte turns search on (requires)"
  assert_contains "$SL_OUT" "changed: search" "model_changed: SEL differs from BASE"
  assert_contains "$SL_OUT" "b: off/static" "search=off resets search.model to its default"
  assert_contains "$SL_OUT" "c: claude-code,codex,gemini" "a CSV is trimmed, de-duplicated and put in catalog order"
  assert_contains "$SL_OUT" "d: none" "an empty CSV is none"
  assert_contains "$SL_OUT" "e: claude-code" "search=on puts claude-code in the harnesses"
  assert_contains "$SL_OUT" "f: refused: " "a harness set without claude-code while search is on is refused"
  assert_contains "$SL_OUT" "install --search" "…and MODEL_ERROR says why"
  assert_contains "$SL_OUT" "g: claude-code" "…and the selection is unchanged"
  assert_contains "$SL_OUT" "g2: claude-code,codex" "with claude-code kept it is accepted"
  assert_contains "$SL_OUT" "h: doc-freshness-pr,doc-freshness-schedule / 0 1 * * *" "ci.cron turns CI on, with install.sh's default workflows"
  assert_contains "$SL_OUT" "i: 0 9 * * 1" "ci.workflows=none resets ci.cron"
  assert_contains "$SL_OUT" "p: doc-freshness-pr,doc-review-pr" "ci.workflows in catalog order"
  assert_contains "$SL_OUT" "k0: off none" "a child set off (ledger.git=off, ci.strict=off) leaves its parent off"
  assert_contains "$SL_OUT" "k: on/on" "ledger.claude=on turns ledger on"
  assert_true "git=bogus is refused, naming the item and the value" grep -qE '^l: .*git.*bogus' <<<"$SL_OUT"
  assert_true "ci.base_branch='two words' is refused" grep -qE '^l2: .*ci\.base_branch' <<<"$SL_OUT"
  assert_contains "$SL_OUT" "l3: /abs/cache" "search.cache takes an absolute path"
  assert_contains "$SL_OUT" "q1: refused" "model_check: two choice options joined by a comma are not a value"
  assert_contains "$SL_OUT" "q2: not a run of options" "_model_csv_has: a name holding a comma is never a member"
  assert_contains "$SL_OUT" "q3: not an empty name" "_model_csv_has: an empty name is never a member"
  assert_contains "$SL_OUT" "m: no index" "model_idx returns 1 for an unknown id"
  assert_contains "$SL_OUT" "n: 0 14" "model_idx: harness 0, bin 14"
  assert_contains "$SL_OUT" "o: claims: a test reason" "a disabled item is refused with its reason"
  assert_contains "$SL_OUT" "o2: off is not forcing it" "…but setting it off is not forcing it"
  teardown
}

test_setup_list_defaults() {
  echo "test: #51 setup --list in a fresh repository: the fixed defaults (merge driver + 5 hooks, 3 Claude hooks, claude-code; nothing else), one line per item (<id>=<value>, scope, label, options, disabled reason, hint), exit 0, nothing written"
  setup
  local before after kv
  before=$(setup_snapshot)
  run_setup -- --list
  assert_eq "0" "$RUN_RC" "exit 0 (stderr: $RUN_ERR)"
  assert_eq "" "$RUN_ERR" "nothing on stderr"
  for kv in git=hooks claude=on harness=claude-code search=off ci.workflows=none ledger=off claims=off bin=off \
    search.model=static search.cache=host ci.base_branch=main "ci.cron=0 9 * * 1" ci.strict=off ledger.git=off ledger.claude=off; do
    assert_eq "${kv#*=}" "$(list_val "${kv%%=*}")" "--list: $kv"
  done
  assert_eq "15" "$(grep -c . <<<"$RUN_OUT")" "one line per item"
  assert_eq "" "$(awk -F'\t' 'NF != 6' <<<"$RUN_OUT")" "every line has 6 tab-separated fields"
  assert_eq "mixed|hooks,merge-driver,off|" "$(list_field git 2)|$(list_field git 4)|$(list_field git 5)" "git: scope, options, no disabled reason"
  assert_eq "team|claude-code,codex,cursor,opencode,gemini" "$(list_field harness 2)|$(list_field harness 4)" "harness: scope, options"
  assert_eq "outside" "$(list_field bin 2)" "bin: outside the repository"
  assert_eq "local" "$(list_field search.cache 2)" "search.cache: local"
  assert_true "harness has a label" test -n "$(list_field harness 3)"
  assert_eq "" "$(git status --porcelain)" "git status --porcelain is empty"
  after=$(setup_snapshot)
  assert_eq "$before" "$after" "no file under the work tree, .git or HOME changed"
  teardown
}

test_setup_list_installed_union() {
  echo "test: #51 with no record, the base is the defaults plus what is already installed (a default run must never remove anything)"
  setup
  inst install --ci
  assert_eq "0" "$IRC" "install --ci (output: $IOUT)"
  run_setup -- --list
  assert_eq "0" "$RUN_RC" "exit 0 (stderr: $RUN_ERR)"
  assert_eq "doc-freshness-pr,doc-freshness-schedule" "$(list_val ci.workflows)" "the installed workflows are ticked"
  assert_eq "hooks|on|claude-code" "$(list_val git)|$(list_val claude)|$(list_val harness)" "the defaults stay ticked"
  inst install --git --merge-driver-only
  run_setup -- --list
  assert_eq "hooks" "$(list_val git)" "merge driver installed: git stays hooks (hooks includes the driver)"
  inst install --ci --ci-strict --cron '0 3 * * 2' --base-branch develop
  run_setup -- --list
  assert_eq "on|0 3 * * 2|develop" "$(list_val ci.strict)|$(list_val ci.cron)|$(list_val ci.base_branch)" "the recorded CI choices"
  mkdir -p docs/search docs/ledger docs/spec-claims
  echo '{"docs":{"model":"transformer:gte-modernbert-base"}}' > docs/search/config.json
  echo '{}' > docs/ledger/config.json
  run_setup -- --list
  assert_eq "on|gte|on|on" "$(list_val search)|$(list_val search.model)|$(list_val ledger)|$(list_val claims)" \
    "the switches on disk: docs/search/config.json (and its model), docs/ledger/config.json, docs/spec-claims/"
  teardown
}

test_setup_list_record_base() {
  echo "test: #51 with a team record, the base is the record (team part, then this user's local overrides), not defaults plus installed"
  setup
  inst install --claude
  mkdir -p .claude/doc-superpowers
  printf '%s\n' '{"schema_version":2,"setup":{"format":1,"harnesses":["codex","claude-code"],"git":"merge-driver","claude":false,"search":{"model":"transformer:gte-modernbert-base"},"ledger":{"git":true,"claude":false},"claims":true}}' \
    > .claude/doc-superpowers/installed.json
  host_stubs Darwin arm64 14.5
  run_setup -- --list
  assert_eq "0" "$RUN_RC" "exit 0 (stderr: $RUN_ERR)"
  assert_eq "claude-code,codex|merge-driver|off|on|gte|host|on|on|off|on" \
    "$(list_val harness)|$(list_val git)|$(list_val claude)|$(list_val search)|$(list_val search.model)|$(list_val search.cache)|$(list_val ledger)|$(list_val ledger.git)|$(list_val ledger.claude)|$(list_val claims)" \
    "the record's values (claude=off although the Claude tier is installed)"
  printf '%s\n' '{"format":1,"overrides":{"claude":true,"git":"hooks","ledger.claude":true},"search":{"cache":"/abs/my cache"}}' \
    > .claude/doc-superpowers/installed.local.json
  run_setup -- --list
  assert_eq "on|hooks|on|/abs/my cache" "$(list_val claude)|$(list_val git)|$(list_val ledger.claude)|$(list_val search.cache)" \
    "the local overrides win, and the local cache path"
  printf '%s\n' '{"schema_version":2,"setup":{"format":1,"harnesses":["codex"],"git":"hooks","claude":true,"search":{"model":"static"},"ledger":null,"claims":false}}' \
    > .claude/doc-superpowers/installed.json
  run_setup -- --list
  assert_eq "claude-code,codex" "$(list_val harness)" "a record with doc-search on and no claude-code: the base keeps claude-code (install --search registers it)"
  SETUP_PATH=""
  teardown
}

test_setup_set_validation() {
  echo "test: #51 setup --set: values checked against the item's kind and options (exit 3 naming the item and the value), requires applied; flags of later tasks exit 3"
  setup
  local spec f
  host_stubs Darwin arm64 14.5
  run_setup -- --list --set search.model=gte
  assert_eq "0" "$RUN_RC" "--set search.model=gte: exit 0 (stderr: $RUN_ERR)"
  assert_eq "on|gte" "$(list_val search)|$(list_val search.model)" "search.model=gte turns search on"
  SETUP_PATH=""
  run_setup -- --list --set=harness=gemini,claude-code --set git=merge-driver
  assert_eq "claude-code,gemini|merge-driver" "$(list_val harness)|$(list_val git)" "--set=<id>=<value>, repeatable; a CSV in catalog order"
  for spec in "nosuch=1" "git=bogus" "ci.cron=1 2" "search.cache=relative/path" "ci.base_branch=a..b" "search=maybe" "ci.workflows=doc-nosuch" \
    "search=on,off" "git=merge-driver,off" "claude=on,off" "ci.strict=on,off" "search.model=static,gte" \
    "harness=claude" "harness=code" "ci.workflows=doc-freshness" "ci.workflows=pr"; do
    run_setup -- --list --set "$spec"
    assert_eq "3" "$RUN_RC" "--set '$spec': exit 3"
    assert_contains "$RUN_ERR" "${spec%%=*}" "--set '$spec': stderr names the item"
    assert_contains "$RUN_ERR" "${spec#*=}" "--set '$spec': stderr names the value"
    assert_eq "" "$RUN_OUT" "--set '$spec': nothing on stdout"
  done
  run_setup -- --list --set novalue
  assert_eq "3" "$RUN_RC" "--set without = : exit 3"
  run_setup -- --list --set
  assert_eq "3" "$RUN_RC" "--set without an argument: exit 3"
  run_setup -- --list --bogus
  assert_eq "3" "$RUN_RC" "an unknown flag: exit 3"
  assert_contains "$RUN_ERR" "--bogus" "…named"
  run_setup -- --list --set search=on --set harness=codex
  assert_eq "1" "$RUN_RC" "harness without claude-code while doc-search is on: refused (exit 1)"
  assert_contains "$RUN_ERR" "claude-code" "…saying why"
  # --build and --for-team are the non-interactive answers: the interactive UI
  # asks both questions itself.
  for f in --build --for-team; do
    run_setup -- "$f"
    assert_eq "3" "$RUN_RC" "$f with no mode (the interactive UI): exit 3"
    assert_contains "$RUN_ERR" "setup: $f " "$f: named"
    assert_contains "$RUN_ERR" "the interactive UI asks" "$f: …saying the UI asks"
  done
  run_setup -- --link-bin --no-link-bin
  assert_eq "3" "$RUN_RC" "--link-bin with --no-link-bin: exit 3"
  local before
  before=$(setup_snapshot)
  for f in "" --plain --link-bin --no-link-bin; do
    run_setup -- ${f:+"$f"}
    assert_eq "0" "$RUN_RC" "interactive${f:+ $f}, no input: exit 0 (stderr: $RUN_ERR)"
    assert_not_contains "$RUN_ERR" "not implemented yet" "interactive${f:+ $f}: implemented"
    assert_contains "$RUN_OUT" "nothing was written" "interactive${f:+ $f}, no input: quits, nothing written"
  done
  assert_eq "$before" "$(setup_snapshot)" "…and nothing was"
  teardown
}

test_setup_outside_repo() {
  echo "test: #51 setup outside a git work tree exits 1 with one line"
  local d
  d=$(harness_mktemp_d norepo)
  cd "$d"
  run_setup GIT_CEILING_DIRECTORIES="$SUITE_TMP" -- --list
  assert_eq "1" "$RUN_RC" "exit 1"
  assert_contains "$RUN_ERR" "not a git repository" "stderr says so"
  assert_eq "1" "$(grep -c . <<<"$RUN_ERR")" "one line"
  assert_eq "" "$RUN_OUT" "nothing on stdout"
  assert_eq "" "$(ls -A "$d")" "nothing written"
  cd "$SUITE_TMP"
}

test_setup_subdir() {
  echo "test: #51 setup acts on the repository top from a subdirectory, and on a linked worktree's own top"
  setup
  local top sub wt
  inst install --ci
  run_setup -- --list
  top="$RUN_OUT"
  cd src
  run_setup -- --list
  sub="$RUN_OUT"
  cd "$TEST_DIR"
  assert_eq "0" "$RUN_RC" "from src/: exit 0 (stderr: $RUN_ERR)"
  assert_eq "$top" "$sub" "from src/, --list is the top's"
  wt="$(harness_mktemp_d wt)/tree"
  git worktree add -q -b wt-branch "$wt"
  mkdir -p "$wt/docs/search"
  echo '{}' > "$wt/docs/search/config.json"
  cd "$wt/docs"
  run_setup -- --list
  assert_eq "on" "$(list_val search)" "in the linked worktree: its own docs/search/config.json"
  cd "$TEST_DIR"
  run_setup -- --list
  assert_eq "off" "$(list_val search)" "in the main worktree: not that one"
  git worktree remove --force "$wt"
  teardown
}

test_setup_refuses_bad_record() {
  echo "test: #51 a record setup cannot use (refused by state.sh, a .setup it cannot read, a local record that is not JSON) makes setup refuse with the reason (exit 1), writing nothing"
  setup
  local before rec=.claude/doc-superpowers/installed.json
  mkdir -p .claude/doc-superpowers
  echo '{"schema_version":3}' > "$rec"
  before=$(setup_snapshot)
  run_setup -- --list
  assert_eq "1" "$RUN_RC" "schema_version 3: exit 1"
  assert_contains "$RUN_ERR" "newer doc-superpowers installer" "…with state.sh's reason"
  assert_contains "$RUN_ERR" "$rec" "…naming the file"
  assert_eq "" "$RUN_OUT" "…nothing on stdout"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  echo 'not json {' > "$rec"
  run_setup -- --list
  assert_eq "1" "$RUN_RC" "not JSON: exit 1"
  echo '{"schema_version":2,"setup":{"format":2}}' > "$rec"
  run_setup -- --list
  assert_eq "1" "$RUN_RC" ".setup.format 2: exit 1"
  assert_contains "$RUN_ERR" "newer" "…a newer setup wrote it"
  echo '{"schema_version":2,"setup":"yes"}' > "$rec"
  run_setup -- --list
  assert_eq "1" "$RUN_RC" ".setup not an object: exit 1"
  echo '{"schema_version":2,"setup":{"format":1,"git":"bogus"}}' > "$rec"
  run_setup -- --list
  assert_eq "1" "$RUN_RC" ".setup.git bogus: exit 1"
  assert_contains "$RUN_ERR" "bogus" "…naming the value"
  echo '{"schema_version":2,"setup":{"format":1,"git":"merge-driver,off"}}' > "$rec"
  run_setup -- --list
  assert_eq "1" "$RUN_RC" ".setup.git \"merge-driver,off\" (two options joined): exit 1"
  assert_contains "$RUN_ERR" "installed.json" "…naming the record"
  assert_contains "$RUN_ERR" "merge-driver,off" "…and the value"
  assert_eq "" "$RUN_OUT" "…nothing listed"
  echo '{"schema_version":2,"setup":{"format":1,"claude":true,"harnesses":["claude-code,codex"]}}' > "$rec"
  run_setup -- --list
  assert_eq "1" "$RUN_RC" ".setup.harnesses holding \"claude-code,codex\" as one name: exit 1"
  assert_contains "$RUN_ERR" "installed.json" "…naming the record"
  rm -f "$rec"
  echo '{"format":1,"overrides":{"git":"hooks,merge-driver"}}' > .claude/doc-superpowers/installed.local.json
  run_setup -- --list
  assert_eq "1" "$RUN_RC" "a local override git \"hooks,merge-driver\": exit 1"
  assert_contains "$RUN_ERR" "installed.local.json" "…naming the local record"
  assert_contains "$RUN_ERR" "hooks,merge-driver" "…and the value"
  rm -f .claude/doc-superpowers/installed.local.json
  echo 'nope' > .claude/doc-superpowers/installed.local.json
  run_setup -- --list
  assert_eq "1" "$RUN_RC" "a local record that is not JSON: exit 1"
  assert_contains "$RUN_ERR" "installed.local.json" "…naming it"
  echo '{"format":1,"search":{"cache":"relative"}}' > .claude/doc-superpowers/installed.local.json
  run_setup -- --list
  assert_eq "1" "$RUN_RC" "a local cache path that is not absolute: exit 1"
  teardown
}

test_setup_probe_states() {
  echo "test: #51 the probe: probe_installed (the value in the item's space) and probe_state (current | outdated | absent), from install.sh status --json and the files on disk"
  setup
  local ids="harness search search.model git claude ci.workflows ci.strict ledger ledger.git ledger.claude claims bin"
  local snip='probe_run; echo "top=$TOP team=[$PROBE_TEAM] local=[$PROBE_LOCAL] err=[$PROBE_RECORD_ERROR]"
    for id in '"$ids"'; do echo "$id=$(probe_installed "$id")/$(probe_state "$id")"; done'
  setup_lib "$snip"
  assert_eq "0" "$SL_RC" "probe ran (output: $(head -c 300 <<<"$SL_OUT"))"
  assert_contains "$SL_OUT" "top=$(pwd -P) team=[] local=[] err=[]" "TOP is the repository top; no record"
  assert_contains "$SL_OUT" "harness=none/absent" "fresh: harness"
  assert_contains "$SL_OUT" "search=off/absent" "fresh: search"
  assert_contains "$SL_OUT" "git=off/absent" "fresh: git"
  assert_contains "$SL_OUT" "claude=off/absent" "fresh: claude"
  assert_contains "$SL_OUT" "ci.workflows=none/absent" "fresh: ci.workflows"
  assert_contains "$SL_OUT" "ledger=off/absent" "fresh: ledger"
  assert_contains "$SL_OUT" "claims=off/absent" "fresh: claims"
  assert_contains "$SL_OUT" "bin=off/absent" "fresh: bin"
  inst install --git --merge-driver-only
  setup_lib "$snip"
  assert_contains "$SL_OUT" "git=merge-driver/current" "the merge driver alone: merge-driver, current"
  inst install --git
  setup_lib "$snip"
  assert_contains "$SL_OUT" "git=hooks/current" "the 5 hooks and the driver: hooks, current"
  echo "# edited" >> .git/hooks/post-merge
  setup_lib "$snip"
  assert_contains "$SL_OUT" "git=hooks/outdated" "an edited hook of ours: hooks, outdated"
  inst install --claude
  setup_lib "$snip"
  assert_contains "$SL_OUT" "claude=on/current" "the Claude tier: on, current"
  inst install --ci --ci-strict
  setup_lib "$snip"
  assert_contains "$SL_OUT" "ci.workflows=doc-freshness-pr,doc-freshness-schedule/current" "CI: the installed workflows"
  assert_contains "$SL_OUT" "ci.strict=on/current" "CI: the recorded strict choice"
  mkdir -p docs/search
  echo '{}' > docs/search/config.json
  setup_lib "$snip"
  assert_contains "$SL_OUT" "search=on/outdated" "the config without the launcher and entry: on, outdated"
  assert_contains "$SL_OUT" "search.model=static/" "an empty config: the static model"
  inst install --search
  setup_lib "$snip"
  assert_contains "$SL_OUT" "search=on/current" "install --search: on, current"
  assert_contains "$SL_OUT" "harness=claude-code/current" "…and the Claude Code entry is present"
  mkdir -p docs/ledger docs/spec-claims
  echo '{}' > docs/ledger/config.json
  setup_lib "$snip"
  assert_contains "$SL_OUT" "ledger=on/current" "docs/ledger/config.json: ledger on"
  assert_contains "$SL_OUT" "ledger.git=off/absent" "…its git set not installed"
  assert_contains "$SL_OUT" "claims=on/current" "docs/spec-claims/: claims on"
  inst install --ledger --ledger-claude
  setup_lib "$snip"
  assert_contains "$SL_OUT" "ledger.git=on/current" "install --ledger: on, current"
  assert_contains "$SL_OUT" "ledger.claude=on/current" "install --ledger-claude: on, current"
  mkdir -p "$HOME/.local/bin"
  printf '#!/bin/sh\n# doc-superpowers terminal shim v1\n' > "$HOME/.local/bin/doc-superpowers"
  setup_lib "$snip"
  assert_contains "$SL_OUT" "bin=on/current" "a shim with the marker on line 2: on"
  printf '#!/bin/sh\necho mine\n' > "$HOME/.local/bin/doc-superpowers"
  setup_lib "$snip"
  assert_contains "$SL_OUT" "bin=off/absent" "a file of the user's there: not ours"
  teardown
}

# --- setup: the plan and the review, --dry-run (#51) ---------------------------

# review_section <header>: the lines under <header> in $RUN_OUT (each indented
# two spaces), up to the next line that is not.
review_section() {
  awk -v h="$1" 'f && /^  / { print; next } f { exit } $0 == h { f = 1 }' <<<"$RUN_OUT"
}

# review_paths <header>: the path on each line under <header>: the text
# between the indent and the next two spaces.
review_paths() {
  review_section "$1" | sed -e 's/^  //' -e 's/  .*//'
}

# plan_ops [snippet] [after]: the plan setup builds for the fixture, after the
# base and <snippet> (model_set calls, PLAN_BUILD_REQUESTED=1, an export), one
# op per line with TAB shown as "|"; or, with <after>, what <after> prints
# once the plan is built. SL_RC and SL_OUT as setup_lib sets them.
plan_ops() {
  local after='if [ "${#PLAN[@]}" -gt 0 ]; then printf "%s\n" "${PLAN[@]}" | tr "\t" "|"; fi'
  [ -z "${2:-}" ] || after="$2"
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  setup_lib 'source "$ROOT/scripts/setup/lib-plan.sh"
    probe_run
    model_base_init
    '"${1:-}"'
    plan_build
    '"$after"
}

# The .setup a default run records.
SETUP_DEFAULT_RECORD='{"format":1,"harnesses":["claude-code"],"git":"hooks","claude":true,"search":null,"ledger":null,"claims":false}'

# The state a default run leaves: the git and Claude tiers installed, and a
# team record holding the defaults (<setup>, if given, replaces its .setup).
setup_applied_defaults() {
  inst install --git --claude
  mkdir -p .claude/doc-superpowers
  printf '{"schema_version":2,"setup":%s}\n' "${1:-$SETUP_DEFAULT_RECORD}" > .claude/doc-superpowers/installed.json
}

test_setup_model_is_on() {
  echo "test: #51 model_is_on <id>: 0 when the selection ticks the item (not off, not none; a value item always is), 1 when it does not, 2 for an unknown id"
  setup
  setup_lib 'probe_run
    model_base_init
    for id in git claude harness search ci.workflows ledger ci.cron search.cache; do
      if model_is_on "$id"; then echo "$id=on"; else echo "$id=off"; fi
    done
    model_set git off
    model_is_on git || echo "git-off=$?"
    model_set ci.workflows doc-review-pr
    model_is_on ci.workflows && echo "ci=on"
    model_is_on nosuch || echo "unknown=$?"'
  assert_eq "0" "$SL_RC" "the snippet ran (output: $(head -c 300 <<<"$SL_OUT"))"
  assert_contains "$SL_OUT" "git=on" "git=hooks: on"
  assert_contains "$SL_OUT" "claude=on" "claude=on: on"
  assert_contains "$SL_OUT" "harness=on" "harness=claude-code: on"
  assert_contains "$SL_OUT" "search=off" "search=off: off"
  assert_contains "$SL_OUT" "ci.workflows=off" "ci.workflows=none: off"
  assert_contains "$SL_OUT" "ledger=off" "ledger=off: off"
  assert_contains "$SL_OUT" "ci.cron=on" "a value item is always on"
  assert_contains "$SL_OUT" "search.cache=on" "…search.cache too"
  assert_contains "$SL_OUT" "git-off=1" "git=off: 1"
  assert_contains "$SL_OUT" "ci=on" "a workflow ticked: on"
  assert_contains "$SL_OUT" "unknown=2" "an unknown id: 2"
  teardown
}

test_setup_dry_run_defaults() {
  echo "test: #51 setup --dry-run in a fresh repository: the summary (one line per group), a blank line, then the review: the merge driver's block and the team record committed for the team, the git and Claude tiers local to you, no network, no download, and the git add line"
  setup
  local expect
  run_setup -- --dry-run
  assert_eq "0" "$RUN_RC" "exit 0 (stderr: $RUN_ERR)"
  assert_eq "" "$RUN_ERR" "nothing on stderr"
  expect='[x] Harness  claude-code
[ ] doc-search  off
[x] Git hooks  hooks + merge driver
[x] Claude hooks  on (3 hooks)
[ ] CI workflows  off
[ ] Work ledger  off
[ ] Spec claims  off
[ ] Terminal command  off'
  assert_eq "$expect" "$(head -n 8 <<<"$RUN_OUT")" "the summary: one line per group, in order"
  assert_eq "blank" "$(awk 'NR > 8 && /^$/ { print "blank"; exit } NR > 8 && !/^  hint: / { print "other: " $0; exit }' <<<"$RUN_OUT")" "after the group lines: the scan hints, then a blank line"
  assert_eq "Committed for the team:|Local to you:|Local to you (outside the repository):|Network:|Downloads:|Then commit:" \
    "$(grep -xE 'Committed for the team:|Local to you:|Local to you \(outside the repository\):|Network:|Downloads:|Then commit:' <<<"$RUN_OUT" | paste -s -d '|' -)" \
    "the six section headers, each once, in order"
  assert_eq ".gitattributes
.claude/doc-superpowers/installed.json" "$(review_paths 'Committed for the team:')" \
    "committed for the team: .gitattributes and .claude/doc-superpowers/installed.json"
  assert_eq "$(printf '%s\n' .claude/hooks/doc-superpowers/ .claude/settings.local.json .git/config .git/hooks/ .git/info/exclude | LC_ALL=C sort)" \
    "$(review_paths 'Local to you:' | LC_ALL=C sort)" \
    "local to you: .git/config, .git/hooks/, .git/info/exclude, .claude/settings.local.json, .claude/hooks/doc-superpowers/"
  assert_eq "  (nothing)" "$(review_section 'Local to you (outside the repository):')" "nothing outside the repository"
  assert_eq "  (nothing)" "$(review_section 'Network:')" "Network: (nothing)"
  assert_eq "  (nothing)" "$(review_section 'Downloads:')" "Downloads: (nothing)"
  assert_eq "  git add -- .gitattributes .claude/doc-superpowers/installed.json" "$(review_section 'Then commit:')" \
    "Then commit: one git add line with the team's paths"
  assert_not_contains "$RUN_OUT" "search-mcp.sh index" "no build"
  plan_ops
  assert_eq "0" "$SL_RC" "plan_build ran (output: $(head -c 300 <<<"$SL_OUT"))"
  assert_eq "git-install|hooks
claude-install
record-team" "$SL_OUT" "the plan: install --git, install --claude, the team record"
  plan_ops '' 'echo "$PLAN_TEAM_SETUP"; echo "team=$PLAN_TEAM_CHANGED local=$PLAN_LOCAL_CHANGED"'
  assert_eq "$SETUP_DEFAULT_RECORD
team=1 local=0" "$SL_OUT" "the team record it would write; no local record"
  teardown
}

test_setup_dry_run_writes_nothing() {
  echo "test: #51 setup --dry-run writes nothing, whatever the selection: the work tree, .git (minus its index), HOME and XDG_CONFIG_HOME are unchanged"
  setup
  local before
  # --build is planned only with a uv on the host: the stub stands in for one.
  safety_stubs_on
  host_stubs Darwin arm64 14.5
  before=$(setup_snapshot)
  run_setup -- --dry-run
  assert_eq "0" "$RUN_RC" "defaults: exit 0 (stderr: $RUN_ERR)"
  run_setup -- --dry-run --set search=on --set search.model=gte --set "search.cache=$TEST_DIR/my cache" \
    --set harness=claude-code,codex,gemini --set bin=on
  assert_eq "0" "$RUN_RC" "doc-search, gte, a cache path, harnesses, the terminal command: exit 0 (stderr: $RUN_ERR)"
  run_setup -- --dry-run --set search=on --build
  assert_eq "0" "$RUN_RC" "--build: exit 0 (stderr: $RUN_ERR)"
  run_setup -- --dry-run --set ci.workflows=doc-review-pr,doc-freshness-pr --set ci.strict=on
  assert_eq "0" "$RUN_RC" "CI: exit 0 (stderr: $RUN_ERR)"
  run_setup -- --dry-run --set ledger=on --set ledger.git=on --set ledger.claude=on --set claims=on
  assert_eq "0" "$RUN_RC" "the ledger and claims: exit 0 (stderr: $RUN_ERR)"
  assert_eq "$before" "$(setup_snapshot)" "a fresh repository: nothing written"
  assert_eq "" "$(git status --porcelain)" "git status --porcelain is empty"
  assert_true "no env hook written" test ! -e "$XDG_CONFIG_HOME/doc-search"
  assert_true "no ~/.local/bin written" test ! -e "$HOME/.local/bin"
  setup_applied_defaults
  before=$(setup_snapshot)
  run_setup -- --dry-run --set git=off --set claude=off --for-team
  assert_eq "0" "$RUN_RC" "an applied repository, uninstalls planned: exit 0 (stderr: $RUN_ERR)"
  run_setup -- --dry-run --set git=off
  assert_eq "1" "$RUN_RC" "a refused plan (the team's merge driver): exit 1"
  run_setup -- --dry-run --set git=merge-driver --set search=on
  assert_eq "0" "$RUN_RC" "a transition planned: exit 0 (stderr: $RUN_ERR)"
  assert_eq "$before" "$(setup_snapshot)" "an applied repository: nothing written"
  safety_stubs_off
  teardown
}

test_setup_dry_run_search_static() {
  echo "test: #51 setup --dry-run --set search=on: the config, the launcher and .mcp.json committed for the team, the env hook outside the repository for a run from a clone, a Downloads block for each contributor's client on its first start, and a build only with --build"
  setup
  local p team dl sp
  # --build is planned only with a uv on the host: the stub stands in for one.
  safety_stubs_on
  host_stubs Darwin arm64 14.5
  run_setup -- --dry-run --set search=on
  assert_eq "0" "$RUN_RC" "exit 0 (stderr: $RUN_ERR)"
  team=$(review_paths 'Committed for the team:')
  for p in docs/search/config.json .claude/doc-superpowers/search-mcp.sh .mcp.json .gitattributes .claude/doc-superpowers/installed.json; do
    assert_true "committed for the team: $p" grep -qxF "$p" <<<"$team"
  done
  assert_eq "  git add -- docs/search/config.json .gitattributes .claude/doc-superpowers/search-mcp.sh .mcp.json .claude/doc-superpowers/installed.json" \
    "$(review_section 'Then commit:')" "the git add line holds every team path, in plan order"
  dl=$(review_section 'Downloads:')
  assert_eq "1" "$(grep -c . <<<"$dl")" "Downloads: one line (no build)"
  assert_contains "$dl" "first start" "Downloads: each contributor's client downloads on its first start of the server"
  assert_contains "$dl" "approval" "…after that client's own approval prompt"
  assert_contains "$dl" "MB" "…with a size"
  assert_contains "$(review_section 'Network:')" "doc-search" "Network names doc-search"
  assert_not_contains "$RUN_OUT" "search-mcp.sh index" "no build step without --build"
  assert_eq "$XDG_CONFIG_HOME/doc-search/env.sh" "$(review_paths 'Local to you (outside the repository):')" \
    "a run from a clone: the env hook (DOC_SUPERPOWERS_ROOT), outside the repository"
  assert_contains "$(head -n 8 <<<"$RUN_OUT")" "[x] doc-search  on, static model (changed)" "the summary marks doc-search changed"
  assert_contains "$(head -n 8 <<<"$RUN_OUT")" "[x] Harness  claude-code" "harness unchanged"
  assert_not_contains "$(head -n 1 <<<"$RUN_OUT")" "(changed)" "…and not marked"
  plan_ops 'model_set search on'
  assert_eq "search-config|static
git-install|hooks
claude-install
search-install
envhook|-|$SETUP_ROOT
record-team" "$SL_OUT" "the plan: the config first (install --search needs it), the installer steps, the env hook, the record; no build"
  run_setup DOC_SEARCH_ENV_FILE="$TEST_DIR/my env.sh" -- --dry-run --set search=on
  assert_eq "$TEST_DIR/my env.sh" "$(review_paths 'Local to you (outside the repository):')" "the env hook path follows DOC_SEARCH_ENV_FILE"
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  setup_lib 'source "$ROOT/scripts/setup/lib-plan.sh"
    i=$(model_idx search.cache)
    w="${CAT_WRITES[i]##*outside:}"
    echo "sym=$w"
    echo "now=$(plan_write_path "$w")"
    DOC_SEARCH_ENV_FILE="/e f.sh"
    echo "env=$(plan_write_path "$w")"
    echo "bin=$(plan_write_path "~/.local/bin/doc-superpowers")"
    echo "repo=$(plan_write_path .mcp.json)"'
  assert_eq "0" "$SL_RC" "plan_write_path ran (output: $SL_OUT)"
  assert_contains "$SL_OUT" "sym=~/.config/doc-search/env.sh" "the catalog keeps the env hook's symbolic path"
  assert_contains "$SL_OUT" "now=$XDG_CONFIG_HOME/doc-search/env.sh" "plan_write_path resolves it at render time: XDG_CONFIG_HOME"
  assert_contains "$SL_OUT" "env=/e f.sh" "…DOC_SEARCH_ENV_FILE"
  assert_contains "$SL_OUT" "bin=$HOME/.local/bin/doc-superpowers" "…another ~/ path: under HOME"
  assert_contains "$SL_OUT" "repo=.mcp.json" "…a repository path: as given"
  run_setup XDG_CONFIG_HOME="$TEST_DIR/other xdg" -- --dry-run --set search=on
  assert_eq "$TEST_DIR/other xdg/doc-search/env.sh" "$(review_paths 'Local to you (outside the repository):')" "…and XDG_CONFIG_HOME"
  run_setup CLAUDE_PLUGIN_CACHE="$(dirname "$SETUP_ROOT")" -- --dry-run --set search=on
  assert_eq "  (nothing)" "$(review_section 'Local to you (outside the repository):')" \
    "setup run from under the plugin cache, the host's cache: no env hook (the launcher finds the cache)"
  run_setup CLAUDE_PLUGIN_CACHE="$(dirname "$SETUP_ROOT")/" -- --dry-run --set search=on
  assert_eq "  (nothing)" "$(review_section 'Local to you (outside the repository):')" "…a trailing slash on CLAUDE_PLUGIN_CACHE too"
  run_setup CLAUDE_PLUGIN_CACHE="$(dirname "$SETUP_ROOT")" -- --dry-run --set search=on --set "search.cache=$TEST_DIR/my cache"
  assert_eq "$XDG_CONFIG_HOME/doc-search/env.sh" "$(review_paths 'Local to you (outside the repository):')" "a cache path: the env hook"
  assert_true "…and the local record, local to you" grep -qxF .claude/doc-superpowers/installed.local.json <<<"$(review_paths 'Local to you:')"
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  plan_ops 'export CLAUDE_PLUGIN_CACHE="$(dirname "$ROOT")"; model_set search.cache "'"$TEST_DIR"'/my cache"'
  assert_eq "envhook|$TEST_DIR/my cache|-
exclude-local
record-team
record-local" "$(tail -n 4 <<<"$SL_OUT")" "a cache path from the plugin cache: envhook <cache> -, the exclude block, then the records"
  plan_ops 'model_set search.cache "'"$TEST_DIR"'/my cache"' 'echo "$PLAN_LOCAL_RECORD"'
  assert_eq "{\"format\":1,\"overrides\":{},\"search\":{\"cache\":\"$TEST_DIR/my cache\"}}" "$SL_OUT" "the local record holds the cache path"
  run_setup -- --dry-run --set search=on --build
  assert_eq "0" "$RUN_RC" "--build: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "search-mcp.sh index" "with --build: the build step"
  dl=$(review_section 'Downloads:')
  assert_eq "2" "$(grep -c . <<<"$dl")" "Downloads: the contributors' first start, and this run"
  assert_contains "$dl" "this run" "…this run's download is named"
  plan_ops 'model_set search on; PLAN_BUILD_REQUESTED=1'
  assert_eq "build" "$(tail -n 1 <<<"$SL_OUT")" "PLAN_BUILD_REQUESTED=1: the build, last"
  plan_ops 'PLAN_BUILD_REQUESTED=1'
  assert_not_contains "$SL_OUT" "build" "no build without doc-search"
  run_setup -- --dry-run --set search.model=gte
  assert_contains "$(review_section 'Downloads:')" "150 MB" "gte: about 150 MB more"
  assert_contains "$(head -n 8 <<<"$RUN_OUT")" "[x] doc-search  on, gte model (changed)" "the summary names the gte model"
  plan_ops 'model_set search.model gte'
  assert_eq "search-config|gte" "$(head -n 1 <<<"$SL_OUT")" "search-config gte"
  run_setup -- --dry-run --build
  assert_eq "  (nothing)" "$(review_section 'Downloads:')" "--build without doc-search: nothing downloads"
  # Review Focus 4: a repository path and a cache path with a space.
  sp=$(harness_mktemp_d "with space")
  cd "$sp"
  git init -q -b main 2>/dev/null || { git init -q && git symbolic-ref HEAD refs/heads/main; }
  git commit -q --allow-empty -m init
  run_setup -- --dry-run --set search=on --set "search.cache=$sp/a cache"
  assert_eq "0" "$RUN_RC" "a repository path with a space: exit 0 (stderr: $RUN_ERR)"
  assert_eq "  git add -- docs/search/config.json .gitattributes .claude/doc-superpowers/search-mcp.sh .mcp.json .claude/doc-superpowers/installed.json" \
    "$(review_section 'Then commit:')" "…the same git add line (paths from the top)"
  plan_ops 'model_set search.cache "'"$sp"'/a cache"'
  assert_contains "$SL_OUT" "envhook|$sp/a cache|$SETUP_ROOT" "…the cache path, whole, in the envhook step"
  cd "$TEST_DIR"
  safety_stubs_off
  teardown
}

test_setup_dry_run_ci_consent() {
  echo "test: #51 setup --dry-run --set ci.workflows=doc-review-pr: the workflow committed for the team, the review's Network names it with its permissions (its consent row); CI changes uninstall first"
  setup
  local team net
  run_setup -- --dry-run --set ci.workflows=doc-review-pr
  assert_eq "0" "$RUN_RC" "exit 0 (stderr: $RUN_ERR)"
  team=$(review_paths 'Committed for the team:')
  assert_true "committed for the team: .github/workflows/doc-review-pr.yml" grep -qxF .github/workflows/doc-review-pr.yml <<<"$team"
  assert_true "…the vendored .github/scripts/" grep -qxF .github/scripts/ <<<"$team"
  assert_true "…and the record" grep -qxF .claude/doc-superpowers/installed.json <<<"$team"
  net=$(review_section 'Network:')
  assert_eq "1" "$(grep -c . <<<"$net")" "Network: one line, the one workflow"
  assert_contains "$net" "doc-review-pr" "Network names doc-review-pr"
  assert_contains "$net" "GitHub" "…which runs on GitHub"
  assert_contains "$net" "pull-requests + issues: write" "…with its permissions"
  assert_contains "$(review_section 'Then commit:')" ".github/workflows/doc-review-pr.yml" "the git add line holds the workflow"
  assert_contains "$(head -n 8 <<<"$RUN_OUT")" "[x] CI workflows  doc-review-pr; base main, cron '0 9 * * 1' (changed)" "the summary's CI line"
  assert_contains "$(jq -r '.items[] | select(.id == "ci.workflows") | .option_details["doc-review-pr"]' "$SETUP_ROOT/scripts/setup/catalog.json")" \
    "pull-requests + issues: write" "the item's details (catalog.json) carry the consent row"
  plan_ops 'model_set ci.workflows doc-review-pr'
  assert_contains "$SL_OUT" "ci-install|doc-review-pr|main|0 9 * * 1|false" "ci-install <csv> <base> <cron> <strict>"
  run_setup -- --dry-run --set ci.workflows=doc-review-pr,doc-freshness-pr --set ci.strict=on
  net=$(review_section 'Network:')
  assert_eq "2" "$(grep -c . <<<"$net")" "two workflows: two Network lines"
  assert_contains "$net" "doc-freshness-pr" "…doc-freshness-pr"
  assert_contains "$(head -n 8 <<<"$RUN_OUT")" ", strict (changed)" "the summary says strict"
  plan_ops 'model_set ci.workflows doc-review-pr,doc-freshness-pr; model_set ci.strict on'
  assert_contains "$SL_OUT" "ci-install|doc-freshness-pr,doc-review-pr|main|0 9 * * 1|true" "strict: true, the CSV in catalog order"
  inst install --ci
  plan_ops
  assert_not_contains "$SL_OUT" "ci-" "workflows installed, no record (base = defaults + installed), unchanged: no CI step"
  plan_ops 'model_set ci.workflows doc-review-pr'
  assert_contains "$SL_OUT" "ci-uninstall|doc-freshness-pr,doc-freshness-schedule
ci-install|doc-review-pr|main|0 9 * * 1|false" "a changed set: the unticked ones uninstalled first, then the set installed"
  plan_ops 'model_set ci.cron "0 3 * * 2"'
  assert_contains "$SL_OUT" "ci-install|doc-freshness-pr,doc-freshness-schedule|main|0 3 * * 2|false" "a changed choice: the set installed again with it"
  assert_not_contains "$SL_OUT" "ci-uninstall" "…nothing uninstalled"
  plan_ops 'model_set ci.workflows none'
  assert_contains "$SL_OUT" "ci-uninstall|doc-freshness-pr,doc-freshness-schedule" "ci.workflows=none: uninstalled"
  assert_not_contains "$SL_OUT" "ci-install" "…and nothing installed"
  teardown
}

test_setup_dry_run_ledger_network() {
  echo "test: #51 setup --dry-run --set ledger=on --set ledger.git=on: the review's Network names the ledger (keys.mode cas) and its git set"
  setup
  local net
  run_setup -- --dry-run --set ledger=on --set ledger.git=on
  assert_eq "0" "$RUN_RC" "exit 0 (stderr: $RUN_ERR)"
  net=$(review_section 'Network:')
  assert_contains "$net" "keys.mode cas" "Network: keys.mode cas"
  assert_contains "$net" "ledger git hooks" "Network names the ledger git set"
  assert_contains "$net" "inflight.enabled" "…and its in-flight push"
  assert_true "committed for the team: docs/ledger/config.json" grep -qxF docs/ledger/config.json <<<"$(review_paths 'Committed for the team:')"
  assert_true "local to you: .git/hooks/" grep -qxF .git/hooks/ <<<"$(review_paths 'Local to you:')"
  assert_contains "$(head -n 8 <<<"$RUN_OUT")" "[x] Work ledger  on, git hooks (changed)" "the summary's ledger line"
  plan_ops 'model_set ledger.git on'
  assert_eq "ledger-config" "$(head -n 1 <<<"$SL_OUT")" "the ledger's config first (install --ledger needs it)"
  assert_contains "$SL_OUT" "claude-install
ledger-install
record-team" "ledger-install after the git and Claude tiers"
  run_setup -- --dry-run --set ledger=on
  net=$(review_section 'Network:')
  assert_contains "$net" "keys.mode cas" "the ledger alone: keys.mode cas"
  assert_not_contains "$net" "ledger git hooks" "…not the git set"
  plan_ops 'model_set ledger.claude on'
  assert_contains "$SL_OUT" "ledger-claude-install" "ledger.claude: ledger-claude-install"
  assert_not_contains "$SL_OUT" "ledger-install" "…not the git set"
  run_setup -- --dry-run --set claims=on
  assert_true "claims: docs/spec-claims/config.json, committed for the team" grep -qxF docs/spec-claims/config.json <<<"$(review_paths 'Committed for the team:')"
  assert_eq "  (nothing)" "$(review_section 'Network:')" "claims: no network of their own"
  teardown
}

test_setup_plan_nothing_to_do() {
  echo "test: #51 the plan diffs the selection against what is installed, not the base: in the state a run leaves, an unchanged selection plans nothing (nothing to do), doc-search unticked with its config left in place included; a per-user change with a team record goes to the local record"
  setup
  local local_rec='{"format":1,"overrides":{"claude":false},"search":{"cache":null}}'
  setup_applied_defaults
  run_setup -- --dry-run
  assert_eq "0" "$RUN_RC" "exit 0 (stderr: $RUN_ERR)"
  assert_eq "  (nothing)" "$(review_section 'Steps:')" "no step"
  assert_eq "nothing to do" "$(tail -n 1 <<<"$RUN_OUT")" "…and it says nothing to do"
  assert_eq "  (nothing)" "$(review_section 'Committed for the team:')" "nothing committed"
  assert_eq "  (nothing)" "$(review_section 'Then commit:')" "nothing to commit"
  assert_contains "$RUN_OUT" "[x] Git hooks  hooks + merge driver (already installed)" "the summary: git already installed"
  assert_contains "$RUN_OUT" "[x] Claude hooks  on (3 hooks) (already installed)" "…the Claude hooks too"
  assert_not_contains "$RUN_OUT" "(changed)" "…nothing changed"
  plan_ops '' 'plan_is_empty && echo EMPTY'
  assert_eq "EMPTY" "$SL_OUT" "plan_is_empty"
  mkdir -p docs/search
  echo '{}' > docs/search/config.json
  plan_ops '' 'plan_is_empty && echo EMPTY'
  assert_eq "EMPTY" "$SL_OUT" "doc-search off in the record, its config left in place, no launcher or entry: nothing to do"
  inst install --search
  setup_applied_defaults '{"format":1,"harnesses":["claude-code"],"git":"hooks","claude":true,"search":{"model":"static"},"ledger":null,"claims":false}'
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  plan_ops 'export CLAUDE_PLUGIN_CACHE="$(dirname "$ROOT")"' 'plan_is_empty && echo EMPTY'
  assert_eq "EMPTY" "$SL_OUT" "doc-search on and in place, run from the plugin cache: nothing to do"
  plan_ops
  assert_eq "envhook|-|$SETUP_ROOT" "$SL_OUT" "run from a clone: the env hook's DOC_SUPERPOWERS_ROOT"
  mkdir -p "$XDG_CONFIG_HOME/doc-search"
  echo 'export FOO=1' > "$XDG_CONFIG_HOME/doc-search/env.sh"
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  setup_lib 'source "$ROOT/scripts/setup/lib-plan.sh"; plan_envhook_block - "$ROOT" >> "$XDG_CONFIG_HOME/doc-search/env.sh"'
  assert_eq "0" "$SL_RC" "plan_envhook_block ran (output: $SL_OUT)"
  plan_ops '' 'plan_is_empty && echo EMPTY'
  assert_eq "EMPTY" "$SL_OUT" "…once the env hook holds that block: nothing to do"
  plan_ops 'model_set search off'
  assert_eq "search-uninstall
record-team" "$SL_OUT" "doc-search unticked: install --search undone (the config stays), the record; no env hook"
  run_setup -- --dry-run --set search=off
  assert_contains "$RUN_OUT" "docs/search/config.json is left in place" "the review says the config stays"
  plan_ops 'model_set claude off'
  assert_eq "claude-uninstall
exclude-local
record-local" "$SL_OUT" "a per-user change with a team record: the local record (and its exclude block), not the team record"
  plan_ops 'model_set claude off' 'echo "$PLAN_LOCAL_RECORD"'
  assert_eq "$local_rec" "$SL_OUT" "…holding the override"
  plan_ops 'model_set claude off; PLAN_FOR_TEAM=1'
  assert_eq "claude-uninstall
record-team" "$SL_OUT" "PLAN_FOR_TEAM=1: the team record instead"
  inst uninstall --claude
  printf '%s\n' "$local_rec" > .claude/doc-superpowers/installed.local.json
  printf '# doc-superpowers setup:begin\n/.claude/doc-superpowers/installed.local.json\n# doc-superpowers setup:end\n' >> .git/info/exclude
  plan_ops '' 'plan_is_empty && echo EMPTY'
  assert_eq "EMPTY" "$SL_OUT" "the override in place: nothing to do"
  run_setup -- --dry-run
  assert_contains "$RUN_OUT" "[ ] Claude hooks  off" "the summary: claude off (the override)"
  assert_eq "nothing to do" "$(tail -n 1 <<<"$RUN_OUT")" "--dry-run: nothing to do"
  plan_ops 'model_set claude on'
  assert_eq "claude-install
record-local" "$SL_OUT" "the override dropped: install --claude, the local record"
  teardown
}

test_setup_plan_order() {
  echo "test: #51 the plan's order: the switches (the installer reads them), the installer steps (git, claude, ci, search, ledger), the harness entries, the env hook, the exclude block, the terminal command, the records, and the build last; a transition uninstalls first"
  setup
  host_stubs Darwin arm64 14.5
  local team p
  plan_ops 'model_set search.model gte; model_set search.cache "/abs/my cache"; model_set harness claude-code,codex,gemini
    model_set ci.workflows doc-review-pr; model_set ledger.git on; model_set ledger.claude on; model_set claims on
    model_set bin on; PLAN_BUILD_REQUESTED=1'
  assert_eq "0" "$SL_RC" "plan_build ran (output: $(head -c 300 <<<"$SL_OUT"))"
  assert_eq "search-config|gte
ledger-config
claims-config
git-install|hooks
claude-install
ci-install|doc-review-pr|main|0 9 * * 1|false
search-install
ledger-install
ledger-claude-install
harness-add|codex
harness-add|gemini
envhook|/abs/my cache|$SETUP_ROOT
exclude-local
bin-link
record-team
record-local
build" "$SL_OUT" "every op, in order (no harness-add for claude-code: install --search writes it)"
  run_setup -- --dry-run --set search=on --set harness=claude-code,codex,cursor,opencode,gemini --set bin=on
  assert_eq "0" "$RUN_RC" "exit 0 (stderr: $RUN_ERR)"
  team=$(review_paths 'Committed for the team:')
  for p in .codex/config.toml .cursor/mcp.json opencode.json .gemini/settings.json; do
    assert_true "committed for the team: $p" grep -qxF "$p" <<<"$team"
  done
  assert_true "outside the repository: the terminal command" grep -qxF "$HOME/.local/bin/doc-superpowers" <<<"$(review_paths 'Local to you (outside the repository):')"
  inst install --git
  plan_ops 'model_set git merge-driver'
  assert_contains "$SL_OUT" "git-uninstall|hooks
git-install|merge-driver" "hooks to merge driver: uninstall --git, then install --git --merge-driver-only"
  plan_ops 'model_set git off'
  assert_eq "git-uninstall|hooks" "$(head -n 1 <<<"$SL_OUT")" "hooks to off: uninstall --git"
  assert_not_contains "$SL_OUT" "git-install" "…and no install"
  inst uninstall --git
  inst install --git --merge-driver-only
  plan_ops 'model_set git off'
  assert_eq "git-uninstall|merge-driver" "$(head -n 1 <<<"$SL_OUT")" "merge driver to off: uninstall --git --merge-driver-only"
  plan_ops
  assert_eq "git-install|hooks" "$(head -n 1 <<<"$SL_OUT")" "merge driver installed, hooks selected: install --git"
  inst install --claude
  plan_ops 'model_set claude off'
  assert_contains "$SL_OUT" "claude-uninstall" "claude off: uninstall --claude"
  mkdir -p .cursor
  # shellcheck disable=SC2016  # JSON text: ${workspaceFolder} is Cursor's
  printf '%s\n' '{"mcpServers":{"other":{"command":"x"},"doc-search":{"command":"sh","args":["-c","cd \"$1\" && exec sh .claude/doc-superpowers/search-mcp.sh serve","sh","${workspaceFolder}"]}}}' > .cursor/mcp.json
  plan_ops
  assert_not_contains "$SL_OUT" "harness-" "a Cursor entry that is merely there, doc-search off: not removed (nothing unticks it)"
  plan_ops 'model_set search on; model_set harness claude-code'
  assert_contains "$SL_OUT" "harness-remove|cursor" "Cursor unticked with doc-search on: removed"
  plan_ops 'model_set harness claude-code'
  assert_contains "$SL_OUT" "harness-remove|cursor" "Cursor unticked with doc-search off: removed"
  echo '{"mcpServers":{"doc-search":{"command":"sh"},"other":{"command":"x"}}}' > .cursor/mcp.json
  plan_ops 'model_set search on; model_set harness claude-code'
  assert_not_contains "$SL_OUT" "harness-" "an entry that differs from setup's is the user's: not removed, unticked or not"
  plan_ops 'model_set search on; model_set harness claude-code,cursor'
  assert_contains "$SL_OUT" "harness-add|cursor" "…and ticking cursor over it plans the add (the step refuses)"
  # shellcheck disable=SC2016  # JSON text: ${workspaceFolder} is Cursor's
  printf '%s\n' '{"mcpServers":{"other":{"command":"x"},"doc-search":{"command":"sh","args":["-c","cd \"$1\" && exec sh .claude/doc-superpowers/search-mcp.sh serve","sh","${workspaceFolder}"]}}}' > .cursor/mcp.json
  plan_ops 'model_set search on'
  assert_not_contains "$SL_OUT" "harness-" "Cursor ticked (base: installed) and present: no harness step"
  mkdir -p docs/ledger "$HOME/.local/bin"
  echo '{}' > docs/ledger/config.json
  printf '#!/bin/sh\n# doc-superpowers terminal shim v1\n' > "$HOME/.local/bin/doc-superpowers"
  inst install --ledger --ledger-claude
  plan_ops 'model_set ledger.git off; model_set ledger.claude off; model_set bin off'
  assert_contains "$SL_OUT" "ledger-uninstall
ledger-claude-uninstall" "the ledger sets unticked: uninstalled"
  assert_contains "$SL_OUT" "bin-unlink" "the terminal command unticked: removed"
  assert_not_contains "$SL_OUT" "ledger-config" "the ledger's config is there: not written"
  SETUP_PATH=""
  teardown
}

test_setup_dry_run_release_notes_readme() {
  echo "test: #51 doc-pr-release's RELEASE-NOTES.next/README.md: the review lists it when install --ci creates it (absent) and when uninstall --ci removes it (the plugin's copy, alone); the git add line runs as printed, staging the deletions it names"
  setup
  local readme=RELEASE-NOTES.next/README.md line rc=0
  run_setup -- --dry-run --set ci.workflows=doc-pr-release
  assert_eq "0" "$RUN_RC" "exit 0 (stderr: $RUN_ERR)"
  assert_true "install: $readme committed for the team" grep -qxF "$readme" <<<"$(review_paths 'Committed for the team:')"
  assert_contains "$(review_section 'Then commit:')" "$readme" "…and on the git add line"
  setup_applied_defaults
  inst install --ci --workflows=doc-pr-release
  assert_eq "0" "$IRC" "install --ci --workflows=doc-pr-release (output: $IOUT)"
  assert_true "the installer created $readme" test -f "$readme"
  run_setup -- --dry-run --set ci.workflows=doc-pr-release,doc-review-pr
  assert_true "present: install --ci leaves it alone, so it is not listed" test -z "$(grep -xF "$readme" <<<"$(review_paths 'Committed for the team:')")"
  echo "edited" >> "$readme"
  run_setup -- --dry-run --set ci.workflows=none
  assert_true "uninstall, the spec edited: kept, so not listed" test -z "$(grep -xF "$readme" <<<"$(review_paths 'Committed for the team:')")"
  cp "$SETUP_ROOT/scripts/hooks/ci/doc-pr-release/RELEASE-NOTES.next.README.md" "$readme"
  run_setup -- --dry-run --set ci.workflows=none
  assert_contains "$(review_section 'Committed for the team:')" "$readme  the fragment format spec, removed" "uninstall, the plugin's copy alone: listed, removed"
  assert_eq "  git add -- .claude/doc-superpowers/installed.json" "$(review_section 'Then commit:')" \
    "untracked paths the step deletes are not on the git add line (git add would fail on them)"
  git add -A && git commit -qm "the CI tier"
  run_setup -- --dry-run --set ci.workflows=none
  line=$(review_section 'Then commit:')
  assert_eq "  git add -A -- .github/workflows/doc-pr-release.yml .github/scripts/ .claude/doc-superpowers/installed.json $readme" "$line" \
    "tracked: the deleted paths are on the line, with -A"
  inst uninstall --ci --workflows=doc-pr-release
  assert_eq "0" "$IRC" "uninstall --ci --workflows=doc-pr-release (output: $IOUT)"
  assert_true "the installer removed $readme" test ! -e "$readme"
  eval "${line#  }" >/dev/null 2>&1 || rc=$?
  assert_eq "0" "$rc" "the printed git add line runs"
  assert_contains "$(git diff --cached --name-status)" "D	$readme" "…and stages the deletion of $readme"
  assert_contains "$(git diff --cached --name-status)" "D	.github/workflows/doc-pr-release.yml" "…and of the workflow"
  teardown
}

test_setup_plan_merge_driver_is_teams() {
  echo "test: #51 the merge driver is the team's: with a team record, a per-user git value set in this run that adds or removes it is refused (exit 1, nothing written, naming --for-team), and a stored override that does is dropped (R18); hooks <-> merge-driver stays a per-user override; --for-team makes it the team's"
  setup
  local before msg_off="git=off removes the merge driver, which is the team's (.gitattributes): pass --for-team to change the team's choice"
  setup_applied_defaults
  before=$(setup_snapshot)
  run_setup -- --dry-run --set git=off
  assert_eq "1" "$RUN_RC" "team hooks, --set git=off: exit 1"
  assert_contains "$RUN_ERR" "setup: $msg_off" "…saying why, and naming --for-team"
  assert_eq "" "$RUN_OUT" "…nothing on stdout"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  setup_lib 'source "$ROOT/scripts/setup/lib-plan.sh"; probe_run; model_base_init; model_set git off
    if plan_build; then echo built; else echo "refused: $PLAN_ERROR"; fi'
  assert_eq "refused: $msg_off" "$SL_OUT" "plan_build returns 1 with PLAN_ERROR"
  run_setup -- --dry-run --set git=off --for-team
  assert_eq "0" "$RUN_RC" "--for-team: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$(review_section 'Steps:')" "hooks uninstall --git" "…uninstall --git"
  assert_contains "$(review_section 'Then commit:')" ".claude/doc-superpowers/installed.json" "…the team record on the git add line"
  plan_ops 'model_set git off; PLAN_FOR_TEAM=1' 'printf "%s\n" "${PLAN[@]}" | tr "\t" "|"; echo "$PLAN_TEAM_SETUP" | jq -r .git'
  assert_eq "git-uninstall|hooks
record-team
off" "$SL_OUT" "--for-team: uninstall --git and the team record with git off"
  run_setup -- --dry-run --set git=merge-driver
  assert_eq "0" "$RUN_RC" "hooks -> merge-driver keeps the driver: allowed (stderr: $RUN_ERR)"
  plan_ops 'model_set git merge-driver' 'printf "%s\n" "${PLAN[@]}" | tr "\t" "|"; echo "$PLAN_LOCAL_RECORD" | jq -c .overrides'
  assert_eq "git-uninstall|hooks
git-install|merge-driver
exclude-local
record-local
{\"git\":\"merge-driver\"}" "$SL_OUT" "…a per-user override in the local record; the team record unchanged"
  printf '%s\n' '{"format":1,"overrides":{"git":"off"},"search":{"cache":null}}' > .claude/doc-superpowers/installed.local.json
  run_setup -- --dry-run
  assert_eq "0" "$RUN_RC" "a stored local override git=off against the team's hooks (R18): exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "setup: your git override (off) conflicts with the team's choice (hooks): dropped" "…dropped, in one line"
  rm -f .claude/doc-superpowers/installed.local.json
  inst uninstall --git
  setup_applied_defaults '{"format":1,"harnesses":["claude-code"],"git":"off","claude":true,"search":null,"ledger":null,"claims":false}'
  inst uninstall --git
  run_setup -- --dry-run
  assert_eq "0" "$RUN_RC" "team off, nothing installed, no change: exit 0 (stderr: $RUN_ERR)"
  assert_eq "nothing to do" "$(tail -n 1 <<<"$RUN_OUT")" "…nothing to do"
  run_setup -- --dry-run --set git=hooks
  assert_eq "1" "$RUN_RC" "team off, --set git=hooks: exit 1"
  assert_contains "$RUN_ERR" "git=hooks adds the merge driver, which is the team's (.gitattributes): pass --for-team" "…saying why"
  run_setup -- --dry-run --set git=merge-driver
  assert_eq "1" "$RUN_RC" "team off, --set git=merge-driver: exit 1"
  assert_contains "$RUN_ERR" "git=merge-driver adds the merge driver" "…saying why"
  run_setup -- --dry-run --set git=hooks --for-team
  assert_eq "0" "$RUN_RC" "--for-team: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$(review_section 'Then commit:')" ".gitattributes" "…the merge driver's block on the git add line"
  teardown
}

test_setup_review_lists_only_real_writes() {
  echo "test: #51 the review lists only what a step writes: install --search leaves a right launcher and entry alone, install --ci skips a workflow file that is not its own; the git add line leaves out an untracked path a step deletes"
  setup
  local team
  mkdir -p docs/search
  echo '{}' > docs/search/config.json
  inst install --search
  echo "# edited" >> .claude/doc-superpowers/search-mcp.sh
  run_setup -- --dry-run
  assert_eq "0" "$RUN_RC" "exit 0 (stderr: $RUN_ERR)"
  team=$(review_paths 'Committed for the team:')
  assert_true "an outdated launcher: listed" grep -qxF .claude/doc-superpowers/search-mcp.sh <<<"$team"
  assert_true "a registered entry: .mcp.json not listed" test -z "$(grep -xF .mcp.json <<<"$team")"
  inst install --search
  jq '.mcpServers["doc-search"].command = "other"' .mcp.json > .mcp.json.new && mv .mcp.json.new .mcp.json
  run_setup -- --dry-run
  team=$(review_paths 'Committed for the team:')
  assert_true "another entry: .mcp.json listed" grep -qxF .mcp.json <<<"$team"
  assert_true "a launcher that is the plugin's: not listed" test -z "$(grep -xF .claude/doc-superpowers/search-mcp.sh <<<"$team")"
  rm -f .claude/doc-superpowers/search-mcp.sh
  run_setup -- --dry-run --set search=off
  team=$(review_paths 'Committed for the team:')
  assert_true "search off, no launcher: .mcp.json listed (removed)" grep -qxF .mcp.json <<<"$team"
  assert_true "…the absent launcher not" test -z "$(grep -xF .claude/doc-superpowers/search-mcp.sh <<<"$team")"
  assert_not_contains "$(review_section 'Then commit:')" ".mcp.json" "…and untracked, .mcp.json is not on the git add line"
  mkdir -p .github/workflows
  echo "name: mine" > .github/workflows/doc-review-pr.yml
  run_setup -- --dry-run --set ci.workflows=doc-review-pr,doc-freshness-pr
  team=$(review_paths 'Committed for the team:')
  assert_true "a workflow install --ci writes: listed" grep -qxF .github/workflows/doc-freshness-pr.yml <<<"$team"
  assert_true "a workflow file of the user's (skipped): not listed" test -z "$(grep -xF .github/workflows/doc-review-pr.yml <<<"$team")"
  inst install --git
  run_setup -- --dry-run --set git=off
  assert_eq "0" "$RUN_RC" "no team record: git=off is the first record's choice (stderr: $RUN_ERR)"
  assert_true ".gitattributes listed (its block removed)" grep -qxF .gitattributes <<<"$(review_paths 'Committed for the team:')"
  assert_not_contains "$(review_section 'Then commit:')" ".gitattributes" "…untracked: not on the git add line"
  assert_not_contains "$(review_section 'Then commit:')" " -A " "…and no -A without a tracked deletion"
  teardown
}

# --- setup: the executor, --yes, the safety proof (#51) ------------------------

# safety_stubs_on: the safety proof's stubs (design §10), for the fixture in
# the cwd. A directory holds:
#   - a recording stub for each of $SAFETY_STUBS (#!/bin/sh: append "$0 $*"
#     to $STUBLOG, exit 0);
#   - a git wrapper: it appends its argv to $GITLOG, exits 128 when an
#     argument is fetch, push, pull, clone, ls-remote, fetch-pack, send-pack,
#     submodule or --remote[=…], or is update, show or prune after "remote",
#     and otherwise execs the real git (found before any PATH change);
#   - a transport trap, git-remote-sptrap: it appends "$0 $*" to $STUBLOG and
#     exits 128. The fixture's config rewrites every https://, http://,
#     ssh://, git:// and git@ URL to sptrap::…, so any git that reaches for a
#     remote runs the trap, git inside a git hook included: git puts its
#     exec-path first on a hook's PATH, so a hook's git never meets the
#     wrapper (git resolves git-remote-<name> in its exec-path, then PATH).
# origin is set to https://example.invalid/x.git, a URL that fails if
# contacted, when the fixture has none. The log paths are written into the
# stubs, so a caller that clears the environment is still logged. Sets
# STUBLOG and GITLOG (exported; empty files), SAFE_PATH (the stubs, then
# $REAL_PATH) and SETUP_PATH="$SAFE_PATH", so every run_setup
# (setup_yes_as_reviewed's too) runs under the stubs; run_hooked and
# run_claude_hook set PATH themselves: pass them PATH="$SAFE_PATH". The test
# shell's own commands keep their PATH, so GITLOG holds only what ran under
# the stubs. safety_stubs_off clears SETUP_PATH.
SAFETY_STUBS="curl wget uv gh npm pip pip3 python3 node ssh nc"
SETUP_PATH=""
safety_stubs_on() {
  local dir real_git s u
  real_git=$(type -P git)
  dir=$(harness_mktemp_d stubs)
  STUBLOG=$(harness_mktemp stub.log)
  GITLOG=$(harness_mktemp git.log)
  export STUBLOG GITLOG
  # shellcheck disable=SC2016  # $0 and $* belong to the stubs
  for s in $SAFETY_STUBS; do
    printf '#!/bin/sh\necho "$0 $*" >> '\''%s'\''\nexit 0\n' "$STUBLOG" > "$dir/$s"
    chmod +x "$dir/$s"
  done
  # shellcheck disable=SC2016  # $0 and $* belong to the trap
  printf '#!/bin/sh\necho "$0 $*" >> '\''%s'\''\nexit 128\n' "$STUBLOG" > "$dir/git-remote-sptrap"
  chmod +x "$dir/git-remote-sptrap"
  {
    # shellcheck disable=SC2016  # $* belongs to the wrapper
    printf '#!/bin/sh\necho "$*" >> '\''%s'\''\n' "$GITLOG"
    cat <<'WRAPPER'
p=""
for a in "$@"; do
  case "$a" in
    fetch | push | pull | clone | ls-remote | fetch-pack | send-pack | submodule | --remote | --remote=*) r=1 ;;
    *) r=0 ;;
  esac
  case "$p $a" in
    "remote update" | "remote show" | "remote prune") r=1 ;;
  esac
  if [ "$r" = 1 ]; then
    echo "git wrapper: refused: git $* (this test contacts no remote)" >&2
    exit 128
  fi
  p="$a"
done
WRAPPER
    # shellcheck disable=SC2016  # $@ belongs to the wrapper
    printf 'exec '\''%s'\'' "$@"\n' "$real_git"
  } > "$dir/git"
  chmod +x "$dir/git"
  "$real_git" remote get-url origin >/dev/null 2>&1 || "$real_git" remote add origin https://example.invalid/x.git
  "$real_git" config --unset-all url.sptrap::.insteadOf >/dev/null 2>&1 || true
  for u in https:// http:// ssh:// git:// git@; do
    "$real_git" config --add url.sptrap::.insteadOf "$u"
  done
  SAFE_PATH="$dir:$REAL_PATH"
  SETUP_PATH="$SAFE_PATH"
}
safety_stubs_off() {
  SETUP_PATH=""
}

# The git calls in $GITLOG that would reach a remote (none may).
safety_gitlog_remote() {
  grep -E '(^| )(fetch|push|pull|clone|ls-remote|fetch-pack|send-pack|submodule|--remote(=[^ ]*)?)( |$)|(^| )remote (update|show|prune)( |$)' "$GITLOG" || true
}

# setup_fs_state: "<path>TAB<x|->TAB<hash or link target>" for every file and
# link setup could change in the fixture: the work tree (with HOME and
# XDG_CONFIG_HOME, which live in it; .git left out), git's hooks, .git/config
# and .git/info/exclude. Paths relative to the fixture's top, sorted.
setup_fs_state() {
  local f x
  {
    find . -path ./.git -prune -o \( -type f -o -type l \) -print
    find .git/hooks \( -type f -o -type l \) -print
    printf '%s\n' .git/config .git/info/exclude
  } | sed 's|^\./||' | LC_ALL=C sort -u | while IFS= read -r f; do
    x=-
    [ ! -x "$f" ] || x=x
    if [ -L "$f" ]; then
      printf '%s\t%s\tL %s\n' "$f" "$x" "$(readlink "$f")"
    elif [ -f "$f" ]; then
      printf '%s\t%s\t%s\n' "$f" "$x" "$(hash_file "$f")"
    fi
  done
}

# setup_changed_paths <before> <after> <status before> <status after>: the
# paths whose setup_fs_state line, or whose `git status --porcelain --ignored
# -uall` line, differs, sorted.
setup_changed_paths() {
  {
    { diff <(printf '%s\n' "$1") <(printf '%s\n' "$2") || true; } | sed -n 's/^[<>] //p' | cut -f1
    { diff <(printf '%s\n' "$3") <(printf '%s\n' "$4") || true; } | sed -n 's/^[<>] ...//p'
  } | sed '/^$/d' | LC_ALL=C sort -u
}

# setup_cover <review paths>: each path on stdin as the review path that
# covers it (itself, or a listed directory "<dir>/" it is under), else as it
# is; sorted, unique.
setup_cover() {
  local p r hit
  while IFS= read -r p; do
    hit="$p"
    while IFS= read -r r; do
      case "$r" in
        */) case "$p" in "$r"*) hit="$r" ;; esac ;;
        *) [ "$p" != "$r" ] || hit="$r" ;;
      esac
    done <<<"$1"
    printf '%s\n' "$hit"
  done | LC_ALL=C sort -u
}

# setup_not_ignored <path>: git does not ignore <path>.
setup_not_ignored() {
  ! git check-ignore -q -- "$1"
}

# setup_yes_as_reviewed <label> [args…]: --dry-run [args…], then --yes
# [args…]: what changed is what the review listed (outside paths made
# relative to the fixture), the team's paths committable and the ones local
# to you in the work tree ignored by git. Leaves --yes's RUN_* set.
setup_yes_as_reviewed() {
  local label="$1" team mine outside listed before after sbefore safter changed p
  shift
  run_setup -- --dry-run "$@"
  assert_eq "0" "$RUN_RC" "$label: --dry-run exits 0 (stderr: $RUN_ERR)"
  team=$(review_paths 'Committed for the team:' | sed '/^(nothing)$/d')
  mine=$(review_paths 'Local to you:' | sed '/^(nothing)$/d')
  outside=$(review_paths 'Local to you (outside the repository):' | sed -e '/^(nothing)$/d' -e "s|^$TEST_DIR/||")
  listed=$(printf '%s\n%s\n%s\n' "$team" "$mine" "$outside" | sed '/^$/d' | LC_ALL=C sort -u)
  before=$(setup_fs_state)
  sbefore=$(git status --porcelain --ignored -uall)
  run_setup -- --yes "$@"
  assert_eq "0" "$RUN_RC" "$label: --yes exits 0 (stderr: $RUN_ERR)"
  after=$(setup_fs_state)
  safter=$(git status --porcelain --ignored -uall)
  changed=$(setup_changed_paths "$before" "$after" "$sbefore" "$safter" | setup_cover "$listed")
  assert_eq "$listed" "$changed" "$label: the paths --yes changed are the paths the review listed"
  while IFS= read -r p; do
    [ -n "$p" ] && [ -e "$p" ] || continue
    assert_true "$label: $p (committed for the team) is not ignored by git" setup_not_ignored "$p"
  done <<<"$team"
  while IFS= read -r p; do
    case "$p" in "" | .git/* | /*) continue ;; esac
    [ -e "$p" ] || continue
    assert_true "$label: $p (local to you) is ignored by git" git check-ignore -q -- "$p"
  done <<<"$mine"
}

test_setup_yes_defaults_safety() {
  echo "test: #51 the safety proof (design §10): a default setup --yes, then a commit that leaves a doc stale, under safety_stubs_on (a recording stub for every downloader and network client, a git wrapper refusing every remote verb, and a transport trap that every git URL is rewritten to, git inside the hooks included; origin set to a URL that fails): no stub and no trap runs, the wrapper sees no remote verb, only the paths the review listed are written, no .github/, no tiers.ci, the defaults recorded; the three Claude hooks and the commit exit 0, the hooks resolving doc-tools.sh themselves; the env hook and ~/.local/bin untouched"
  indexed_fixture
  safety_stubs_on
  setup_yes_as_reviewed "a default run under the stubs"
  assert_true "the wrapper logged --yes's own git calls (install --git registering the merge driver): the check is not vacuous" \
    grep -qF 'config --local merge.doc-index.name' "$GITLOG"
  git add -A
  echo changed >> src/util.js
  git add src/util.js
  assert_true "the Claude hooks are registered" test -f .claude/settings.local.json
  if [ -f .claude/settings.local.json ]; then
    # The gate judges the commit about to be made (the change staged).
    run_claude_hook PreToolUse pre-commit-gate "$(pretool_json 'git commit -m code')" PATH="$SAFE_PATH" DOC_TOOLS=
    assert_eq "0" "$RUN_RC" "the Claude gate on that commit: exit 0, DOC_SUPERPOWERS_STRICT unset (stderr: $RUN_ERR)"
    assert_contains "$RUN_OUT$RUN_ERR" "docs/architecture.md" "…it ran, and named the doc the commit leaves stale"
  fi
  run_hooked PATH="$SAFE_PATH" DOC_TOOLS= -- git commit -qam code
  assert_eq "0" "$RUN_RC" "the commit, leaving docs/architecture.md stale: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_ERR" "docs/architecture.md" "…the pre-commit hook setup installed ran, and reported the stale doc"
  if [ -f .claude/settings.local.json ]; then
    run_claude_hook PostToolUse post-commit-sync "$(posttool_json 'git commit -qam code')" PATH="$SAFE_PATH" DOC_TOOLS=
    assert_eq "0" "$RUN_RC" "the Claude post-commit sync: exit 0 (stderr: $RUN_ERR)"
    run_claude_hook Stop session-summary "$STOP_JSON" PATH="$SAFE_PATH" DOC_TOOLS=
    assert_eq "0" "$RUN_RC" "the Claude session summary: exit 0 (stderr: $RUN_ERR)"
  fi
  assert_eq "" "$(cat "$STUBLOG")" "no stub ran ($SAFETY_STUBS), and no git reached for a remote (the transport trap)"
  assert_eq "" "$(safety_gitlog_remote)" "the wrapper saw no remote verb"
  assert_true "no .github/" test ! -e .github
  assert_eq "null" "$(jq '.tiers.ci' .claude/doc-superpowers/installed.json 2>&1)" "installed.json: no tiers.ci"
  assert_eq "$SETUP_DEFAULT_RECORD" "$(jq -c .setup .claude/doc-superpowers/installed.json 2>&1)" "installed.json: .setup is the defaults"
  assert_eq "2" "$(jq '.schema_version' .claude/doc-superpowers/installed.json 2>&1)" "installed.json: schema_version 2"
  assert_true "the env hook untouched: no \$XDG_CONFIG_HOME/doc-search" test ! -e "$XDG_CONFIG_HOME/doc-search"
  assert_true "no \$HOME/.local/bin" test ! -e "$HOME/.local/bin"
  safety_stubs_off
  teardown
}

test_setup_yes_writes_what_review_listed() {
  echo "test: #51 setup --yes writes exactly what its --dry-run review listed, split as listed (the work tree, HOME, git's hooks, .git/config, .git/info/exclude); it ends with the git add line of the team's paths it changed"
  setup
  setup_yes_as_reviewed "defaults, a fresh repository"
  assert_eq "  git add -- .gitattributes .claude/doc-superpowers/installed.json" "$(review_section 'Then commit:')" \
    "defaults: Then commit: the team's two paths"
  setup_yes_as_reviewed "a team record, --set claude=off (your own)" --set claude=off
  assert_eq "  (nothing)" "$(review_section 'Then commit:')" "claude=off, your own: no team path changed, nothing to commit"
  setup_yes_as_reviewed "back on, --set claude=on" --set claude=on
  teardown
}

# setup_assert_noop <label>: a plain --yes now says nothing to do and changes
# no byte (setup_snapshot: .git/config's content included) and no mtime in the
# work tree (.claude/, HOME and XDG_CONFIG_HOME are in it), git's hooks and
# info/exclude. .git/config's mtime is left out (design §10).
setup_assert_noop() {
  local before marker
  before=$(setup_snapshot)
  marker=$(harness_mktemp marker)
  # Whole-second mtimes: anything written after this is strictly newer.
  sleep 1
  run_setup -- --yes
  assert_eq "0" "$RUN_RC" "$1: --yes again: exit 0 (stderr: $RUN_ERR)"
  assert_eq "nothing to do" "$RUN_OUT" "$1: it says nothing to do"
  assert_eq "$before" "$(setup_snapshot)" "$1: no byte changed"
  assert_eq "" "$(find "$TEST_DIR" -path "$TEST_DIR/.git" -prune -o -newer "$marker" -print
    find "$TEST_DIR/.git/hooks" "$TEST_DIR/.git/info/exclude" -newer "$marker" -print)" \
    "$1: no mtime changed in the work tree, .git/hooks, .git/info/exclude"
}

test_setup_idempotent() {
  echo "test: #51 setup --yes again says nothing to do and changes no byte and no mtime: after a default run, and after a per-user override was recorded (the local record, the exclude block)"
  setup
  run_setup -- --yes
  assert_eq "0" "$RUN_RC" "the first --yes: exit 0 (stderr: $RUN_ERR)"
  setup_assert_noop "after a default run"
  run_setup -- --yes --set claude=off
  assert_eq "0" "$RUN_RC" "--yes --set claude=off: exit 0 (stderr: $RUN_ERR)"
  setup_assert_noop "after claude=off was recorded as yours"
  teardown
}

test_setup_rerun_after_failed_step() {
  echo "test: #51 a step that fails stops setup --yes with exit 2, naming the step and the steps done; the records are not written; a re-run finishes the job"
  setup
  echo "a file, not a directory" > .claude
  run_setup -- --yes
  assert_eq "2" "$RUN_RC" "install --claude fails (.claude is a file): exit 2"
  assert_contains "$RUN_ERR" "setup: step 2 (claude-install) failed; done: git-install; re-run to finish" \
    "stderr names the failed step and the steps done"
  assert_true "the merge driver was installed (step 1 ran)" grep -qF 'doc-index' .gitattributes
  rm .claude
  run_setup -- --yes
  assert_eq "0" "$RUN_RC" "the re-run: exit 0 (stderr: $RUN_ERR)"
  inst status --json --git --claude
  assert_eq "installed installed installed installed installed|registered|configured|active active active" \
    "$(jq -r '[([.tiers.git.hooks[].state] | join(" ")), .tiers.git.merge_driver.state, .tiers.git.gitattributes.state, ([.tiers.claude.hooks[].state] | join(" "))] | join("|")' <<<"$IOUT" 2>&1)" \
    "everything installed: the 5 git hooks, the merge driver, .gitattributes, the 3 Claude hooks"
  assert_eq "$SETUP_DEFAULT_RECORD" "$(jq -c .setup .claude/doc-superpowers/installed.json 2>&1)" "the team record written"
  run_setup -- --yes
  assert_eq "nothing to do" "$RUN_OUT" "a third --yes: nothing to do"
  teardown
}

test_setup_refuses_symlinked_record() {
  echo "test: #51 setup --yes never writes a record through a symbolic link: a linked installed.json, a linked directory on its way, a linked installed.local.json: exit 1 before the first step, nothing written, the link's target unchanged"
  setup
  local tgt h before d
  tgt=$(harness_mktemp target.json)
  printf '{"schema_version": 2}\n' > "$tgt"
  h=$(hash_file "$tgt")
  mkdir -p .claude/doc-superpowers
  ln -s "$tgt" .claude/doc-superpowers/installed.json
  before=$(setup_snapshot)
  run_setup -- --yes
  assert_eq "1" "$RUN_RC" "a linked installed.json: exit 1"
  assert_contains "$RUN_ERR" ".claude/doc-superpowers/installed.json is a symbolic link" "…naming it"
  assert_contains "$RUN_ERR" "nothing was changed" "…saying nothing was changed"
  assert_eq "$h" "$(hash_file "$tgt")" "…the link's target unchanged"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written (no step ran)"
  rm .claude/doc-superpowers/installed.json
  rmdir .claude/doc-superpowers
  d=$(harness_mktemp_d elsewhere)
  ln -s "$d" .claude/doc-superpowers
  before=$(setup_snapshot)
  run_setup -- --yes
  assert_eq "1" "$RUN_RC" "a linked .claude/doc-superpowers/: exit 1"
  assert_contains "$RUN_ERR" ".claude/doc-superpowers is a symbolic link" "…naming the link"
  assert_eq "" "$(ls -A "$d")" "…nothing written where it points"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  rm .claude/doc-superpowers
  setup_applied_defaults
  printf '{}\n' > "$tgt"
  h=$(hash_file "$tgt")
  ln -s "$tgt" .claude/doc-superpowers/installed.local.json
  before=$(setup_snapshot)
  run_setup -- --yes --set claude=off
  assert_eq "1" "$RUN_RC" "a linked installed.local.json: exit 1"
  assert_contains "$RUN_ERR" ".claude/doc-superpowers/installed.local.json is a symbolic link" "…naming it"
  assert_eq "$h" "$(hash_file "$tgt")" "…the link's target unchanged"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written: the Claude hooks still installed"
  teardown
}

test_setup_refuses_links_on_step_paths() {
  echo "test: #51 setup --yes refuses a symbolic link at any path a step writes (the review's team and local paths, a directory as a directory), not only at setup's own records: a linked .claude/settings.local.json (install --claude's), .gitattributes (install --git's), .claude/hooks/ (on the way to the hook scripts) exits 1 before the first step, naming the link, nothing written"
  setup
  local tgt d h before
  tgt=$(harness_mktemp target)
  d=$(harness_mktemp_d elsewhere)
  mkdir -p .claude
  printf '{}\n' > "$tgt"
  h=$(hash_file "$tgt")
  ln -s "$tgt" .claude/settings.local.json
  before=$(setup_snapshot)
  run_setup -- --yes
  assert_eq "1" "$RUN_RC" "a linked .claude/settings.local.json: exit 1 (stderr: $RUN_ERR)"
  assert_contains "$RUN_ERR" ".claude/settings.local.json is a symbolic link" "…naming it"
  assert_contains "$RUN_ERR" "nothing was changed" "…saying nothing was changed"
  assert_eq "" "$RUN_OUT" "…no step ran"
  assert_eq "$h" "$(hash_file "$tgt")" "…the link's target unchanged"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written (the merge driver not installed either)"
  teardown
  setup
  printf '*.png binary\n' > "$tgt"
  h=$(hash_file "$tgt")
  ln -s "$tgt" .gitattributes
  before=$(setup_snapshot)
  run_setup -- --yes
  assert_eq "1" "$RUN_RC" "a linked .gitattributes: exit 1 (stderr: $RUN_ERR)"
  assert_contains "$RUN_ERR" ".gitattributes is a symbolic link" "…naming it"
  assert_eq "$h" "$(hash_file "$tgt")" "…the link's target unchanged"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  teardown
  setup
  mkdir -p .claude
  ln -s "$d" .claude/hooks
  before=$(setup_snapshot)
  run_setup -- --yes
  assert_eq "1" "$RUN_RC" "a linked .claude/hooks/: exit 1 (stderr: $RUN_ERR)"
  assert_contains "$RUN_ERR" ".claude/hooks is a symbolic link (on the way to .claude/hooks/doc-superpowers" "…naming the link on the way"
  assert_eq "" "$(ls -A "$d")" "…nothing written where it points"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  teardown
}

test_setup_yes_refusals() {
  echo "test: #51 setup --yes refuses before the first step, writing nothing: a step setup cannot run yet (exit 1, naming it), a plan the model refuses (exit 1), --yes with --dry-run (exit 3)"
  setup
  local before
  before=$(setup_snapshot)
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  setup_lib 'source "$ROOT/scripts/setup/lib-plan.sh"
    source "$ROOT/scripts/setup/lib-exec.sh"
    probe_run
    model_base_init
    plan_build
    PLAN=(record-team "no-such-op	x" claude-install)
    rc=0
    exec_plan || rc=$?
    echo "rc=$rc"'
  assert_contains "$SL_OUT" "setup: no-such-op: not implemented yet" "exec_plan: an op without its op_ function is named"
  assert_contains "$SL_OUT" "rc=1" "…exit 1"
  assert_eq "$before" "$(setup_snapshot)" "…checked before the first step: nothing written (record-team came first)"
  run_setup -- --dry-run --yes
  assert_eq "3" "$RUN_RC" "--dry-run --yes: exit 3"
  assert_contains "$RUN_ERR" "--dry-run" "…naming both"
  run_setup -- --yes --dry-run
  assert_eq "3" "$RUN_RC" "--yes --dry-run: exit 3"
  assert_eq "$before" "$(setup_snapshot)" "nothing written by any of them"
  setup_applied_defaults
  before=$(setup_snapshot)
  run_setup -- --yes --set git=off
  assert_eq "1" "$RUN_RC" "a refused plan (git=off against the team's merge driver): exit 1"
  assert_contains "$RUN_ERR" "nothing was changed" "…saying nothing was changed"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  teardown
}

test_setup_record_writers() {
  echo "test: #51 the record writers: record-team sets .setup in installed.json with jq, keeping every other key byte for byte (.tiers.ci as install --ci wrote it, schema_version 2); install --ci afterwards keeps .setup; a record or exclude block whose content would not change is not written (mtime kept)"
  setup
  local f=.claude/doc-superpowers/installed.json old marker
  inst install --ci --workflows=doc-freshness-pr
  assert_eq "0" "$IRC" "install --ci (output: $(head -c 300 <<<"$IOUT"))"
  old=$(cat "$f")
  run_setup -- --yes
  assert_eq "0" "$RUN_RC" "--yes with a CI-only record: exit 0 (stderr: $RUN_ERR)"
  assert_eq "$old" "$(jq 'del(.setup)' "$f" 2>&1)" "every other key kept, byte for byte (jq's layout is the installer's own)"
  assert_eq "$SETUP_DEFAULT_RECORD" "$(jq -c .setup "$f" 2>&1)" ".setup written"
  inst install --ci --workflows=doc-freshness-pr --cron '0 8 * * 1'
  assert_eq "0" "$IRC" "install --ci afterwards (output: $(head -c 300 <<<"$IOUT"))"
  assert_eq "$SETUP_DEFAULT_RECORD" "$(jq -c .setup "$f" 2>&1)" "…keeps .setup"
  assert_eq "0 8 * * 1" "$(jq -r .tiers.ci.cron "$f" 2>&1)" "…and records its own change"
  run_setup -- --yes --set claude=off
  assert_eq "0" "$RUN_RC" "--yes --set claude=off: exit 0 (stderr: $RUN_ERR)"
  marker=$(harness_mktemp marker)
  sleep 1
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  setup_lib 'source "$ROOT/scripts/setup/lib-plan.sh"
    source "$ROOT/scripts/setup/lib-exec.sh"
    probe_run
    model_base_init
    plan_build
    PLAN_TEAM_SETUP=$(jq -c .setup "$PROBE_STATE_FILE")
    PLAN_LOCAL_RECORD=$(jq -c . "$PROBE_LOCAL_FILE")
    op_record_team
    echo "team wrote=$EXEC_WROTE"
    op_record_local
    echo "local wrote=$EXEC_WROTE"
    op_exclude_local
    echo "exclude rc=$?"'
  assert_eq "0" "$SL_RC" "the writers ran (output: $(head -c 300 <<<"$SL_OUT"))"
  assert_eq "team wrote=0
local wrote=0
exclude rc=0" "$SL_OUT" "an unchanged record is not written; the exclude block is there once"
  assert_eq "" "$(find .claude .git/info -newer "$marker" -print)" "no mtime changed in .claude/ or .git/info/"
  assert_eq "1" "$(grep -c '^# doc-superpowers setup:begin$' .git/info/exclude)" "one exclude block"
  teardown
}

test_setup_exclude_block() {
  echo "test: #51 the local record is kept out of git by setup's own block in info/exclude (not the Claude tier's): written before the record, once, and kept by install --claude and uninstall --claude"
  setup
  local ex=.git/info/exclude
  setup_applied_defaults
  run_setup -- --yes --set claude=off
  assert_eq "0" "$RUN_RC" "--yes --set claude=off: exit 0 (stderr: $RUN_ERR)"
  assert_eq '{"format":1,"overrides":{"claude":false},"search":{"cache":null}}' \
    "$(jq -c . .claude/doc-superpowers/installed.local.json 2>&1)" "the local record: claude off, yours"
  assert_eq "# doc-superpowers setup:begin
.claude/doc-superpowers/installed.local.json
# doc-superpowers setup:end" "$(sed -n '/^# doc-superpowers setup:begin$/,/^# doc-superpowers setup:end$/p' "$ex")" \
    "the exclude block: setup's markers around the local record's path"
  assert_eq "1" "$(grep -c '^# doc-superpowers setup:begin$' "$ex")" "…once"
  assert_true "the local record is ignored by git" git check-ignore -q -- .claude/doc-superpowers/installed.local.json
  assert_contains "$(git status --porcelain -uall)" "installed.json" "…the team record is not (it is committed)"
  assert_not_contains "$(git status --porcelain -uall)" "installed.local.json" "git status does not list the local record"
  inst install --claude
  assert_true "install --claude: still ignored" git check-ignore -q -- .claude/doc-superpowers/installed.local.json
  inst uninstall --claude
  assert_true "uninstall --claude: still ignored" git check-ignore -q -- .claude/doc-superpowers/installed.local.json
  assert_eq "1" "$(grep -c '^# doc-superpowers setup:begin$' "$ex")" "…the block kept, once"
  teardown
}

# --- setup: doc-search: the config, the launcher, the env hook, the build (#51)

# setup_cache_root: a plugin cache holding m/doc-superpowers/9.9.9, a symlink
# to this checkout, and a shim running the dispatcher through that path under
# $BASH_BIN. Sets SETUP_PCACHE (the cache) and SETUP_PCACHE_CMD (the shim):
# with CLAUDE_PLUGIN_CACHE="$SETUP_PCACHE" and SETUP_CMD="$SETUP_PCACHE_CMD",
# setup runs from under the plugin cache, as a marketplace install runs it
# ($ROOT is logical: the link's path, not the checkout's).
setup_cache_root() {
  SETUP_PCACHE=$(harness_mktemp_d pcache)
  mkdir -p "$SETUP_PCACHE/m/doc-superpowers"
  ln -s "$SETUP_ROOT" "$SETUP_PCACHE/m/doc-superpowers/9.9.9"
  SETUP_PCACHE_CMD="$SETUP_PCACHE/ds-shim"
  printf '#!/bin/sh\nexec "%s" "%s" "$@"\n' "$BASH_BIN" "$SETUP_PCACHE/m/doc-superpowers/9.9.9/scripts/doc-superpowers" \
    > "$SETUP_PCACHE_CMD"
  chmod +x "$SETUP_PCACHE_CMD"
}

# The config setup writes for gte: its static config with docs.model set.
SETUP_GTE_MODEL="transformer:gte-modernbert-base"

test_setup_search_write_only_safety() {
  echo "test: #51 the safety proof for doc-search, write only (design §10): setup --yes --set search=on under the stubs and the transport trap, run from under the plugin cache: no stub runs (uv neither), no remote verb; it writes the config (setup's copy of doc-search init's defaults), the launcher and .mcp.json, only the paths the review listed, and no env hook (the launcher finds the plugin cache)"
  setup
  setup_cache_root
  export CLAUDE_PLUGIN_CACHE="$SETUP_PCACHE"
  SETUP_CMD="$SETUP_PCACHE_CMD"
  safety_stubs_on
  setup_yes_as_reviewed "doc-search, write only" --set search=on
  assert_eq "" "$(cat "$STUBLOG")" "no stub ran (uv, curl, … and the transport trap)"
  assert_eq "" "$(safety_gitlog_remote)" "git: no remote verb"
  assert_true "docs/search/config.json is setup's copy of doc-search init's defaults, byte for byte" \
    cmp -s docs/search/config.json "$SETUP_ROOT/scripts/setup/search-config.json"
  assert_true "the launcher" test -f .claude/doc-superpowers/search-mcp.sh
  assert_eq "true" "$(jq '.mcpServers | has("doc-search")' .mcp.json 2>&1)" ".mcp.json holds the doc-search entry"
  assert_true "no env hook: setup ran from under the plugin cache, with the host's cache" \
    test ! -e "$XDG_CONFIG_HOME/doc-search/env.sh"
  assert_eq '{"model":"static"}' "$(jq -c .setup.search .claude/doc-superpowers/installed.json 2>&1)" "the record: doc-search on, static"
  assert_contains "$RUN_OUT" "doc-search init's defaults" "the step writes init's defaults (no config yet)"
  assert_contains "$RUN_OUT" "  git add -- docs/search/config.json" "the git add line names the config"
  setup_assert_noop "doc-search on, write only"
  safety_stubs_off
  unset CLAUDE_PLUGIN_CACHE SETUP_CMD
  teardown
}

test_setup_search_gte_and_cache() {
  echo "test: #51 doc-search's gte model and a cache path (with a space): the config's docs.model; the env hook block, sh -n clean, exporting the cache lines and DOC_SUPERPOWERS_ROOT, the user's lines kept, a re-run byte-identical; per variable: '-' keeps a line, a cache path set back to host drops the cache lines, the block goes only when it would hold no line; an existing config gets docs.model alone"
  setup
  host_stubs Darwin arm64 14.5
  local env="$XDG_CONFIG_HOME/doc-search/env.sh" h got
  mkdir -p "$XDG_CONFIG_HOME/doc-search"
  printf 'export FOO=1\n' > "$env"
  run_setup -- --yes --set search.model=gte --set "search.cache=$TEST_DIR/my cache"
  assert_eq "0" "$RUN_RC" "gte and a cache path: exit 0 (stderr: $RUN_ERR)"
  assert_eq "$SETUP_GTE_MODEL" "$(jq -r .docs.model docs/search/config.json 2>&1)" "the config's docs.model is gte"
  assert_eq "$(jq --arg m "$SETUP_GTE_MODEL" '.docs.model = $m' "$SETUP_ROOT/scripts/setup/search-config.json")" \
    "$(cat docs/search/config.json)" "…init's defaults with docs.model set, nothing else"
  assert_true "the env hook passes sh -n" sh -n "$env"
  # shellcheck disable=SC2016  # expanded by the sh that sources the hook
  got=$(env -i PATH="$REAL_PATH" sh -c '. "$1"; printf "%s|%s|%s|%s" "$SEMBLE_CACHE_LOCATION" "$DOC_SEARCH_CACHE_LOCATION" "$DOC_SUPERPOWERS_ROOT" "$FOO"' _ "$env")
  assert_eq "$TEST_DIR/my cache/semble|$TEST_DIR/my cache/doc-search|$SETUP_ROOT|1" "$got" \
    "sourced in sh: the cache lines, DOC_SUPERPOWERS_ROOT (a run from a clone), and the user's FOO"
  assert_eq "export FOO=1" "$(head -n 1 "$env")" "the user's line is kept, first"
  assert_eq "1" "$(grep -c '^# doc-superpowers setup:begin (managed; edit with doc-superpowers setup)$' "$env")" "one block"
  h=$(hash_file "$env")
  run_setup -- --yes --set search.model=gte --set "search.cache=$TEST_DIR/my cache"
  assert_eq "0|nothing to do" "$RUN_RC|$RUN_OUT" "a second run: nothing to do"
  assert_eq "$h" "$(hash_file "$env")" "…the env hook byte-identical"
  # A cache path set back to host: the cache lines go, the root line stays.
  run_setup -- --yes --set search.cache=host
  assert_eq "0" "$RUN_RC" "search.cache=host: exit 0 (stderr: $RUN_ERR)"
  assert_eq "export FOO=1
# doc-superpowers setup:begin (managed; edit with doc-superpowers setup)
export DOC_SUPERPOWERS_ROOT='$SETUP_ROOT'
# doc-superpowers setup:end" "$(cat "$env")" "the cache lines removed, DOC_SUPERPOWERS_ROOT kept, the user's line kept"
  assert_eq "null" "$(jq -c .search.cache .claude/doc-superpowers/installed.local.json 2>&1)" "the local record: the host's cache"
  # From under the plugin cache: the root line is '-', kept as it is.
  setup_cache_root
  SETUP_CMD="$SETUP_PCACHE_CMD"
  run_setup CLAUDE_PLUGIN_CACHE="$SETUP_PCACHE" -- --yes --set "search.cache=$TEST_DIR/c2"
  assert_eq "0" "$RUN_RC" "from the plugin cache, a cache path: exit 0 (stderr: $RUN_ERR)"
  assert_eq "export FOO=1
# doc-superpowers setup:begin (managed; edit with doc-superpowers setup)
export SEMBLE_CACHE_LOCATION='$TEST_DIR/c2/semble'
export DOC_SEARCH_CACHE_LOCATION='$TEST_DIR/c2/doc-search'
export DOC_SUPERPOWERS_ROOT='$SETUP_ROOT'
# doc-superpowers setup:end" "$(cat "$env")" "the cache lines written, the root line ('-') kept as it was"
  # The root line gone by hand: setting the cache back to host leaves no line,
  # so the block goes; the user's line stays.
  sed -i.bak '/^export DOC_SUPERPOWERS_ROOT=/d' "$env"
  rm -f "$env.bak"
  run_setup CLAUDE_PLUGIN_CACHE="$SETUP_PCACHE" -- --yes --set search.cache=host
  assert_eq "0" "$RUN_RC" "from the plugin cache, back to host: exit 0 (stderr: $RUN_ERR)"
  assert_eq "export FOO=1" "$(cat "$env")" "the block removed (it would hold no line); the user's line kept"
  run_setup CLAUDE_PLUGIN_CACHE="$SETUP_PCACHE" -- --yes
  assert_eq "0|nothing to do" "$RUN_RC|$RUN_OUT" "…and then nothing to do"
  unset SETUP_CMD
  # An existing config: docs.model alone changes; the review says so.
  mkdir -p docs/search
  printf '{"docs": {"model": "%s", "include": ["x.md"]}, "extra": 1}\n' "$SETUP_GTE_MODEL" > docs/search/config.json
  run_setup -- --dry-run --set search.model=static
  assert_contains "$(review_section 'Steps:')" "sets docs.model" "an existing config: the step sets docs.model"
  assert_not_contains "$(review_section 'Steps:')" "init's defaults" "…and does not claim init's defaults"
  run_setup -- --yes --set search.model=static
  assert_eq "0" "$RUN_RC" "static over an existing gte config: exit 0 (stderr: $RUN_ERR)"
  assert_eq '{"docs":{"model":null,"include":["x.md"]},"extra":1}' "$(jq -c . docs/search/config.json 2>&1)" \
    "only docs.model changed (to the static model, null)"
  # The env hook writer checks its result with sh -n before the mv.
  printf 'export FOO=1\n' > "$env"
  h=$(hash_file "$env")
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  setup_lib 'source "$ROOT/scripts/setup/lib-plan.sh"
    source "$ROOT/scripts/setup/lib-exec.sh"
    rc=0
    _exec_write "$XDG_CONFIG_HOME/doc-search/env.sh" "if then fi (" _exec_sh_n || rc=$?
    echo "rc=$rc"'
  assert_contains "$SL_OUT" "rc=1" "_exec_write with the sh -n check: a result that does not parse is refused"
  assert_contains "$SL_OUT" "sh -n" "…saying why"
  assert_eq "$h" "$(hash_file "$env")" "…the file unchanged"
  assert_eq "" "$(find "$XDG_CONFIG_HOME/doc-search" -name '.env.sh.*')" "…no temp file left"
  SETUP_PATH=""
  teardown
}

test_setup_build_needs_consent() {
  echo "test: #51 nothing downloads without consent: setup --yes --set search=on runs no uv; --yes --set search=on --build runs the uv stub once, through the launcher (run --project … doc-search index); the review of a build names uv's cache, the plugin's search/.venv and the Hugging Face cache, with sizes"
  setup
  local out
  safety_stubs_on
  run_setup -- --yes --set search=on
  assert_eq "0" "$RUN_RC" "--yes --set search=on: exit 0 (stderr: $RUN_ERR)"
  assert_eq "" "$(cat "$STUBLOG")" "…uv not invoked"
  run_setup UV_CACHE_DIR= HF_HOME= XDG_CACHE_HOME= -- --dry-run --set search=on --build
  assert_eq "0" "$RUN_RC" "--dry-run --build: exit 0 (stderr: $RUN_ERR)"
  out=$(review_section 'Local to you (outside the repository):')
  assert_contains "$out" "  $HOME/.cache/uv  " "the build's writes: uv's cache (its default)"
  assert_contains "$out" "  $SETUP_ROOT/search/.venv  " "…the plugin's search/.venv"
  assert_contains "$out" "  $HOME/.cache/huggingface  " "…the Hugging Face cache (its default)"
  assert_contains "$out" "about" "…with sizes"
  run_setup UV_CACHE_DIR="$TEST_DIR/uvc" HF_HOME="$TEST_DIR/hf" -- --dry-run --set search=on --build
  out=$(review_paths 'Local to you (outside the repository):')
  assert_true "UV_CACHE_DIR is followed" grep -qxF "$TEST_DIR/uvc" <<<"$out"
  assert_true "HF_HOME is followed" grep -qxF "$TEST_DIR/hf" <<<"$out"
  assert_eq "" "$(cat "$STUBLOG")" "the dry-runs ran no uv"
  run_setup -- --yes --set search=on --build
  assert_eq "0" "$RUN_RC" "--yes --set search=on --build: exit 0 (stderr: $RUN_ERR)"
  assert_eq "1" "$(grep -c . "$STUBLOG")" "the uv stub ran once, and no other stub"
  out=$(cat "$STUBLOG")
  assert_contains "$out" "/uv run --project $SETUP_ROOT/search " "…uv run --project <the plugin running setup>/search (DOC_SUPERPOWERS_ROOT)"
  assert_contains "$out" "doc-search index" "…doc-search index"
  assert_eq "" "$(safety_gitlog_remote)" "git: no remote verb"
  safety_stubs_off
  teardown
}

test_setup_search_untick_keeps_config() {
  echo "test: #51 doc-search unticked: --yes --set search=off removes the launcher and the .mcp.json entry, keeps docs/search/config.json (setup never removes a switch), and says so"
  setup
  run_setup -- --yes --set search=on
  assert_eq "0" "$RUN_RC" "search on: exit 0 (stderr: $RUN_ERR)"
  run_setup -- --yes --set search=off
  assert_eq "0" "$RUN_RC" "search off: exit 0 (stderr: $RUN_ERR)"
  assert_true "the launcher removed" test ! -e .claude/doc-superpowers/search-mcp.sh
  assert_eq "false" "$(if [ -f .mcp.json ]; then jq '.mcpServers // {} | has("doc-search")' .mcp.json; else echo false; fi)" \
    "the .mcp.json entry removed"
  assert_true "docs/search/config.json kept" test -f docs/search/config.json
  assert_contains "$RUN_OUT" "docs/search/config.json is left in place" "…and setup says so"
  assert_eq "null" "$(jq -c .setup.search .claude/doc-superpowers/installed.json 2>&1)" "the record: doc-search off"
  run_setup -- --yes
  assert_eq "0|nothing to do" "$RUN_RC|$RUN_OUT" "then nothing to do (the config left in place is not a step)"
  teardown
}

test_setup_no_uv_build_refused() {
  echo "test: #51 a host without uv: --yes --set search=on still writes (exit 0); --yes --set search=on --build is refused at plan time (exit 1, uv not found, nothing written); the item itself is not disabled"
  setup
  local before
  SETUP_PATH=$(path_without uv)
  before=$(setup_snapshot)
  run_setup -- --yes --set search=on --build
  assert_eq "1" "$RUN_RC" "--build without uv: exit 1"
  assert_contains "$RUN_ERR" "uv not found" "…uv not found"
  assert_contains "$RUN_ERR" "nothing was changed" "…nothing was changed"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  run_setup -- --list
  assert_eq "" "$(list_field search 5)" "--list: doc-search has no disabled reason (no uv disables the build, not the item)"
  run_setup -- --yes --set search=on
  assert_eq "0" "$RUN_RC" "--yes --set search=on without uv: exit 0 (stderr: $RUN_ERR)"
  assert_true "…the config written" test -f docs/search/config.json
  assert_true "…the launcher" test -f .claude/doc-superpowers/search-mcp.sh
  SETUP_PATH=""
  teardown
}

# --- setup: the harness entries (#51) -----------------------------------------

# The Codex block, exactly (design §8).
SETUP_CODEX_BLOCK=$(cat <<'EOF'
# doc-superpowers setup:begin doc-search
[mcp_servers.doc-search]
command = "sh"
args = ["-c", "cd \"$(git rev-parse --show-toplevel)\" && exec sh .claude/doc-superpowers/search-mcp.sh serve"]
startup_timeout_sec = 60
# doc-superpowers setup:end doc-search
EOF
)
SETUP_ALL_HARNESSES="claude-code,codex,cursor,opencode,gemini"

# harness_states: "<h>=<harness_entry_state h>" for the five, in the fixture.
harness_states() {
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  setup_lib 'probe_run
    for h in claude-code codex cursor opencode gemini; do echo "$h=$(harness_entry_state "$h")"; done'
  printf '%s\n' "$SL_OUT"
}

test_setup_harness_entries() {
  echo "test: #51 doc-search's entries for every harness: --yes --set search=on --set harness=<all five> writes .mcp.json (install --search), .codex/config.toml (setup's marked block, exactly), .cursor/mcp.json, opencode.json (with \$schema, the file being created) and .gemini/settings.json, each as references/search.md gives it; the review lists all five under Committed for the team and names Codex's trust requirement; each file parses and each harness_entry_state is registered; a second run is nothing to do"
  setup
  local out f h
  safety_stubs_on
  run_setup -- --dry-run --set search=on --set harness=$SETUP_ALL_HARNESSES
  assert_eq "0" "$RUN_RC" "--dry-run: exit 0 (stderr: $RUN_ERR)"
  out=$(review_paths 'Committed for the team:')
  for f in .mcp.json .codex/config.toml .cursor/mcp.json opencode.json .gemini/settings.json; do
    assert_true "the review lists $f under Committed for the team" grep -qxF "$f" <<<"$out"
  done
  assert_contains "$RUN_OUT" "trusted" "the review names Codex's trust requirement"
  setup_yes_as_reviewed "all five harnesses" --set search=on --set harness=$SETUP_ALL_HARNESSES
  assert_contains "$RUN_OUT" "trusted" "--yes names Codex's trust requirement too"
  for f in .mcp.json .cursor/mcp.json opencode.json .gemini/settings.json; do
    assert_true "$f parses (jq -e .)" jq -e . "$f"
  done
  assert_eq "1" "$(grep -c '^\[mcp_servers.doc-search\]' .codex/config.toml)" ".codex/config.toml: one doc-search table"
  assert_eq "$SETUP_CODEX_BLOCK" "$(cat .codex/config.toml)" "…the marked block, exactly (a new file holds nothing else)"
  assert_eq '{"mcpServers":{"doc-search":{"command":"sh","args":["-c","cd \"$1\" && exec sh .claude/doc-superpowers/search-mcp.sh serve","sh","${workspaceFolder}"]}}}' \
    "$(jq -c . .cursor/mcp.json)" ".cursor/mcp.json: the sh -c 'cd \"\$1\" && …' sh \${workspaceFolder} form"
  assert_eq '{"mcpServers":{"doc-search":{"command":"sh","args":[".claude/doc-superpowers/search-mcp.sh","serve"]}}}' \
    "$(jq -c . .gemini/settings.json)" ".gemini/settings.json: mcpServers"
  assert_eq '{"$schema":"https://opencode.ai/config.json","mcp":{"doc-search":{"type":"local","command":["sh","-c","cd \"$(git rev-parse --show-toplevel)\" && exec sh .claude/doc-superpowers/search-mcp.sh serve"],"timeout":60000}}}' \
    "$(jq -c . opencode.json)" "opencode.json: mcp, and \$schema (setup created the file)"
  out=$(harness_states)
  for h in claude-code codex cursor opencode gemini; do
    assert_contains "$out" "$h=registered" "harness_entry_state $h: registered"
  done
  assert_eq "$(jq -nc '["claude-code","codex","cursor","opencode","gemini"]')" "$(jq -c .setup.harnesses .claude/doc-superpowers/installed.json)" "the record lists the five"
  setup_assert_noop "all five harnesses"
  assert_eq "" "$(cat "$STUBLOG")" "no stub ran"
  safety_stubs_off
  teardown
}

test_setup_harness_file_names() {
  echo "test: #51 harness_file names each harness's project file"
  setup
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  setup_lib 'for h in claude-code codex cursor opencode gemini; do echo "$h=$(harness_file "$h")"; done'
  assert_eq ".mcp.json
.codex/config.toml
.cursor/mcp.json
opencode.json
.gemini/settings.json" "$(sed 's/^[a-z-]*=//' <<<"$SL_OUT")" "the five files, in catalog order"
  teardown
}

test_setup_harness_keeps_other_content() {
  echo "test: #51 an existing harness file keeps every other byte or key: .cursor/mcp.json, .gemini/settings.json and opencode.json keep their other servers and keys (no \$schema added to an existing opencode.json); .codex/config.toml keeps 'model', its [mcp_servers.other] table and its comments byte for byte, the block after them; a second run adds no second block; unticking codex removes exactly the block, the file otherwise byte-identical; a file without a final newline gets one before the block; doc-search off takes every entry out"
  setup
  local orig
  orig=$(harness_mktemp codex.orig)
  mkdir -p .cursor .gemini .codex
  printf '{"mcpServers":{"other":{"command":"x"}},"theme":"dark"}\n' > .cursor/mcp.json
  printf '{"general":{"vimMode":true},"mcpServers":{"other":{"url":"https://example.invalid/mcp"}}}\n' > .gemini/settings.json
  printf '{"model":"m","mcp":{"other":{"type":"remote","url":"https://example.invalid/mcp"}}}\n' > opencode.json
  printf '# my codex settings\nmodel = "x"\n\n[mcp_servers.other]\ncommand = "other-server"   # keep me\nargs = ["--flag"]\n' > .codex/config.toml
  cp .codex/config.toml "$orig"
  run_setup -- --yes --set search=on --set harness=$SETUP_ALL_HARNESSES
  assert_eq "0" "$RUN_RC" "--yes: exit 0 (stderr: $RUN_ERR)"
  assert_eq '{"mcpServers":{"other":{"command":"x"},"doc-search":{"command":"sh","args":["-c","cd \"$1\" && exec sh .claude/doc-superpowers/search-mcp.sh serve","sh","${workspaceFolder}"]}},"theme":"dark"}' \
    "$(jq -c . .cursor/mcp.json)" ".cursor/mcp.json: other server and key kept, doc-search added"
  assert_eq '{"general":{"vimMode":true},"mcpServers":{"other":{"url":"https://example.invalid/mcp"},"doc-search":{"command":"sh","args":[".claude/doc-superpowers/search-mcp.sh","serve"]}}}' \
    "$(jq -c . .gemini/settings.json)" ".gemini/settings.json: other keys kept"
  assert_eq '{"model":"m","mcp":{"other":{"type":"remote","url":"https://example.invalid/mcp"},"doc-search":{"type":"local","command":["sh","-c","cd \"$(git rev-parse --show-toplevel)\" && exec sh .claude/doc-superpowers/search-mcp.sh serve"],"timeout":60000}}}' \
    "$(jq -c . opencode.json)" "opencode.json: other keys kept, no \$schema added to an existing file"
  assert_true ".codex/config.toml: every original byte comes first" cmp -s "$orig" <(head -c "$(wc -c < "$orig")" .codex/config.toml)
  assert_eq "$SETUP_CODEX_BLOCK" "$(tail -n 6 .codex/config.toml)" "…then the block"
  assert_eq "1" "$(grep -c 'setup:begin doc-search' .codex/config.toml)" "…one block"
  run_setup -- --yes --set search=on --set harness=$SETUP_ALL_HARNESSES
  assert_eq "0|nothing to do" "$RUN_RC|$RUN_OUT" "a second run: nothing to do"
  assert_eq "1" "$(grep -c 'setup:begin doc-search' .codex/config.toml)" "…no second block"
  run_setup -- --yes --set search=on --set harness=claude-code,cursor,opencode,gemini
  assert_eq "0" "$RUN_RC" "untick codex: exit 0 (stderr: $RUN_ERR)"
  assert_true "…the file is byte-identical to the original" cmp -s "$orig" .codex/config.toml
  assert_eq "true" "$(jq '.mcpServers | has("doc-search")' .cursor/mcp.json)" "…the other entries stay"
  printf 'model = "y"' > .codex/config.toml
  run_setup -- --yes --set search=on --set harness=$SETUP_ALL_HARNESSES
  assert_eq "0" "$RUN_RC" "no final newline: exit 0 (stderr: $RUN_ERR)"
  assert_eq 'model = "y"
'"$SETUP_CODEX_BLOCK" "$(cat .codex/config.toml)" "…the line kept, a newline added, then the block"
  run_setup -- --yes --set search=on --set harness=claude-code,cursor,opencode,gemini
  assert_eq 'model = "y"' "$(cat .codex/config.toml)" "…removal leaves the original line"
  run_setup -- --yes --set search=on --set harness=$SETUP_ALL_HARNESSES
  run_setup -- --yes --set search=off
  assert_eq "0" "$RUN_RC" "doc-search off: exit 0 (stderr: $RUN_ERR)"
  assert_eq '{"mcpServers":{"other":{"command":"x"}},"theme":"dark"}' "$(jq -c . .cursor/mcp.json)" "doc-search off: .cursor/mcp.json keeps its server and its other key"
  assert_eq '{"model":"m","mcp":{"other":{"type":"remote","url":"https://example.invalid/mcp"}}}' "$(jq -c . opencode.json)" "…opencode.json too"
  assert_eq '{"general":{"vimMode":true},"mcpServers":{"other":{"url":"https://example.invalid/mcp"}}}' "$(jq -c . .gemini/settings.json)" "…and .gemini/settings.json"
  assert_eq 'model = "y"' "$(cat .codex/config.toml)" "…and .codex/config.toml"
  teardown
}

test_setup_harness_removal_keeps_files() {
  echo "test: #51 removal takes out only setup's entry (the doc-search key; the marked Codex block) and never deletes a file, a directory or the server table, even when setup created them: after add and untick, .cursor/mcp.json holds {\"mcpServers\":{}}, opencode.json its \$schema and an empty mcp, .codex/config.toml is empty; a committed {\"mcpServers\":{}}, an empty .codex/config.toml and a user's empty mcp key stay as they were; the review line says the file stays"
  setup
  local before
  run_setup -- --yes --set search=on --set harness=$SETUP_ALL_HARNESSES
  assert_eq "0" "$RUN_RC" "all five: exit 0 (stderr: $RUN_ERR)"
  run_setup -- --dry-run --set harness=claude-code
  assert_contains "$RUN_OUT" "the file stays" "the review says the file stays"
  run_setup -- --yes --set harness=claude-code
  assert_eq "0" "$RUN_RC" "untick the four: exit 0 (stderr: $RUN_ERR)"
  assert_eq "" "$(cat .codex/config.toml)" ".codex/config.toml stays, empty"
  assert_eq "0" "$(wc -c < .codex/config.toml | tr -d ' ')" "…zero bytes"
  assert_eq '{"mcpServers":{}}' "$(jq -c . .cursor/mcp.json)" ".cursor/mcp.json stays, its server table empty"
  assert_eq '{"$schema":"https://opencode.ai/config.json","mcp":{}}' "$(jq -c . opencode.json)" "opencode.json stays"
  assert_eq '{"mcpServers":{}}' "$(jq -c . .gemini/settings.json)" ".gemini/settings.json stays"
  assert_true ".mcp.json stays (Claude Code's entry)" test -f .mcp.json
  assert_eq "$(jq -nc '["claude-code"]')" "$(jq -c .setup.harnesses .claude/doc-superpowers/installed.json)" "the record: claude-code"
  setup_assert_noop "after the entries went"
  teardown
  # Files the team already had.
  setup
  mkdir -p .cursor .codex
  printf '{"mcpServers":{}}\n' > .cursor/mcp.json
  : > .codex/config.toml
  printf '{"mcp":{}}\n' > opencode.json
  before=$(setup_snapshot)
  run_setup -- --yes --set search=on --set harness=claude-code,codex,cursor,opencode
  assert_eq "0" "$RUN_RC" "files the team had: exit 0 (stderr: $RUN_ERR)"
  run_setup -- --yes --set harness=claude-code
  assert_eq "0" "$RUN_RC" "untick: exit 0 (stderr: $RUN_ERR)"
  assert_eq '{"mcpServers":{}}' "$(jq -c . .cursor/mcp.json)" "a committed {\"mcpServers\":{}} stays"
  assert_eq "0" "$(wc -c < .codex/config.toml | tr -d ' ')" "an empty .codex/config.toml stays, empty"
  assert_eq '{"mcp":{}}' "$(jq -c . opencode.json)" "a user's empty mcp key stays"
  teardown
}

test_setup_harness_user_entries_kept() {
  echo "test: #51 an entry the user wrote is never setup's to remove: with no record and doc-search off, a plain --dry-run and --yes leave a hand-written .cursor/mcp.json doc-search entry (and the file) alone; so does a recorded run (harness=claude-code) over a contributor's hand-added entry; unticking a harness leaves an entry that differs from setup's; only a registered entry goes, when this run unticks its harness or turns doc-search off; ticking a harness whose file holds a different doc-search entry is refused before any step (exit 1, naming the file and the key), and the dry-run says so"
  setup
  local mine before
  mkdir -p .cursor
  mine='{"mcpServers":{"doc-search":{"command":"sh","args":["my/own/launcher.sh","serve"]}}}'
  printf '%s\n' "$mine" > .cursor/mcp.json
  cp .cursor/mcp.json "$TEST_DIR/cursor.orig"
  run_setup -- --dry-run
  assert_eq "0" "$RUN_RC" "no record, a hand-written entry: --dry-run exit 0 (stderr: $RUN_ERR)"
  assert_not_contains "$RUN_OUT" "doc-search server entry" "…it plans nothing about the entry"
  assert_not_contains "$RUN_OUT" ".cursor/mcp.json" "…and does not list the file"
  run_setup -- --yes
  assert_eq "0" "$RUN_RC" "…--yes: exit 0 (stderr: $RUN_ERR)"
  assert_true "…the file is byte-identical" cmp -s "$TEST_DIR/cursor.orig" .cursor/mcp.json
  assert_eq "$(jq -nc '["claude-code"]')" "$(jq -c .setup.harnesses .claude/doc-superpowers/installed.json)" "…and the record lists claude-code alone"
  # The documented hand-added entry (exactly setup's), against a record without cursor, doc-search off.
  printf '%s\n' '{"mcpServers":{"doc-search":{"command":"sh","args":["-c","cd \"$1\" && exec sh .claude/doc-superpowers/search-mcp.sh serve","sh","${workspaceFolder}"]}}}' > .cursor/mcp.json
  cp .cursor/mcp.json "$TEST_DIR/cursor.orig"
  run_setup -- --yes
  assert_eq "0" "$RUN_RC" "a recorded run over a contributor's registered entry: exit 0 (stderr: $RUN_ERR)"
  assert_true "…the file is byte-identical" cmp -s "$TEST_DIR/cursor.orig" .cursor/mcp.json
  # Ticking over a different entry: refused before any step.
  printf '%s\n' "$mine" > .cursor/mcp.json
  run_setup -- --dry-run --set search=on --set harness=claude-code,cursor
  assert_eq "0" "$RUN_RC" "ticking cursor over a different entry: --dry-run exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "Not setup's" "…the dry-run says it is not setup's"
  assert_contains "$RUN_OUT" ".cursor/mcp.json" "…naming the file"
  before=$(setup_snapshot)
  run_setup -- --yes --set search=on --set harness=claude-code,cursor
  assert_eq "1" "$RUN_RC" "…--yes: exit 1"
  assert_contains "$RUN_ERR" ".cursor/mcp.json" "…naming the file"
  assert_contains "$RUN_ERR" '"doc-search"' "…and the key"
  assert_contains "$RUN_ERR" "nothing was changed" "…nothing was changed"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written (no config, no launcher)"
  # Unticking a harness whose entry was edited by hand; only the registered ones go.
  printf '{}\n' > .cursor/mcp.json
  run_setup -- --yes --set search=on --set harness=$SETUP_ALL_HARNESSES
  assert_eq "0" "$RUN_RC" "all five, after removing the entry: exit 0 (stderr: $RUN_ERR)"
  jq '.mcpServers["doc-search"].args = ["mine"]' .cursor/mcp.json > .cursor/mcp.tmp && mv .cursor/mcp.tmp .cursor/mcp.json
  cp .cursor/mcp.json "$TEST_DIR/cursor.orig"
  run_setup -- --yes --set harness=claude-code,codex,opencode,gemini
  assert_eq "0" "$RUN_RC" "untick cursor, its entry edited by hand: exit 0 (stderr: $RUN_ERR)"
  assert_true "…its file is untouched" cmp -s "$TEST_DIR/cursor.orig" .cursor/mcp.json
  run_setup -- --yes --set search=off
  assert_eq "0" "$RUN_RC" "doc-search off: exit 0 (stderr: $RUN_ERR)"
  assert_true "…the hand-edited entry is still untouched" cmp -s "$TEST_DIR/cursor.orig" .cursor/mcp.json
  assert_eq "false" "$(jq '.mcp | has("doc-search")' opencode.json)" "…while the registered entries went (opencode)"
  assert_eq "false" "$(jq '.mcpServers | has("doc-search")' .gemini/settings.json)" "…(gemini)"
  teardown
}

test_setup_codex_user_definitions() {
  echo "test: #51 a Codex file whose own lines define doc-search is refused untouched (exit 1, already defines [mcp_servers.doc-search]), in every spelling: a quoted header, a subtable, a doc-search key (and a dotted one) under [mcp_servers], a top-level mcp_servers.doc-search key, an inline mcp_servers table; a doc-search key in another table, and a comment, are not definitions"
  setup
  local before body i=0
  mkdir -p .codex
  for body in \
    '[mcp_servers]
doc-search = { command = "mine" }' \
    '[mcp_servers]
"doc-search".command = "mine"' \
    'mcp_servers.doc-search.command = "mine"
model = "x"' \
    '[mcp_servers."doc-search"]
command = "mine"' \
    '[ mcp_servers . doc-search . env ]
A = "1"' \
    'mcp_servers = { other = { command = "x" } }' \
    'model = "x"
[mcp_servers]
other = { command = "x" }
doc-search.args = ["a"]'; do
    i=$((i + 1))
    printf '%s\n' "$body" > .codex/config.toml
    before=$(setup_snapshot)
    run_setup -- --yes --set search=on --set harness=claude-code,codex
    assert_eq "1" "$RUN_RC" "definition $i: exit 1"
    assert_contains "$RUN_ERR" "already defines [mcp_servers.doc-search]" "definition $i: already defines [mcp_servers.doc-search]"
    assert_eq "$before" "$(setup_snapshot)" "definition $i: nothing written"
  done
  printf '%s\n' '# [mcp_servers.doc-search] is what setup writes' '[mcp_servers.other]' 'doc-search = "a value, not a server"' > .codex/config.toml
  run_setup -- --yes --set search=on --set harness=claude-code,codex
  assert_eq "0" "$RUN_RC" "a comment and a doc-search key in another table: exit 0 (stderr: $RUN_ERR)"
  assert_eq "1" "$(grep -c '^\[mcp_servers.doc-search\]' .codex/config.toml)" "…the block is added"
  teardown
}

test_setup_harness_review_matches_exec() {
  echo "test: #51 the review's Then commit: line equals the executor's for a harness removal: an untracked .cursor/mcp.json with other content, whose entry goes, is on both (the file is not a deleted path)"
  setup
  local want
  mkdir -p .cursor
  printf '{"mcpServers":{"other":{"command":"x"}}}\n' > .cursor/mcp.json
  run_setup -- --yes --set search=on --set harness=claude-code,cursor
  assert_eq "0" "$RUN_RC" "cursor on: exit 0 (stderr: $RUN_ERR)"
  run_setup -- --dry-run --set harness=claude-code
  assert_eq "0" "$RUN_RC" "--dry-run untick: exit 0 (stderr: $RUN_ERR)"
  want=$(review_section 'Then commit:')
  assert_contains "$want" ".cursor/mcp.json" "the review's git add line names the untracked file"
  run_setup -- --yes --set harness=claude-code
  assert_eq "0" "$RUN_RC" "--yes untick: exit 0 (stderr: $RUN_ERR)"
  assert_eq "$want" "$(review_section 'Then commit:')" "the executor's git add line is the review's"
  assert_eq '{"mcpServers":{"other":{"command":"x"}}}' "$(jq -c . .cursor/mcp.json)" "the other server stays"
  teardown
}

test_setup_codex_refresh_and_ending() {
  echo "test: #51 setup's Codex block is refreshed when its content differs (a hand-edited or older one: the plan says refresh, --yes puts the current block back in place, a second run is nothing to do); a file's own ending is restored on removal: without a final newline, with one, with trailing blank lines, and a block with text after it"
  setup
  local orig orig_text
  orig=$(harness_mktemp codex.orig)
  run_setup -- --yes --set search=on --set harness=claude-code,codex
  assert_eq "0" "$RUN_RC" "codex on: exit 0 (stderr: $RUN_ERR)"
  sed -i.bak 's/startup_timeout_sec = 60/startup_timeout_sec = 5/' .codex/config.toml
  rm -f .codex/config.toml.bak
  run_setup -- --dry-run --set search=on --set harness=claude-code,codex
  assert_contains "$(review_section 'Steps:')" "refresh the doc-search server entry for Codex" "an edited block: the plan refreshes it"
  run_setup -- --yes --set search=on --set harness=claude-code,codex
  assert_eq "0" "$RUN_RC" "refresh: exit 0 (stderr: $RUN_ERR)"
  assert_eq "$SETUP_CODEX_BLOCK" "$(cat .codex/config.toml)" "…the current block is back"
  run_setup -- --yes --set search=on --set harness=claude-code,codex
  assert_eq "0|nothing to do" "$RUN_RC|$RUN_OUT" "…and then nothing to do"
  # Endings: add, then untick, gives the original bytes back.
  for orig_text in 'model = "x"' 'model = "x"
' 'model = "x"


' ''; do
    printf '%s' "$orig_text" > .codex/config.toml
    cp .codex/config.toml "$orig"
    run_setup -- --yes --set search=on --set harness=claude-code,codex
    assert_eq "0" "$RUN_RC" "an ending: add: exit 0 (stderr: $RUN_ERR)"
    assert_eq "1" "$(grep -c 'setup:begin doc-search' .codex/config.toml)" "…one block"
    run_setup -- --yes --set search=on --set harness=claude-code
    assert_eq "0" "$RUN_RC" "…untick: exit 0 (stderr: $RUN_ERR)"
    assert_true "…the original bytes are back ($(wc -c < "$orig" | tr -d ' ') bytes)" cmp -s "$orig" .codex/config.toml
  done
  # A block with the user's text after it.
  printf 'model = "x"\n' > .codex/config.toml
  run_setup -- --yes --set search=on --set harness=claude-code,codex
  printf '[other]\nkey = 1\n' >> .codex/config.toml
  run_setup -- --yes --set search=on --set harness=claude-code
  assert_eq 'model = "x"
[other]
key = 1' "$(cat .codex/config.toml)" "text after the block: only the block went"
  teardown
}

test_setup_harness_refuses() {
  echo "test: #51 a harness file that is not the expected shape is refused before any step runs (exit 1, nothing written, the file unchanged): opencode.json holding [], a .cursor/mcp.json that is not JSON, a .gemini/settings.json whose mcpServers is a list, .codex/config.toml with an unmarked [mcp_servers.doc-search] (already defines …), one with a begin marker and no end marker, a harness file that is a symbolic link"
  setup
  local before f
  printf '[]\n' > opencode.json
  before=$(setup_snapshot)
  run_setup -- --yes --set search=on --set harness=claude-code,opencode
  assert_eq "1" "$RUN_RC" "opencode.json holding []: exit 1"
  assert_contains "$RUN_ERR" "opencode.json" "…naming the file"
  assert_contains "$RUN_ERR" "nothing was changed" "…saying nothing was changed"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written: no config, no launcher, no .mcp.json, no record"
  run_setup -- --yes --set search=on --set harness=claude-code,opencode
  assert_eq "1" "$RUN_RC" "…and again: still exit 1"
  rm -f opencode.json
  mkdir -p .cursor
  printf '{ // a comment\n  "mcpServers": {}\n}\n' > .cursor/mcp.json
  before=$(setup_snapshot)
  run_setup -- --yes --set search=on --set harness=claude-code,cursor
  assert_eq "1" "$RUN_RC" "a .cursor/mcp.json that is not JSON: exit 1"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  rm -rf .cursor
  mkdir -p .gemini
  printf '{"mcpServers":[1]}\n' > .gemini/settings.json
  before=$(setup_snapshot)
  run_setup -- --yes --set search=on --set harness=claude-code,gemini
  assert_eq "1" "$RUN_RC" "mcpServers a list: exit 1"
  assert_contains "$RUN_ERR" "mcpServers" "…naming the key"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  rm -rf .gemini
  mkdir -p .codex
  f='model = "x"

[mcp_servers.doc-search]
command = "mine"
'
  printf '%s' "$f" > .codex/config.toml
  before=$(setup_snapshot)
  run_setup -- --yes --set search=on --set harness=claude-code,codex
  assert_eq "1" "$RUN_RC" "an unmarked [mcp_servers.doc-search]: exit 1"
  assert_contains "$RUN_ERR" "already defines [mcp_servers.doc-search]" "…already defines [mcp_servers.doc-search]"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written, the file unchanged"
  run_setup -- --yes --set harness=claude-code
  assert_eq "0" "$RUN_RC" "unticking codex does not touch the user's table (exit 0, stderr: $RUN_ERR)"
  assert_eq "${f%$'\n'}" "$(cat .codex/config.toml)" "…it is still there"
  printf '# doc-superpowers setup:begin doc-search\n[mcp_servers.doc-search]\ncommand = "sh"\n' > .codex/config.toml
  before=$(setup_snapshot)
  run_setup -- --yes --set search=on --set harness=claude-code,codex
  assert_eq "1" "$RUN_RC" "a begin marker with no end marker: exit 1"
  assert_contains "$RUN_ERR" "end marker" "…naming the end marker"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  rm -rf .codex
  mkdir -p .cursor "$TEST_DIR/elsewhere"
  printf '{}\n' > "$TEST_DIR/elsewhere/mcp.json"
  ln -s "$TEST_DIR/elsewhere/mcp.json" .cursor/mcp.json
  before=$(setup_snapshot)
  run_setup -- --yes --set search=on --set harness=claude-code,cursor
  assert_eq "1" "$RUN_RC" "a symbolic link as the harness file: exit 1"
  assert_contains "$RUN_ERR" "symbolic link" "…saying so"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  teardown
}

test_setup_codex_block_idempotent() {
  echo "test: #51 the Codex block: harness_entry_state reads absent, registered, different (the block edited by hand; an unmarked table); harness_entry_add replaces an edited block in place and never adds a second; harness_entry_remove removes exactly the block; an unmarked table is neither replaced nor removed, and is not setup's entry"
  setup
  local before
  mkdir -p .codex
  printf 'a = 1\n' > .codex/config.toml
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  setup_lib 'source "$ROOT/scripts/setup/lib-plan.sh"
    source "$ROOT/scripts/setup/lib-exec.sh"
    probe_run
    f=.codex/config.toml
    echo "s0=$(harness_entry_state codex)"
    harness_entry_add codex; echo "add=$?"
    echo "s1=$(harness_entry_state codex)"
    harness_entry_add codex; echo "add2=$?"
    echo "begins=$(grep -c "setup:begin doc-search" $f)"
    sed -i.bak "s/startup_timeout_sec = 60/startup_timeout_sec = 5/" $f; rm -f $f.bak
    echo "s2=$(harness_entry_state codex)"
    harness_entry_add codex; echo "add3=$?"
    echo "s3=$(harness_entry_state codex) begins=$(grep -c "setup:begin doc-search" $f) timeout=$(grep -c "startup_timeout_sec = 60" $f)"
    harness_entry_remove codex; echo "rm=$?"
    echo "s4=$(harness_entry_state codex)"
    echo "left=$(cat $f)"'
  assert_contains "$SL_OUT" "s0=absent" "no block yet: absent"
  assert_contains "$SL_OUT" "add=0" "add: 0"
  assert_contains "$SL_OUT" "s1=registered" "…registered"
  assert_contains "$SL_OUT" "add2=0" "add again: 0"
  assert_contains "$SL_OUT" "begins=1" "…still one block"
  assert_contains "$SL_OUT" "s2=different" "a hand-edited block: different"
  assert_contains "$SL_OUT" "s3=registered begins=1 timeout=1" "add replaces it in place: registered, one block, the 60 back"
  assert_contains "$SL_OUT" "rm=0" "remove: 0"
  assert_contains "$SL_OUT" "s4=absent" "…absent"
  assert_contains "$SL_OUT" "left=a = 1" "…the original line is all that is left"
  printf '[mcp_servers.doc-search]\ncommand = "mine"\n' > .codex/config.toml
  before=$(cat .codex/config.toml)
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  setup_lib 'source "$ROOT/scripts/setup/lib-plan.sh"
    source "$ROOT/scripts/setup/lib-exec.sh"
    probe_run
    echo "s=$(harness_entry_state codex)"
    rc=0; harness_entry_add codex || rc=$?
    echo "add=$rc err=$HARNESS_ERROR"
    rc=0; harness_entry_remove codex || rc=$?
    echo "rm=$rc"
    if harness_entry_present codex; then echo present; else echo notours; fi'
  assert_contains "$SL_OUT" "s=different" "an unmarked table: different"
  assert_contains "$SL_OUT" "add=1 err=" "add refuses (1)…"
  assert_contains "$SL_OUT" "already defines [mcp_servers.doc-search]" "…with HARNESS_ERROR set"
  assert_contains "$SL_OUT" "rm=0" "remove leaves it (0)"
  assert_contains "$SL_OUT" "notours" "…it is not setup's entry"
  assert_eq "$before" "$(cat .codex/config.toml)" "…the file unchanged"
  teardown
}

test_setup_harness_space_path() {
  echo "test: #51 Review Focus 4: a repository path with a space: every entry is written and parses; the Codex entry's command and the Cursor entry's, run as the client runs them (sh -c; from a subdirectory for Codex; \${workspaceFolder} replaced for Cursor), reach the launcher in the repository top"
  setup
  local sp top args line f
  sp=$(mktemp -d "$SUITE_TMP/with space.XXXXXX")
  cd "$sp"
  git init -q -b main 2>/dev/null || { git init -q && git symbolic-ref HEAD refs/heads/main; }
  git commit -q --allow-empty -m init
  top=$(pwd -P)
  run_setup -- --yes --set search=on --set harness=$SETUP_ALL_HARNESSES
  assert_eq "0" "$RUN_RC" "--yes in a repository whose path has a space: exit 0 (stderr: $RUN_ERR)"
  for f in .mcp.json .cursor/mcp.json opencode.json .gemini/settings.json; do
    assert_true "$f written and parses" jq -e . "$f"
  done
  assert_eq "$SETUP_CODEX_BLOCK" "$(cat .codex/config.toml)" ".codex/config.toml: the block"
  printf '#!/bin/sh\necho "launcher in $PWD: $*"\n' > .claude/doc-superpowers/search-mcp.sh
  mkdir -p sub/dir
  line=$(sed -n 's/^args = //p' .codex/config.toml)
  args=$(jq -r '.[1]' <<<"$line")
  assert_eq "launcher in $top: serve" "$(cd sub/dir && env -i PATH="$REAL_PATH" sh -c "$args")" "Codex's command, run from a subdirectory: the launcher runs in the top"
  args=$(jq -r '.mcpServers["doc-search"].args[1]' .cursor/mcp.json)
  assert_eq "launcher in $top: serve" "$(cd sub && env -i PATH="$REAL_PATH" sh -c "$args" sh "$top")" "Cursor's command, with the workspace folder substituted: the same"
  assert_eq '${workspaceFolder}' "$(jq -r '.mcpServers["doc-search"].args[3]' .cursor/mcp.json)" "Cursor's \${workspaceFolder} is an argument of its own, never spliced into the command string"
  cd "$TEST_DIR"
  /bin/rm -rf "$sp"
  teardown
}

test_setup_harness_notes() {
  echo "test: #51 a harness ticked without doc-search prints only its skill install steps: a pointer to its INSTALL guide (.codex/INSTALL.md, .cursor-plugin/INSTALL.md, .opencode/INSTALL.md, GEMINI.md) and doc-superpowers help setup, in the review and in --yes; no harness file is written; Claude Code gets no pointer; a second run is nothing to do and prints none"
  setup
  local pair h g
  for pair in codex:.codex/INSTALL.md cursor:.cursor-plugin/INSTALL.md opencode:.opencode/INSTALL.md gemini:GEMINI.md; do
    h=${pair%%:*}
    g=${pair#*:}
    run_setup -- --dry-run --set harness=claude-code,"$h"
    assert_eq "0" "$RUN_RC" "$h: --dry-run exit 0 (stderr: $RUN_ERR)"
    assert_contains "$RUN_OUT" "$g" "$h: the review points to $g"
    assert_contains "$RUN_OUT" "doc-superpowers help setup" "$h: …and to doc-superpowers help setup"
  done
  run_setup -- --dry-run
  assert_not_contains "$RUN_OUT" "INSTALL.md" "claude-code alone: no pointer"
  run_setup -- --yes --set harness=claude-code,codex,gemini
  assert_eq "0" "$RUN_RC" "--yes: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" ".codex/INSTALL.md" "--yes points to Codex's guide"
  assert_contains "$RUN_OUT" "GEMINI.md" "…and Gemini CLI's"
  assert_not_contains "$RUN_OUT" ".cursor-plugin/INSTALL.md" "…not Cursor's (not ticked)"
  assert_true "no .codex/config.toml (doc-search is off)" test ! -e .codex/config.toml
  assert_true "no .gemini/settings.json" test ! -e .gemini/settings.json
  run_setup -- --yes --set harness=claude-code,codex,gemini
  assert_eq "0|nothing to do" "$RUN_RC|$RUN_OUT" "a second run: nothing to do, no pointers"
  run_setup -- --dry-run --set search=on
  assert_contains "$RUN_OUT" "trusted" "doc-search on, Codex ticked: the trust requirement is named"
  teardown
}

test_setup_envhook_marker_prefix_line() {
  echo "test: #51 the env hook's block is found by its whole-line begin marker: a user line that merely starts with the marker, before the real block, survives byte for byte when the block is rewritten"
  setup
  local env="$XDG_CONFIG_HOME/doc-search/env.sh" b e
  b='# doc-superpowers setup:begin (managed; edit with doc-superpowers setup)'
  e='# doc-superpowers setup:end'
  mkdir -p "$XDG_CONFIG_HOME/doc-search"
  printf '%s\n' 'export FOO=1' "$b (a note of mine)" 'export BAR=2' "$b" \
    "export SEMBLE_CACHE_LOCATION='/old/semble'" "export DOC_SEARCH_CACHE_LOCATION='/old/doc-search'" "$e" 'export BAZ=3' > "$env"
  run_setup -- --yes --set search=on --set "search.cache=$TEST_DIR/new cache"
  assert_eq "0" "$RUN_RC" "--yes: exit 0 (stderr: $RUN_ERR)"
  assert_eq "export FOO=1
$b (a note of mine)
export BAR=2
$b
export SEMBLE_CACHE_LOCATION='$TEST_DIR/new cache/semble'
export DOC_SEARCH_CACHE_LOCATION='$TEST_DIR/new cache/doc-search'
export DOC_SUPERPOWERS_ROOT='$SETUP_ROOT'
$e
export BAZ=3" "$(cat "$env")" "the user's marker-prefixed line and its neighbours kept; only the real block rewritten"
  run_setup -- --yes --set search=on --set search.cache=host
  assert_eq "0" "$RUN_RC" "back to host: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$(cat "$env")" "$b (a note of mine)" "…the user's line is still there"
  assert_eq "1" "$(grep -cxF "$b" "$env")" "…and one real block"
  teardown
}

# --- setup: CI, the ledger and claims, per-user overrides, --apply (#51) -------

# The states status --json gives the git and Claude tiers, on one line:
# "<5 hook states>|<driver>|<.gitattributes>|<3 Claude hook states>".
setup_tier_states() {
  inst status --json --git --claude
  jq -r '[([.tiers.git.hooks[].state] | join(" ")), .tiers.git.merge_driver.state, .tiers.git.gitattributes.state, ([.tiers.claude.hooks[].state] | join(" "))] | join("|")' <<<"$IOUT" 2>&1
}
SETUP_TIERS_ALL="installed installed installed installed installed|registered|configured|active active active"

test_setup_ci_opt_in() {
  echo "test: #51 CI is opt-in through setup: --set ci.workflows=doc-freshness-pr --set ci.strict=on runs install --ci with those choices (the workflow file, .tiers.ci strict and the workflow installed), writing what the review listed; a re-run has nothing to do; --set ci.workflows=none runs uninstall --ci for it, and the team record stays"
  setup
  local f=.claude/doc-superpowers/installed.json
  setup_yes_as_reviewed "CI opt-in" --set ci.workflows=doc-freshness-pr --set ci.strict=on
  assert_contains "$RUN_OUT" "install --ci --workflows=doc-freshness-pr --base-branch main --cron '0 9 * * 1' --ci-strict=true" \
    "the step runs install --ci with the chosen flags"
  assert_true ".github/workflows/doc-freshness-pr.yml written" test -f .github/workflows/doc-freshness-pr.yml
  assert_true "…and only that workflow" test ! -e .github/workflows/doc-freshness-schedule.yml
  assert_eq "true" "$(jq .tiers.ci.ci_strict "$f" 2>&1)" ".tiers.ci.ci_strict is true"
  assert_eq "installed" "$(jq -r '.tiers.ci.workflows["doc-freshness-pr"].state' "$f" 2>&1)" ".tiers.ci: doc-freshness-pr installed"
  assert_eq "$SETUP_DEFAULT_RECORD" "$(jq -c .setup "$f" 2>&1)" "the team record: the defaults (CI stays in .tiers.ci)"
  setup_assert_noop "after the CI opt-in"
  run_setup -- --yes --set ci.workflows=none
  assert_eq "0" "$RUN_RC" "--set ci.workflows=none: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "uninstall --ci --workflows=doc-freshness-pr" "…the step runs uninstall --ci for it"
  assert_true "…the workflow file is gone" test ! -e .github/workflows/doc-freshness-pr.yml
  assert_eq "$SETUP_DEFAULT_RECORD" "$(jq -c .setup "$f" 2>&1)" "…and .setup is still there"
  setup_assert_noop "after CI was turned off"
  teardown
}

test_setup_ledger_claims() {
  echo "test: #51 the ledger and spec claims through setup: their switches written by setup ({} and {\"schema\": 1}, only when absent), install --ledger's pre-commit block, the record; while a switch exists the item cannot be unticked (exit 1 naming the file to git rm, nothing written; model_set returns 1 with MODEL_ERROR) and --list shows it locked, a record saying otherwise included; its hook sets can still go"
  setup
  local f=.claude/doc-superpowers/installed.json before
  setup_yes_as_reviewed "ledger, its git hooks, claims" --set ledger=on --set ledger.git=on --set claims=on
  assert_eq "{}" "$(cat docs/ledger/config.json 2>&1)" "docs/ledger/config.json is {}"
  assert_eq '{"schema": 1}' "$(cat docs/spec-claims/config.json 2>&1)" "docs/spec-claims/config.json is {\"schema\": 1}"
  assert_true "the ledger's pre-commit block" grep -qF 'ledger-superpowers:begin' .git/hooks/pre-commit
  assert_eq '{"git":true,"claude":false}|true' "$(jq -c '.setup.ledger' "$f")|$(jq -c '.setup.claims' "$f")" \
    "the team record: the ledger with its git hooks, claims on"
  assert_contains "$(review_section 'Then commit:')" "docs/ledger/config.json" "the git add line names the ledger's switch"
  assert_contains "$(review_section 'Then commit:')" "docs/spec-claims/config.json" "…and claims'"
  setup_assert_noop "after the ledger and claims"
  before=$(setup_snapshot)
  run_setup -- --yes --set ledger=off
  assert_eq "1" "$RUN_RC" "--set ledger=off while docs/ledger/config.json exists: exit 1"
  assert_contains "$RUN_ERR" "docs/ledger/config.json" "…stderr names the switch"
  assert_contains "$RUN_ERR" "git rm docs/ledger/config.json" "…and the manual step"
  assert_eq "" "$RUN_OUT" "…no step ran"
  run_setup -- --dry-run --set claims=off
  assert_eq "1" "$RUN_RC" "--set claims=off while docs/spec-claims/ exists: exit 1 (--dry-run too)"
  assert_contains "$RUN_ERR" "git rm -r docs/spec-claims" "…naming the manual step"
  assert_eq "$before" "$(setup_snapshot)" "nothing written by either"
  run_setup -- --list
  assert_eq "on" "$(list_val ledger)" "--list: ledger on"
  assert_contains "$(list_field ledger 5)" "(locked: " "--list: the ledger is locked"
  assert_contains "$(list_field ledger 5)" "docs/ledger/config.json" "…naming its switch"
  assert_contains "$(list_field claims 5)" "(locked: " "--list: claims are locked"
  assert_eq "" "$(list_field ledger.git 5)" "--list: the ledger's hook sets are not locked"
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  setup_lib 'probe_run
    model_base_init
    rc=0; model_set ledger off || rc=$?
    echo "rc=$rc ledger=$(model_get ledger) err=$MODEL_ERROR"
    rc=0; model_set ledger on || rc=$?
    echo "on=$rc"'
  assert_contains "$SL_OUT" "rc=1 ledger=on err=" "model_set ledger off: 1, the selection unchanged"
  assert_contains "$SL_OUT" "git rm docs/ledger/config.json" "…MODEL_ERROR names the manual step"
  assert_contains "$SL_OUT" "on=0" "model_set ledger on: 0"
  run_setup -- --yes --set ledger.git=off
  assert_eq "0" "$RUN_RC" "--set ledger.git=off: exit 0 (stderr: $RUN_ERR)"
  assert_true "…the ledger's pre-commit block is gone" test -z "$(grep -F 'ledger-superpowers:begin' .git/hooks/pre-commit 2>/dev/null)"
  assert_eq "{}" "$(cat docs/ledger/config.json 2>&1)" "…the switch stays"
  # A record that says the ledger is off while its switch is there: the
  # switch wins (shown on, locked).
  jq -c '.setup.ledger = null | .setup.claims = false' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  run_setup -- --list
  assert_eq "on|on" "$(list_val ledger)|$(list_val claims)" "a record saying off, the switches there: on"
  assert_contains "$(list_field ledger 5)" "(locked: " "…and locked"
  teardown
  setup
  mkdir -p docs/ledger
  printf '{"base": "trunk"}\n' > docs/ledger/config.json
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  setup_lib 'source "$ROOT/scripts/setup/lib-plan.sh"
    source "$ROOT/scripts/setup/lib-exec.sh"
    probe_run
    op_ledger_config; echo "ledger rc=$? wrote=$EXEC_WROTE"
    mkdir -p docs/spec-claims; printf "{\"schema\": 1, \"base\": \"x\"}\n" > docs/spec-claims/config.json
    op_claims_config; echo "claims rc=$? wrote=$EXEC_WROTE"'
  assert_contains "$SL_OUT" "ledger rc=0 wrote=0" "op_ledger_config: an existing config is not written"
  assert_contains "$SL_OUT" "claims rc=0 wrote=0" "op_claims_config: an existing config is not written"
  assert_eq '{"base": "trunk"}' "$(cat docs/ledger/config.json)" "…the ledger's config unchanged"
  assert_eq '{"schema": 1, "base": "x"}' "$(cat docs/spec-claims/config.json)" "…claims' unchanged"
  teardown
  # The manual step the lock names: the switch removed, then --set off.
  setup
  run_setup -- --yes --set claims=on
  assert_eq "0" "$RUN_RC" "claims on: exit 0 (stderr: $RUN_ERR)"
  rm -r docs/spec-claims
  run_setup -- --dry-run
  assert_contains "$RUN_OUT" "write docs/spec-claims/config.json" "the switch removed by hand: the record still says on, so a plain run would write it back"
  run_setup -- --yes --set claims=off
  assert_eq "0" "$RUN_RC" "…--set claims=off (the step the lock names): exit 0 (stderr: $RUN_ERR)"
  assert_eq "false" "$(jq .setup.claims .claude/doc-superpowers/installed.json 2>&1)" "…the record says off"
  assert_true "…and the switch is not written back" test ! -e docs/spec-claims
  setup_assert_noop "after claims went off"
  teardown
}

test_setup_apply_no_record() {
  echo "test: #51 setup --apply with no team setup recorded exits 1 with one line (no team setup recorded: run doc-superpowers setup), writing nothing: a fresh repository, and one whose installed.json holds only the CI tier (install --ci); --apply --dry-run too"
  setup
  local before
  before=$(setup_snapshot)
  run_setup -- --apply
  assert_eq "1" "$RUN_RC" "a fresh repository: exit 1"
  assert_eq "setup: no team setup recorded: run doc-superpowers setup" "$RUN_ERR" "…one line saying so"
  assert_eq "" "$RUN_OUT" "…nothing on stdout"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  inst install --ci
  assert_eq "0" "$IRC" "install --ci (output: $(head -c 300 <<<"$IOUT"))"
  before=$(setup_snapshot)
  run_setup -- --apply
  assert_eq "1" "$RUN_RC" "a CI-only record: exit 1"
  assert_eq "setup: no team setup recorded: run doc-superpowers setup" "$RUN_ERR" "…the same line"
  run_setup -- --apply --dry-run
  assert_eq "1" "$RUN_RC" "--apply --dry-run: exit 1"
  assert_contains "$RUN_ERR" "no team setup recorded: run doc-superpowers setup" "…the same line"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  teardown
}

test_setup_apply_fresh_clone() {
  echo "test: #51 setup --apply in a fresh clone reproduces the team's setup: repository A runs --yes --set search=on and commits everything; a clone B with a new HOME runs --apply: the 5 git hooks installed, the merge driver registered, the 3 Claude hooks active, the env hook listed under Local to you (outside the repository), no committed file changed, the team record not rewritten; a second --apply has nothing to do"
  setup
  local a="$TEST_DIR" b
  run_setup -- --yes --set search=on
  assert_eq "0" "$RUN_RC" "A: --yes --set search=on: exit 0 (stderr: $RUN_ERR)"
  git add -A && git commit -qm "the team's setup"
  b=$(harness_mktemp_d clone)
  rm -rf "$b"
  git clone -q "$a" "$b"
  export HOME="$a/home-b" XDG_CONFIG_HOME="$a/xdg-b"
  mkdir -p "$HOME" "$XDG_CONFIG_HOME"
  cd "$b"
  run_setup -- --apply
  assert_eq "0" "$RUN_RC" "B: --apply: exit 0 (stderr: $RUN_ERR)"
  assert_eq "$SETUP_TIERS_ALL" "$(setup_tier_states)" "B: the 5 git hooks installed, the driver registered, .gitattributes configured, the 3 Claude hooks active"
  assert_eq "" "$(git status --porcelain)" "B: no committed file changed, nothing new to commit"
  assert_not_contains "$RUN_OUT" "record the team's setup" "B: --apply never writes the team record"
  assert_contains "$RUN_OUT" "Local to you (outside the repository):" "B: the writes outside the repository are listed"
  assert_contains "$(review_section 'Local to you (outside the repository):')" "$XDG_CONFIG_HOME/doc-search/env.sh" "…the env hook among them"
  assert_true "B: the env hook written in B's HOME" test -f "$XDG_CONFIG_HOME/doc-search/env.sh"
  run_setup -- --apply
  assert_eq "0" "$RUN_RC" "B: --apply again: exit 0 (stderr: $RUN_ERR)"
  assert_eq "nothing to do" "$RUN_OUT" "B: …nothing to do"
  cd "$a"
  rm -rf "$b"
  teardown
}

test_setup_apply_modes() {
  echo "test: #51 setup --apply takes no --set and no --for-team, and is a mode of its own (exit 3); --apply --dry-run prints what --apply would do and writes nothing; --apply installs the recorded per-user parts and never writes the team record, even where a plain --yes would"
  setup
  local f=.claude/doc-superpowers/installed.json before rec
  for args in "--apply --set claude=off" "--apply --for-team" "--apply --yes" "--yes --apply" "--apply --list"; do
    # shellcheck disable=SC2086  # the flags, split on purpose
    run_setup -- $args
    assert_eq "3" "$RUN_RC" "$args: exit 3"
  done
  run_setup -- --apply --set claude=off
  assert_contains "$RUN_ERR" "--set" "--apply --set: stderr names --set"
  run_setup -- --apply --for-team
  assert_contains "$RUN_ERR" "--for-team" "--apply --for-team: stderr names --for-team"
  # A record without its claims key: a plain --yes would add it; --apply does not.
  rec='{"format":1,"harnesses":["claude-code"],"git":"hooks","claude":true,"search":null,"ledger":null}'
  mkdir -p .claude/doc-superpowers
  printf '{"schema_version":2,"setup":%s}\n' "$rec" > "$f"
  before=$(setup_snapshot)
  for args in "--apply --dry-run" "--dry-run --apply"; do
    # shellcheck disable=SC2086  # the flags, split on purpose
    run_setup -- $args
    assert_eq "0" "$RUN_RC" "$args: exit 0 (stderr: $RUN_ERR)"
    assert_contains "$(review_section 'Steps:')" "install --git" "$args: the git tier's install listed"
    assert_contains "$(review_section 'Steps:')" "install --claude" "$args: …and the Claude tier's"
    assert_not_contains "$RUN_OUT" "record the team's setup" "$args: no team record step"
    assert_eq "$before" "$(setup_snapshot)" "$args: nothing written"
  done
  run_setup -- --dry-run
  assert_contains "$RUN_OUT" "record the team's setup" "(a plain --dry-run would write the team record)"
  run_setup -- --apply
  assert_eq "0" "$RUN_RC" "--apply: exit 0 (stderr: $RUN_ERR)"
  assert_eq "$SETUP_TIERS_ALL" "$(setup_tier_states)" "…the git and Claude tiers installed"
  assert_eq "$rec" "$(jq -c .setup "$f")" "…the team record as it was"
  assert_eq "  (nothing)" "$(review_section 'Local to you (outside the repository):')" "…nothing outside the repository, and it says so"
  assert_not_contains "$RUN_OUT" "skipped:" "…nothing skipped"
  run_setup -- --apply
  assert_eq "nothing to do" "$RUN_OUT" "--apply again: nothing to do"
  teardown
}

test_setup_apply_skips_disabled() {
  echo "test: #51 --apply skips an item this host's checks disable (model_apply_skips): the item is left as it is installed, MODEL_SKIPPED names it with its reason, the plan acts on the rest"
  setup
  mkdir -p .claude/doc-superpowers
  printf '{"schema_version":2,"setup":%s}\n' "$SETUP_DEFAULT_RECORD" > .claude/doc-superpowers/installed.json
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  plan_ops 'DISABLED[$(model_idx claude)]="no hooks here (a test reason)"
    model_apply_skips
    printf "skip=%s\n" "${MODEL_SKIPPED[@]}" | tr "\t" "|"
    echo "claude=$(model_get claude)"
    PLAN_APPLY=1'
  assert_eq "0" "$SL_RC" "the snippet ran (output: $(head -c 300 <<<"$SL_OUT"))"
  assert_contains "$SL_OUT" "skip=claude|no hooks here (a test reason)" "MODEL_SKIPPED: the item and its reason"
  assert_contains "$SL_OUT" "claude=off" "…left as installed (not installed: off)"
  assert_contains "$SL_OUT" "git-install|hooks" "the rest is applied"
  assert_not_contains "$SL_OUT" "claude-install" "…the skipped item is not"
  assert_not_contains "$SL_OUT" "record-team" "…and --apply plans no team record"
  # An option this host disables (DISABLED_OPT, "<id>=<option>TAB<reason>"
  # lines, Task 8's host checks): the item is skipped the same way.
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  setup_lib 'probe_run
    model_base_init
    model_set search.model gte
    DISABLED_OPT="search.model=gte	needs macOS 14 (a test reason)"
    model_apply_skips
    printf "skip=%s\n" "${MODEL_SKIPPED[@]}" | tr "\t" "|"
    echo "model=$(model_get search.model) search=$(model_get search)"
    rc=0; model_option_disabled search.model static || rc=$?
    echo "static=$rc"'
  assert_eq "0" "$SL_RC" "the option snippet ran (output: $(head -c 300 <<<"$SL_OUT"))"
  assert_contains "$SL_OUT" "skip=search.model|gte: needs macOS 14 (a test reason)" "MODEL_SKIPPED: a disabled option, named with its reason"
  assert_contains "$SL_OUT" "model=static search=on" "…the item left as installed (static: no config), the rest kept"
  assert_contains "$SL_OUT" "static=1" "model_option_disabled: an option not listed is not disabled"
  teardown
}

test_setup_peruser_override() {
  echo "test: #51 per-user items: with a team record, --yes --set claude=off uninstalls the Claude tier for you only (installed.local.json overrides.claude false, .setup.claude still true, the local record excluded from git); --for-team (now with --yes) makes it the team's; with no team record yet, the first record takes the selection"
  setup
  local f=.claude/doc-superpowers/installed.json l=.claude/doc-superpowers/installed.local.json
  setup_applied_defaults
  run_setup -- --yes --set claude=off
  assert_eq "0" "$RUN_RC" "--yes --set claude=off: exit 0 (stderr: $RUN_ERR)"
  inst status --json --claude
  assert_eq "absent absent absent" "$(jq -r '[.tiers.claude.hooks[].state] | join(" ")' <<<"$IOUT" 2>&1)" "…the Claude tier uninstalled"
  assert_eq "false" "$(jq '.overrides.claude' "$l" 2>&1)" "installed.local.json: overrides.claude false"
  assert_eq "true" "$(jq '.setup.claude' "$f" 2>&1)" "the team record: .setup.claude still true"
  assert_true "installed.local.json is excluded from git" git check-ignore -q -- "$l"
  run_setup -- --yes --set claude=off --for-team
  assert_eq "0" "$RUN_RC" "--yes --set claude=off --for-team: exit 0 (stderr: $RUN_ERR)"
  assert_eq "false" "$(jq '.setup.claude' "$f" 2>&1)" "….setup.claude is false"
  assert_eq "null" "$(jq '.overrides.claude' "$l" 2>&1)" "…no override left (it is the team's value now)"
  assert_contains "$(review_section 'Then commit:')" "$f" "…the team record on the git add line"
  setup_assert_noop "after --for-team"
  teardown
  # --for-team promotes only what this run sets: another per-user override
  # (git=merge-driver, yours) stays yours.
  setup
  setup_applied_defaults
  run_setup -- --yes --set git=merge-driver
  assert_eq "0" "$RUN_RC" "--yes --set git=merge-driver: exit 0 (stderr: $RUN_ERR)"
  assert_eq '"merge-driver"' "$(jq '.overrides.git' "$l" 2>&1)" "…overrides.git merge-driver (yours)"
  run_setup -- --yes --set claude=off --for-team
  assert_eq "0" "$RUN_RC" "then --yes --set claude=off --for-team: exit 0 (stderr: $RUN_ERR)"
  assert_eq '"hooks"|false' "$(jq '.setup.git' "$f" 2>&1)|$(jq '.setup.claude' "$f" 2>&1)" \
    "…the team record: claude off (set this run), git still hooks (not set this run)"
  assert_eq '"merge-driver"' "$(jq '.overrides.git' "$l" 2>&1)" "…overrides.git survives"
  assert_eq "null" "$(jq '.overrides.claude' "$l" 2>&1)" "…no claude override (the team's value now)"
  setup_assert_noop "after a targeted --for-team"
  teardown
  setup
  run_setup -- --yes --set claude=off
  assert_eq "0" "$RUN_RC" "no team record, --set claude=off: exit 0 (stderr: $RUN_ERR)"
  assert_eq "false" "$(jq '.setup.claude' "$f" 2>&1)" "…the first record seeds the team's value"
  assert_true "…no local record" test ! -e "$l"
  teardown
}

test_setup_for_team_merge_driver_yes() {
  echo "test: #51 ruling R9 under --yes: with a team record, --yes --set git=off is refused (exit 1, nothing written); with --for-team it runs (exit 0) and the team record says git off"
  setup
  local f=.claude/doc-superpowers/installed.json before
  setup_applied_defaults
  before=$(setup_snapshot)
  run_setup -- --yes --set git=off
  assert_eq "1" "$RUN_RC" "--yes --set git=off: exit 1"
  assert_contains "$RUN_ERR" "pass --for-team" "…naming --for-team"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  run_setup -- --yes --set git=off --for-team
  assert_eq "0" "$RUN_RC" "--yes --set git=off --for-team: exit 0 (stderr: $RUN_ERR)"
  assert_eq '"off"' "$(jq '.setup.git' "$f" 2>&1)" "….setup.git is off"
  assert_true "…the merge driver's block is gone" test -z "$(grep -F doc-index .gitattributes 2>/dev/null)"
  setup_assert_noop "after git=off for the team"
  teardown
}

test_setup_exclude_survives_claude_uninstall() {
  echo "test: #51 after a per-user override, install.sh uninstall --claude (the Claude tier's own block removed) leaves installed.local.json excluded from git"
  setup
  setup_applied_defaults
  run_setup -- --yes --set claude=off
  assert_eq "0" "$RUN_RC" "--yes --set claude=off: exit 0 (stderr: $RUN_ERR)"
  inst install --claude
  inst uninstall --claude
  assert_eq "0" "$IRC" "uninstall --claude (output: $(head -c 300 <<<"$IOUT"))"
  assert_true "installed.local.json still excluded" git check-ignore -q .claude/doc-superpowers/installed.local.json
  teardown
}

test_setup_migrates_ci_only_record() {
  echo "test: #51 a v2 CI-only record (install --ci) is migrated by the first --yes: .tiers.ci byte for byte, .setup added, schema_version 2; install --ci (3.8.0's code path in this tree) afterwards keeps .setup unchanged"
  setup
  local f=.claude/doc-superpowers/installed.json ci setup_before
  inst install --ci
  assert_eq "0" "$IRC" "install --ci (output: $(head -c 300 <<<"$IOUT"))"
  ci=$(jq '.tiers.ci' "$f")
  run_setup -- --yes
  assert_eq "0" "$RUN_RC" "--yes: exit 0 (stderr: $RUN_ERR)"
  assert_eq "$ci" "$(jq '.tiers.ci' "$f" 2>&1)" ".tiers.ci byte for byte"
  assert_eq "$SETUP_DEFAULT_RECORD" "$(jq -c .setup "$f" 2>&1)" ".setup added"
  assert_eq "2" "$(jq .schema_version "$f" 2>&1)" "schema_version 2"
  setup_before=$(jq .setup "$f")
  inst install --ci
  assert_eq "0" "$IRC" "install --ci again (output: $(head -c 300 <<<"$IOUT"))"
  assert_eq "$setup_before" "$(jq .setup "$f" 2>&1)" "install --ci keeps .setup unchanged"
  teardown
}

test_setup_installed_union_removes_nothing() {
  echo "test: #51 with things installed and no record, a plain --yes removes nothing: the workflows and the ledger's git hooks stay, and the record holds them"
  setup
  local f=.claude/doc-superpowers/installed.json
  inst install --ci --workflows=doc-freshness-pr,doc-review-pr
  assert_eq "0" "$IRC" "install --ci (output: $(head -c 300 <<<"$IOUT"))"
  mkdir -p docs/ledger
  printf '{}\n' > docs/ledger/config.json
  inst install --ledger
  assert_eq "0" "$IRC" "install --ledger (output: $(head -c 300 <<<"$IOUT"))"
  run_setup -- --yes
  assert_eq "0" "$RUN_RC" "--yes: exit 0 (stderr: $RUN_ERR)"
  assert_not_contains "$RUN_OUT" "uninstall" "no step uninstalls anything"
  assert_true "doc-freshness-pr.yml still there" test -f .github/workflows/doc-freshness-pr.yml
  assert_true "doc-review-pr.yml still there" test -f .github/workflows/doc-review-pr.yml
  assert_true "the ledger's pre-commit block still there" grep -qF 'ledger-superpowers:begin' .git/hooks/pre-commit
  assert_true "the record's .setup exists" jq -e '.setup | type == "object"' "$f"
  assert_eq '{"git":true,"claude":false}' "$(jq -c .setup.ledger "$f" 2>&1)" "…holding the ledger and its git hooks"
  teardown
}

test_setup_codex_untick_user_subtable() {
  echo "test: #51 unticking Codex while the user's own subtable of setup's table ([mcp_servers.doc-search.env]) sits outside setup's block is refused before any step (exit 1, naming the subtable), nothing written: removing the block would leave the subtable without its table"
  setup
  local before
  run_setup -- --yes --set search=on --set harness=claude-code,codex
  assert_eq "0" "$RUN_RC" "doc-search with Codex: exit 0 (stderr: $RUN_ERR)"
  printf '\n[mcp_servers.doc-search.env]\nA = "1"\n' >> .codex/config.toml
  before=$(setup_snapshot)
  run_setup -- --yes --set harness=claude-code
  assert_eq "1" "$RUN_RC" "untick Codex: exit 1"
  assert_contains "$RUN_ERR" "subtable" "…stderr says a subtable of setup's table is defined outside the block"
  assert_contains "$RUN_ERR" ".codex/config.toml" "…naming the file"
  assert_contains "$RUN_ERR" "nothing was changed" "…and that nothing was changed"
  assert_eq "" "$RUN_OUT" "…no step ran"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  teardown
}

# --- setup: host checks and scan hints (#51) ----------------------------------

# host_stubs <os> <arch> <macOS version>: SETUP_PATH = a directory of stubs
# first (uname, sw_vers, uv), so that a run sees that host, before the
# SETUP_PATH already set (the safety stubs) or $REAL_PATH. "fail" as the os
# makes uname and sw_vers fail (a check that cannot decide). A test that
# selects gte runs under host_stubs Darwin arm64 14.5, so that it passes on
# any host (gte is off on arm64 macOS 13).
host_stubs() {
  local dir
  dir=$(harness_mktemp_d hoststubs)
  if [ "$1" = fail ]; then
    printf '#!/bin/sh\nexit 1\n' > "$dir/uname"
    printf '#!/bin/sh\nexit 1\n' > "$dir/sw_vers"
  else
    printf '#!/bin/sh\ncase "$1" in -s) echo %s ;; -m) echo %s ;; *) echo %s ;; esac\n' "$1" "$2" "$1" > "$dir/uname"
    printf '#!/bin/sh\necho %s\n' "$3" > "$dir/sw_vers"
  fi
  printf '#!/bin/sh\nexit 0\n' > "$dir/uv"
  chmod +x "$dir"/uname "$dir"/sw_vers "$dir"/uv
  SETUP_PATH="$dir:${SETUP_PATH:-$REAL_PATH}"
}

# A global git config that sets core.hooksPath: its path.
host_global_hookspath() {
  local g
  g=$(harness_mktemp gitconfig)
  printf '[core]\n\thooksPath = %s\n' "$SUITE_TMP/globalhooks" > "$g"
  printf '%s' "$g"
}

test_setup_host_checks() {
  echo "test: #51 host checks only disable, with a reason: gte on arm64 macOS below 14 or on a host that is neither macOS nor Linux (the static model stays); a global core.hooksPath or a work-tree one (.husky) disables the git tier's hooks mode (the merge driver stays); the terminal command when ~/.local/bin is unwritable or holds a file that is not setup's shim; a check that cannot decide disables nothing; --set of a disabled option exits 1"
  setup
  local before g reason ov
  # arm64 macOS 13.6: gte is off, static stays.
  host_stubs Darwin arm64 13.6
  run_setup -- --list
  assert_eq "0" "$RUN_RC" "arm64 macOS 13.6: --list exits 0 (stderr: $RUN_ERR)"
  assert_contains "$(list_field search.model 5)" "macOS 14" "…search.model: the reason names macOS 14"
  assert_contains "$(list_field search.model 5)" "gte:" "…and the option it disables"
  assert_eq "static" "$(list_val search.model)" "…the value stays static"
  assert_eq "" "$(list_field search 5)" "…doc-search itself is not disabled"
  assert_eq "" "$(list_field git 5)" "…nor git"
  before=$(setup_snapshot)
  run_setup -- --yes --set search.model=gte
  assert_eq "1" "$RUN_RC" "…--yes --set search.model=gte: exit 1"
  assert_contains "$RUN_ERR" "macOS 14" "…stderr gives the reason"
  assert_eq "" "$RUN_OUT" "…no step ran"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  run_setup -- --dry-run --set search.model=gte
  assert_eq "1" "$RUN_RC" "…--dry-run --set search.model=gte: exit 1 too"
  run_setup -- --list --set search.model=gte
  assert_eq "1" "$RUN_RC" "…--list --set search.model=gte: exit 1 too"
  run_setup -- --dry-run --set search=on
  assert_eq "0" "$RUN_RC" "…--set search=on (static) is fine (stderr: $RUN_ERR)"
  assert_contains "$(head -n 8 <<<"$RUN_OUT")" "[x] doc-search  on, static model" "…the summary: static"
  assert_contains "$RUN_OUT" "search.model: gte is off here: onnxruntime 1.31 needs macOS 14" "…and the summary says why gte is off"
  run_setup -- --yes --set search=on
  assert_eq "0" "$RUN_RC" "…--yes --set search=on: exit 0 (stderr: $RUN_ERR)"
  assert_eq "null" "$(jq '.docs.model' docs/search/config.json 2>&1)" "…the config holds the static model"
  teardown

  # arm64 macOS 14.5, Intel macOS, Linux: gte stays available; the estimate hint.
  setup
  head -c 27000 /dev/zero | tr '\0' x > docs/big.md
  host_stubs Darwin arm64 14.5
  run_setup -- --list
  assert_eq "" "$(list_field search.model 5)" "arm64 macOS 14.5: no reason"
  assert_eq "a gte first build: about 3 s here" "$(list_field search.model 6)" "…the estimate: 37 chunks at 16 a second"
  run_setup -- --list --set search.model=gte
  assert_eq "0" "$RUN_RC" "…--set search.model=gte: exit 0 (stderr: $RUN_ERR)"
  assert_eq "gte" "$(list_val search.model)" "…gte selected"
  host_stubs Darwin x86_64 12.7
  run_setup -- --list
  assert_eq "" "$(list_field search.model 5)" "Intel macOS: no reason (the old macOS only matters on arm64)"
  assert_eq "a gte first build: about 11 s here" "$(list_field search.model 6)" "…the estimate: 37 chunks at 3.6 a second"
  host_stubs Linux x86_64 ""
  run_setup -- --list
  assert_eq "" "$(list_field search.model 5)" "Linux: no reason"
  assert_eq "" "$(list_field search.model 6)" "…and no estimate"
  host_stubs FreeBSD amd64 ""
  run_setup -- --list
  assert_contains "$(list_field search.model 5)" "macOS and Linux only" "FreeBSD: gte is off, the reason says why"
  assert_contains "$(list_field search.model 5)" "FreeBSD" "…naming the host"
  assert_eq "" "$(list_field search.model 6)" "…no estimate"
  run_setup -- --yes --set search.model=gte
  assert_eq "1" "$RUN_RC" "…--yes --set search.model=gte: exit 1"
  host_stubs fail "" ""
  run_setup -- --list
  assert_eq "" "$(list_field search.model 5)" "uname failing: a check that cannot decide disables nothing"
  host_stubs Darwin arm64 ""
  run_setup -- --list
  assert_eq "" "$(list_field search.model 5)" "no macOS version: nothing disabled"
  SETUP_PATH=""
  teardown

  # A global core.hooksPath: hooks mode is off, the merge driver stays.
  setup
  g=$(host_global_hookspath)
  run_setup GIT_CONFIG_GLOBAL="$g" -- --list
  assert_eq "merge-driver" "$(list_val git)" "global core.hooksPath: the base falls back to merge-driver, not off"
  reason=$(list_field git 5)
  assert_contains "$reason" "core.hooksPath is set in your global git config" "…the reason names the scope"
  assert_contains "$reason" "hooks:" "…and the option it disables"
  run_setup GIT_CONFIG_GLOBAL="$g" -- --list --set git=hooks
  assert_eq "1" "$RUN_RC" "…--set git=hooks: exit 1"
  assert_contains "$RUN_ERR" "global git config" "…stderr gives the reason"
  run_setup GIT_CONFIG_GLOBAL="$g" -- --dry-run
  assert_eq "0" "$RUN_RC" "…--dry-run: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "[x] Git hooks  merge driver only" "…the summary: the merge driver alone"
  assert_contains "$RUN_OUT" "git: hooks is off here: core.hooksPath is set in your global git config" "…with the reason under it"
  assert_contains "$RUN_OUT" "install the merge driver alone" "…the step installs the merge driver only"
  run_setup GIT_CONFIG_GLOBAL="$g" -- --yes
  assert_eq "0" "$RUN_RC" "…--yes: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "install the merge driver alone" "…it installed the merge driver only"
  assert_true "…the driver is registered" test -n "$(git config --get merge.doc-index.driver)"
  assert_contains "$(cat .gitattributes)" "doc-index" "…and .gitattributes routes the index to it"
  assert_true "…no git hook of ours" test ! -e .git/hooks/pre-commit
  assert_eq "hooks" "$(jq -r '.setup.git' .claude/doc-superpowers/installed.json 2>&1)" "…the team record keeps hooks: one host's quirk is not the team's setting"
  ov=null
  if [ -e .claude/doc-superpowers/installed.local.json ]; then ov=$(jq '.overrides.git' .claude/doc-superpowers/installed.local.json); fi
  assert_eq "null" "$ov" "…and no override of yours"
  assert_contains "$(tail -n 1 <<<"$RUN_OUT")" "skipped: git: hooks: core.hooksPath is set in your global git config" "…the last line names what was skipped"
  run_setup GIT_CONFIG_GLOBAL="$g" -- --yes
  assert_eq "0" "$RUN_RC" "…a second --yes: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "nothing to do" "…nothing to do"
  # The owed end-to-end --apply test: a record asking for hooks, a host that cannot.
  teardown
  setup
  mkdir -p .claude/doc-superpowers
  printf '{"schema_version":2,"setup":%s}\n' "$SETUP_DEFAULT_RECORD" > .claude/doc-superpowers/installed.json
  run_setup GIT_CONFIG_GLOBAL="$g" -- --apply
  assert_eq "0" "$RUN_RC" "--apply on that host: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "install the merge driver alone" "…the merge driver alone"
  assert_contains "$RUN_OUT" "install the 3 Claude Code hooks" "…and the rest of the record"
  assert_contains "$(tail -n 1 <<<"$RUN_OUT")" "skipped: git: hooks: core.hooksPath is set in your global git config" "…the last line is skipped: <id>: <option>: <reason>"
  assert_eq "1" "$(grep -c '^skipped: ' <<<"$RUN_OUT")" "…one skipped line"
  assert_eq "$SETUP_DEFAULT_RECORD" "$(jq -c .setup .claude/doc-superpowers/installed.json)" "…the team record untouched"
  run_setup GIT_CONFIG_GLOBAL="$g" -- --apply --dry-run
  assert_eq "0" "$RUN_RC" "…--apply --dry-run: exit 0"
  assert_contains "$(tail -n 1 <<<"$RUN_OUT")" "skipped: git: hooks: " "…also ends with the skipped line"
  teardown

  # A work-tree core.hooksPath (Husky): hooks mode is off, and says so.
  setup
  mkdir .husky
  printf '#!/bin/sh\n' > .husky/pre-commit
  git add .husky && git commit -qm husky
  git config core.hooksPath .husky
  run_setup -- --list
  reason=$(list_field git 5)
  assert_eq "merge-driver" "$(list_val git)" "core.hooksPath .husky: the base falls back to merge-driver"
  assert_contains "$reason" ".husky" "…the reason names the folder"
  assert_contains "$reason" "committed with this machine's plugin path" "…says the hooks would be committed with this machine's plugin path"
  assert_contains "$reason" "merge driver alone stays" "…and that the merge driver alone stays"
  run_setup -- --dry-run
  assert_not_contains "$(review_section 'Local to you:')" ".husky" "…the review lists no hooks folder under Local to you"
  assert_not_contains "$(review_section 'Committed for the team:')" ".husky" "…nor under Committed for the team"
  run_setup -- --yes --set git=hooks
  assert_eq "1" "$RUN_RC" "…--yes --set git=hooks: exit 1"
  assert_contains "$RUN_ERR" ".husky" "…naming the folder"
  run_setup -- --yes
  assert_eq "0" "$RUN_RC" "…--yes: exit 0 (stderr: $RUN_ERR)"
  assert_eq "#!/bin/sh" "$(cat .husky/pre-commit)" "…the Husky hook is untouched"
  assert_eq "" "$(git status --porcelain -- .husky)" "…nothing written under .husky"
  git config core.hooksPath "$PWD/.husky"
  run_setup -- --list
  assert_contains "$(list_field git 5)" ".husky" "an absolute path inside the work tree is the same"
  git config core.hooksPath .git/custom-hooks
  run_setup -- --list
  assert_eq "" "$(list_field git 5)" "a folder under .git is installed into, as before: not disabled"
  git config core.hooksPath ../elsewhere-hooks
  run_setup -- --list
  assert_eq "" "$(list_field git 5)" "a folder outside the work tree: not disabled"
  teardown

  # The terminal command.
  setup
  mkdir -p "$HOME/.local/bin"
  run_setup -- --list
  # shellcheck disable=SC2088  # a message, not a path
  assert_eq "" "$(list_field bin 5)" "~/.local/bin writable and empty: not disabled"
  printf '#!/bin/sh\necho mine\n' > "$HOME/.local/bin/doc-superpowers"
  run_setup -- --list
  assert_contains "$(list_field bin 5)" "not setup's shim" "another file at ~/.local/bin/doc-superpowers: disabled, with the reason"
  run_setup -- --yes --set bin=on
  assert_eq "1" "$RUN_RC" "…--yes --set bin=on: exit 1"
  assert_contains "$RUN_ERR" "not setup's shim" "…naming the reason"
  printf '#!/bin/sh\n# doc-superpowers terminal shim v1\n' > "$HOME/.local/bin/doc-superpowers"
  run_setup -- --list
  assert_eq "" "$(list_field bin 5)" "the shim's marker on line 2: ours, not disabled"
  assert_eq "on" "$(list_val bin)" "…and installed"
  rm -f "$HOME/.local/bin/doc-superpowers"
  chmod 555 "$HOME/.local/bin"
  if [ -w "$HOME/.local/bin" ]; then
    echo "  (running as a user who can write anywhere: the unwritable-folder case is skipped)"
  else
    run_setup -- --list
    # shellcheck disable=SC2088  # a message, not a path
    assert_contains "$(list_field bin 5)" "not writable" "~/.local/bin not writable: disabled"
    run_setup -- --dry-run
    assert_contains "$RUN_OUT" "is off here: ~/.local/bin is not writable" "…the summary says why"
  fi
  chmod 755 "$HOME/.local/bin"
  teardown
}

test_setup_host_disabled_option_in_record() {
  echo "test: #51 a team record holding gte on a host that cannot run it: --apply installs the rest, writes the missing config with the record's model (gte, R15a), names the option last (skipped: search.model: gte: <reason>) and exits 0; a plain --yes does the same and leaves the record saying gte; --set of the option is refused once the config no longer holds it"
  setup
  local rec before f=.claude/doc-superpowers/installed.json
  rec='{"format":1,"harnesses":["claude-code"],"git":"hooks","claude":true,"search":{"model":"transformer:gte-modernbert-base"},"ledger":null,"claims":false}'
  mkdir -p .claude/doc-superpowers
  printf '{"schema_version":2,"setup":%s}\n' "$rec" > "$f"
  host_stubs Darwin arm64 13.6
  run_setup -- --list
  assert_eq "on|static" "$(list_val search)|$(list_val search.model)" "the base: doc-search on, the model falls back to static"
  run_setup -- --apply
  assert_eq "0" "$RUN_RC" "--apply: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$(tail -n 1 <<<"$RUN_OUT")" "skipped: search.model: gte: onnxruntime 1.31 needs macOS 14" "…the last line names the option and the reason"
  assert_eq "$SETUP_GTE_MODEL" "$(jq -r '.docs.model' docs/search/config.json 2>&1)" "…the config written holds the record's model (gte), not this host's fallback"
  assert_eq "$rec" "$(jq -c .setup "$f")" "…the team record untouched"
  run_setup -- --apply
  assert_eq "0" "$RUN_RC" "…--apply again: exit 0"
  assert_contains "$RUN_OUT" "nothing to do" "…nothing to do"
  assert_contains "$(tail -n 1 <<<"$RUN_OUT")" "skipped: search.model: gte: " "…and still names the option"
  run_setup -- --yes
  assert_eq "0" "$RUN_RC" "a plain --yes: exit 0 (stderr: $RUN_ERR)"
  assert_eq "$rec" "$(jq -c .setup "$f")" "…the record still says gte"
  assert_eq "$SETUP_GTE_MODEL" "$(jq -r '.docs.model' docs/search/config.json)" "…and the config still holds the record's model"
  assert_contains "$(tail -n 1 <<<"$RUN_OUT")" "skipped: search.model: gte: " "…the skipped line is there too"
  before=$(setup_snapshot)
  run_setup -- --yes --set search.model=gte
  assert_eq "0" "$RUN_RC" "--yes --set search.model=gte, which the config already holds: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "nothing to do" "…nothing to do"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  run_setup -- --yes --set search.model=static
  assert_eq "0" "$RUN_RC" "--set search.model=static: exit 0 (stderr: $RUN_ERR)"
  run_setup -- --yes --set search.model=gte
  assert_eq "1" "$RUN_RC" "then --yes --set search.model=gte, a new selection of the disabled option: exit 1"
  SETUP_PATH=""
  teardown
}

test_setup_host_fallback_config_keeps_record() {
  echo "test: #51 R15a: a team record holding gte on a host that cannot run it, and no docs/search/config.json: --yes writes the config with the record's model (gte), not this host's fallback; the skipped line names gte; --build is refused (exit 1, nothing written); --set search=off then names no stale gte skip"
  setup
  local rec before f=.claude/doc-superpowers/installed.json
  rec='{"format":1,"harnesses":["claude-code"],"git":"hooks","claude":true,"search":{"model":"transformer:gte-modernbert-base"},"ledger":null,"claims":false}'
  mkdir -p .claude/doc-superpowers
  printf '{"schema_version":2,"setup":%s}\n' "$rec" > "$f"
  host_stubs Darwin arm64 13.6
  before=$(setup_snapshot)
  run_setup -- --yes --build
  assert_eq "1" "$RUN_RC" "--yes --build with the config going to hold gte: exit 1"
  assert_contains "$RUN_ERR" "gte" "…naming the gte model"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  run_setup -- --yes
  assert_eq "0" "$RUN_RC" "--yes: exit 0 (stderr: $RUN_ERR)"
  assert_eq "$SETUP_GTE_MODEL" "$(jq -r '.docs.model' docs/search/config.json 2>&1)" "…the config written holds the record's model, gte"
  assert_eq "$rec" "$(jq -c .setup "$f")" "…the record still says gte"
  assert_contains "$(tail -n 1 <<<"$RUN_OUT")" "skipped: search.model: gte: onnxruntime 1.31 needs macOS 14" "…and gte is named as skipped here"
  run_setup -- --yes
  assert_eq "0" "$RUN_RC" "--yes again: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "nothing to do" "…nothing to do"
  assert_contains "$(tail -n 1 <<<"$RUN_OUT")" "skipped: search.model: gte: " "…still naming gte"
  run_setup -- --apply
  assert_eq "0" "$RUN_RC" "--apply: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$(tail -n 1 <<<"$RUN_OUT")" "skipped: search.model: gte: " "…--apply names it too"
  teardown

  # Task 8 (a): turning doc-search off leaves no stale gte skip behind.
  setup
  mkdir -p .claude/doc-superpowers
  printf '{"schema_version":2,"setup":%s}\n' "$rec" > "$f"
  host_stubs Darwin arm64 13.6
  run_setup -- --dry-run --set search=off
  assert_eq "0" "$RUN_RC" "record gte, --set search=off: exit 0 (stderr: $RUN_ERR)"
  run_setup -- --yes --set search=off
  assert_eq "0" "$RUN_RC" "--yes --set search=off: exit 0 (stderr: $RUN_ERR)"
  assert_not_contains "$RUN_OUT" "skipped: search.model" "…no stale skipped line for search.model"
  assert_eq "null" "$(jq -c .setup.search "$f")" "…the record: doc-search off"
  SETUP_PATH=""
  teardown
}

test_setup_child_default_parent_off() {
  echo "test: #51 R19: --set <child>=<its default> while its parent is off changes nothing (the catalog's undo lines: search.cache=host, search.model=static, ci.base_branch=main, ci.cron='0 9 * * 1'): nothing to do, no byte changed; a child set to another value still turns its parent on"
  setup
  local before spec
  run_setup -- --yes
  assert_eq "0" "$RUN_RC" "a default run first: exit 0 (stderr: $RUN_ERR)"
  before=$(setup_snapshot)
  for spec in "search.cache=host" "search.model=static" "ci.base_branch=main" "ci.cron=0 9 * * 1"; do
    run_setup -- --yes --set "$spec"
    assert_eq "0|nothing to do" "$RUN_RC|$RUN_OUT" "parent off, --set $spec (its default): nothing to do (stderr: $RUN_ERR)"
    assert_eq "$before" "$(setup_snapshot)" "…no byte changed"
    run_setup -- --list --set "$spec"
    assert_eq "off|none" "$(list_val search)|$(list_val ci.workflows)" "…--list: the parents stay off"
  done
  assert_file_not_exists docs/search/config.json "no doc-search config"
  assert_true "no workflow" test ! -e .github/workflows
  run_setup -- --list --set search.cache=/abs/my-cache
  assert_eq "on|/abs/my-cache" "$(list_val search)|$(list_val search.cache)" "a non-default child value turns its parent on"
  run_setup -- --list --set 'ci.cron=0 3 * * 2'
  assert_eq "doc-freshness-pr,doc-freshness-schedule|0 3 * * 2" "$(list_val ci.workflows)|$(list_val ci.cron)" "…ci.cron too (the installer's default set)"
  run_setup -- --list --set search=on --set search.cache=host
  assert_eq "on|host" "$(list_val search)|$(list_val search.cache)" "with the parent on, the default is simply set"
  teardown
}

test_setup_stale_git_override_dropped() {
  echo "test: #51 R18: a stored per-user git override that the team's later choice turns into an R9 conflict (yours merge-driver, the team's off) is dropped with one line; --dry-run, --yes and --apply exit 0, the team's value is applied, and the local record loses the override (listed under Local to you)"
  setup
  local f=.claude/doc-superpowers/installed.json l=.claude/doc-superpowers/installed.local.json saved
  local msg="setup: your git override (merge-driver) conflicts with the team's choice (off): dropped"
  setup_applied_defaults
  run_setup -- --yes --set git=merge-driver
  assert_eq "0" "$RUN_RC" "the user's override git=merge-driver: exit 0 (stderr: $RUN_ERR)"
  assert_eq "merge-driver" "$(jq -r .overrides.git "$l")" "…recorded as theirs"
  # The team records git=off (--for-team, elsewhere); the user pulls it.
  saved=$(jq -c '.setup.git = "off"' "$f")
  printf '%s\n' "$saved" > "$f"
  run_setup -- --dry-run
  assert_eq "0" "$RUN_RC" "--dry-run: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "$msg" "…the one line"
  assert_contains "$(review_paths 'Local to you:')" "$l" "…the local record under Local to you"
  run_setup -- --apply
  assert_eq "0" "$RUN_RC" "--apply: exit 0 (stderr: $RUN_ERR)"
  assert_eq "1" "$(grep -cxF "$msg" <<<"$RUN_OUT")" "…the line, once"
  assert_eq "null" "$(jq -c '.overrides.git // null' "$l")" "…the override is gone from the local record"
  assert_eq "" "$(git config --get merge.doc-index.driver)" "…the team's off applied: no merge driver"
  assert_eq "off" "$(jq -r .setup.git "$f")" "…the team record untouched"
  run_setup -- --yes
  assert_eq "0|nothing to do" "$RUN_RC|$RUN_OUT" "then --yes: nothing to do (stderr: $RUN_ERR)"
  run_setup -- --yes --set git=merge-driver
  assert_eq "1" "$RUN_RC" "a git=merge-driver set this run is still refused (R9)"
  assert_contains "$RUN_ERR" "pass --for-team" "…naming --for-team"
  teardown
}

test_setup_ignored_team_path_warned() {
  echo "test: #51 a team path git ignores: the review and the run each print one warning line naming it (commit it with git add -f, or un-ignore it); none when nothing is ignored"
  setup
  local w="warning: .claude/doc-superpowers/installed.json is ignored by git: commit it with git add -f, or un-ignore it"
  run_setup -- --dry-run
  assert_not_contains "$RUN_OUT" "warning:" "nothing ignored: no warning"
  printf '.claude/\n' > .gitignore
  run_setup -- --dry-run
  assert_eq "0" "$RUN_RC" "--dry-run: exit 0 (stderr: $RUN_ERR)"
  assert_eq "1" "$(grep -cxF "$w" <<<"$RUN_OUT")" "the review warns, once, naming the path"
  assert_not_contains "$RUN_OUT" "warning: .gitattributes" "…not a path git does not ignore"
  run_setup -- --yes
  assert_eq "0" "$RUN_RC" "--yes: exit 0 (stderr: $RUN_ERR)"
  assert_eq "1" "$(grep -cxF "$w" <<<"$RUN_OUT")" "the run warns too, once"
  teardown
}

test_setup_unreadable_catalog() {
  echo "test: #51 an unreadable scripts/setup/catalog.json: setup is refused (exit 1, the catalog named, nothing written)"
  setup
  local r before
  r=$(harness_mktemp_d catroot)
  mkdir -p "$r/scripts"
  cp "$SETUP_ROOT/scripts/doc-superpowers" "$r/scripts/"
  cp -R "$SETUP_ROOT/scripts/setup" "$r/scripts/"
  printf '{not json\n' > "$r/scripts/setup/catalog.json"
  before=$(setup_snapshot)
  # Its own shim (bash_bin_shim's is named after the script, and $SETUP is one).
  printf '#!/bin/sh\nexec "%s" "%s" "$@"\n' "$BASH_BIN" "$r/scripts/doc-superpowers" > "$r/dsp"
  chmod +x "$r/dsp"
  SETUP_CMD="$r/dsp"
  run_setup -- --dry-run
  unset SETUP_CMD
  assert_eq "1" "$RUN_RC" "exit 1 (refused), not 2"
  assert_contains "$RUN_ERR" "setup: cannot read the catalog $r/scripts/setup/catalog.json" "…naming the catalog"
  assert_contains "$RUN_ERR" "nothing was changed" "…nothing was changed"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  teardown
}

test_setup_envhook_needs_home() {
  echo "test: #51 the env hook without HOME (and no XDG_CONFIG_HOME or DOC_SEARCH_ENV_FILE): refused before any step (exit 1, HOME named, nothing written)"
  setup
  local before
  before=$(setup_snapshot)
  run_setup HOME= XDG_CONFIG_HOME= DOC_SEARCH_ENV_FILE= -- --yes --set search=on --set "search.cache=$TEST_DIR/cache"
  assert_eq "1" "$RUN_RC" "exit 1"
  assert_contains "$RUN_ERR" "HOME is not set" "…naming HOME"
  assert_eq "" "$RUN_OUT" "…no step ran"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  teardown
}

test_setup_hints_never_change_defaults() {
  echo "test: #51 scan hints show and never decide: in a fixture with .cursor/, more docs, a GitHub remote and a doc index, --list is the fresh fixture's output except for the hint column (the 6th), the summary's group lines and the plan are the same; the hints say what each scan found; spec claims already present show their hint"
  setup
  local fresh scan fresh_head fresh_steps
  host_stubs Darwin arm64 14.5
  run_setup -- --list
  fresh="$RUN_OUT"
  assert_eq "" "$(awk -F'\t' 'NF != 6' <<<"$fresh")" "every --list line has 6 tab-separated fields"
  assert_eq "1 docs (default corpus)" "$(list_field search 6)" "fresh: the corpus count (docs/architecture.md)"
  assert_eq "no doc index yet: run /doc-superpowers init" "$(list_field git 6)" "…no doc index yet"
  assert_eq "no GitHub remote" "$(list_field ci.workflows 6)" "…no GitHub remote"
  assert_eq "" "$(list_field harness 6)" "…no harness detected"
  assert_eq "" "$(list_field claims 6)" "…no spec claims"
  run_setup -- --dry-run
  fresh_head=$(head -n 8 <<<"$RUN_OUT")
  fresh_steps=$(awk '$0 == "Steps:" {f=1} f && /^$/ {exit} f' <<<"$RUN_OUT")
  assert_contains "$RUN_OUT" "  hint: Git hooks: no doc index yet: run /doc-superpowers init" "--dry-run: the summary shows the hints"
  assert_contains "$RUN_OUT" "  hint: CI workflows: no GitHub remote" "…all of them"
  mkdir -p .cursor .gemini docs/guides docs/archive
  printf '# a\n' > docs/guides/a.md
  printf '# b\n' > README.md
  printf '# old\n' > docs/archive/old.md
  printf 'not markdown\n' > docs/notes.txt
  printf '{}\n' > docs/.doc-index.json
  git remote add origin https://github.com/example/example.git
  run_setup -- --list
  scan="$RUN_OUT"
  assert_eq "$(cut -f1-5 <<<"$fresh")" "$(cut -f1-5 <<<"$scan")" "scanned: --list is the fresh output except for the hint column"
  assert_eq "3 docs (default corpus)" "$(list_field search 6)" "…3 docs (architecture, guides/a, README: docs/archive/, the doc index and a .txt are not the corpus)"
  assert_eq "detected: .cursor/, .gemini/" "$(list_field harness 6)" "…the harnesses found"
  assert_eq "claude-code" "$(list_val harness)" "…and none of them selected"
  assert_eq "" "$(list_field git 6)" "…the doc index exists: no hint"
  assert_eq "" "$(list_field ci.workflows 6)" "…a GitHub remote: no hint"
  run_setup -- --dry-run
  assert_eq "$fresh_head" "$(head -n 8 <<<"$RUN_OUT")" "the summary's group lines are the same"
  assert_eq "$fresh_steps" "$(awk '$0 == "Steps:" {f=1} f && /^$/ {exit} f' <<<"$RUN_OUT")" "…and so are the steps"
  assert_contains "$RUN_OUT" "  hint: Harness: detected: .cursor/, .gemini/" "…the summary lists the detected harnesses as a hint"
  mkdir -p docs/spec-claims
  run_setup -- --list
  assert_eq "docs/spec-claims/ already present: its pre-commit leg blocks on findings" "$(list_field claims 6)" "spec claims present: their hint"
  SETUP_PATH=""
  teardown
}


# --- setup: the terminal command and the plain-prompt UI (#51) ----------------

# run_setup_prompt <answers> [VAR=value …] -- <args…>: run_setup with
# <answers> (printf's format, so \n separates them) on stdin: a file, not a
# TTY, so the interactive mode is the prompt UI.
run_setup_prompt() {
  local answers="$1"
  shift
  RUN_STDIN=$(harness_mktemp answers)
  # shellcheck disable=SC2059  # the answers are a printf format: \n ends each
  printf "$answers" > "$RUN_STDIN"
  run_setup "$@"
  rm -f "$RUN_STDIN"
  RUN_STDIN=/dev/null
}

# setup_bin_home: a private HOME with a space in its path (Review Focus 4),
# kept out of git like the harness's own.
setup_bin_home() {
  export HOME="$TEST_DIR/my home"
  mkdir -p "$HOME"
  printf 'my home/\n' >> .git/info/exclude
}

# setup_bin_copy <dir> <overview text>: a plugin copy holding what the shim
# runs: scripts/doc-superpowers and scripts/help, its overview replaced.
setup_bin_copy() {
  mkdir -p "$1/scripts"
  cp "$SETUP_ROOT/scripts/doc-superpowers" "$1/scripts/"
  cp -R "$SETUP_ROOT/scripts/help" "$1/scripts/"
  printf '%s\n' "$2" > "$1/scripts/help/overview.txt"
}

# run_shim [VAR=value …] -- <args…>: the terminal command, as a terminal runs
# it (PATH="$REAL_PATH", no DOC_SUPERPOWERS_ROOT unless given), from a
# directory outside any repository. RUN_RC, RUN_OUT, RUN_ERR.
run_shim() {
  local errf envs=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    envs+=("$1")
    shift
  done
  [ "$#" -gt 0 ] && shift
  errf=$(harness_mktemp shim.err)
  RUN_RC=0
  RUN_OUT=$(cd "$SUITE_TMP" && env -u DOC_SUPERPOWERS_ROOT -u CLAUDE_PLUGIN_CACHE PATH="$REAL_PATH" \
    ${envs[@]+"${envs[@]}"} "$HOME/.local/bin/doc-superpowers" "$@" </dev/null 2>"$errf") || RUN_RC=$?
  RUN_ERR=$(cat "$errf")
  rm -f "$errf"
}

test_setup_bin_shim() {
  echo "test: #51 the terminal command (design §4.2): --yes --link-bin writes ~/.local/bin/doc-superpowers (mode 755, the marker on line 2), as the review listed it, outside the repository, and prints the PATH line when ~/.local/bin is not on PATH; the shim runs this plugin's help; it resolves DOC_SUPERPOWERS_ROOT, then the clone root baked in, then the newest numeric version under the plugin cache (paths with spaces in HOME, the cache and the plugin root); none: exit 2, one line; --no-link-bin removes ours and writes nothing else; a file that is not ours is refused (exit 1) and left alone, before any step"
  setup
  setup_bin_home
  local shim="$HOME/.local/bin/doc-superpowers" pc before h plug
  run_setup -- --dry-run --link-bin
  assert_eq "0" "$RUN_RC" "--dry-run --link-bin: exit 0 (stderr: $RUN_ERR)"
  assert_eq "$shim" "$(review_paths 'Local to you (outside the repository):')" "the review lists the shim, outside the repository"
  assert_contains "$(review_section 'Steps:')" "write the terminal command $shim" "…and the step"
  run_setup -- --yes --link-bin
  assert_eq "0" "$RUN_RC" "--yes --link-bin: exit 0 (stderr: $RUN_ERR)"
  assert_true "the shim is written" test -f "$shim"
  assert_true "…executable" test -x "$shim"
  assert_eq "# doc-superpowers terminal shim v1" "$(sed -n 2p "$shim" 2>&1)" "…the marker on line 2"
  assert_eq "755" "$(stat -c '%a' "$shim" 2>/dev/null || stat -f '%Lp' "$shim")" "…mode 755"
  assert_true "it passes sh -n" sh -n "$shim"
  assert_eq "clone_root='$SETUP_ROOT'" "$(grep '^clone_root=' "$shim")" "a run from a clone bakes the clone's root in, sh-quoted"
  assert_contains "$RUN_OUT" 'add ~/.local/bin to your PATH: export PATH="$HOME/.local/bin:$PATH"' "~/.local/bin not on PATH: the line to add"
  assert_contains "$(review_section 'Then commit:')" "git add" "the team's files are on the git add line"
  assert_not_contains "$(review_section 'Then commit:')" ".local/bin" "…the shim is not (outside the repository)"
  run_setup -- --dry-run --link-bin
  assert_eq "(nothing)" "$(review_paths 'Local to you (outside the repository):')" "in place: nothing outside the repository to write"
  run_shim -- help
  assert_eq "0" "$RUN_RC" "the shim: help exits 0 (stderr: $RUN_ERR)"
  assert_eq "$(cat "$SETUP_ROOT/scripts/help/overview.txt")" "$RUN_OUT" "the shim runs this plugin's help (overview.txt)"
  setup_assert_noop "the shim in place"
  # ~/.local/bin on PATH: no PATH line.
  rm -f "$shim"
  run_setup PATH="$HOME/.local/bin:${SETUP_PATH:-$REAL_PATH}" -- --yes --link-bin
  assert_eq "0" "$RUN_RC" "~/.local/bin on PATH: exit 0 (stderr: $RUN_ERR)"
  assert_true "…the shim written again" test -f "$shim"
  assert_not_contains "$RUN_OUT" "add ~/.local/bin to your PATH" "…and no PATH line"
  # --no-link-bin removes ours, and nothing else.
  run_setup -- --yes --no-link-bin
  assert_eq "0" "$RUN_RC" "--no-link-bin: exit 0 (stderr: $RUN_ERR)"
  assert_true "…the shim removed" test ! -e "$shim"
  assert_true "…the folder kept" test -d "$HOME/.local/bin"
  assert_contains "$RUN_OUT" "remove the terminal command" "…the step said so"
  run_setup -- --yes --link-bin --no-link-bin
  assert_eq "3" "$RUN_RC" "--link-bin with --no-link-bin: exit 3"
  # A file of the user's: refused, left alone.
  printf '#!/bin/sh\necho mine\n' > "$shim"
  h=$(hash_file "$shim")
  before=$(setup_snapshot)
  run_setup -- --yes --link-bin
  assert_eq "1" "$RUN_RC" "a file of the user's at ~/.local/bin/doc-superpowers: --link-bin exits 1"
  assert_contains "$RUN_ERR" "not setup's shim" "…saying why"
  assert_eq "$h" "$(hash_file "$shim")" "…the file unchanged"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  run_setup -- --yes --no-link-bin
  assert_eq "0" "$RUN_RC" "--no-link-bin over the user's file: exit 0 (stderr: $RUN_ERR)"
  assert_eq "$h" "$(hash_file "$shim")" "…the user's file left alone"
  # The executor's own check, before the first step: the file appears after
  # the plan was made.
  rm -f "$shim"
  before=$(setup_snapshot)
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  setup_lib 'source "$ROOT/scripts/setup/lib-plan.sh"
    source "$ROOT/scripts/setup/lib-exec.sh"
    probe_run
    model_base_init
    model_set bin on
    model_set claude off
    plan_build
    printf "#!/bin/sh\necho mine\n" > "$HOME/.local/bin/doc-superpowers"
    rc=0
    exec_plan || rc=$?
    echo "rc=$rc"'
  assert_contains "$SL_OUT" "rc=1" "op_bin_link's check: a file of the user's that appeared after the plan: refused (1)"
  assert_contains "$SL_OUT" "not setup's shim" "…saying why"
  assert_eq "#!/bin/sh|echo mine" "$(tr '\n' '|' <"$shim" | sed 's/|$//')" "…the file left as the user wrote it"
  rm -f "$shim"
  assert_eq "$before" "$(setup_snapshot)" "…and no step ran (claude-uninstall came first)"
  teardown

  # A fresh repository: --no-link-bin writes nothing outside it; --link-bin
  # writes what its review listed, and nothing else.
  setup
  setup_bin_home
  run_setup -- --yes --no-link-bin
  assert_eq "0" "$RUN_RC" "a fresh repository, --yes --no-link-bin: exit 0 (stderr: $RUN_ERR)"
  assert_true "…no ~/.local/bin" test ! -e "$HOME/.local/bin"
  teardown
  setup
  setup_yes_as_reviewed "--link-bin" --link-bin
  assert_true "…the shim written" test -f "$HOME/.local/bin/doc-superpowers"
  teardown
  # A ~/.local/bin that is a symbolic link, or a shim path that is one: the
  # probe disables the item, before any UI is shown.
  setup
  mkdir -p "$HOME/.local" "$TEST_DIR/real-bin"
  ln -s "$TEST_DIR/real-bin" "$HOME/.local/bin"
  run_setup -- --list
  assert_contains "$(list_field bin 5)" "~/.local/bin is a symbolic link" "a linked ~/.local/bin: bin disabled, with the reason"
  before=$(setup_snapshot)
  run_setup -- --yes --link-bin
  assert_eq "1" "$RUN_RC" "…--yes --link-bin: exit 1"
  assert_contains "$RUN_ERR" "symbolic link" "…saying why"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  rm "$HOME/.local/bin"
  mkdir -p "$HOME/.local/bin"
  ln -s "$TEST_DIR/real-bin/x" "$HOME/.local/bin/doc-superpowers"
  run_setup -- --list
  assert_contains "$(list_field bin 5)" "doc-superpowers is a symbolic link" "a linked shim path: bin disabled, with the reason"
  teardown

  # Resolution: written from under the plugin cache (no clone root baked
  # in), then run against another cache holding 3.9.0 and 3.10.0.
  setup
  setup_bin_home
  shim="$HOME/.local/bin/doc-superpowers"
  setup_cache_root
  SETUP_CMD="$SETUP_PCACHE_CMD"
  run_setup CLAUDE_PLUGIN_CACHE="$SETUP_PCACHE" -- --yes --link-bin
  unset SETUP_CMD
  assert_eq "0" "$RUN_RC" "from the plugin cache: --yes --link-bin exits 0 (stderr: $RUN_ERR)"
  assert_eq "clone_root=''" "$(grep '^clone_root=' "$shim")" "…no clone root baked in"
  pc="$(harness_mktemp_d pc)/plugin cache"
  setup_bin_copy "$pc/m/doc-superpowers/3.9.0" "OLDER"
  setup_bin_copy "$pc/m/doc-superpowers/3.10.0" "NEWEST"
  setup_bin_copy "$pc/m/doc-superpowers/3.11.0-rc1" "NOT A VERSION"
  setup_bin_copy "$pc/m/doc-superpowers/latest" "NOT A VERSION"
  mkdir -p "$pc/m/doc-superpowers/4.0.0"
  run_shim CLAUDE_PLUGIN_CACHE="$pc" -- help
  assert_eq "0|NEWEST" "$RUN_RC|$RUN_OUT" "the newest numeric version (3.10.0 over 3.9.0; not 3.11.0-rc1, latest, or a 4.0.0 without the dispatcher), the cache path with a space (stderr: $RUN_ERR)"
  run_shim CLAUDE_PLUGIN_CACHE="$pc" DOC_SUPERPOWERS_ROOT="$pc/m/doc-superpowers/3.9.0" -- help
  assert_eq "0|OLDER" "$RUN_RC|$RUN_OUT" "DOC_SUPERPOWERS_ROOT first (stderr: $RUN_ERR)"
  run_shim CLAUDE_PLUGIN_CACHE="$pc" DOC_SUPERPOWERS_ROOT="$pc/nowhere" -- help
  assert_eq "0|NEWEST" "$RUN_RC|$RUN_OUT" "a DOC_SUPERPOWERS_ROOT without scripts/doc-superpowers is passed over"
  setup_bin_copy "$HOME/.claude/plugins/cache/m/doc-superpowers/3.10.1" "HOME CACHE"
  run_shim -- help
  assert_eq "0|HOME CACHE" "$RUN_RC|$RUN_OUT" "no CLAUDE_PLUGIN_CACHE: ~/.claude/plugins/cache (a HOME with a space) (stderr: $RUN_ERR)"
  run_shim CLAUDE_PLUGIN_CACHE="$(harness_mktemp_d empty-cache)" -- help
  assert_eq "2" "$RUN_RC" "no root anywhere: exit 2"
  assert_eq "" "$RUN_OUT" "…nothing on stdout"
  assert_eq "1" "$(printf '%s\n' "$RUN_ERR" | grep -c .)" "…one line on stderr"
  assert_contains "$RUN_ERR" "DOC_SUPERPOWERS_ROOT" "…naming the variable"
  teardown

  # A clone root with a space in it, baked in.
  setup
  setup_bin_home
  shim="$HOME/.local/bin/doc-superpowers"
  plug="$(harness_mktemp_d plug)/plugin root"
  ln -s "$SETUP_ROOT" "$plug"
  SETUP_CMD=$(harness_mktemp plugcmd)
  printf '#!/bin/sh\nexec "%s" "%s" "$@"\n' "$BASH_BIN" "$plug/scripts/doc-superpowers" > "$SETUP_CMD"
  chmod +x "$SETUP_CMD"
  run_setup -- --yes --link-bin
  rm -f "$SETUP_CMD"
  unset SETUP_CMD
  assert_eq "0" "$RUN_RC" "from a clone whose path holds a space: exit 0 (stderr: $RUN_ERR)"
  assert_eq "clone_root='$plug'" "$(grep '^clone_root=' "$shim")" "…its root baked in, quoted"
  run_shim CLAUDE_PLUGIN_CACHE="$(harness_mktemp_d empty-cache)" -- help
  assert_eq "0" "$RUN_RC" "the baked root with a space: help exits 0 (stderr: $RUN_ERR)"
  assert_eq "$(cat "$SETUP_ROOT/scripts/help/overview.txt")" "$RUN_OUT" "…this plugin's help"
  # A quote in the root too: the rendered line still reads back as the path.
  plug="$(harness_mktemp_d plug)/it's a root"
  ln -s "$SETUP_ROOT" "$plug"
  export PLUG="$plug"
  # shellcheck disable=SC2016  # the snippet runs in the child bash, in the fixture
  setup_lib 'source "$ROOT/scripts/setup/lib-plan.sh"
    source "$ROOT/scripts/setup/lib-exec.sh"
    ROOT="$PLUG"
    exec_shim_render > rendered'
  unset PLUG
  assert_eq "0" "$SL_RC" "exec_shim_render with a quote in the root: rc 0 ($SL_OUT)"
  assert_true "…the shim passes sh -n" sh -n "$TEST_DIR/rendered"
  grep '^clone_root=' "$TEST_DIR/rendered" > "$TEST_DIR/rendered.line"
  # shellcheck disable=SC2016  # expanded by the sh that reads the line
  assert_eq "$plug" "$(sh -c '. "$1"; printf "%s" "$clone_root"' _ "$TEST_DIR/rendered.line")" "…its clone_root reads back as the path"
  teardown
}

test_setup_prompt_defaults() {
  echo "test: #51 the prompt UI (stdin not a TTY): 'a' then 'o' (Write only) writes exactly what --yes writes; the summary offers [a]pply [c]ustomize [s]how details [q]uit, the review [o] write only [b]ack and no Write and build (nothing builds); no per-user question without a team record; the terminal command is not written"
  local prompt yes
  setup
  run_setup_prompt 'a\no\n' --
  assert_eq "0" "$RUN_RC" "a, o: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "[x] Harness  claude-code" "the summary first"
  assert_contains "$RUN_OUT" "[a]pply  [c]ustomize  [s]how details  [q]uit" "…then its actions"
  assert_contains "$RUN_OUT" "Committed for the team:" "a: the review"
  assert_contains "$RUN_OUT" "[o] write only  [b]ack" "…then its actions"
  assert_not_contains "$RUN_OUT" "[w]rite and build" "…no Write and build: nothing builds"
  assert_not_contains "$RUN_OUT" "Save the per-user changes" "no team record: no per-user question"
  assert_contains "$RUN_OUT" "Then commit:" "o: the steps ran, then the git add line"
  assert_true "no ~/.local/bin" test ! -e "$HOME/.local/bin"
  prompt=$(setup_fs_state)
  teardown
  setup
  run_setup -- --yes
  assert_eq "0" "$RUN_RC" "--yes: exit 0 (stderr: $RUN_ERR)"
  yes=$(setup_fs_state)
  assert_eq "$yes" "$prompt" "the prompt's a, o wrote the same files, byte for byte, as --yes"
  teardown
  # --plain and DOC_SP_SETUP_UI=prompt are the same UI.
  setup
  run_setup_prompt 'q\n' -- --plain
  assert_eq "0" "$RUN_RC" "--plain, q: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "[a]pply  [c]ustomize  [s]how details  [q]uit" "--plain: the prompt UI"
  run_setup_prompt 'q\n' DOC_SP_SETUP_UI=prompt --
  assert_contains "$RUN_OUT" "[a]pply  [c]ustomize  [s]how details  [q]uit" "DOC_SP_SETUP_UI=prompt: the prompt UI"
  run_setup_prompt 'q\n' DOC_SP_SETUP_UI=bogus --
  assert_eq "3" "$RUN_RC" "DOC_SP_SETUP_UI=bogus: exit 3"
  teardown
}

test_setup_prompt_customize() {
  echo "test: #51 the prompt UI's Customize: the groups numbered in GROUPS order (doc-search = 2), a group's items in catalog order (search = 1); a number toggles; an empty line goes up one level; c 2 1 <empty> <empty> a o writes what --yes --set search=on writes"
  local prompt yes
  setup
  run_setup_prompt 'c\n2\n1\n\n\na\no\n' --
  assert_eq "0" "$RUN_RC" "c 2 1 _ _ a o: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "  1) [x] Harness  claude-code" "the groups, numbered: 1 Harness"
  assert_contains "$RUN_OUT" "  2) [ ] doc-search  off" "…2 doc-search"
  assert_contains "$RUN_OUT" "  8) [ ] Terminal command  off" "…8 Terminal command"
  assert_contains "$RUN_OUT" "  1) [ ] doc-search (one MCP server over the docs and the code) -- committed for the team" "doc-search's items: 1 the switch, with its scope"
  assert_contains "$RUN_OUT" "  3) [ ] Index cache location: host -- local to you" "…3 the cache, a value item"
  assert_contains "$RUN_OUT" "  1) [x] doc-search (one MCP server over the docs and the code) -- committed for the team (changed)" "1 toggled it on, marked changed"
  assert_contains "$RUN_OUT" "  2) [x] doc-search  on, static model (changed)" "back in the groups: doc-search on"
  assert_contains "$RUN_OUT" "[x] doc-search  on, static model (changed)" "back in the summary: changed"
  assert_contains "$RUN_OUT" "[w]rite and build  [o] write only  [b]ack" "doc-search on: the review offers Write and build"
  prompt=$(setup_fs_state)
  teardown
  setup
  run_setup -- --yes --set search=on
  assert_eq "0" "$RUN_RC" "--yes --set search=on: exit 0 (stderr: $RUN_ERR)"
  yes=$(setup_fs_state)
  assert_eq "$yes" "$prompt" "the prompt wrote the same files as --yes --set search=on"
  teardown
}

test_setup_prompt_items() {
  echo "test: #51 the prompt UI's items: a multi's options toggled by number; a choice chosen by number; a value item read as a line, an invalid value saying why and asking again; d <n> shows an item's details, scope and undo; s shows help setup; an unknown answer asks again; a disabled or locked item says why when chosen; the terminal command ticked is written"
  setup
  setup_bin_home
  # Harness: codex ticked; Git hooks: merge driver; CI: a bad cron, then a good one.
  run_setup_prompt 'x\ns\nc\n1\n1\n2\n\n\n3\n1\n2\n\n5\n3\nnot a cron\n0 6 * * 1\nd 2\n\n\nb\na\no\n' --
  assert_eq "0" "$RUN_RC" "exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "answer a, c, s or q" "an unknown answer: asked again"
  assert_contains "$RUN_OUT" "$(head -n 1 "$SETUP_ROOT/scripts/help/setup.txt")" "s: help setup"
  assert_contains "$RUN_OUT" "  2) [ ] codex" "the harness options, numbered"
  assert_contains "$RUN_OUT" "  2) [x] codex" "…2 ticked codex"
  assert_contains "$RUN_OUT" "  2) ( ) merge-driver" "the git options"
  assert_contains "$RUN_OUT" "ci.cron takes" "a bad cron: the reason"
  assert_contains "$RUN_OUT" "Base branch" "d 2: the item"
  assert_contains "$RUN_OUT" "Undo: " "…how to undo it"
  assert_eq '["claude-code","codex"]' "$(jq -c .setup.harnesses .claude/doc-superpowers/installed.json 2>&1)" "the record: claude-code and codex"
  assert_eq '"merge-driver"' "$(jq -c .setup.git .claude/doc-superpowers/installed.json 2>&1)" "…git: the merge driver"
  assert_eq "0 6 * * 1" "$(jq -r .tiers.ci.cron .claude/doc-superpowers/installed.json 2>&1)" "…the cron the second answer gave (CI turned on with it)"
  assert_true "no .git/hooks/pre-commit (merge driver only)" test ! -e .git/hooks/pre-commit
  # The terminal command, ticked: written.
  run_setup_prompt 'c\n8\n1\n\n\na\no\n' --
  assert_eq "0" "$RUN_RC" "the terminal command ticked: exit 0 (stderr: $RUN_ERR)"
  assert_true "…the shim written" test -f "$HOME/.local/bin/doc-superpowers"
  assert_contains "$(review_section 'Local to you (outside the repository):')" "$HOME/.local/bin/doc-superpowers" "…the review listed it outside the repository"
  # A disabled item says why.
  printf '#!/bin/sh\necho mine\n' > "$HOME/.local/bin/doc-superpowers"
  run_setup_prompt 'c\n8\n1\n' --
  assert_eq "0" "$RUN_RC" "a disabled item chosen, then EOF: exit 0"
  assert_contains "$RUN_OUT" "not setup's shim" "…the reason, when chosen"
  assert_contains "$RUN_OUT" "  1) [ ] Terminal command (~/.local/bin/doc-superpowers) -- local to you (outside the repository) (off here)" "…marked off here"
  # A locked item says why.
  mkdir -p docs/ledger
  echo '{}' > docs/ledger/config.json
  run_setup_prompt 'c\n6\n1\n' --
  assert_contains "$RUN_OUT" "cannot be turned off here" "a locked item chosen: the reason"
  teardown
  # Numbers with leading zeros are decimal (bash reads 08 as octal in an
  # index); 0, a huge number and a word are asked again; nothing falls through
  # to --list's catalog.
  setup
  run_setup_prompt 'c\n08\n01\n\n\na\no\n' --
  assert_eq "0" "$RUN_RC" "c 08 01: exit 0 (stderr: $RUN_ERR)"
  assert_true "…08 opened the Terminal command group, 01 ticked it: the shim written" test -f "$HOME/.local/bin/doc-superpowers"
  assert_not_contains "$RUN_ERR" "value too great" "…no octal error"
  assert_not_contains "$RUN_OUT" "harness=claude-code" "…and no --list catalog"
  run_setup_prompt 'c\n5\n1\n010\n0\n99999999999999999999\nx\n\n\n\nq\n' --
  assert_eq "0" "$RUN_RC" "the CI multi: 010, 0, a huge number, a word, then q: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "  10) [x] doc-review-pr" "…010 ticked the 10th workflow (decimal, not octal 8)"
  assert_eq "3" "$(grep -c 'answer a number from 1 to 11, or an empty line' <<<"$RUN_OUT")" "…0, the huge number and the word asked again"
  assert_eq "" "$RUN_ERR" "…nothing on stderr (no integer expression error)"
  assert_contains "$RUN_OUT" "Quit: nothing was written." "…q quit"
  assert_not_contains "$RUN_OUT" "harness=claude-code" "…and no --list catalog"
  run_setup_prompt 'c\n3\n1\n3\n' --
  assert_contains "$RUN_OUT" "  1) [ ] Git hooks and the merge driver: off" "a choice set to off shows unticked"
  run_setup_prompt 'c\n5\n' --
  assert_contains "$RUN_OUT" "  2) [ ] Base branch: main" "a value item under an unticked parent shows unticked"
  teardown
}

test_setup_prompt_eof_quits() {
  echo "test: #51 the prompt UI: end of input at any prompt quits and writes nothing (summary, groups, items, a value, the review, the build question), and so does q"
  local before a
  setup
  before=$(setup_snapshot)
  for a in '' 'c\n' 'c\n2\n' 'c\n5\n3\n' 'c\n2\n1\n\n\na\n' 'c\n2\n1\n\n\na\nw\n' 'q\n' 'c\n2\n1\n\n\nq\n'; do
    run_setup_prompt "$a" --
    assert_eq "0" "$RUN_RC" "answers '$a' then EOF: exit 0 (stderr: $RUN_ERR)"
    assert_contains "$RUN_OUT" "nothing was written" "…says nothing was written"
    assert_eq "$before" "$(setup_snapshot)" "…and nothing was"
  done
  teardown
}

test_setup_prompt_build_consent() {
  echo "test: #51 the prompt UI's Write and build asks 'This downloads <what>. Continue? [y/N]': n writes and builds nothing (the uv stub not run), an empty answer is no, y builds (the uv stub, once)"
  setup
  safety_stubs_on
  run_setup_prompt 'c\n2\n1\n\n\na\nw\nn\n' --
  assert_eq "0" "$RUN_RC" "w, n: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "This downloads " "w asks"
  assert_contains "$RUN_OUT" "MB" "…naming the size"
  assert_contains "$RUN_OUT" ". Continue? [y/N]" "…default no"
  assert_true "…n: written (the config)" test -f docs/search/config.json
  assert_eq "" "$(cat "$STUBLOG")" "…and not built: no uv"
  run_setup_prompt 'a\nw\n\n' --
  assert_eq "0" "$RUN_RC" "w, an empty answer: exit 0 (stderr: $RUN_ERR)"
  assert_eq "" "$(cat "$STUBLOG")" "…an empty answer is no: no uv"
  run_setup_prompt 'a\nw\ny\n' --
  assert_eq "0" "$RUN_RC" "w, y: exit 0 (stderr: $RUN_ERR)"
  assert_eq "1" "$(grep -c . "$STUBLOG")" "…y: the uv stub ran once"
  assert_contains "$(cat "$STUBLOG")" "doc-search index" "…the build"
  assert_eq "" "$(safety_gitlog_remote)" "git: no remote verb"
  safety_stubs_off
  teardown
}

test_setup_prompt_peruser_question() {
  echo "test: #51 the prompt UI asks once, with a team record and a per-user item changed: 'Save the per-user changes for: [y]ou only  [t]he team' (default y): y (or an empty answer) records your own override, t the team's choice"
  setup
  setup_applied_defaults
  run_setup_prompt 'c\n4\n1\nd 1\n\n\na\n\no\n' --
  assert_eq "0" "$RUN_RC" "claude off, you only (the default): exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "Team: on; you: off" "d 1: the details show the team's value and yours"
  assert_contains "$RUN_OUT" "Save the per-user changes for: [y]ou only  [t]he team" "the question"
  assert_eq "1" "$(grep -c 'Save the per-user changes for' <<<"$RUN_OUT")" "…asked once"
  assert_eq "false|true" "$(jq -r .overrides.claude .claude/doc-superpowers/installed.local.json 2>&1)|$(jq -r .setup.claude .claude/doc-superpowers/installed.json 2>&1)" \
    "…your override, the team's record unchanged"
  teardown
  setup
  setup_applied_defaults
  run_setup_prompt 'c\n4\n1\n\n\na\nt\no\n' --
  assert_eq "0" "$RUN_RC" "claude off, the team: exit 0 (stderr: $RUN_ERR)"
  assert_eq "false" "$(jq -r .setup.claude .claude/doc-superpowers/installed.json 2>&1)" "…the team's record says claude off"
  assert_true "…no local record" test ! -e .claude/doc-superpowers/installed.local.json
  run_setup_prompt 'a\no\n' --
  assert_not_contains "$RUN_OUT" "Save the per-user changes" "nothing per-user changed: no question"
  teardown
}

# --- setup: the TUI (#51) -----------------------------------------------------

# run_setup_tui <keys> [VAR=value …] -- <args…>: run_setup with <keys>
# (printf's format: \033 is Esc, \033[A an arrow, \n enter) on stdin, a file,
# and the TUI forced (DOC_SP_SETUP_UI=tui) with no colour and a 100x30
# terminal, unless a VAR=value pair says otherwise. Off a terminal the TUI
# touches no stty and starts each frame with a form-feed line.
run_setup_tui() {
  local keys="$1" envs=(DOC_SP_SETUP_UI=tui NO_COLOR=1 COLUMNS=100 LINES=30)
  shift
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    envs+=("$1")
    shift
  done
  RUN_STDIN=$(harness_mktemp keys)
  # shellcheck disable=SC2059  # the keys are a printf format
  printf "$keys" > "$RUN_STDIN"
  run_setup "${envs[@]}" "$@"
  rm -f "$RUN_STDIN"
  RUN_STDIN=/dev/null
}

# tui_frame <n|last>: frame <n> (1-based) of $RUN_OUT: the lines after its
# form-feed line, up to the next one (the last frame runs to the end).
tui_frame() {
  awk -v want="$1" '/^\f$/ { n++; next } n > 0 { a[n] = a[n] $0 "\n" } END { if (want == "last") want = n; printf "%s", a[want] }' <<<"$RUN_OUT"
}

# tui_max_width <text>: its longest line, in characters (a UTF-8 continuation
# byte is not one; a form feed neither).
tui_max_width() {
  printf '%s\n' "$1" | LC_ALL=C tr -d '\200-\277\f' | LC_ALL=C awk '{ if (length($0) > m) m = length($0) } END { print m + 0 }'
}

# tui_line_no <text> <fixed string>: the number of <text>'s first line that
# holds <fixed string>, or 0.
tui_line_no() {
  awk -v s="$2" 'index($0, s) { print NR; f = 1; exit } END { if (!f) print 0 }' <<<"$1"
}

# tui_state_untimed: setup_fs_state, installed.json's line replaced by its
# content without the CI tier's install times (a CI install stamps the time).
tui_state_untimed() {
  setup_fs_state | grep -v '^\.claude/doc-superpowers/installed\.json	'
  jq -S 'del(.. | .installed_at?)' .claude/doc-superpowers/installed.json 2>&1
}

# tui_downs <n>: <n> down arrows, as run_setup_tui's keys.
tui_downs() {
  local i=0 s=""
  while [ "$i" -lt "$1" ]; do
    s="$s\\033[B"
    i=$((i + 1))
  done
  printf '%s' "$s"
}

test_setup_tui_defaults_write_only() {
  echo "test: #51 the TUI (keys piped): enter on the summary (Apply these), enter on the review (Write only) write what --yes writes; the summary's actions are Apply these, Customize..., Show what each does, Cancel, the cursor on Apply these; the review's Write and build (only when something builds), Write only, Back, the cursor on Write only"
  local tui yes f
  setup
  run_setup_tui '\n\n' --
  assert_eq "0" "$RUN_RC" "enter, enter: exit 0 (stderr: $RUN_ERR)"
  f=$(tui_frame 1)
  assert_contains "$f" "[x] Harness  claude-code" "frame 1: the summary"
  assert_contains "$f" "> Apply these" "…the cursor on Apply these"
  assert_contains "$f" "  Customize" "…Customize…"
  assert_contains "$f" "  Show what each does" "…Show what each does"
  assert_contains "$f" "  Cancel" "…Cancel"
  assert_true "…in that order" test "$(tui_line_no "$f" "Apply these")" -lt "$(tui_line_no "$f" "Customize")" \
    -a "$(tui_line_no "$f" "Customize")" -lt "$(tui_line_no "$f" "Show what each does")" \
    -a "$(tui_line_no "$f" "Show what each does")" -lt "$(tui_line_no "$f" "Cancel")"
  f=$(tui_frame 2)
  assert_contains "$f" "Committed for the team:" "frame 2: the review"
  assert_contains "$f" "> Write only" "…the cursor on Write only"
  assert_contains "$f" "Back" "…and Back"
  assert_not_contains "$f" "Write and build" "…no Write and build: nothing builds"
  assert_contains "$RUN_OUT" "Then commit:" "Write only: the steps ran, then the git add line"
  assert_eq "" "$RUN_ERR" "nothing on stderr"
  tui=$(setup_fs_state)
  teardown
  setup
  run_setup -- --yes
  assert_eq "0" "$RUN_RC" "--yes: exit 0 (stderr: $RUN_ERR)"
  yes=$(setup_fs_state)
  assert_eq "$yes" "$tui" "the TUI's enter, enter wrote the same files, byte for byte, as --yes"
  # Something builds: Write and build is offered, the cursor still on Write only.
  run_setup_tui '\n' -- --set search=on
  assert_eq "0" "$RUN_RC" "--set search=on, enter, then the end of input: exit 0 (stderr: $RUN_ERR)"
  f=$(tui_frame 2)
  assert_contains "$f" "Write and build" "search on: the review offers Write and build"
  assert_contains "$f" "> Write only" "…the cursor still on Write only: a build is never the default"
  assert_not_contains "$f" "> Write and build" "…not on Write and build"
  assert_eq "$yes" "$(setup_fs_state)" "…and the end of input wrote nothing"
  teardown
}

test_setup_tui_customize_esc_changed() {
  echo "test: #51 the TUI: Customize... opens the tree, collapsed; down to doc-search, space ticks it; Esc goes back to the summary, whose doc-search line says (changed), the cursor on Apply these; q quits and writes nothing"
  local before f
  setup
  before=$(setup_snapshot)
  run_setup_tui '\033[B\n\033[B \033q' --
  assert_eq "0" "$RUN_RC" "down, enter, down, space, Esc, q: exit 0 (stderr: $RUN_ERR)"
  f=$(tui_frame 2)
  assert_contains "$f" "> Customize" "frame 2: the cursor on Customize..."
  f=$(tui_frame 4)
  assert_contains "$f" "[ ] doc-search  off" "frame 4: the tree, doc-search unticked"
  assert_contains "$(grep -F 'doc-search  off' <<<"$f")" ">" "…the cursor on it"
  assert_contains "$f" "[ ] Terminal command  off" "…every group shown"
  f=$(tui_frame 5)
  assert_contains "$f" "[x] doc-search  on, static model (changed)" "frame 5: space ticked doc-search"
  f=$(tui_frame last)
  assert_contains "$(grep -F 'doc-search' <<<"$f" | head -n 1)" "(changed)" "the last frame, the summary: its doc-search line says (changed)"
  assert_contains "$f" "> Apply these" "…the cursor back on Apply these"
  assert_contains "$RUN_OUT" "Quit: nothing was written." "q: quit"
  assert_eq "$before" "$(setup_snapshot)" "…and nothing was written"
  teardown
}

test_setup_tui_arrow_vs_esc() {
  echo "test: #51 the TUI's key reader: \\033[A is up and \\033[B down (not Esc then [ and a letter); \\033q is Esc, then q; DOC_SP_SETUP_DEBUG=1 prints one line per key, its screen and cursor index"
  setup
  run_setup_tui '\033[B\n\033[B\033[B\033[A\033q' DOC_SP_SETUP_DEBUG=1 --
  assert_eq "0" "$RUN_RC" "exit 0 (stderr: $RUN_ERR)"
  assert_eq "tui: key=down screen=summary cur=1
tui: key=enter screen=tree cur=0
tui: key=down screen=tree cur=1
tui: key=down screen=tree cur=2
tui: key=up screen=tree cur=1
tui: key=esc screen=summary cur=0
tui: key=char:q screen=summary cur=0" "$(grep '^tui: ' <<<"$RUN_ERR")" "the keys read: down, enter, down, down, up, Esc, q"
  assert_contains "$RUN_OUT" "Quit: nothing was written." "q quit"
  run_setup_tui 'kjjkbq' DOC_SP_SETUP_DEBUG=1 --
  assert_eq "tui: key=up screen=summary cur=0
tui: key=down screen=summary cur=1
tui: key=down screen=summary cur=2
tui: key=up screen=summary cur=1
tui: key=esc screen=summary cur=1
tui: key=char:q screen=summary cur=1" "$(grep '^tui: ' <<<"$RUN_ERR")" "k and j are up and down, b is Esc"
  run_setup_tui '\n\n' --
  assert_not_contains "$RUN_ERR" "tui: key=" "without DOC_SP_SETUP_DEBUG: no debug line"
  teardown
}

test_setup_tui_narrow() {
  echo "test: #51 the TUI's size (Review Focus 5): at 100 columns the details pane is beside the tree; at 70 it comes under the tree and no line is longer than 70; below 60x16 the prompt UI runs, after one line saying the terminal is too small; under LC_ALL=C every byte is ASCII, in a UTF-8 locale the groups open with a triangle"
  local f n
  setup
  # Two panes: the details' first line on the tree's first row.
  run_setup_tui '\033[B\n\033[B' --
  assert_eq "0" "$RUN_RC" "100 columns: exit 0 (stderr: $RUN_ERR)"
  f=$(tui_frame last)
  assert_contains "$(grep -F 'Harness' <<<"$f" | head -n 1)" "doc-search (one" "100 columns: the details beside the tree (doc-search's, on the Harness row)"
  n=$(tui_max_width "$RUN_OUT")
  assert_true "…no line longer than 100 ($n)" test "$n" -le 100
  # Stacked: the details after the tree's last row.
  run_setup_tui '\033[B\n\033[B' COLUMNS=70 --
  assert_eq "0" "$RUN_RC" "70 columns: exit 0 (stderr: $RUN_ERR)"
  n=$(tui_max_width "$RUN_OUT")
  assert_true "…no line longer than 70 ($n)" test "$n" -le 70
  f=$(tui_frame last)
  assert_true "…the details (doc-search's) under the tree's last row (Terminal command)" \
    test "$(tui_line_no "$f" "doc-search (one")" -gt "$(tui_line_no "$f" "Terminal command")"
  assert_true "…the tree first" test "$(tui_line_no "$f" "Terminal command")" -gt 0
  # Too small: the prompt UI, after one line saying why.
  run_setup_tui 'q\n' COLUMNS=50 LINES=12 --
  assert_eq "0" "$RUN_RC" "50x12: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$(head -n 1 <<<"$RUN_OUT")" "terminal too small" "…the first line says the terminal is too small"
  assert_contains "$RUN_OUT" "[a]pply  [c]ustomize  [s]how details  [q]uit" "…then the prompt UI"
  assert_true "…its summary after that line" test "$(tui_line_no "$RUN_OUT" "[x] Harness")" -gt 1
  run_setup_tui 'q\n' COLUMNS=100 LINES=15 --
  assert_contains "$RUN_OUT" "terminal too small" "100x15: too few lines"
  run_setup_tui 'q\n' COLUMNS=60 LINES=16 --
  assert_not_contains "$RUN_OUT" "terminal too small" "60x16: the TUI"
  # ASCII under LC_ALL=C; a group opened.
  run_setup_tui '\033[B\n\033[B\n\033[B' LC_ALL=C --
  assert_eq "0" "$RUN_RC" "LC_ALL=C: exit 0 (stderr: $RUN_ERR)"
  assert_eq "0" "$(LC_ALL=C tr -d '\000-\177' <<<"$RUN_OUT" | wc -c | tr -d ' ')" "…no byte of 0x80 or more"
  assert_contains "$RUN_OUT" "- [ ] doc-search  off" "…an open group is '-'"
  assert_contains "$RUN_OUT" "+ [x] Git hooks" "…a closed one '+'"
  run_setup_tui '\033[B\n\033[B\n\033[B' LC_ALL= LC_CTYPE=en_US.UTF-8 --
  assert_contains "$RUN_OUT" "$(printf '\342\226\276') [ ] doc-search" "LC_CTYPE=en_US.UTF-8: an open group is a down triangle"
  teardown
}

test_setup_tui_eof_quits() {
  echo "test: #51 the TUI: the end of input quits and writes nothing, on every screen (summary, tree, a value being edited, the review, the build question, the per-user question); so does q, and Cancel; space never chooses an action (only enter does), so spaces write nothing"
  local before k
  setup
  before=$(setup_snapshot)
  # Space toggles in the tree and never chooses: on the summary, the review
  # and the per-user question it is no answer, so spaces alone write nothing.
  for k in '' '\033[B\n' '\n' 'q' '\033[B\nq' '\033[B\033[B\033[B\n' "\\033[B\\n$(tui_downs 4)\\n$(tui_downs 13)e" \
    '  ' '          ' ' \033[B \033[B  \033[A \033[B\033[B  '; do
    run_setup_tui "$k" --
    assert_eq "0" "$RUN_RC" "keys '$k' then the end of input: exit 0 (stderr: $RUN_ERR)"
    assert_contains "$RUN_OUT" "Quit: nothing was written." "…says nothing was written"
    assert_eq "$before" "$(setup_snapshot)" "…and nothing was"
  done
  run_setup_tui '\n\033[D\n' -- --set search=on
  assert_eq "0" "$RUN_RC" "the build question, then the end of input: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$(tui_frame last)" ". Continue? [y/N]" "…the build question was asked"
  assert_contains "$RUN_OUT" "Quit: nothing was written." "…then quit"
  assert_eq "$before" "$(setup_snapshot)" "…and nothing was written"
  # Spaces on the review (Write and build offered) choose nothing.
  run_setup_tui '\n    ' -- --set search=on
  assert_eq "0" "$RUN_RC" "the review, spaces, then the end of input: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$(tui_frame last)" "> Write only" "…still on the review, the cursor on Write only"
  assert_contains "$RUN_OUT" "Quit: nothing was written." "…then quit"
  assert_eq "$before" "$(setup_snapshot)" "…and nothing was written"
  teardown
  # Spaces on the per-user question choose nothing either.
  setup
  setup_applied_defaults
  before=$(setup_snapshot)
  run_setup_tui "\\033[B\\n$(tui_downs 3) \\033\\n    " --
  assert_eq "0" "$RUN_RC" "the per-user question, spaces, then the end of input: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$(tui_frame last)" "Save the per-user changes for:" "…still on the question"
  assert_contains "$RUN_OUT" "Quit: nothing was written." "…then quit"
  assert_eq "$before" "$(setup_snapshot)" "…and nothing was written"
  teardown
}

test_setup_tui_same_plan() {
  echo "test: #51 the TUI changes the selection as --set does: space on doc-search writes what --yes --set search=on writes; a choice's option chosen with enter, a value edited with e (a line read), a multi's option ticked with space write what the same --set values write"
  local tui yes
  setup
  run_setup_tui '\033[B\n\033[B \033\n\n' --
  assert_eq "0" "$RUN_RC" "doc-search ticked, Esc, Apply these, Write only: exit 0 (stderr: $RUN_ERR)"
  tui=$(setup_fs_state)
  teardown
  setup
  run_setup -- --yes --set search=on
  yes=$(setup_fs_state)
  assert_eq "$yes" "$tui" "…the same files as --yes --set search=on"
  teardown
  # Git hooks opened (row 2): merge-driver (row 5) chosen; CI workflows (row 8)
  # opened: the cron (row 22) edited, doc-spec-verify (row 20) ticked.
  setup
  run_setup_tui "\\033[B\\n$(tui_downs 2)\\n$(tui_downs 3)\\n$(tui_downs 3)\\n$(tui_downs 14)e0 6 * * 1\\n\\033[A\\033[A \\033\\n\\n" --
  assert_eq "0" "$RUN_RC" "git, the cron, a workflow: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "(*) merge-driver" "the choice's options shown, merge-driver chosen"
  assert_contains "$RUN_OUT" "Schedule (cron): 0 6 * * 1 (changed)" "the value edited"
  assert_contains "$RUN_OUT" "[x] doc-spec-verify" "the multi's option ticked"
  tui=$(tui_state_untimed)
  teardown
  setup
  run_setup -- --yes --set git=merge-driver --set 'ci.cron=0 6 * * 1' --set ci.workflows=doc-freshness-pr,doc-freshness-schedule,doc-spec-verify
  assert_eq "0" "$RUN_RC" "--yes with the same --set values: exit 0 (stderr: $RUN_ERR)"
  yes=$(tui_state_untimed)
  assert_eq "$yes" "$tui" "…the same files as --yes with those --set values (the CI record's install times aside)"
  # An invalid value says why and changes nothing; ? shows the item's help.
  run_setup_tui "\\033[B\\n$(tui_downs 4)\\n$(tui_downs 14)enot a cron\\n?" --
  assert_contains "$RUN_OUT" "ci.cron takes" "an invalid cron: the reason"
  assert_contains "$(tui_frame last)" "Undo: " "?: the item's help, its undo"
  # A locked item says why.
  mkdir -p docs/ledger
  echo '{}' > docs/ledger/config.json
  run_setup_tui "\\033[B\\n$(tui_downs 5) " --
  assert_contains "$RUN_OUT" "cannot be turned off here" "space on a locked item: the reason"
  teardown
}

test_setup_tui_scope_and_build() {
  echo "test: #51 the TUI asks whose the per-user changes are when a team record exists (You only, the default; The team), turns away the merge driver's removal as yours (back to the summary, saying why), and asks 'This downloads <what>. Continue? [y/N]' before Write and build: n or enter writes only, y builds"
  local f before
  setup
  setup_applied_defaults
  # Claude hooks (row 3) unticked, Esc, Apply these: the question; enter: you only.
  run_setup_tui "\\033[B\\n$(tui_downs 3) \\033\\n\\n\\n" --
  assert_eq "0" "$RUN_RC" "claude off, you only: exit 0 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "Team: on; you: on" "the details pane: the team's value and yours"
  assert_contains "$RUN_OUT" "Team: on; you: off" "…yours, once unticked"
  assert_contains "$RUN_OUT" "Save the per-user changes for:" "the question"
  assert_contains "$RUN_OUT" "> You only" "…the cursor on You only"
  assert_contains "$RUN_OUT" "  The team" "…and The team"
  assert_eq "false|true" "$(jq -r .overrides.claude .claude/doc-superpowers/installed.local.json 2>&1)|$(jq -r .setup.claude .claude/doc-superpowers/installed.json 2>&1)" \
    "…your override; the team's record unchanged"
  teardown
  setup
  setup_applied_defaults
  run_setup_tui "\\033[B\\n$(tui_downs 3) \\033\\nt\\n" --
  assert_eq "0" "$RUN_RC" "claude off, t: exit 0 (stderr: $RUN_ERR)"
  assert_eq "false" "$(jq -r .setup.claude .claude/doc-superpowers/installed.json 2>&1)" "…the team's record says claude off"
  assert_true "…no local record" test ! -e .claude/doc-superpowers/installed.local.json
  teardown
  # git off as yours would drop the team's merge driver (R9): refused, saying so.
  setup
  setup_applied_defaults
  before=$(setup_snapshot)
  run_setup_tui "\\033[B\\n$(tui_downs 2) \\033\\n\\nq" --
  assert_eq "0" "$RUN_RC" "git off, you only, q: exit 0 (stderr: $RUN_ERR)"
  f=$(tui_frame last)
  assert_contains "$f" "removes the merge driver" "…back on the summary, saying why"
  assert_contains "$f" "The team" "…and how: The team"
  assert_contains "$f" "> Apply these" "…the summary"
  assert_eq "$before" "$(setup_snapshot)" "…nothing written"
  teardown
  # Write and build: the question first.
  setup
  safety_stubs_on
  run_setup_tui '\033[B\n\033[B \033\n\033[D\nn' --
  assert_eq "0" "$RUN_RC" "Write and build, n: exit 0 (stderr: $RUN_ERR)"
  f=$(tui_frame last)
  assert_contains "$f" "This downloads " "the question"
  assert_contains "$f" "MB" "…naming the size"
  assert_contains "$f" ". Continue? [y/N]" "…default no"
  assert_true "…n: written (the config)" test -f docs/search/config.json
  assert_eq "" "$(cat "$STUBLOG")" "…and not built: no uv"
  run_setup_tui '\n\033[D\n\n' --
  assert_eq "0" "$RUN_RC" "Write and build, enter: exit 0 (stderr: $RUN_ERR)"
  assert_eq "" "$(cat "$STUBLOG")" "…enter is no: no uv"
  run_setup_tui '\n\033[D\ny' --
  assert_eq "0" "$RUN_RC" "Write and build, y: exit 0 (stderr: $RUN_ERR)"
  assert_eq "1" "$(grep -c . "$STUBLOG")" "…y: the uv stub ran once"
  assert_contains "$(cat "$STUBLOG")" "doc-search index" "…the build"
  assert_eq "" "$(safety_gitlog_remote)" "git: no remote verb"
  safety_stubs_off
  teardown
}

test_setup_tui_traps_kept() {
  echo "test: #51 tui_run puts back the EXIT, INT, TERM and HUP traps it found when it returns, and when a signal stops it, runs the EXIT trap it found after its own"
  local out rc=0
  setup
  # shellcheck disable=SC2016  # the snippet runs in the child bash
  out=$(PATH="$REAL_PATH" "$BASH_BIN" -c 'set -euo pipefail
    ROOT="$1"
    for l in model probe plan exec prompt tui; do source "$ROOT/scripts/setup/lib-$l.sh"; done
    model_load_catalog "$ROOT/scripts/setup/catalog.json"
    probe_run
    model_base_init
    LOG="$2"
    trap "echo prior exit >> \"\$LOG\"" EXIT
    trap "echo prior int" INT
    COLUMNS=100 LINES=30 NO_COLOR=1 tui_run 3<<<"q" >/dev/null
    echo "result: $TUI_RESULT"
    trap -p EXIT INT TERM
    tui_read_key() { kill -TERM $$; }
    COLUMNS=100 LINES=30 NO_COLOR=1 tui_run 3<<<"q" >/dev/null
    echo "not reached"' _ "$SETUP_ROOT" "$TEST_DIR/exit.log" 2>&1) || rc=$?
  assert_contains "$out" "result: quit" "q: tui_run returns quit"
  assert_contains "$out" "trap -- 'echo prior exit >> " "…the EXIT trap it found is back"
  assert_contains "$out" "trap -- 'echo prior int' SIGINT" "…and the INT trap"
  assert_not_contains "$out" "_tui_" "…none of its own is left"
  assert_eq "143" "$rc" "a TERM while it runs: exit 143"
  assert_contains "$out" "interrupted: nothing was written" "…saying nothing was written"
  # (Into a file: bash 5 runs an EXIT trap with the redirections of the
  # function it exits from still in place, here tui_run's >/dev/null.)
  assert_eq "prior exit" "$(cat "$TEST_DIR/exit.log" 2>&1)" "…then the EXIT trap it found runs, once"
  assert_not_contains "$out" "not reached" "…and nothing after"
  teardown
}

# tty_settings <stty -a file>: its settings, one a line, sorted, without
# pendin (see test_setup_tui_tty_restore).
tty_settings() {
  { tr -s ' \t;' '\n' < "$1" | grep -v -x -e pendin -e -pendin | sed '/^$/d' | LC_ALL=C sort; } 2>/dev/null || true
}

test_setup_tui_tty_restore() {
  echo "test: #51 the TUI on a real terminal (Review Focus 2; script(1)'s pseudo-terminal): chosen with no DOC_SP_SETUP_UI; it enters the alternate screen and hides the cursor; keys are read unechoed, one at a time (stty -echo -icanon); a SIGINT to its process group (^C) restores the terminal settings (stty), the cursor and the main screen, and nothing is written"
  local kind="" d before out rest i pg bg
  if script -q /dev/null true </dev/null >/dev/null 2>&1; then
    kind=bsd
  elif script -qc true /dev/null </dev/null >/dev/null 2>&1; then
    kind=util
  else
    record_skip "the TUI's terminal restore: no script(1) here"
    return 0
  fi
  # A suite started with '&' inherits SIGINT ignored, which no trap can undo
  # (see test-doc-tools.sh's harness self-test): nothing to deliver then.
  if [ "$("$BASH_BIN" -c 'kill -INT $$; echo ALIVE' 2>/dev/null)" = ALIVE ]; then
    record_skip "the TUI's terminal restore: SIGINT is ignored in this run (the suite was started in the background with '&') — run the suite in the foreground to cover it"
    return 0
  fi
  setup
  d=$(harness_mktemp_d tty)
  cat > "$d/wrap.sh" <<'WRAP'
tty > "$D/tty"
ps -o pgid= -p $$ | tr -d ' ' > "$D/pgid"
stty -a > "$D/before"
trap ': interrupted' INT
"$SETUP" setup 2> "$D/err"
echo $? > "$D/rc"
stty -a > "$D/after"
WRAP
  before=$(setup_snapshot)
  # The ^C comes from a helper in the background; script(1) runs in the
  # foreground, since an asynchronous command starts with SIGINT ignored, and
  # a signal ignored on entry cannot be trapped.
  (
    i=0
    while [ "$i" -lt 200 ] && ! grep -q '\[?1049h' "$d/out" 2>/dev/null; do
      sleep 0.1
      i=$((i + 1))
    done
    sleep 1
    # The settings while the TUI waits for a key, read through the pty's name
    # (GNU stty takes -F, BSD stty -f).
    stty -F "$(cat "$d/tty")" -a > "$d/during" 2>/dev/null \
      || stty -f "$(cat "$d/tty")" -a > "$d/during" 2>/dev/null || true
    pg=$(cat "$d/pgid" 2>/dev/null || true)
    # Only the pseudo-terminal's own group: never this suite's.
    [ -n "$pg" ] && [ "$pg" != "$(ps -o pgid= -p $$ | tr -d ' ')" ] || pg=""
    [ -z "$pg" ] || kill -INT -- "-$pg" 2>/dev/null || true
    i=0
    while [ "$i" -lt 100 ] && [ ! -s "$d/after" ]; do
      sleep 0.1
      i=$((i + 1))
    done
    [ -s "$d/after" ] || [ -z "$pg" ] || kill -TERM -- "-$pg" 2>/dev/null || true
    kill "$(cat "$d/sleep" 2>/dev/null)" 2>/dev/null || true
  ) &
  bg=$!
  { sleep 60 & echo $! > "$d/sleep"; wait; } | if [ "$kind" = bsd ]; then
    env -u DOC_SP_SETUP_UI -u DOC_SP_SETUP_DEBUG TERM=xterm COLUMNS=100 LINES=30 NO_COLOR=1 PATH="$REAL_PATH" D="$d" SETUP="$SETUP" \
      script -q /dev/null /bin/sh "$d/wrap.sh"
  else
    env -u DOC_SP_SETUP_UI -u DOC_SP_SETUP_DEBUG TERM=xterm COLUMNS=100 LINES=30 NO_COLOR=1 PATH="$REAL_PATH" D="$d" SETUP="$SETUP" \
      script -qc "/bin/sh $(printf '%q' "$d/wrap.sh")" /dev/null
  fi > "$d/out" 2>&1 || true
  wait "$bg" 2>/dev/null || true
  out=$(cat "$d/out")
  assert_contains "$out" $'\033[?1049h' "the TUI was chosen on a terminal: it entered the alternate screen"
  assert_contains "$out" $'\033[?25l' "…and hid the cursor"
  tty_settings "$d/during" > "$d/during.lst"
  assert_true "while it waits for a key: -icanon" grep -qx -- -icanon "$d/during.lst"
  assert_true "…and -echo" grep -qx -- -echo "$d/during.lst"
  assert_eq "130" "$(cat "$d/rc" 2>/dev/null)" "^C: setup exits 130"
  # stty -a, a setting a line, PENDIN aside: a BSD kernel sets PENDIN itself
  # whenever a terminal goes back to canonical mode (any read -n does that),
  # until the next read.
  assert_eq "$(tty_settings "$d/before")" "$(tty_settings "$d/after")" "…the terminal settings after equal those before"
  assert_true "…which were read" test -s "$d/after"
  rest="${out##*$'\033[?1049h'}"
  assert_contains "$rest" $'\033[?1049l' "…the main screen restored"
  assert_contains "$rest" $'\033[?25h' "…the cursor shown"
  assert_contains "$(cat "$d/err" 2>/dev/null)" "nothing was written" "…it says nothing was written"
  assert_eq "$before" "$(setup_snapshot)" "…and nothing was"
  teardown
}

echo ""
echo "=== setup: model, probe, --list (#51) ==="
test_setup_catalog
test_setup_model
test_setup_list_defaults
test_setup_list_installed_union
test_setup_list_record_base
test_setup_set_validation
test_setup_outside_repo
test_setup_subdir
test_setup_refuses_bad_record
test_setup_probe_states
test_setup_model_is_on
test_setup_dry_run_defaults
test_setup_dry_run_writes_nothing
test_setup_dry_run_search_static
test_setup_dry_run_ci_consent
test_setup_dry_run_ledger_network
test_setup_plan_nothing_to_do
test_setup_plan_order
test_setup_dry_run_release_notes_readme
test_setup_plan_merge_driver_is_teams
test_setup_review_lists_only_real_writes
test_setup_yes_defaults_safety
test_setup_yes_writes_what_review_listed
test_setup_idempotent
test_setup_rerun_after_failed_step
test_setup_refuses_symlinked_record
test_setup_refuses_links_on_step_paths
test_setup_yes_refusals
test_setup_record_writers
test_setup_exclude_block
test_setup_search_write_only_safety
test_setup_search_gte_and_cache
test_setup_build_needs_consent
test_setup_search_untick_keeps_config
test_setup_no_uv_build_refused
test_setup_harness_entries
test_setup_harness_file_names
test_setup_harness_keeps_other_content
test_setup_harness_removal_keeps_files
test_setup_harness_user_entries_kept
test_setup_codex_user_definitions
test_setup_harness_review_matches_exec
test_setup_codex_refresh_and_ending
test_setup_harness_refuses
test_setup_codex_block_idempotent
test_setup_harness_space_path
test_setup_harness_notes
test_setup_envhook_marker_prefix_line
test_setup_ci_opt_in
test_setup_ledger_claims
test_setup_apply_no_record
test_setup_apply_fresh_clone
test_setup_apply_modes
test_setup_apply_skips_disabled
test_setup_peruser_override
test_setup_for_team_merge_driver_yes
test_setup_exclude_survives_claude_uninstall
test_setup_migrates_ci_only_record
test_setup_installed_union_removes_nothing
test_setup_codex_untick_user_subtable
test_setup_host_checks
test_setup_host_disabled_option_in_record
test_setup_host_fallback_config_keeps_record
test_setup_child_default_parent_off
test_setup_stale_git_override_dropped
test_setup_ignored_team_path_warned
test_setup_envhook_needs_home
test_setup_unreadable_catalog
test_setup_hints_never_change_defaults
test_setup_bin_shim
test_setup_prompt_defaults
test_setup_prompt_customize
test_setup_prompt_items
test_setup_prompt_eof_quits
test_setup_prompt_build_consent
test_setup_prompt_peruser_question
test_setup_tui_defaults_write_only
test_setup_tui_customize_esc_changed
test_setup_tui_arrow_vs_esc
test_setup_tui_narrow
test_setup_tui_eof_quits
test_setup_tui_same_plan
test_setup_tui_scope_and_build
test_setup_tui_traps_kept
test_setup_tui_tty_restore

# --- install.sh status --check -----------------------------------------------------
#
# status --check compares each committed copy (the installed workflows, the
# vendored doc-tools.sh and helpers, the search launcher) with what install
# would write now: a copy that differs is listed under drift, and a drift or
# a workflow recorded installed but missing exits 1.

# ck_fixture: a project with docs/search/config.json and the CI tier (the
# default workflows) and the --search set installed, all committed.
ck_fixture() {
  srh_fixture
  inst install --ci --search
  [ "$IRC" = 0 ] || echo "ck_fixture: install --ci --search failed: $IOUT" >&2
  git add -A && git commit -qm "install --ci --search"
}

test_status_check_reports_drift() {
  echo "test: status --check — exit 0 on a fresh install --ci --search; a byte appended to the vendored doc-tools.sh, a changed launcher stamp, an edited workflow or step script: exit 1, the path named drifted; --json lists them under drift, the workflow and launcher states unchanged"
  ck_fixture
  inst status --check --ci --search
  assert_eq "0" "$IRC" "a fresh install: exit 0 (output: $IOUT)"
  assert_contains "$IOUT" "no copy drifted" "…and says so"
  inst status --check --ci --search --json
  assert_eq "0" "$IRC" "--json: exit 0 too"
  assert_eq "[]|checked" "$(srh_json '"\(.drift | tojson)|\(.tiers.ci.drift_check)"')" "…drift is [] and the CI tier was checked"
  printf 'x' >> .github/scripts/doc-tools.sh
  inst status --check --ci --search
  assert_eq "1" "$IRC" "a byte appended to .github/scripts/doc-tools.sh: exit 1"
  assert_contains "$IOUT" "drifted: .github/scripts/doc-tools.sh" "…naming that path as drifted"
  awk 'NR == 2 { print "# doc-search launcher v0.0.1"; next } { print }' .claude/doc-superpowers/search-mcp.sh > ck.tmp
  cat ck.tmp > .claude/doc-superpowers/search-mcp.sh
  rm -f ck.tmp
  inst status --check --ci --search
  assert_eq "1" "$IRC" "the launcher's stamp line changed: exit 1"
  assert_contains "$IOUT" "drifted: .claude/doc-superpowers/search-mcp.sh" "…the launcher named drifted"
  inst status --check --ci --search --json
  assert_eq "1" "$IRC" "--json: exit 1"
  assert_eq '[".github/scripts/doc-tools.sh",".claude/doc-superpowers/search-mcp.sh"]' "$(srh_json '.drift | tojson')" "…both paths under drift"
  assert_eq "installed|installed|outdated" \
    "$(srh_json '"\(.tiers.ci.workflows["doc-freshness-pr"].state)|\(.tiers.ci.workflows["doc-freshness-schedule"].state)|\(.tiers.search.launcher)"')" \
    "…the workflow states keep their values, the launcher its outdated"
  git checkout -q -- .github/scripts/doc-tools.sh .claude/doc-superpowers/search-mcp.sh
  echo "# edited" >> .github/workflows/doc-freshness-pr.yml
  echo "# edited" >> .github/scripts/doc-superpowers-steps/freshness-check.sh
  inst status --check --ci --search --json
  assert_eq "1" "$IRC" "an edited workflow and step script: exit 1"
  assert_eq '[".github/workflows/doc-freshness-pr.yml",".github/scripts/doc-superpowers-steps/freshness-check.sh"]' "$(srh_json '.drift | tojson')" "…both under drift"
  inst status --check
  assert_eq "1" "$IRC" "status --check with no tier named checks the CI tier and the --search set: exit 1"
  assert_contains "$IOUT" "drifted: .github/workflows/doc-freshness-pr.yml" "…naming the workflow"
  inst status --ci --search --json
  assert_eq "0" "$IRC" "status --json without --check: exit 0 whatever drifted"
  assert_eq "false" "$(srh_json 'has("drift")')" "…and no drift key"
  inst status --ci --search
  assert_eq "0" "$IRC" "plain status: exit 0"
  assert_not_contains "$IOUT" "drifted:" "…with no drift lines"
  git checkout -q -- .github
  inst status --check --ci --search
  assert_eq "0" "$IRC" "restored: exit 0"
  inst install --check --ci
  assert_eq "2" "$IRC" "--check on install: a usage error (exit 2)"
  teardown
}

test_status_check_untracked_and_missing() {
  echo "test: status --check — with no install record the CI copies are untracked (exit 0); a workflow recorded installed but missing exits 1; the launcher's compare needs no record; an unreadable record exits 1"
  srh_fixture
  mkdir -p .github/scripts .claude/doc-superpowers
  printf 'not the plugin copy\n' > .github/scripts/doc-tools.sh
  cp "$SCRIPT_DIR/search/launch.sh" .claude/doc-superpowers/search-mcp.sh
  inst status --check --ci --search
  assert_eq "0" "$IRC" "copies made by hand, no installed.json: exit 0 (output: $IOUT)"
  assert_contains "$IOUT" "untracked" "…the CI tier is untracked"
  inst status --check --ci --search --json
  assert_eq "0" "$IRC" "--json: exit 0"
  assert_eq "untracked|[]" "$(srh_json '"\(.tiers.ci.drift_check)|\(.drift | tojson)"')" "…drift_check untracked, drift []"
  echo "# edited" >> .claude/doc-superpowers/search-mcp.sh
  inst status --check --search --json
  assert_eq "1" "$IRC" "an edited launcher with no record: exit 1"
  assert_eq '[".claude/doc-superpowers/search-mcp.sh"]' "$(srh_json '.drift | tojson')" "…the launcher under drift"
  rm -rf .github .claude
  inst install --ci
  git add -A && git commit -qm ci
  rm -f .github/workflows/doc-freshness-schedule.yml
  inst status --check --ci --json
  assert_eq "1" "$IRC" "a workflow recorded installed but missing: exit 1"
  assert_eq "recorded-missing|[]" "$(srh_json '"\(.tiers.ci.workflows["doc-freshness-schedule"].state)|\(.drift | tojson)"')" "…its state recorded-missing, nothing drifted"
  inst status --check --ci
  assert_eq "1" "$IRC" "…the human form exits 1 too"
  assert_contains "$IOUT" "recorded installed but missing" "…and says so"
  git checkout -q -- .github
  printf '<<<<<<< ours\n{}\n' > .claude/doc-superpowers/installed.json
  inst status --check --ci --json
  assert_eq "1" "$IRC" "an unreadable install record: exit 1 (nothing can be checked)"
  assert_eq "unreadable" "$(srh_json .tiers.ci.drift_check)" "…drift_check unreadable"
  teardown
}

test_status_check_names_no_checked_tier() {
  echo "test: status --check naming only tiers it does not check (--git, --claude, --ledger, --ledger-claude, --search-gate): a usage error, exit 2, saying nothing was checked and what --check covers; with --ci or --search beside them it runs"
  srh_fixture
  local t
  for t in --git --claude --ledger --ledger-claude --search-gate "--git --claude"; do
    # shellcheck disable=SC2086  # one or two flags
    inst status --check $t
    assert_eq "2" "$IRC" "status --check $t: exit 2"
    assert_contains "$IOUT" "nothing checked (the drift check covers --ci and --search)" "…saying nothing was checked"
    assert_not_contains "$IOUT" "no copy drifted" "…never that no copy drifted"
  done
  inst status --check --git --json
  assert_eq "2" "$IRC" "status --check --git --json: exit 2 too"
  inst status --check --git --ci
  assert_eq "0" "$IRC" "status --check --git --ci: runs, exit 0 ($IOUT)"
  assert_contains "$IOUT" "Drift check:" "…with a drift-check line"
  teardown
}

test_status_check_reads_the_pin_offline() {
  echo "test: status --check renders an AI workflow with the DOC_SUPERPOWERS_COMMIT its committed file holds, and never reads the marketplace (no git ls-remote)"
  srh_fixture
  local pin shim real
  pin=0123456789abcdef0123456789abcdef01234567
  DOC_SUPERPOWERS_PLUGIN_COMMIT=$pin inst install --ci --workflows=doc-review-pr --marketplace-url https://example.invalid/market.git
  assert_eq "0" "$IRC" "install --ci doc-review-pr with a given commit: exit 0 ($IOUT)"
  git add -A && git commit -qm ci
  shim=$(harness_mktemp_d git-shim)
  real=$(command -v git)
  printf '#!/bin/sh\nif [ "$1" = ls-remote ]; then : > "%s/ls-remote-ran"; exit 128; fi\nexec "%s" "$@"\n' "$TEST_DIR" "$real" > "$shim/git"
  chmod +x "$shim/git"
  IRC=0
  IOUT=$(PATH="$shim:$REAL_PATH" "$BASH_BIN" "$HOOKS_DIR/install.sh" status --check --ci 2>&1) || IRC=$?
  assert_eq "0" "$IRC" "status --check: exit 0 ($IOUT)"
  assert_true "…git ls-remote never ran" test ! -e "$TEST_DIR/ls-remote-ran"
  assert_contains "$(cat .github/workflows/doc-review-pr.yml)" "DOC_SUPERPOWERS_COMMIT: \"$pin\"" "…the workflow holds the pin"
  teardown
}

# ck_repo_copy <dest>: what check-self-install.sh and status --check read of
# this checkout (its working tree, untracked files too), as a new repository.
ck_repo_copy() {
  local root f
  root=$(cd "$SCRIPT_DIR/.." && pwd)
  mkdir -p "$1"
  git -C "$root" ls-files -co --exclude-standard -z -- scripts .github .claude/doc-superpowers .claude-plugin \
    RELEASE-NOTES.md skills/doc-superpowers/SKILL.md .gitattributes \
    | while IFS= read -r -d '' f; do
      [ -f "$root/$f" ] || continue
      mkdir -p "$1/$(dirname "$f")"
      cp -p "$root/$f" "$1/$f"
    done
  git -C "$1" init -q
}

test_status_check_agrees_with_check_self_install() {
  echo "test: on a copy of this repository, check-self-install.sh and status --check --ci both exit 0; with a byte appended to its .github/scripts/doc-tools.sh, or a changed workflow, both exit 1"
  setup
  local repo="$TEST_DIR/repo" rc
  ck_repo_copy "$repo"
  rc=0
  (cd "$repo" && BASH_BIN="$BASH_BIN" PATH="$REAL_PATH" "$BASH_BIN" scripts/check-self-install.sh >/dev/null 2>&1) || rc=$?
  assert_eq "0" "$rc" "check-self-install.sh on the copy: exit 0"
  IRC=0
  IOUT=$(cd "$repo" && PATH="$REAL_PATH" "$BASH_BIN" scripts/hooks/install.sh status --check --ci 2>&1) || IRC=$?
  assert_eq "0" "$IRC" "status --check --ci on the copy: exit 0 ($IOUT)"
  printf 'x' >> "$repo/.github/scripts/doc-tools.sh"
  rc=0
  (cd "$repo" && BASH_BIN="$BASH_BIN" PATH="$REAL_PATH" "$BASH_BIN" scripts/check-self-install.sh >/dev/null 2>&1) || rc=$?
  assert_eq "1" "$rc" "a byte appended to .github/scripts/doc-tools.sh: check-self-install.sh exits 1"
  IRC=0
  IOUT=$(cd "$repo" && PATH="$REAL_PATH" "$BASH_BIN" scripts/hooks/install.sh status --check --ci 2>&1) || IRC=$?
  assert_eq "1" "$IRC" "…and status --check --ci exits 1"
  assert_contains "$IOUT" "drifted: .github/scripts/doc-tools.sh" "…naming it"
  cp -p "$repo/scripts/doc-tools.sh" "$repo/.github/scripts/doc-tools.sh"
  echo "# edited" >> "$repo/.github/workflows/doc-freshness-schedule.yml"
  rc=0
  (cd "$repo" && BASH_BIN="$BASH_BIN" PATH="$REAL_PATH" "$BASH_BIN" scripts/check-self-install.sh >/dev/null 2>&1) || rc=$?
  assert_eq "1" "$rc" "an edited workflow: check-self-install.sh exits 1"
  IRC=0
  IOUT=$(cd "$repo" && PATH="$REAL_PATH" "$BASH_BIN" scripts/hooks/install.sh status --check --ci 2>&1) || IRC=$?
  assert_eq "1" "$IRC" "…and status --check --ci exits 1"
  assert_contains "$IOUT" "drifted: .github/workflows/doc-freshness-schedule.yml" "…naming it"
  teardown
}

echo ""
echo "=== install.sh status --check ==="
test_status_check_reports_drift
test_status_check_untracked_and_missing
test_status_check_names_no_checked_tier
test_status_check_reads_the_pin_offline
test_status_check_agrees_with_check_self_install

# --- doc-security-schedule: the weekly security-floor check -------------------------

# sf_step <config JSON or "-" for no config> <notes file>: run the step script
# on <notes file> and docs/search/config.json. Sets RUN_RC and RUN_OUT (both
# streams: a GitHub annotation is a stdout line).
sf_step() {
  rm -f docs/search/config.json
  if [ "$1" != - ]; then
    mkdir -p docs/search
    printf '%s\n' "$1" > docs/search/config.json
  fi
  RUN_RC=0
  RUN_OUT=$(env DOC_TOOLS="$DOC_TOOLS" DOC_SUPERPOWERS_RELEASE_TAG="${SF_TAG:-}" PATH="$REAL_PATH" "$BASH_BIN" "$HOOKS_DIR/ci/doc-superpowers-steps/security-floor.sh" "$2" docs/search/config.json 2>&1) || RUN_RC=$?
}

test_security_floor_step() {
  echo "test: security-floor.sh — requires below the newest security release: exit 1 naming both versions; meeting it: exit 0; a fenced ### Security does not count; no requires (or no config): exit 0 with a warning"
  setup
  local fixture="$SCRIPT_DIR/../search/tests/fixtures/release-notes-security.md"
  sf_step '{"requires": ">=3.18.0"}' "$fixture"
  assert_eq "1" "$RUN_RC" "requires >=3.18.0, newest security release 3.19.0: exit 1 ($RUN_OUT)"
  assert_contains "$RUN_OUT" "::error::" "…an error annotation"
  assert_contains "$RUN_OUT" "3.18.0" "…naming the floor"
  assert_contains "$RUN_OUT" "3.19.0" "…and the security release"
  sf_step '{"requires": ">=3.19.0"}' "$fixture"
  assert_eq "0" "$RUN_RC" "requires >=3.19.0: exit 0 ($RUN_OUT)"
  assert_not_contains "$RUN_OUT" "::error::" "…no error"
  printf '# Release Notes\n\n## v3.20.0 (2026-11-20)\n\n```\n### Security\n```\n\n## v3.19.0 (2026-11-19)\n\n### Changed\n- x\n' > fenced.md
  sf_step '{"requires": ">=3.18.0"}' fenced.md
  assert_eq "0" "$RUN_RC" "a ### Security inside a code fence is no security release: exit 0 ($RUN_OUT)"
  sf_step '{"required": true}' "$fixture"
  assert_eq "0" "$RUN_RC" "no requires: exit 0"
  assert_contains "$RUN_OUT" "::warning::" "…with a warning"
  assert_contains "$RUN_OUT" "requires" "…that names requires"
  sf_step '{"requires": null}' "$fixture"
  assert_eq "0" "$RUN_RC" "requires null: exit 0"
  assert_contains "$RUN_OUT" "::warning::" "…with a warning"
  sf_step - "$fixture"
  assert_eq "0" "$RUN_RC" "no docs/search/config.json: exit 0"
  assert_contains "$RUN_OUT" "::warning::" "…with a warning"
  sf_step '{"requires": "3.18"}' "$fixture"
  assert_eq "1" "$RUN_RC" "a requires that is not >=X.Y.Z: exit 1"
  sf_step '{"requires": ">=3.18.0"}' "$TEST_DIR/no such notes.md"
  assert_eq "1" "$RUN_RC" "notes that cannot be read: exit 1"
  teardown
}

test_security_floor_step_checks_the_tag() {
  echo "test: security-floor.sh — DOC_SUPERPOWERS_RELEASE_TAG (the tag fetch-release-notes.sh chose): notes whose first release heading is another version warn and are clamped to the tag, as install.sh upgrade's upg_scan does; the same version, no warning; a malformed tag, exit 1"
  setup
  local fixture="$SCRIPT_DIR/../search/tests/fixtures/release-notes-security.md"
  SF_TAG=3.19.0 sf_step '{"requires": ">=3.18.0"}' "$fixture"
  assert_eq "1" "$RUN_RC" "tag 3.19.0, notes opening 3.19.0, requires >=3.18.0: exit 1 as before"
  assert_not_contains "$RUN_OUT" "::warning::" "…no warning"
  SF_TAG=3.18.0 sf_step '{"requires": ">=3.18.0"}' "$fixture"
  assert_contains "$RUN_OUT" "::warning::" "tag 3.18.0, notes opening 3.19.0: a warning"
  assert_contains "$RUN_OUT" "v3.18.0" "…naming the tag"
  assert_contains "$RUN_OUT" "3.19.0" "…and the notes' first release heading"
  assert_eq "0" "$RUN_RC" "…clamped to the tag: 3.19.0's security section dropped, requires >=3.18.0 meets 3.18.0 ($RUN_OUT)"
  printf '# Release Notes\n\nno release heading\n' > bare.md
  SF_TAG=3.19.0 sf_step '{"requires": ">=3.18.0"}' bare.md
  assert_contains "$RUN_OUT" "::warning::" "notes with no release heading under tag 3.19.0: a warning"
  assert_eq "0" "$RUN_RC" "…and no security release, exit 0"
  SF_TAG='3.19.0;x' sf_step '{"requires": ">=3.19.0"}' "$fixture"
  assert_eq "1" "$RUN_RC" "a tag that is not X.Y.Z (requires >=3.19.0, which meets): exit 1"
  assert_contains "$RUN_OUT" "is not a release version" "…saying why"
  teardown
}

# frn_tag <repo> <tag> [<notes text>]: commit (RELEASE-NOTES.md holding the
# text, or no such file without one) and tag it.
frn_tag() {
  if [ "$#" -ge 3 ]; then printf '%s' "$3" > "$1/RELEASE-NOTES.md"; else rm -f "$1/RELEASE-NOTES.md"; printf '%s\n' "$2" > "$1/other.txt"; fi
  git -C "$1" add -A >/dev/null
  git -C "$1" -c user.name=t -c user.email=t@example.invalid commit -q -m "$2"
  git -C "$1" tag "$2"
}

# frn_run <URL>: run fetch-release-notes.sh into notes.out. Sets RUN_RC, RUN_OUT.
frn_run() {
  rm -f notes.out
  RUN_RC=0
  rm -f gh-output
  RUN_OUT=$(env RUNNER_TEMP="$PWD/runner-temp" GITHUB_OUTPUT="$PWD/gh-output" PATH="$REAL_PATH" "$BASH_BIN" "$HOOKS_DIR/ci/doc-superpowers-steps/fetch-release-notes.sh" "$1" notes.out 2>&1) || RUN_RC=$?
}

test_fetch_release_notes_step() {
  echo "test: fetch-release-notes.sh — the highest vX.Y.Z tag (numeric order, other names ignored), fetched alone and shallow; its RELEASE-NOTES.md, capped at 2,000,000 bytes; an empty URL, no release tag, a tag without notes: exit 1"
  setup
  local rel="$PWD/releases" url
  mkdir -p "$rel" runner-temp
  git init -q "$rel"
  url="file://$rel"
  frn_tag "$rel" v3.9.0 "notes of 3.9.0"
  frn_tag "$rel" v3.10.0 "notes of 3.10.0"
  frn_tag "$rel" v4.0.0-rc1 "notes of an rc"
  frn_tag "$rel" latest "notes of a moving tag"
  frn_run "$url"
  assert_eq "0" "$RUN_RC" "a repository with release tags: exit 0 ($RUN_OUT)"
  assert_eq "notes of 3.10.0" "$(cat notes.out 2>/dev/null || true)" "…v3.10.0's notes (3.10 above 3.9; v4.0.0-rc1 and latest ignored)"
  assert_contains "$RUN_OUT" "v3.10.0" "…naming the tag"
  assert_true "…fetched shallow" test -f runner-temp/doc-superpowers-releases.git/shallow
  assert_eq "1" "$(git -C runner-temp/doc-superpowers-releases.git for-each-ref --format='%(refname)' | grep -c . || true)" "…that tag alone"
  assert_eq "tag=3.10.0" "$(cat gh-output 2>/dev/null || true)" "…and the chosen tag recorded as the step output tag (GITHUB_OUTPUT)"
  # Over the cap: the first 2,000,000 bytes.
  frn_tag "$rel" v3.11.0 "$(head -c 2100000 /dev/zero | tr '\0' 'x')"
  frn_run "$url"
  assert_eq "0" "$RUN_RC" "notes over 2,000,000 bytes: exit 0"
  assert_eq "2000000" "$(wc -c < notes.out | tr -d ' ')" "…cut to 2,000,000 bytes"
  frn_tag "$rel" v3.12.0
  frn_run "$url"
  assert_eq "1" "$RUN_RC" "the newest tag holds no RELEASE-NOTES.md: exit 1"
  assert_contains "$RUN_OUT" "::error::" "…an error annotation"
  assert_contains "$RUN_OUT" "v3.12.0" "…naming the tag"
  frn_run ""
  assert_eq "1" "$RUN_RC" "an empty URL: exit 1"
  assert_contains "$RUN_OUT" "--marketplace-url" "…saying how to set one"
  frn_run "file://$PWD/no-such-repository"
  assert_eq "1" "$RUN_RC" "a URL that cannot be listed: exit 1"
  local bare="$PWD/untagged"
  git init -q "$bare"
  frn_tag "$bare" latest "notes"
  frn_run "file://$bare"
  assert_eq "1" "$RUN_RC" "no vX.Y.Z tag: exit 1"
  assert_contains "$RUN_OUT" "no release tag" "…saying so"
  teardown
}

test_security_schedule_is_opt_in() {
  echo "test: doc-security-schedule — not in the default set; installed by name (and by --workflows=all), with its step script and install-jq.sh vendored; read-only, no secret, pinned actions; it fetches only RELEASE-NOTES.md and runs nothing it fetched"
  local tpl="$HOOKS_DIR/ci/doc-security-schedule.yml" body
  assert_file_exists "$tpl" "the template exists"
  assert_eq "# doc-superpowers workflow v1" "$(head -n 1 "$tpl" 2>/dev/null || true)" "it carries the workflow marker"
  body=$(cat "$tpl")
  assert_contains "$body" "workflow_dispatch" "…runs by hand"
  assert_contains "$body" "- cron: '__CRON_SCHEDULE__'" "…and on the recorded cron"
  assert_not_contains "$body" 'secrets.' "…uses no secret"
  assert_eq "" "$(grep -E ':[[:space:]]*write' "$tpl" || true)" "…grants no write permission"
  assert_contains "$body" "contents: read" "…contents: read"
  assert_eq "" "$(grep -E '^[[:space:]]*-?[[:space:]]*uses:' "$tpl" | grep -vE '@[0-9a-f]{40}( |$)' || true)" "…every action pinned by commit"
  assert_contains "$body" ".github/scripts/doc-superpowers-steps/fetch-release-notes.sh \"\$DOC_SUPERPOWERS_MARKETPLACE_URL\"" "…its fetch is fetch-release-notes.sh, on the rendered URL"
  assert_contains "$body" 'DOC_SUPERPOWERS_RELEASE_TAG: ${{ steps.notes.outputs.tag }}' "…and the check reads the tag it chose"
  setup
  inst install --ci
  assert_eq "0" "$IRC" "install --ci: exit 0"
  assert_file_not_exists ".github/workflows/doc-security-schedule.yml" "the default set does not install it"
  inst install --ci --workflows=doc-security-schedule
  assert_eq "0" "$IRC" "install --ci --workflows=doc-security-schedule: exit 0 ($IOUT)"
  assert_file_exists ".github/workflows/doc-security-schedule.yml" "the named workflow is installed"
  assert_true "its step script is vendored executable" test -x .github/scripts/doc-superpowers-steps/security-floor.sh
  assert_true "…and install-jq.sh" test -x .github/scripts/doc-superpowers-steps/install-jq.sh
  assert_true "…and fetch-release-notes.sh" test -x .github/scripts/doc-superpowers-steps/fetch-release-notes.sh
  assert_contains "$(cat .github/workflows/doc-security-schedule.yml)" '"https://github.com/woodrowpearson/doc-superpowers.git"' "the release notes' repository: the marketplace URL, plugin.json's by default"
  _assert_installed_workflows_wired "install --ci --workflows=doc-security-schedule"
  inst status --check --ci
  assert_eq "0" "$IRC" "status --check --ci: exit 0 ($IOUT)"
  teardown
  setup
  inst install --ci --workflows=all
  assert_eq "0" "$IRC" "install --ci --workflows=all: exit 0"
  assert_file_exists ".github/workflows/doc-security-schedule.yml" "--workflows=all installs it"
  teardown
}

echo ""
echo "=== doc-security-schedule ==="
test_security_floor_step
test_security_floor_step_checks_the_tag
test_fetch_release_notes_step
test_security_schedule_is_opt_in

# --- install.sh upgrade ---------------------------------------------------------
#
# The fixtures never touch the network: a local bare "origin" of
# doc-superpowers, built once per suite under the scratch root, with tags
# v3.17.0, v3.18.0 and v3.19.0 (only v3.19.0 has a ### Security section).
# Every commit holds this checkout's installer and doc-tools.sh, so each tag's
# installer is the one under test.

UPG_ORIGIN=""

# upg_release_notes <version> <date> [security]: a RELEASE-NOTES.md whose first
# release is <version>; a fenced security heading and an older release follow.
upg_release_notes() {
  printf '# Release Notes\n\n## v%s (%s)\n\nThe release.\n' "$1" "$2"
  if [ "${3:-}" = security ]; then
    printf '\n### Security\n- A fix users must upgrade for.\n'
  fi
  printf '\n```\n## v99.0.0 (2026-01-01)\n### Security\n```\n\n## v3.0.0 (2026-01-01)\n\nAn old release.\n'
}

# upg_tag_release <work tree> <version> <date> [security]: commit a release and tag it.
upg_tag_release() {
  upg_release_notes "$2" "$3" ${4+"$4"} > "$1/RELEASE-NOTES.md"
  git -C "$1" add -A
  git -C "$1" commit -qm "release v$2"
  git -C "$1" tag "v$2"
}

upg_origin() {
  [ -z "$UPG_ORIGIN" ] || return 0
  local src
  src=$(harness_mktemp_d upg-src)
  git -C "$src" init -q -b main 2>/dev/null || { git -C "$src" init -q && git -C "$src" symbolic-ref HEAD refs/heads/main; }
  mkdir -p "$src/scripts" "$src/.claude-plugin" "$src/skills/doc-superpowers"
  # doc-tools.sh tools version reads a plugin's notes only beside its SKILL.md.
  printf -- '---\nname: doc-superpowers\n---\n' > "$src/skills/doc-superpowers/SKILL.md"
  cp -R "$HOOKS_DIR" "$src/scripts/hooks"
  cp "$SCRIPT_DIR/doc-tools.sh" "$src/scripts/doc-tools.sh"
  printf '{"name": "doc-superpowers", "repository": "https://example.invalid/doc-superpowers"}\n' > "$src/.claude-plugin/plugin.json"
  upg_tag_release "$src" 3.17.0 2026-11-17
  upg_tag_release "$src" 3.18.0 2026-11-18
  upg_tag_release "$src" 3.19.0 2026-11-19 security
  UPG_ORIGIN="$(harness_mktemp_d upg-origin)/doc-superpowers.git"
  git clone -q --bare "$src" "$UPG_ORIGIN"
}

# upg_bare_copy <name>: a per-test bare copy of the origin (tags and all) → UPG_BARE.
upg_bare_copy() {
  UPG_BARE="$TEST_DIR/$1.git"
  git clone -q --bare "$UPG_ORIGIN" "$UPG_BARE"
}

# upg_release_root [origin] [base name]: a clone of <origin> (default the
# suite's) at <base>/doc-superpowers, on main, and a detached worktree of it at
# the v3.18.0 tag, <base>/doc-superpowers-v3.18.0: UPG_ROOT. UPG_BASE is <base>,
# UPG_BASE_P its physical path, UPG_NEW the worktree upgrade makes for v3.19.0.
upg_release_root() {
  UPG_BASE="$TEST_DIR/${2:-releases}"
  mkdir -p "$UPG_BASE"
  git clone -q "${1:-$UPG_ORIGIN}" "$UPG_BASE/doc-superpowers"
  git -C "$UPG_BASE/doc-superpowers" worktree add --detach "$UPG_BASE/doc-superpowers-v3.18.0" v3.18.0 >/dev/null 2>&1
  UPG_ROOT="$UPG_BASE/doc-superpowers-v3.18.0"
  UPG_BASE_P=$(cd "$UPG_BASE" && pwd -P)
  UPG_NEW="$UPG_BASE_P/doc-superpowers-v3.19.0"
  UPG_CACHE="$HOME/.cache/doc-superpowers"
  UPG_ENV="$XDG_CONFIG_HOME/doc-search/env.sh"
}

# upg_run [VAR=value …] -- <upgrade args…>: run UPG_ROOT's installer's upgrade
# from the test's directory, with the per-user variables cleared (a VAR=value
# pair sets one). Sets RUN_RC, RUN_OUT and RUN_ERR.
upg_run() {
  local envs=() errf
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    envs+=("$1")
    shift
  done
  [ "$#" -gt 0 ] && shift
  errf=$(harness_mktemp upg.err)
  RUN_RC=0
  RUN_OUT=$(env PATH="$REAL_PATH" CLAUDE_PLUGIN_CACHE= CODEX_HOME= XDG_CACHE_HOME= DOC_SEARCH_ENV_FILE= \
    DOC_SUPERPOWERS_ROOT= ${envs[@]+"${envs[@]}"} \
    "$BASH_BIN" "$UPG_ROOT/scripts/hooks/install.sh" upgrade "$@" </dev/null 2>"$errf") || RUN_RC=$?
  RUN_ERR=$(cat "$errf")
  rm -f "$errf"
}

# upg_snapshot <dir>: a checksum line per file under <dir>, .git left out.
upg_snapshot() {
  (cd "$1" && LC_ALL=C find . -name .git -prune -o -type f -print | LC_ALL=C sort | while IFS= read -r f; do cksum "$f"; done)
}

# upg_detached <dir>: HEAD of <dir> is no branch.
upg_detached() {
  ! git -C "$1" symbolic-ref -q HEAD >/dev/null 2>&1
}

# upg_env_root <env hook>: the DOC_SUPERPOWERS_ROOT the file sets, sourced as the launcher sources it.
upg_env_root() {
  (
    unset DOC_SUPERPOWERS_ROOT
    # shellcheck disable=SC1090  # the env hook under test
    . "$1" >/dev/null 2>&1
    printf '%s' "${DOC_SUPERPOWERS_ROOT:-}"
  )
}

# upg_name_root [env hook]: the env hook (default UPG_ENV) holds one line,
# DOC_SUPERPOWERS_ROOT set to UPG_ROOT, as the README's release-checkout
# install writes it: the root a checkout upgrade moves (D6).
upg_name_root() {
  local f=${1:-$UPG_ENV}
  mkdir -p "$(dirname "$f")"
  printf "export DOC_SUPERPOWERS_ROOT='%s'\n" "$UPG_ROOT" > "$f"
}

# upg_tag_commit <repo> <tag>: the commit <tag> names.
upg_tag_commit() {
  git -C "$1" rev-parse "$2^{commit}"
}

test_upgrade_check_reports_and_caches() {
  echo "test: upgrade --check from a v3.18.0 release worktree — installed, latest and newest security named, exit 1; the newest tag's notes cached with a sidecar; nothing else changed"
  setup
  upg_origin
  upg_release_root
  local before notes
  before=$(upg_snapshot "$UPG_ROOT")
  upg_run -- --check
  assert_eq "1" "$RUN_RC" "behind: exit 1"
  assert_contains "$RUN_OUT" "installed 3.18.0" "…names the installed version"
  assert_contains "$RUN_OUT" "latest 3.19.0" "…the newest release tag"
  assert_contains "$RUN_OUT" "newest security 3.19.0" "…and the newest security release (the fenced v99.0.0 is ignored)"
  assert_contains "$RUN_OUT" "below security release 3.19.0" "…says the install is below it"
  assert_contains "$RUN_OUT" "fix: bash '$UPG_BASE_P/doc-superpowers-v3.18.0/scripts/hooks/install.sh' upgrade" "…and names the fix, the path sh-quoted"
  notes=$(harness_mktemp upg-notes)
  git -C "$UPG_ORIGIN" show v3.19.0:RELEASE-NOTES.md > "$notes"
  assert_true "the newest tag's RELEASE-NOTES.md is cached" cmp -s "$notes" "$UPG_CACHE/release-notes.md"
  assert_eq "v3.19.0" "$(jq -r .tag "$UPG_CACHE/release-notes.json" 2>/dev/null)" "…the sidecar's tag"
  assert_eq "$UPG_ORIGIN" "$(jq -r .source "$UPG_CACHE/release-notes.json" 2>/dev/null)" "…its source: the root's origin"
  assert_true "…fetched: ISO-8601 UTC" grep -Eq '"fetched": *"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"' "$UPG_CACHE/release-notes.json"
  assert_eq "$before" "$(upg_snapshot "$UPG_ROOT")" "the root's files are unchanged"
  assert_true "no worktree is made" test ! -e "$UPG_NEW"
  assert_true "no env hook is written" test ! -e "$UPG_ENV"
  upg_run -- --check --json
  assert_eq "1" "$RUN_RC" "--check --json: exit 1 too"
  assert_eq "checkout|3.18.0|3.19.0|3.19.0|true|true|checked" \
    "$(jq -r '"\(.kind)|\(.installed)|\(.latest)|\(.newest_security)|\(.behind)|\(.below_security)|\(.action)"' <<<"$RUN_OUT" 2>/dev/null)" \
    "…one JSON object: kind, versions, behind, below_security, action"
  upg_run XDG_CACHE_HOME="$TEST_DIR/xdg cache" -- --check
  assert_true "XDG_CACHE_HOME is honoured" test -f "$TEST_DIR/xdg cache/doc-superpowers/release-notes.json"
  git -C "$UPG_BASE/doc-superpowers" worktree add --detach "$UPG_BASE/current" v3.19.0 >/dev/null 2>&1
  UPG_ROOT="$UPG_BASE/current"
  upg_run -- --check
  assert_eq "0" "$RUN_RC" "a v3.19.0 root: current, exit 0"
  assert_contains "$RUN_OUT" "current" "…and says so"
  teardown
}

test_upgrade_makes_a_sibling_release_worktree() {
  echo "test: upgrade from a v3.18.0 release worktree the env hook names — a detached worktree at <parent>/doc-superpowers-v3.19.0, the old root byte-identical, the env hook pointed at it; again from the new root: current"
  setup
  upg_origin
  upg_release_root
  local before old
  upg_name_root
  cp "$UPG_ENV" "$TEST_DIR/env.orig"
  before=$(upg_snapshot "$UPG_ROOT")
  upg_run --
  assert_eq "0" "$RUN_RC" "upgrade: exit 0"
  assert_true "the new worktree exists" test -f "$UPG_NEW/RELEASE-NOTES.md"
  assert_eq "$(upg_tag_commit "$UPG_ORIGIN" v3.19.0)" "$(git -C "$UPG_NEW" rev-parse HEAD 2>/dev/null)" "…at the tag's commit"
  assert_true "…detached" upg_detached "$UPG_NEW"
  assert_eq "$before" "$(upg_snapshot "$UPG_ROOT")" "the old root's files are byte-identical"
  assert_eq "$UPG_NEW" "$(upg_env_root "$UPG_ENV")" "the env hook sets DOC_SUPERPOWERS_ROOT to the new root"
  assert_true "…its .bak the old file" cmp -s "$UPG_ENV.bak" "$TEST_DIR/env.orig"
  assert_true "…and it parses as sh" sh -n "$UPG_ENV"
  assert_contains "$RUN_OUT" "$UPG_NEW" "the output names the new root"
  assert_eq "v3.19.0" "$(jq -r .tag "$UPG_CACHE/release-notes.json" 2>/dev/null)" "the cache is written on upgrade too"
  old=$UPG_ROOT
  UPG_ROOT=$UPG_NEW
  upg_run --
  assert_eq "0" "$RUN_RC" "from the new root: exit 0"
  assert_contains "$RUN_OUT" "current" "…already current"
  UPG_ROOT=$old
  upg_run --
  assert_eq "3" "$RUN_RC" "from the old root again: the target directory exists, refused (exit 3)"
  assert_contains "$RUN_ERR" "already exists" "…and says why"
  teardown
}

test_upgrade_rewrites_only_the_root_line() {
  echo "test: upgrade rewrites only the DOC_SUPERPOWERS_ROOT line of the env hook (export X= or X=), sh-quoted, a .bak first; DOC_SEARCH_ENV_FILE is honoured; two assignments or a link are refused"
  setup
  upg_origin
  upg_release_root
  local want custom
  mkdir -p "$(dirname "$UPG_ENV")"
  printf '# doc-search settings\nUV_PYTHON=3.14\nexport DOC_SUPERPOWERS_ROOT="%s"\nexport OTHER="a b"\n' "$UPG_ROOT" > "$UPG_ENV"
  cp "$UPG_ENV" "$TEST_DIR/env.orig"
  upg_run --
  assert_eq "0" "$RUN_RC" "upgrade: exit 0"
  assert_true "the .bak is the old file" cmp -s "$UPG_ENV.bak" "$TEST_DIR/env.orig"
  want=$(printf "# doc-search settings\nUV_PYTHON=3.14\nexport DOC_SUPERPOWERS_ROOT='%s'\nexport OTHER=\"a b\"" "$UPG_NEW")
  assert_eq "$want" "$(cat "$UPG_ENV")" "only the export line changed, its form kept"
  # The X= form, in the file DOC_SEARCH_ENV_FILE names.
  upg_release_root "" second
  custom="$TEST_DIR/my env.sh"
  printf "  DOC_SUPERPOWERS_ROOT='%s'\nUV_PYTHON=3.14\n" "$UPG_ROOT" > "$custom"
  upg_run DOC_SEARCH_ENV_FILE="$custom" --
  assert_eq "0" "$RUN_RC" "DOC_SEARCH_ENV_FILE: exit 0"
  want=$(printf "  DOC_SUPERPOWERS_ROOT='%s'\nUV_PYTHON=3.14" "$UPG_NEW")
  assert_eq "$want" "$(cat "$custom")" "…the X= form kept, its indent too"
  assert_true "…the default env hook is left alone" cmp -s "$UPG_ENV.bak" "$TEST_DIR/env.orig"
  # Two assignments: refused before anything is written.
  upg_release_root "" third
  printf 'DOC_SUPERPOWERS_ROOT=/a\nexport DOC_SUPERPOWERS_ROOT=/b\n' > "$custom"
  cp "$custom" "$TEST_DIR/custom.orig"
  /bin/rm -f "$custom.bak"
  upg_run DOC_SEARCH_ENV_FILE="$custom" --
  assert_eq "3" "$RUN_RC" "two DOC_SUPERPOWERS_ROOT assignments: refused (exit 3)"
  assert_contains "$RUN_ERR" "DOC_SUPERPOWERS_ROOT" "…naming the variable"
  assert_true "…the file is unchanged" cmp -s "$custom" "$TEST_DIR/custom.orig"
  assert_true "…no .bak" test ! -e "$custom.bak"
  assert_true "…and no worktree" test ! -e "$UPG_NEW"
  # A link: refused (a write would replace it with a file).
  ln -s "$TEST_DIR/custom.orig" "$TEST_DIR/linked env.sh"
  upg_run DOC_SEARCH_ENV_FILE="$TEST_DIR/linked env.sh" --
  assert_eq "3" "$RUN_RC" "an env hook that is a symbolic link: refused (exit 3)"
  assert_true "…no worktree" test ! -e "$UPG_NEW"
  teardown
}

test_upgrade_relinks_the_skill_link() {
  echo "test: upgrade relinks ~/.claude/skills/doc-superpowers when it points inside the old root, and leaves a link elsewhere alone"
  setup
  upg_origin
  upg_release_root
  local link="$HOME/.claude/skills/doc-superpowers"
  mkdir -p "$HOME/.claude/skills"
  ln -s "$UPG_ROOT" "$link"
  upg_name_root
  upg_run --
  assert_eq "0" "$RUN_RC" "upgrade: exit 0"
  assert_true "the link is still a link" test -L "$link"
  assert_eq "$UPG_NEW" "$(cd "$link" && pwd -P)" "…now to the new root"
  /bin/rm -f "$link"
  mkdir -p "$TEST_DIR/elsewhere"
  ln -s "$TEST_DIR/elsewhere" "$link"
  upg_release_root "" second
  upg_name_root
  upg_run --
  assert_eq "0" "$RUN_RC" "a second root: exit 0"
  assert_eq "$TEST_DIR/elsewhere" "$(readlink "$link")" "a link elsewhere is left alone"
  teardown
}

test_upgrade_refuses_a_dirty_or_branch_root() {
  echo "test: upgrade refuses a dirty root and a branch checkout (exit 3) and touches nothing; --check still reports, a branch checkout's fix a git pull"
  setup
  upg_origin
  upg_release_root
  echo stray > "$UPG_ROOT/stray.txt"
  upg_run --
  assert_eq "3" "$RUN_RC" "an untracked file: refused (exit 3)"
  assert_contains "$RUN_ERR" "uncommitted" "…and says why"
  assert_true "…no new worktree" test ! -e "$UPG_NEW"
  assert_true "…no env hook" test ! -e "$UPG_ENV"
  assert_true "…no cache" test ! -e "$UPG_CACHE"
  upg_run -- --check
  assert_eq "1" "$RUN_RC" "--check on a dirty root: exit 1 (behind)"
  /bin/rm -f "$UPG_ROOT/stray.txt"
  /bin/rm -rf "$UPG_CACHE"
  UPG_ROOT="$UPG_BASE/doc-superpowers"
  upg_run --
  assert_eq "3" "$RUN_RC" "a branch checkout: refused (exit 3)"
  assert_contains "$RUN_ERR" "branch" "…and says why"
  assert_true "…no new worktree" test ! -e "$UPG_NEW"
  assert_true "…no cache" test ! -e "$UPG_CACHE"
  git -C "$UPG_ROOT" reset -q --hard v3.18.0
  upg_run -- --check
  assert_eq "1" "$RUN_RC" "--check on a branch checkout behind (main at v3.18.0): exit 1"
  assert_contains "$RUN_OUT" "fix: git -C '$UPG_BASE_P/doc-superpowers' pull" "…its fix is a pull, which upgrade does not refuse (check.py's PULL_FIX), the path sh-quoted"
  teardown
}

test_upgrade_sibling_layout_only_for_the_env_hooks_root() {
  echo "test: a checkout upgrade makes its sibling worktree only for the root the env hook's DOC_SUPERPOWERS_ROOT names (by its physical path), never into ~/.claude/skills: no env hook, one naming another root, or a root in ~/.claude/skills is refused (exit 3) and touches nothing; --check still reports"
  setup
  upg_origin
  upg_release_root
  upg_run --
  assert_eq "3" "$RUN_RC" "no env hook: refused (exit 3)"
  assert_contains "$RUN_ERR" "DOC_SUPERPOWERS_ROOT" "…naming the variable"
  assert_true "…no new worktree" test ! -e "$UPG_NEW"
  assert_true "…no env hook written" test ! -e "$UPG_ENV"
  assert_true "…no cache" test ! -e "$UPG_CACHE"
  mkdir -p "$(dirname "$UPG_ENV")"
  printf 'export DOC_SUPERPOWERS_ROOT=/another/root\n' > "$UPG_ENV"
  cp "$UPG_ENV" "$TEST_DIR/env.orig"
  upg_run --
  assert_eq "3" "$RUN_RC" "an env hook naming another root: refused (exit 3)"
  assert_contains "$RUN_ERR" "/another/root" "…naming the root it names"
  assert_true "…the env hook unchanged" cmp -s "$UPG_ENV" "$TEST_DIR/env.orig"
  assert_true "…no .bak" test ! -e "$UPG_ENV.bak"
  assert_true "…no new worktree" test ! -e "$UPG_NEW"
  upg_run -- --check
  assert_eq "1" "$RUN_RC" "--check there: still reports, exit 1 (behind)"
  # A root named through a link to it is the same root.
  ln -s "$UPG_ROOT" "$TEST_DIR/root link"
  printf "export DOC_SUPERPOWERS_ROOT='%s'\n" "$TEST_DIR/root link" > "$UPG_ENV"
  upg_run --
  assert_eq "0" "$RUN_RC" "an env hook naming the root through a link: exit 0"
  assert_true "…the new worktree made" test -f "$UPG_NEW/RELEASE-NOTES.md"
  # A release checkout in ~/.claude/skills: its sibling would load as a second skill.
  local skills="$HOME/.claude/skills"
  mkdir -p "$skills"
  git -C "$UPG_BASE/doc-superpowers" worktree add --detach "$skills/doc-superpowers" v3.18.0 >/dev/null 2>&1
  UPG_ROOT="$skills/doc-superpowers"
  upg_name_root
  cp "$UPG_ENV" "$TEST_DIR/env.orig"
  upg_run --
  assert_eq "3" "$RUN_RC" "a root in ~/.claude/skills, named by the env hook: refused (exit 3)"
  assert_contains "$RUN_ERR" ".claude/skills" "…and says why"
  assert_true "…no sibling in ~/.claude/skills" test ! -e "$skills/doc-superpowers-v3.19.0"
  assert_true "…the env hook unchanged" cmp -s "$UPG_ENV" "$TEST_DIR/env.orig"
  teardown
}

test_upgrade_plugin_install() {
  echo "test: a plugin install — upgrade names claude plugin update doc-superpowers and refuses (exit 3); --check fetches from the marketplace clone's origin and writes the cache"
  setup
  upg_origin
  local proot="$HOME/.claude/plugins/cache/mkt/doc-superpowers/3.18.0" before
  mkdir -p "$proot"
  git -C "$UPG_ORIGIN" archive v3.18.0 | tar -x -C "$proot"
  git clone -q "$UPG_ORIGIN" "$HOME/.claude/plugins/marketplaces/mkt"
  UPG_ROOT=$proot
  UPG_CACHE="$HOME/.cache/doc-superpowers"
  before=$(upg_snapshot "$proot")
  upg_run --
  assert_eq "3" "$RUN_RC" "upgrade: refused (exit 3)"
  assert_contains "$RUN_OUT$RUN_ERR" "claude plugin update doc-superpowers" "…naming the plugin update"
  assert_true "…no cache" test ! -e "$UPG_CACHE"
  upg_run -- --check
  assert_eq "1" "$RUN_RC" "--check: behind, exit 1"
  assert_contains "$RUN_OUT" "latest 3.19.0" "…the newest tag, from the marketplace clone's origin"
  assert_contains "$RUN_OUT" "claude plugin update doc-superpowers" "…the fix is the plugin update"
  assert_eq "v3.19.0" "$(jq -r .tag "$UPG_CACHE/release-notes.json" 2>/dev/null)" "…the cache is written"
  assert_eq "$UPG_ORIGIN" "$(jq -r .source "$UPG_CACHE/release-notes.json" 2>/dev/null)" "…its source: the marketplace clone's origin"
  assert_eq "$before" "$(upg_snapshot "$proot")" "the plugin copy is untouched"
  # A plugin cache CLAUDE_PLUGIN_CACHE names.
  proot="$TEST_DIR/pcache/mkt/doc-superpowers/3.18.0"
  mkdir -p "$proot"
  git -C "$UPG_ORIGIN" archive v3.18.0 | tar -x -C "$proot"
  UPG_ROOT=$proot
  upg_run CLAUDE_PLUGIN_CACHE="$TEST_DIR/pcache" --
  assert_eq "3" "$RUN_RC" "a root under CLAUDE_PLUGIN_CACHE: refused (exit 3)"
  assert_contains "$RUN_OUT$RUN_ERR" "claude plugin update doc-superpowers" "…naming the plugin update"
  teardown
}

test_upgrade_to_and_usage() {
  echo "test: upgrade --to — an older tag needs --force, an unknown one is refused (exit 3); a malformed --to, a tier flag, or --to on install is a usage error (exit 2)"
  setup
  upg_origin
  upg_release_root
  upg_name_root
  local bad
  upg_run -- --to v3.17.0
  assert_eq "3" "$RUN_RC" "--to an older tag: refused (exit 3)"
  assert_contains "$RUN_ERR" "--force" "…naming --force"
  assert_true "…no worktree" test ! -e "$UPG_BASE_P/doc-superpowers-v3.17.0"
  upg_run -- --to v3.17.0 --force
  assert_eq "0" "$RUN_RC" "--to v3.17.0 --force: exit 0"
  assert_eq "$(upg_tag_commit "$UPG_ORIGIN" v3.17.0)" "$(git -C "$UPG_BASE_P/doc-superpowers-v3.17.0" rev-parse HEAD 2>/dev/null)" "…a worktree at v3.17.0"
  upg_run -- --to=v9.9.9
  assert_eq "3" "$RUN_RC" "--to an unknown tag: refused (exit 3)"
  for bad in 3.19.0 v3.19 'v3.20.0;touch pwned' -v1.0.0 ''; do
    upg_run -- --to "$bad"
    assert_eq "2" "$RUN_RC" "--to '$bad': usage error (exit 2)"
  done
  assert_true "…nothing ran from a hostile --to" test ! -e "$TEST_DIR/pwned"
  upg_run -- --to
  assert_eq "2" "$RUN_RC" "--to with no value: exit 2"
  upg_run -- --check --git
  assert_eq "2" "$RUN_RC" "a tier flag on upgrade: exit 2"
  upg_run -- extra
  assert_eq "2" "$RUN_RC" "a stray argument: exit 2"
  RUN_RC=0
  PATH="$REAL_PATH" "$BASH_BIN" "$HOOKS_DIR/install.sh" install --to v3.19.0 >/dev/null 2>&1 || RUN_RC=$?
  assert_eq "2" "$RUN_RC" "--to on install: exit 2"
  assert_contains "$(PATH="$REAL_PATH" "$BASH_BIN" "$HOOKS_DIR/install.sh" help)" "install.sh upgrade   [--to vX.Y.Z] [--check] [--force] [--json]" "help lists upgrade"
  teardown
}

test_upgrade_ignores_hostile_and_mismatched_tags() {
  echo "test: upgrade reads only vX.Y.Z tag names (a hostile one never runs), and refuses a tag whose RELEASE-NOTES.md opens with another version (exit 3)"
  setup
  upg_origin
  upg_bare_copy hostile
  # A tag name holds no space, so the command is spelt with ${IFS}.
  git -C "$UPG_BARE" tag 'v3.20.0;touch${IFS}pwned' v3.19.0
  git -C "$UPG_BARE" tag 'v3.20.1$(touch${IFS}pwned2)' v3.19.0
  git -C "$UPG_BARE" tag 'v3.21.0-rc1' v3.19.0
  git -C "$UPG_BARE" tag 'v3.22' v3.19.0
  git -C "$UPG_BARE" tag 'x3.23.0' v3.19.0
  upg_release_root "$UPG_BARE"
  upg_run -- --check
  assert_eq "1" "$RUN_RC" "--check: exit 1"
  assert_contains "$RUN_OUT" "latest 3.19.0" "…the hostile and malformed tags are not releases"
  assert_eq "v3.19.0" "$(jq -r .tag "$UPG_CACHE/release-notes.json" 2>/dev/null)" "…the sidecar names v3.19.0"
  upg_name_root
  upg_run --
  assert_eq "0" "$RUN_RC" "upgrade: exit 0"
  assert_true "…to v3.19.0" test -d "$UPG_NEW"
  assert_eq "" "$(find "$TEST_DIR" -name 'pwned*' 2>/dev/null)" "nothing named pwned was made"
  # A tag whose notes open with another version is no release commit.
  git -C "$UPG_BARE" tag v3.24.0 v3.19.0
  upg_release_root "$UPG_BARE" second
  upg_run -- --check
  assert_eq "3" "$RUN_RC" "v3.24.0 whose notes open with v3.19.0: refused (exit 3)"
  assert_contains "$RUN_ERR" "v3.19.0" "…naming the heading it found"
  assert_true "…no cache from it" test ! -e "$UPG_CACHE/release-notes.json" -o "$(jq -r .tag "$UPG_CACHE/release-notes.json" 2>/dev/null)" != v3.24.0
  teardown
}

test_upgrade_orders_versions_per_field() {
  echo "test: upgrade sorts tags per numeric field: v10.0.0 is newer than v9.0.0"
  setup
  upg_origin
  local work
  work="$TEST_DIR/work"
  git clone -q "$UPG_ORIGIN" "$work"
  upg_tag_release "$work" 9.0.0 2026-11-20
  upg_tag_release "$work" 10.0.0 2026-11-21
  upg_bare_copy ten
  git -C "$work" push -q --tags "$UPG_BARE"
  upg_release_root "$UPG_BARE"
  upg_run -- --check
  assert_eq "1" "$RUN_RC" "--check: exit 1"
  assert_contains "$RUN_OUT" "latest 10.0.0" "v10.0.0 is the newest"
  assert_contains "$RUN_OUT" "newest security none" "…its notes hold no security release"
  teardown
}

test_upgrade_ignores_a_security_release_newer_than_its_tag() {
  echo "test: a security section newer than the tag whose notes carry it (a hostile ## v99999.0.0 + ### Security) is no security release"
  setup
  upg_origin
  local work
  work="$TEST_DIR/work"
  git clone -q "$UPG_ORIGIN" "$work"
  printf '# Release Notes\n\n## v3.20.0 (2026-11-20)\n\nThe release.\n\n## v99999.0.0 (2026-01-01)\n\n### Security\n- Upgrade to a release that does not exist.\n\n## v3.19.0 (2026-11-19)\n\n### Security\n- A fix users must upgrade for.\n' > "$work/RELEASE-NOTES.md"
  git -C "$work" commit -qam "release v3.20.0"
  git -C "$work" tag v3.20.0
  upg_bare_copy hostile-sec
  git -C "$work" push -q --tags "$UPG_BARE"
  upg_release_root "$UPG_BARE"
  upg_run -- --check --json
  assert_eq "1" "$RUN_RC" "--check: behind, exit 1"
  assert_eq "3.20.0|3.19.0" "$(jq -r '"\(.latest)|\(.newest_security)"' <<<"$RUN_OUT" 2>/dev/null)" "…latest 3.20.0; the newest security release is 3.19.0, not v99999.0.0"
  teardown
}

test_upgrade_caps_oversized_notes_before_writing() {
  echo "test: a tag whose RELEASE-NOTES.md is far over the cap — only the capped prefix is ever written (a 3 MB file-size limit holds), the cache is at most 2,000,000 bytes"
  setup
  upg_origin
  local work errf rc=0 size
  work="$TEST_DIR/work"
  git clone -q "$UPG_ORIGIN" "$work"
  printf '# Release Notes\n\n## v3.20.0 (2026-11-20)\n\n### Security\n- A fix.\n\n' > "$work/RELEASE-NOTES.md"
  # About 10 MB of filler lines after the heading.
  awk 'BEGIN { for (i = 0; i < 160000; i++) print "filler line, filler line, filler line, filler line, " i }' >> "$work/RELEASE-NOTES.md"
  git -C "$work" commit -qam "release v3.20.0"
  git -C "$work" tag v3.20.0
  upg_bare_copy big-notes
  git -C "$work" push -q --tags "$UPG_BARE"
  upg_release_root "$UPG_BARE"
  errf=$(harness_mktemp upg.err)
  # ulimit -f counts 512-byte blocks: 6000 is about 3 MB, under the notes' size.
  RUN_OUT=$( (ulimit -f 6000; env PATH="$REAL_PATH" CLAUDE_PLUGIN_CACHE= CODEX_HOME= XDG_CACHE_HOME= DOC_SEARCH_ENV_FILE= DOC_SUPERPOWERS_ROOT= \
    "$BASH_BIN" "$UPG_ROOT/scripts/hooks/install.sh" upgrade --check </dev/null 2>"$errf") ) || rc=$?
  RUN_ERR=$(cat "$errf")
  assert_eq "1" "$rc" "--check under a 3 MB file-size limit: behind, exit 1 (stderr: $RUN_ERR)"
  assert_contains "$RUN_OUT" "newest security 3.20.0" "…the security heading near the top is read"
  size=0
  [ ! -f "$UPG_CACHE/release-notes.md" ] || size=$(wc -c < "$UPG_CACHE/release-notes.md" | tr -d ' ')
  assert_true "…the cached notes are at most 2,000,000 bytes (${size:-none})" test "${size:-0}" -gt 0 -a "${size:-0}" -le 2000000
  teardown
}

test_upgrade_notes_parity_with_releases_py() {
  echo "test: the shared fixture search/tests/fixtures/release-notes-security.md, as a tag's RELEASE-NOTES.md — latest 3.19.0, newest security 3.19.0, what doc_search.releases reads (test_releases.py pins the same two)"
  setup
  upg_origin
  local work
  work="$TEST_DIR/work"
  git clone -q "$UPG_ORIGIN" "$work"
  git -C "$work" reset -q --hard v3.18.0
  cp "$SCRIPT_DIR/../search/tests/fixtures/release-notes-security.md" "$work/RELEASE-NOTES.md"
  git -C "$work" commit -qam "release v3.19.0, the shared fixture's notes"
  git -C "$work" tag -f v3.19.0 >/dev/null
  upg_bare_copy fixture
  git -C "$work" push -q -f --tags "$UPG_BARE"
  upg_release_root "$UPG_BARE"
  upg_run -- --check --json
  assert_eq "1" "$RUN_RC" "--check: behind, exit 1 (stderr: $RUN_ERR)"
  assert_eq "3.19.0|3.19.0" "$(jq -r '"\(.latest)|\(.newest_security)"' <<<"$RUN_OUT" 2>/dev/null)" "…latest 3.19.0 and newest security 3.19.0: the fenced v9.9.9 and v9.9.8, the fenced v3.17.1 Security and the non-release section's are not counted"
  assert_true "…the fixture is what was cached" cmp -s "$SCRIPT_DIR/../search/tests/fixtures/release-notes-security.md" "$UPG_CACHE/release-notes.md"
  teardown
}

test_upgrade_codex_root_in_place() {
  echo "test: the Codex root (\$CODEX_HOME/doc-superpowers) upgrades in place, a clean branch checkout allowed (git checkout --detach <tag>); dirty: refused; ignored files do not count"
  setup
  upg_origin
  local codex="$HOME/.codex/doc-superpowers"
  git clone -q "$UPG_ORIGIN" "$codex"
  git -C "$codex" reset -q --hard v3.18.0
  UPG_ROOT=$codex
  UPG_CACHE="$HOME/.cache/doc-superpowers"
  echo stray > "$codex/stray.txt"
  upg_run --
  assert_eq "3" "$RUN_RC" "dirty: refused (exit 3)"
  assert_eq "$(upg_tag_commit "$UPG_ORIGIN" v3.18.0)" "$(git -C "$codex" rev-parse HEAD)" "…HEAD unchanged"
  /bin/rm -f "$codex/stray.txt"
  printf 'ignored/\n' >> "$codex/.git/info/exclude"
  mkdir -p "$codex/ignored"
  echo x > "$codex/ignored/file"
  upg_run --
  assert_eq "0" "$RUN_RC" "clean (an ignored file aside), on a branch: exit 0"
  assert_eq "$(upg_tag_commit "$UPG_ORIGIN" v3.19.0)" "$(git -C "$codex" rev-parse HEAD)" "…HEAD at v3.19.0"
  assert_true "…detached" upg_detached "$codex"
  assert_true "…no sibling worktree" test ! -e "$HOME/.codex/doc-superpowers-v3.19.0"
  assert_true "…no env hook" test ! -e "$XDG_CONFIG_HOME/doc-search/env.sh"
  assert_true "…the ignored file kept" test -f "$codex/ignored/file"
  upg_run --
  assert_eq "0" "$RUN_RC" "again: current, exit 0"
  assert_contains "$RUN_OUT" "current" "…and says so"
  # A Codex root that is no checkout of its own, inside another repository:
  # that repository is never checked out.
  local outer="$TEST_DIR/outer" head
  git clone -q "$UPG_ORIGIN" "$outer"
  git -C "$outer" reset -q --hard v3.18.0
  mkdir -p "$outer/codex/doc-superpowers"
  git -C "$UPG_ORIGIN" archive v3.18.0 | tar -x -C "$outer/codex/doc-superpowers"
  printf 'codex/\n' >> "$outer/.git/info/exclude"
  head=$(git -C "$outer" rev-parse HEAD)
  UPG_ROOT="$outer/codex/doc-superpowers"
  upg_run CODEX_HOME="$outer/codex" --
  assert_eq "3" "$RUN_RC" "a Codex root inside another repository, no checkout of its own: refused (exit 3)"
  assert_eq "$head" "$(git -C "$outer" rev-parse HEAD)" "…the enclosing repository's HEAD unchanged"
  assert_true "…and still on its branch" git -C "$outer" symbolic-ref -q HEAD
  teardown
}

test_upgrade_cache_and_fetch_failures() {
  echo "test: upgrade refuses a cache directory that is a link (exit 3); a fetch that fails exits 4 and makes nothing"
  setup
  upg_origin
  upg_release_root
  mkdir -p "$TEST_DIR/elsewhere" "$HOME/.cache"
  ln -s "$TEST_DIR/elsewhere" "$UPG_CACHE"
  upg_run -- --check
  assert_eq "3" "$RUN_RC" "a linked cache directory: refused (exit 3)"
  assert_eq "" "$(ls -A "$TEST_DIR/elsewhere")" "…nothing written through it"
  /bin/rm -f "$UPG_CACHE"
  # A failure part-way through --check is never "behind" (exit 1).
  printf 'not a directory\n' > "$TEST_DIR/cache file"
  upg_run XDG_CACHE_HOME="$TEST_DIR/cache file" -- --check
  assert_eq "4" "$RUN_RC" "--check whose cache directory cannot be made: exit 4, not 1 (behind)"
  assert_contains "$RUN_ERR" "cache file/doc-superpowers" "…naming the directory"
  git -C "$UPG_BASE/doc-superpowers" remote set-url origin "$TEST_DIR/no such origin.git"
  upg_run -- --check
  assert_eq "4" "$RUN_RC" "an origin that cannot be fetched: exit 4"
  upg_run --
  assert_eq "4" "$RUN_RC" "…upgrade too"
  assert_true "…no worktree" test ! -e "$UPG_NEW"
  assert_true "…no cache" test ! -e "$UPG_CACHE/release-notes.json"
  # A credential in the origin URL never reaches a message (port 9: refused).
  git -C "$UPG_BASE/doc-superpowers" remote set-url origin "https://someone:s3cr3t-token@127.0.0.1:9/doc-superpowers.git"
  upg_run -- --check
  assert_eq "4" "$RUN_RC" "an origin with a credential that cannot be fetched: exit 4"
  assert_contains "$RUN_ERR" "https://127.0.0.1:9/doc-superpowers.git" "…the message names the origin"
  assert_not_contains "$RUN_ERR" "s3cr3t-token" "…without its credential"
  teardown
}

# upg_mode <path>: the permission bits of <path>, octal (stat on Linux or macOS).
upg_mode() {
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null
}

test_upgrade_refuses_a_writable_cache_dir() {
  echo "test: upgrade makes the cache directory 0700, and refuses one that its group or others can write (exit 3, refused, with or without --check, as a linked or not-own one is; nothing written), as doc_search.release_cache reads only such a directory"
  setup
  upg_origin
  upg_release_root
  upg_run -- --check
  assert_eq "1" "$RUN_RC" "a new cache directory: behind, exit 1"
  assert_eq "700" "$(upg_mode "$UPG_CACHE")" "…made with mode 700"
  /bin/rm -rf "$UPG_CACHE"
  mkdir -p "$UPG_CACHE"
  chmod 755 "$UPG_CACHE"
  upg_run -- --check
  assert_eq "1" "$RUN_RC" "an existing 755 cache directory: accepted, exit 1 (behind)"
  assert_eq "755" "$(upg_mode "$UPG_CACHE")" "…its mode left as it was"
  /bin/rm -f "$UPG_CACHE/release-notes.md" "$UPG_CACHE/release-notes.json"
  chmod 775 "$UPG_CACHE"
  upg_run -- --check
  assert_eq "3" "$RUN_RC" "a group-writable cache directory: refused under --check (exit 3)"
  assert_contains "$RUN_ERR" "writable by its group or others" "…the message says why"
  assert_eq "1" "$(grep -c 'Nothing was changed' <<<"$RUN_ERR" || true)" "…and says nothing was changed once"
  assert_contains "$RUN_ERR" "$UPG_CACHE" "…and names the directory"
  assert_eq "" "$(ls -A "$UPG_CACHE")" "…nothing written into it"
  chmod 757 "$UPG_CACHE"
  upg_run -- --check
  assert_eq "3" "$RUN_RC" "a world-writable cache directory: refused (exit 3)"
  assert_eq "" "$(ls -A "$UPG_CACHE")" "…nothing written into it"
  upg_name_root
  cp "$UPG_ENV" "$TEST_DIR/env.orig"
  upg_run --
  assert_eq "3" "$RUN_RC" "upgrade (no --check), from the root the env hook names: refused, exit 3"
  assert_contains "$RUN_ERR" "writable by its group or others" "…for the cache directory"
  assert_true "…no worktree is made" test ! -e "$UPG_NEW"
  assert_true "…the env hook is unchanged" cmp -s "$UPG_ENV" "$TEST_DIR/env.orig"
  assert_eq "" "$(ls -A "$UPG_CACHE")" "…nothing written into the cache directory"
  chmod 755 "$UPG_CACHE"
  teardown
}

test_upgrade_env_write_failure_names_the_new_root() {
  echo "test: an env hook that cannot be rewritten after the new worktree is made — exit 1, the message names the new root and that DOC_SUPERPOWERS_ROOT is unchanged"
  setup
  upg_origin
  upg_release_root
  upg_name_root
  # The file can be written, its directory cannot: the rewrite's temp file fails.
  chmod 555 "$(dirname "$UPG_ENV")"
  upg_run --
  chmod 755 "$(dirname "$UPG_ENV")"
  assert_eq "1" "$RUN_RC" "the rewrite fails part-way: exit 1"
  assert_true "…the new worktree was made" test -d "$UPG_NEW"
  assert_contains "$RUN_ERR" "$UPG_NEW" "…the message names the new root"
  assert_contains "$RUN_ERR" "DOC_SUPERPOWERS_ROOT is unchanged" "…and says the env hook still names the old one"
  assert_eq "$UPG_ROOT" "$(upg_env_root "$UPG_ENV")" "…which it does"
  teardown
}

test_upgrade_never_runs_git_hooks() {
  echo "test: upgrade --check runs no git hook: not the root's own on its tag fetch, not a template's in the plugin path's scratch repository"
  setup
  upg_origin
  upg_bare_copy hooked
  upg_release_root "$UPG_BARE"
  local hooks tmpl
  hooks="$(cd "$UPG_ROOT" && cd "$(git rev-parse --git-common-dir)" && pwd)/hooks"
  mkdir -p "$hooks"
  printf '#!/bin/sh\ntouch "%s/root-hook-ran"\n' "$TEST_DIR" > "$hooks/reference-transaction"
  chmod +x "$hooks/reference-transaction"
  # A new tag, so the fetch has a ref to write.
  git -C "$UPG_BARE" tag x-new v3.19.0
  upg_run -- --check
  assert_eq "1" "$RUN_RC" "--check: behind, exit 1"
  assert_true "…the root's reference-transaction hook did not run on the fetch" test ! -e "$TEST_DIR/root-hook-ran"
  # The plugin path: a template's hook never reaches the scratch repository.
  tmpl="$TEST_DIR/template"
  mkdir -p "$tmpl/hooks"
  printf '#!/bin/sh\ntouch "%s/template-hook-ran"\n' "$TEST_DIR" > "$tmpl/hooks/reference-transaction"
  chmod +x "$tmpl/hooks/reference-transaction"
  printf '[init]\n\ttemplateDir = %s\n' "$tmpl" > "$TEST_DIR/gitconfig"
  local proot="$HOME/.claude/plugins/cache/mkt/doc-superpowers/3.18.0"
  mkdir -p "$proot"
  git -C "$UPG_ORIGIN" archive v3.18.0 | tar -x -C "$proot"
  git clone -q "$UPG_ORIGIN" "$HOME/.claude/plugins/marketplaces/mkt"
  UPG_ROOT=$proot
  upg_run GIT_CONFIG_GLOBAL="$TEST_DIR/gitconfig" -- --check
  assert_eq "1" "$RUN_RC" "plugin --check with a hook template configured: exit 1"
  assert_true "…the template's hook did not run" test ! -e "$TEST_DIR/template-hook-ran"
  teardown
}

echo ""
echo "=== install.sh upgrade ==="
test_upgrade_check_reports_and_caches
test_upgrade_makes_a_sibling_release_worktree
test_upgrade_rewrites_only_the_root_line
test_upgrade_relinks_the_skill_link
test_upgrade_refuses_a_dirty_or_branch_root
test_upgrade_sibling_layout_only_for_the_env_hooks_root
test_upgrade_plugin_install
test_upgrade_to_and_usage
test_upgrade_ignores_hostile_and_mismatched_tags
test_upgrade_orders_versions_per_field
test_upgrade_ignores_a_security_release_newer_than_its_tag
test_upgrade_caps_oversized_notes_before_writing
test_upgrade_notes_parity_with_releases_py
test_upgrade_codex_root_in_place
test_upgrade_cache_and_fetch_failures
test_upgrade_refuses_a_writable_cache_dir
test_upgrade_env_write_failure_names_the_new_root
test_upgrade_never_runs_git_hooks

test_claude_hook_contract_held() {
  echo "test: every Claude hook run above held the contract (exit 0, or 2 only under STRICT; stdout one JSON object or nothing)"
  assert_true "Claude hook runs checked: $CLAUDE_HOOK_RUNS (the suite makes over 50)" test "$CLAUDE_HOOK_RUNS" -ge 50
  assert_eq "0" "$CLAUDE_HOOK_BREACHES" "contract breaches (each one is also a FAIL where it ran)"
}

echo ""
echo "=== Every Claude hook run: the exit-code and JSON contract ==="
test_claude_hook_contract_held

print_summary
