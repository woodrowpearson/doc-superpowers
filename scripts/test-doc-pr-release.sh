#!/usr/bin/env bash
# Tests for the CI workflow helper scripts (doc-pr-release + doc-release) and
# the two templates that call them.
#
# Each helper is tested in isolation against throwaway git fixtures under the
# shared harness's private suite root (test-helpers.sh: isolated git config,
# private HOME, counted asserts, cleanup on EXIT/INT/TERM). `gh` is mocked via
# a PATH shim where a helper needs it. Every helper runs under $BASH_BIN.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
TEMPLATE_DIR="$REPO_ROOT/scripts/hooks/ci"
HELPERS_DIR="$TEMPLATE_DIR/doc-pr-release"
STEPS_DIR="$TEMPLATE_DIR/doc-superpowers-steps"

# shellcheck source=scripts/test-helpers.sh
source "$SCRIPT_DIR/test-helpers.sh"

for _h in "$HELPERS_DIR"/update-pr-body.sh "$HELPERS_DIR"/extract-context.sh \
          "$HELPERS_DIR"/commit-and-push.sh "$STEPS_DIR"/sentinel-check.sh \
          "$STEPS_DIR"/write-context.sh "$STEPS_DIR"/resolve-auth.sh \
          "$STEPS_DIR"/verify-fragment.sh "$STEPS_DIR"/precheck.sh; do
  [ -x "$_h" ] || { echo "FAIL: $_h not found or not executable" >&2; exit 1; }
done
command -v jq >/dev/null || { echo "FAIL: jq required for tests" >&2; exit 1; }

# Shimmed so each helper runs under the interpreter this suite was launched
# with, not whatever its shebang resolves to. See bash_bin_shim().
UPDATE_SCRIPT="$(bash_bin_shim "$HELPERS_DIR/update-pr-body.sh")"
EXTRACT_SCRIPT="$(bash_bin_shim "$HELPERS_DIR/extract-context.sh")"
COMMIT_SCRIPT="$(bash_bin_shim "$HELPERS_DIR/commit-and-push.sh")"
SENTINEL_SCRIPT="$(bash_bin_shim "$STEPS_DIR/sentinel-check.sh")"
WRITE_CONTEXT_SCRIPT="$(bash_bin_shim "$STEPS_DIR/write-context.sh")"
AUTH_SCRIPT="$(bash_bin_shim "$STEPS_DIR/resolve-auth.sh")"
VERIFY_SCRIPT="$(bash_bin_shim "$STEPS_DIR/verify-fragment.sh")"
PRECHECK_SCRIPT="$(bash_bin_shim "$STEPS_DIR/precheck.sh")"
DOC_TOOLS_SCRIPT="$(bash_bin_shim "$REPO_ROOT/scripts/doc-tools.sh")"

SENTINEL_SUBJECT_RE='^\[doc-superpowers\] sync PR-[0-9]+ release notes'

# --- fixture helpers ---------------------------------------------------------

# A throwaway repo with one seed commit on `main`; echoes its path.
new_repo() {
  local dir
  dir=$(harness_mktemp_d repo)
  (
    cd "$dir"
    git init -q -b main 2>/dev/null || { git init -q && git symbolic-ref HEAD refs/heads/main; }
    git config user.email t@t.com
    git config user.name t
    git config commit.gpgsign false
    echo seed > seed.txt
    git add seed.txt
    git commit -q -m "chore: seed"
  )
  printf '%s' "$dir"
}

# commit_file <repo> <path> <content> <subject>
commit_file() {
  (
    cd "$1"
    mkdir -p "$(dirname "$2")"
    printf '%s\n' "$3" > "$2"
    git add "$2"
    git commit -q -m "$4"
  )
}

# A `gh` shim answering `gh pr view` with the given PR JSON; echoes its dir.
gh_shim() {
  local dir
  dir=$(harness_mktemp_d gh-shim)
  cat > "$dir/gh" <<EOF
#!/usr/bin/env bash
if [ "\$1" = "pr" ] && [ "\$2" = "view" ]; then
  cat <<'JSON'
$1
JSON
  exit 0
fi
echo "mock gh: unhandled args: \$*" >&2
exit 1
EOF
  chmod +x "$dir/gh"
  printf '%s' "$dir"
}

# run_extract <repo> <gh-shim-dir> <pr> <out-file> — never aborts the suite.
run_extract() {
  local rc=0
  ( cd "$1" && PATH="$2:$PATH" PR_NUMBER="$3" BASE_REF=main "$EXTRACT_SCRIPT" > "$4" 2>"$4.err" ) || rc=$?
  return "$rc"
}

# _payload_sha <file>: sha256 of the file's bytes from line 3 on (the line-2 hash).
_payload_sha() {
  tail -n +3 "$1" | { command -v sha256sum >/dev/null 2>&1 && sha256sum || shasum -a 256; } | awk '{print $1}'
}

# sealed_fragment <file> <pr> <payload>: a fragment whose hash matches.
sealed_fragment() {
  local hash
  mkdir -p "$(dirname "$1")"
  hash=$(printf '%s' "$3" | { command -v sha256sum >/dev/null 2>&1 && sha256sum || shasum -a 256; } | awk '{print $1}')
  printf '<!-- doc-superpowers:fragment PR-%s -->\n<!-- doc-superpowers:hash %s -->\n%s' "$2" "$hash" "$3" > "$1"
}

# gh_shim_file <json-file>: a `gh pr view` shim answering with the file.
gh_shim_file() {
  local dir
  dir=$(harness_mktemp_d gh-file)
  printf '#!/bin/sh\n[ "$1" = pr ] && [ "$2" = view ] && exec cat "%s"\necho "mock gh: $*" >&2\nexit 1\n' "$1" > "$dir/gh"
  chmod +x "$dir/gh"
  printf '%s' "$dir"
}

# The subjects of a commits array, '|'-joined, from a context JSON file.
subjects() {
  jq -r "[.$2[].subject] | join(\"|\")" "$1" 2>/dev/null || echo "<unreadable $1>"
}

# ============================================================================
# update-pr-body.sh tests
# ============================================================================
echo "=== update-pr-body.sh ==="

test_insert_new_section() {
  echo "Test: insert markers into a body that has none"
  local existing="## Summary
User wrote this."
  local new_section="### Added
- new thing"
  local expected="## Summary
User wrote this.

<!-- doc-superpowers:start -->
### Added
- new thing
<!-- doc-superpowers:end -->"
  local actual rc=0
  actual=$(DOC_SUPERPOWERS_DRY_RUN=1 \
    DOC_SUPERPOWERS_EXISTING_BODY="$existing" \
    "$UPDATE_SCRIPT" 999 <<<"$new_section") || rc=$?
  assert_eq "0" "$rc" "insert_new_section exits 0"
  assert_eq "$expected" "$actual" "insert_new_section"
}

test_replace_existing_section() {
  echo "Test: replace existing managed section, preserve user content"
  local existing="## Summary
User prose.

<!-- doc-superpowers:start -->
### Added
- old thing
<!-- doc-superpowers:end -->

More user prose below."
  local new_section="### Added
- new thing
### Fixed
- bug"
  local expected="## Summary
User prose.

<!-- doc-superpowers:start -->
### Added
- new thing
### Fixed
- bug
<!-- doc-superpowers:end -->

More user prose below."
  local actual rc=0
  actual=$(DOC_SUPERPOWERS_DRY_RUN=1 \
    DOC_SUPERPOWERS_EXISTING_BODY="$existing" \
    "$UPDATE_SCRIPT" 999 <<<"$new_section") || rc=$?
  assert_eq "0" "$rc" "replace_existing_section exits 0"
  assert_eq "$expected" "$actual" "replace_existing_section"
}

test_empty_body() {
  echo "Test: empty existing body"
  local new_section="### Added
- one"
  local expected="<!-- doc-superpowers:start -->
### Added
- one
<!-- doc-superpowers:end -->"
  local actual rc=0
  actual=$(DOC_SUPERPOWERS_DRY_RUN=1 \
    DOC_SUPERPOWERS_EXISTING_BODY="" \
    "$UPDATE_SCRIPT" 999 <<<"$new_section") || rc=$?
  assert_eq "0" "$rc" "empty_body exits 0"
  assert_eq "$expected" "$actual" "empty_body"
}

test_noop_when_unchanged() {
  echo "Test: no-op exit code when content unchanged"
  local existing="<!-- doc-superpowers:start -->
### Added
- same
<!-- doc-superpowers:end -->"
  local new_section="### Added
- same"
  local rc=0
  DOC_SUPERPOWERS_DRY_RUN=1 \
    DOC_SUPERPOWERS_EXISTING_BODY="$existing" \
    "$UPDATE_SCRIPT" 999 <<<"$new_section" >/dev/null || rc=$?
  assert_eq "0" "$rc" "noop_exit_code"
}

test_malformed_markers_fails() {
  echo "Test: malformed body (start without end) — fail closed"
  local existing="## Summary
<!-- doc-superpowers:start -->
### Added
- dangling"
  local rc=0
  DOC_SUPERPOWERS_DRY_RUN=1 \
    DOC_SUPERPOWERS_EXISTING_BODY="$existing" \
    "$UPDATE_SCRIPT" 999 <<<"### Added" >/dev/null 2>&1 || rc=$?
  assert_eq "1" "$rc" "malformed_markers_fails (rc=1)"
}

test_trailing_newline_noop() {
  echo "Test: existing body with trailing newline + same content = no-op"
  local existing
  existing=$'<!-- doc-superpowers:start -->\n### Added\n- same\n<!-- doc-superpowers:end -->\n'
  local new_section=$'### Added\n- same'
  local actual rc=0
  actual=$(DOC_SUPERPOWERS_DRY_RUN=1 \
    DOC_SUPERPOWERS_EXISTING_BODY="$existing" \
    "$UPDATE_SCRIPT" 999 <<<"$new_section") || rc=$?
  local trimmed="${existing%$'\n'}"
  assert_eq "0" "$rc" "trailing_newline_noop exits 0"
  assert_eq "$trimmed" "$actual" "trailing_newline_noop"
}

test_crlf_normalized() {
  echo "Test: CRLF line endings in existing body do not corrupt replace path"
  local existing
  existing=$'## Summary\r\n<!-- doc-superpowers:start -->\r\n### Added\r\n- old\r\n<!-- doc-superpowers:end -->\r\n'
  local new_section=$'### Added\n- new'
  local expected
  expected=$'## Summary\n<!-- doc-superpowers:start -->\n### Added\n- new\n<!-- doc-superpowers:end -->'
  local actual rc=0
  actual=$(DOC_SUPERPOWERS_DRY_RUN=1 \
    DOC_SUPERPOWERS_EXISTING_BODY="$existing" \
    "$UPDATE_SCRIPT" 999 <<<"$new_section") || rc=$?
  assert_eq "0" "$rc" "crlf_normalized exits 0"
  assert_eq "$expected" "$actual" "crlf_normalized"
}

test_marker_injection_rejected() {
  echo "Test: NEW_SECTION containing a literal marker is rejected (exit 1)"
  local new_section=$'### Added\n- malicious\n<!-- doc-superpowers:end -->\nextra'
  local rc=0
  DOC_SUPERPOWERS_DRY_RUN=1 \
    DOC_SUPERPOWERS_EXISTING_BODY="" \
    "$UPDATE_SCRIPT" 999 <<<"$new_section" >/dev/null 2>&1 || rc=$?
  assert_eq "1" "$rc" "marker_injection_rejected (rc=1)"
}

test_midline_marker_rejected() {
  echo "Test: existing body has start-marker inside a line (not on its own) — rejected"
  # The leading "x " keeps the marker off start-of-line. The previous
  # grep -oF count would treat this as a valid managed section; we now
  # reject it so awk's $0 == start (line-anchored) replace path agrees
  # with the count.
  local existing="user prose x <!-- doc-superpowers:start --> still prose
<!-- doc-superpowers:end -->"
  local rc=0
  DOC_SUPERPOWERS_DRY_RUN=1 \
    DOC_SUPERPOWERS_EXISTING_BODY="$existing" \
    "$UPDATE_SCRIPT" 999 <<<"### Added" >/dev/null 2>&1 || rc=$?
  assert_eq "1" "$rc" "midline_marker_rejected (rc=1)"
}

test_trailing_whitespace_no_double_blank() {
  echo "Test: existing body with multiple trailing newlines stays at one blank-line separator"
  local existing
  existing=$'## Summary\nUser prose.\n\n\n'
  local new_section=$'### Added\n- one'
  local expected=$'## Summary\nUser prose.\n\n<!-- doc-superpowers:start -->\n### Added\n- one\n<!-- doc-superpowers:end -->'
  local actual rc=0
  actual=$(DOC_SUPERPOWERS_DRY_RUN=1 \
    DOC_SUPERPOWERS_EXISTING_BODY="$existing" \
    "$UPDATE_SCRIPT" 999 <<<"$new_section") || rc=$?
  assert_eq "0" "$rc" "trailing_whitespace_no_double_blank exits 0"
  assert_eq "$expected" "$actual" "trailing_whitespace_no_double_blank"
}

test_insert_new_section
test_replace_existing_section
test_empty_body
test_noop_when_unchanged
test_malformed_markers_fails
test_trailing_newline_noop
test_crlf_normalized
test_marker_injection_rejected
test_midline_marker_rejected
test_trailing_whitespace_no_double_blank

# --- Named sections (DOC_SUPERPOWERS_SECTION) ---------------------------------
#
# DOC_SUPERPOWERS_SECTION=<name> selects the markers
# <!-- doc-superpowers:<name>:start --> / <!-- doc-superpowers:<name>:end -->;
# a new named section goes at the top of the body. Unset, everything above
# holds unchanged.

NAMED_START='<!-- doc-superpowers:spec-claims:start -->'
NAMED_END='<!-- doc-superpowers:spec-claims:end -->'

# named_update <existing body> <new section> [<name>]: a dry run of the named
# section <name> (default spec-claims); sets NAMED_OUT and NAMED_RC.
named_update() {
  NAMED_RC=0
  NAMED_OUT=$(DOC_SUPERPOWERS_SECTION="${3:-spec-claims}" DOC_SUPERPOWERS_DRY_RUN=1 \
    DOC_SUPERPOWERS_EXISTING_BODY="$1" "$UPDATE_SCRIPT" 999 <<<"$2" 2>&1) || NAMED_RC=$?
}

test_named_section_inserted_at_top() {
  echo "Test: a new named section goes at the top of the body, then one blank line"
  named_update $'## Summary\nUser wrote this.' $'## Spec amendments (1)\n- one'
  assert_eq "0" "$NAMED_RC" "inserted: exits 0"
  assert_eq "$NAMED_START"$'\n## Spec amendments (1)\n- one\n'"$NAMED_END"$'\n\n## Summary\nUser wrote this.' "$NAMED_OUT" \
    "the section, one blank line, the body as it was"
  named_update $'\n\n## Summary\nUser wrote this.' $'## Spec amendments (1)\n- one'
  assert_eq "$NAMED_START"$'\n## Spec amendments (1)\n- one\n'"$NAMED_END"$'\n\n## Summary\nUser wrote this.' "$NAMED_OUT" \
    "a body starting with blank lines: still exactly one blank line between"
  named_update "" $'## Spec amendments (1)\n- one'
  assert_eq "$NAMED_START"$'\n## Spec amendments (1)\n- one\n'"$NAMED_END" "$NAMED_OUT" "an empty body: the section alone"
  named_update $'## Summary\n```\nan unclosed fence' $'## Spec amendments (1)\n- one'
  assert_eq "0" "$NAMED_RC" "a body ending inside an unclosed fence: exits 0 (the section goes above it)"
  assert_eq "$NAMED_START"$'\n## Spec amendments (1)\n- one\n'"$NAMED_END"$'\n\n## Summary\n```\nan unclosed fence' "$NAMED_OUT" \
    "…at the top"
}

test_named_section_replaced_in_place() {
  echo "Test: an existing named section is replaced where it stands"
  local existing="## Summary
User prose.

$NAMED_START
## Spec amendments (1)
- old
$NAMED_END

More user prose below."
  named_update "$existing" $'## Spec amendments (2)\n- new\n- newer'
  assert_eq "0" "$NAMED_RC" "replaced: exits 0"
  assert_eq "## Summary
User prose.

$NAMED_START
## Spec amendments (2)
- new
- newer
$NAMED_END

More user prose below." "$NAMED_OUT" "the section replaced in place, the prose around it kept"
  named_update "$existing" $'## Spec amendments (1)\n- old'
  assert_eq "0|${existing}" "$NAMED_RC|$NAMED_OUT" "the same content: a no-op"
  named_update "## Summary
$NAMED_START
- dangling" "- new"
  assert_eq "1" "$NAMED_RC" "a named start without its end: refused (exit 1)"
}

test_named_and_default_sections_coexist() {
  echo "Test: the named and the default sections coexist; each run edits only its own"
  local body="## Summary
User prose.

<!-- doc-superpowers:start -->
### Added
- old thing
<!-- doc-superpowers:end -->"
  named_update "$body" $'## Spec amendments (1)\n- one'
  assert_eq "0" "$NAMED_RC" "named into a body with a default section: exits 0"
  local both="$NAMED_START
## Spec amendments (1)
- one
$NAMED_END

$body"
  assert_eq "$both" "$NAMED_OUT" "…at the top, the default section untouched"
  local rc=0 out
  out=$(DOC_SUPERPOWERS_DRY_RUN=1 DOC_SUPERPOWERS_EXISTING_BODY="$both" "$UPDATE_SCRIPT" 999 <<<$'### Added\n- new thing') || rc=$?
  assert_eq "0" "$rc" "default (DOC_SUPERPOWERS_SECTION unset) over both: exits 0"
  assert_eq "$NAMED_START
## Spec amendments (1)
- one
$NAMED_END

## Summary
User prose.

<!-- doc-superpowers:start -->
### Added
- new thing
<!-- doc-superpowers:end -->" "$out" "…only the default section changes"
  named_update "$both" $'## Spec amendments (2)\n- two'
  assert_eq "$NAMED_START
## Spec amendments (2)
- two
$NAMED_END

$body" "$NAMED_OUT" "named over both: only the named section changes"
  named_update "$both" $'## Spec amendments (1)\n- one' other-section
  assert_eq "0" "$NAMED_RC" "another name over both: exits 0"
  assert_eq '<!-- doc-superpowers:other-section:start -->' "$(head -n 1 <<<"$NAMED_OUT")" "…its own section, at the top"
  # Marker injection, both kinds, either way round.
  named_update "$both" "- x"$'\n'"$NAMED_END"
  assert_eq "1" "$NAMED_RC" "named content holding its own end marker: refused (exit 1)"
  named_update "$both" $'- x\n<!-- doc-superpowers:end -->'
  assert_eq "1" "$NAMED_RC" "named content holding the default end marker: refused (exit 1)"
  rc=0
  DOC_SUPERPOWERS_DRY_RUN=1 DOC_SUPERPOWERS_EXISTING_BODY="$both" "$UPDATE_SCRIPT" 999 \
    <<<"- x"$'\n'"$NAMED_START" >/dev/null 2>&1 || rc=$?
  assert_eq "1" "$rc" "default content holding a named start marker: refused (exit 1)"
}

test_named_section_bad_name_exit_2() {
  echo "Test: DOC_SUPERPOWERS_SECTION outside [a-z0-9-]+ — exit 2, nothing printed"
  local name
  for name in Spec-Claims 'spec claims' spec_claims '../x' 'a:b' 'x-->'; do
    named_update $'## Summary' "- one" "$name"
    assert_eq "2" "$NAMED_RC" "DOC_SUPERPOWERS_SECTION='$name': exits 2"
    assert_not_contains "$NAMED_OUT" "doc-superpowers:" "…writes no section"
  done
}

test_named_section_inserted_at_top
test_named_section_replaced_in_place
test_named_and_default_sections_coexist
test_named_section_bad_name_exit_2

# ============================================================================
# extract-context.sh tests
# ============================================================================
echo
echo "=== extract-context.sh ==="

test_extract_context_full() {
  echo "Test: linear history — commit ranges, then the post-fragment range"
  local work shim out
  work=$(new_repo)
  local base_sha head_sha
  base_sha=$(git -C "$work" rev-parse HEAD)
  git -C "$work" checkout -q -b feature/x
  commit_file "$work" a.txt a "feat: add a"
  commit_file "$work" b.txt b "fix: add b"
  head_sha=$(git -C "$work" rev-parse HEAD)
  shim=$(gh_shim '{"number": 42, "body": "## Summary\nExisting body.", "headRefName": "feature/x", "baseRefName": "main"}')

  out="$work/ctx-1.json"
  local rc=0
  run_extract "$work" "$shim" 42 "$out" || rc=$?
  assert_eq "0" "$rc" "extract-context exits 0 (linear)"
  local json
  json=$(cat "$out")
  assert_json_field "$json" '.pr_number' "42" "pr_number"
  assert_json_field "$json" '.head_sha' "$head_sha" "head_sha"
  assert_json_field "$json" '.base_sha' "$base_sha" "base_sha"
  assert_json_field "$json" '.existing_fragment // "null"' "null" "existing_fragment_null"
  assert_json_field "$json" '.full_commits | length' "2" "full_commits_len"
  assert_json_field "$json" '.new_commits | length' "2" "new_commits_len"
  assert_json_field "$json" '.full_commits[0].subject' "feat: add a" "first_subject"
  assert_json_field "$json" '.full_commits[1].subject' "fix: add b" "second_subject"

  # Add fragment + sentinel commit; new_commits should shrink.
  (
    cd "$work"
    mkdir -p RELEASE-NOTES.next
    printf '%s\n' '<!-- doc-superpowers:fragment PR-42 -->' '<!-- doc-superpowers:hash deadbeef -->' \
      '### Added' '- a' > RELEASE-NOTES.next/PR-42.md
    git add RELEASE-NOTES.next/PR-42.md
    git commit -q -m "[doc-superpowers] sync PR-42 release notes"
  )
  commit_file "$work" c.txt c "chore: post-frag commit"

  out="$work/ctx-2.json"
  rc=0
  run_extract "$work" "$shim" 42 "$out" || rc=$?
  assert_eq "0" "$rc" "extract-context exits 0 (after fragment)"
  json=$(cat "$out")
  assert_json_field "$json" '.existing_fragment | startswith("<!-- doc-superpowers:fragment")' "true" "existing_fragment_present"
  assert_json_field "$json" '.new_commits | length' "1" "new_commits_after_frag"
  assert_json_field "$json" '.new_commits[0].subject' "chore: post-frag commit" "new_commit_subject"
}

test_extract_context_update_branch() {
  # GitHub's "Update branch" button merges the base INTO the PR branch. The
  # merge commit is not PR work and must never reach the agent.
  echo "Test: 'Update branch' merge — merge commit and base-only commits stay out of full_commits"
  local work shim out rc=0
  work=$(new_repo)
  git -C "$work" checkout -q -b feature/x
  commit_file "$work" a.txt a "feat: add a"
  git -C "$work" checkout -q main
  commit_file "$work" main1.txt m1 "chore: main-only 1"
  git -C "$work" checkout -q feature/x
  git -C "$work" merge -q --no-ff --no-edit -m "Merge branch 'main' into feature/x" main
  shim=$(gh_shim '{"number": 42, "body": "", "headRefName": "feature/x", "baseRefName": "main"}')

  out="$work/ctx-1.json"
  run_extract "$work" "$shim" 42 "$out" || rc=$?
  assert_eq "0" "$rc" "extract-context exits 0 after an Update-branch merge"
  assert_eq "feat: add a" "$(subjects "$out" full_commits)" \
    "full_commits = PR work only (no merge commit, no base-only commit)"
  assert_eq "feat: add a" "$(subjects "$out" new_commits)" \
    "new_commits = PR work only before any fragment exists"

  # Fragment synced, then the base moves and is merged in again, then more PR
  # work. A base commit merged in after the sync is not this PR's work: it
  # stays out of new_commits (I-9: extract-context excludes base-branch
  # commits).
  (
    cd "$work"
    mkdir -p RELEASE-NOTES.next
    printf '%s\n' '<!-- doc-superpowers:fragment PR-42 -->' '<!-- doc-superpowers:hash deadbeef -->' \
      '### Added' '- a' > RELEASE-NOTES.next/PR-42.md
    git add RELEASE-NOTES.next/PR-42.md
    git commit -q -m "[doc-superpowers] sync PR-42 release notes"
    git checkout -q main
  )
  commit_file "$work" main2.txt m2 "chore: main-only 2"
  git -C "$work" checkout -q feature/x
  git -C "$work" merge -q --no-ff --no-edit -m "Merge branch 'main' into feature/x" main
  commit_file "$work" b.txt b "fix: add b"

  out="$work/ctx-2.json"
  rc=0
  run_extract "$work" "$shim" 42 "$out" || rc=$?
  assert_eq "0" "$rc" "extract-context exits 0 after a second Update-branch merge"
  assert_not_contains "$(subjects "$out" new_commits)" "Merge branch" \
    "new_commits never carries the Update-branch merge commit"
  assert_eq "fix: add b" "$(subjects "$out" new_commits)" \
    "new_commits after a fragment sync = PR work only (base commit merged in later excluded)"
}

test_extract_context_human_fragment_edit() {
  # A human rewords the bot's fragment and commits it. The markers stay valid
  # (so it is not "corrupt"; the agent's hash check is what detects the edit),
  # the human text is what the agent sees, and the new-commit range starts
  # after the human's edit, the last commit that touched the fragment.
  echo "Test: human fragment edit — human text surfaced, not corrupt, range restarts after the edit"
  local work shim out rc=0
  work=$(new_repo)
  git -C "$work" checkout -q -b feature/x
  commit_file "$work" a.txt a "feat: add a"
  (
    cd "$work"
    mkdir -p RELEASE-NOTES.next
    printf '%s\n' '<!-- doc-superpowers:fragment PR-42 -->' '<!-- doc-superpowers:hash deadbeef -->' \
      '### Added' '- a (bot wording)' > RELEASE-NOTES.next/PR-42.md
    git add RELEASE-NOTES.next/PR-42.md
    git commit -q -m "[doc-superpowers] sync PR-42 release notes"
    printf '%s\n' '<!-- doc-superpowers:fragment PR-42 -->' '<!-- doc-superpowers:hash deadbeef -->' \
      '### Added' '- a, reworded by a human' > RELEASE-NOTES.next/PR-42.md
    git commit -q -am "docs: reword the release note"
  )
  commit_file "$work" c.txt c "feat: add c"
  shim=$(gh_shim '{"number": 42, "body": "", "headRefName": "feature/x", "baseRefName": "main"}')

  out="$work/ctx.json"
  run_extract "$work" "$shim" 42 "$out" || rc=$?
  assert_eq "0" "$rc" "extract-context exits 0 on a human-edited fragment"
  local json
  json=$(cat "$out")
  assert_json_field "$json" '.existing_fragment | contains("reworded by a human")' "true" \
    "existing_fragment is the human's text"
  assert_json_field "$json" '.existing_fragment_corrupt' "false" \
    "a human edit with intact markers is not flagged corrupt"
  assert_eq "feat: add c" "$(subjects "$out" new_commits)" \
    "new_commits restart after the human's fragment edit"
}

test_extract_context_rejects_zero() {
  echo "Test: PR_NUMBER=0 is rejected"
  local rc=0
  PR_NUMBER=0 BASE_REF=main "$EXTRACT_SCRIPT" >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "rejects_zero (rc=2)"
}

# expect_corrupt <pr> <expected true|false> <msg> — fragment already in $work.
_extract_corrupt_flag() {
  local work="$1" pr="$2" shim out rc=0
  shim=$(gh_shim "{\"number\": $pr, \"body\": \"\", \"headRefName\": \"feat/x\", \"baseRefName\": \"main\"}")
  out="$work/out.json"
  run_extract "$work" "$shim" "$pr" "$out" || rc=$?
  if [ "$rc" -ne 0 ]; then
    printf 'extract-context rc=%s: %s' "$rc" "$(cat "$out.err" 2>/dev/null)"
    return 0
  fi
  jq -r '.existing_fragment_corrupt' "$out" 2>/dev/null || echo "<unreadable>"
}

# fragment_repo <pr> <file-lines...> — repo on feat/x with PR-<pr>.md uncommitted.
fragment_repo() {
  local pr="$1" work
  shift
  work=$(new_repo)
  (
    cd "$work"
    git checkout -q -b feat/x
    mkdir -p RELEASE-NOTES.next
    printf '%s\n' "$@" > "RELEASE-NOTES.next/PR-$pr.md"
  )
  printf '%s' "$work"
}

test_extract_context_corrupt_fragment() {
  echo "Test: malformed existing fragment (bad line 2) is flagged existing_fragment_corrupt=true"
  local work
  work=$(fragment_repo 7 '<!-- doc-superpowers:fragment PR-7 -->' 'this is not a hash marker' '### Added')
  assert_eq "true" "$(_extract_corrupt_flag "$work" 7)" "corrupt_fragment_flagged"
}

test_extract_context_wrong_line1() {
  echo "Test: fragment whose line 1 names another PR is flagged corrupt"
  local work
  work=$(fragment_repo 42 '<!-- doc-superpowers:fragment PR-41 -->' '<!-- doc-superpowers:hash deadbeef -->' '### Added' '- x')
  assert_eq "true" "$(_extract_corrupt_flag "$work" 42)" "wrong_pr_on_line1_flagged"
}

test_extract_context_too_few_lines() {
  echo "Test: fragment with both markers but no content line is flagged corrupt"
  local work
  work=$(fragment_repo 43 '<!-- doc-superpowers:fragment PR-43 -->' '<!-- doc-superpowers:hash deadbeef -->')
  assert_eq "true" "$(_extract_corrupt_flag "$work" 43)" "two_line_fragment_flagged"
}

test_extract_context_oversized_fragment() {
  echo "Test: oversized fragment (>1 MiB) is flagged as corrupt"
  local work
  work=$(new_repo)
  (
    cd "$work"
    git checkout -q -b feat/x
    mkdir -p RELEASE-NOTES.next
    # 1.1 MiB of zeros — over the 1 MiB cap.
    dd if=/dev/zero of=RELEASE-NOTES.next/PR-8.md bs=1024 count=1126 2>/dev/null
  )
  assert_eq "true" "$(_extract_corrupt_flag "$work" 8)" "oversized_fragment_flagged"
}

test_extract_context_well_formed_fragment() {
  echo "Test: well-formed existing fragment leaves existing_fragment_corrupt=false"
  local work
  work=$(fragment_repo 9 '<!-- doc-superpowers:fragment PR-9 -->' '<!-- doc-superpowers:hash deadbeef -->' '### Added')
  assert_eq "false" "$(_extract_corrupt_flag "$work" 9)" "well_formed_fragment_ok"
}

test_extract_context_full
test_extract_context_update_branch
test_extract_context_human_fragment_edit
test_extract_context_rejects_zero
test_extract_context_corrupt_fragment
test_extract_context_wrong_line1
test_extract_context_too_few_lines
test_extract_context_oversized_fragment
test_extract_context_well_formed_fragment

# ============================================================================
# commit-and-push.sh tests
# ============================================================================
echo
echo "=== commit-and-push.sh ==="

test_commit_no_args() {
  echo "Test: no args → rc=2"
  local rc=0
  "$COMMIT_SCRIPT" >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "no_args_rc2"
}

test_commit_nonnumeric() {
  echo "Test: non-numeric PR number → rc=2"
  local rc=0
  "$COMMIT_SCRIPT" abc >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "nonnumeric_rc2"
}

test_commit_zero_rejected() {
  echo "Test: PR_NUMBER=0 → rc=2"
  local rc=0
  "$COMMIT_SCRIPT" 0 >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "zero_rc2"
}

test_commit_no_fragment_rc0() {
  echo "Test: fragment file missing → rc=0 with no-op message"
  local work rc=0
  work=$(new_repo)
  ( cd "$work" && "$COMMIT_SCRIPT" 999 >/dev/null 2>&1 ) || rc=$?
  assert_eq "0" "$rc" "no_fragment_rc0"
}

test_commit_unset_head_ref_rc1() {
  echo "Test: GITHUB_HEAD_REF unset + fragment present → rc=1 (refuses push)"
  local work rc=0
  work=$(new_repo)
  (
    cd "$work"
    mkdir -p RELEASE-NOTES.next
    printf '%s\n' '<!-- doc-superpowers:fragment PR-7 -->' '### Added' '- thing' > RELEASE-NOTES.next/PR-7.md
    # shellcheck disable=SC1007  # intentional: clear GITHUB_HEAD_REF for the command only
    GITHUB_HEAD_REF= "$COMMIT_SCRIPT" 7 >/dev/null 2>&1
  ) || rc=$?
  assert_eq "1" "$rc" "unset_head_ref_rc1"
}

# A bare origin plus a clone checked out on `feature` (pushed); echoes the
# parent dir: <dir>/origin.git and <dir>/clone.
origin_and_clone() {
  local dir
  dir=$(harness_mktemp_d remote)
  (
    git init -q --bare "$dir/origin.git"
    git init -q -b main "$dir/seed" 2>/dev/null || { git init -q "$dir/seed" && git -C "$dir/seed" symbolic-ref HEAD refs/heads/main; }
    cd "$dir/seed"
    git config user.email t@t.com
    git config user.name t
    echo seed > seed.txt
    git add seed.txt
    git -c commit.gpgsign=false commit -q -m seed
    git checkout -q -b feature
    echo a > a.txt
    git add a.txt
    git -c commit.gpgsign=false commit -q -m "feat: a"
    git remote add origin "$dir/origin.git"
    git push -q origin main feature
    git clone -q --branch feature "$dir/origin.git" "$dir/clone"
    cd "$dir/clone"
    git config user.email t@t.com
    git config user.name t
  )
  printf '%s' "$dir"
}

write_fragment_file() {
  mkdir -p "$1/RELEASE-NOTES.next"
  printf '<!-- doc-superpowers:fragment PR-%s -->\n<!-- doc-superpowers:hash 00 -->\n### Added\n- %s\n' \
    "$2" "$3" > "$1/RELEASE-NOTES.next/PR-$2.md"
}

test_commit_superseded_by_a_human_push() {
  # A push to the branch during the run starts a newer run of this workflow
  # (the write group queues it); this run's fragment is stale. I-9: no rebase
  # — nothing is committed or pushed, and the step exits 0 (superseded), like
  # commit-changes.sh.
  echo "Test: someone pushed during the run → superseded: exit 0, nothing pushed (no rebase)"
  local dir rc=0 out tip
  dir=$(origin_and_clone)
  out="$dir/gh-output"
  (
    cd "$dir/seed"
    echo human > human.txt
    git add human.txt
    git -c commit.gpgsign=false commit -q -m "human push"
    git push -q origin feature
  )
  tip=$(git -C "$dir/origin.git" rev-parse feature)
  write_fragment_file "$dir/clone" 3 thing
  ( cd "$dir/clone" && GITHUB_OUTPUT="$out" GITHUB_HEAD_REF=feature "$COMMIT_SCRIPT" 3 > "$out.log" 2>&1 ) || rc=$?
  assert_eq "0" "$rc" "exits 0"
  assert_eq "$tip" "$(git -C "$dir/origin.git" rev-parse feature)" "origin keeps the human's tip; no sync commit pushed"
  assert_contains "$(cat "$out")" "superseded=true" "superseded=true in GITHUB_OUTPUT"
  assert_contains "$(cat "$out.log")" "superseded" "…and a notice says so"
}

test_commit_stages_only_fragment() {
  # The bot must never sweep a checkout's other changes into its commit: the
  # CI workspace can hold agent scratch files, and the job pushes to a human's
  # PR branch.
  echo "Test: commits only its own fragment path (tracked edits + untracked files left alone)"
  local dir rc=0
  dir=$(origin_and_clone)
  (
    cd "$dir/clone"
    echo "local edit" >> seed.txt
    echo stray > stray.txt
  )
  write_fragment_file "$dir/clone" 5 thing
  ( cd "$dir/clone" && GITHUB_HEAD_REF=feature "$COMMIT_SCRIPT" 5 >/dev/null 2>&1 ) || rc=$?
  assert_eq "0" "$rc" "commit-and-push exits 0"
  assert_eq "RELEASE-NOTES.next/PR-5.md" \
    "$(git -C "$dir/clone" show --name-only --format= HEAD)" \
    "the sync commit contains only RELEASE-NOTES.next/PR-5.md"
  local status
  status=$(git -C "$dir/clone" status --porcelain)
  assert_contains "$status" " M seed.txt" "unrelated tracked edit left unstaged"
  assert_contains "$status" "?? stray.txt" "untracked file left untracked"
  assert_true "sync commit pushed to origin/feature" \
    grep -qE "$SENTINEL_SUBJECT_RE" <<<"$(git -C "$dir/origin.git" log -1 --format=%s feature)"
}

test_commit_prestaged_file_excluded() {
  # A file already in the index when the helper runs stays out of the bot's
  # commit (I-9: commit-and-push commits only the fragment path).
  echo "Test: a pre-staged unrelated file is not swept into the sync commit"
  local dir rc=0
  dir=$(origin_and_clone)
  ( cd "$dir/clone" && echo staged > staged.txt && git add staged.txt )
  write_fragment_file "$dir/clone" 6 thing
  ( cd "$dir/clone" && GITHUB_HEAD_REF=feature "$COMMIT_SCRIPT" 6 >/dev/null 2>&1 ) || rc=$?
  assert_eq "0" "$rc" "commit-and-push exits 0 with a pre-staged file"
  assert_eq "RELEASE-NOTES.next/PR-6.md" \
    "$(git -C "$dir/clone" show --name-only --format= HEAD | tr '\n' ' ' | sed 's/ $//')" \
    "the sync commit contains only the fragment even when the index holds other changes"
  assert_eq "A  staged.txt" "$(git -C "$dir/clone" status --porcelain -- staged.txt)" "…and the other file stays staged"
}

test_commit_noop_unchanged_fragment() {
  echo "Test: fragment already committed and unchanged → rc=0, no commit, no push"
  local dir rc=0 out
  dir=$(origin_and_clone)
  write_fragment_file "$dir/clone" 4 thing
  ( cd "$dir/clone" && GITHUB_HEAD_REF=feature "$COMMIT_SCRIPT" 4 >/dev/null 2>&1 ) || rc=$?
  assert_eq "0" "$rc" "first run commits and pushes"
  local head_before origin_before
  head_before=$(git -C "$dir/clone" rev-parse HEAD)
  origin_before=$(git -C "$dir/origin.git" rev-parse feature)
  rc=0
  out=$(cd "$dir/clone" && GITHUB_HEAD_REF=feature "$COMMIT_SCRIPT" 4 2>&1) || rc=$?
  assert_eq "0" "$rc" "second run with an unchanged fragment exits 0"
  assert_contains "$out" "Fragment unchanged" "second run reports the no-op"
  assert_eq "$head_before" "$(git -C "$dir/clone" rev-parse HEAD)" "no new local commit"
  assert_eq "$origin_before" "$(git -C "$dir/origin.git" rev-parse feature)" "nothing pushed"
}

test_commit_no_args
test_commit_nonnumeric
test_commit_zero_rejected
test_commit_no_fragment_rc0
test_commit_unset_head_ref_rc1
test_commit_superseded_by_a_human_push
test_commit_stages_only_fragment
test_commit_prestaged_file_excluded
test_commit_noop_unchanged_fragment

# ============================================================================
# Workflow step helpers (extracted from the templates' inline run: bodies)
# ============================================================================
echo
echo "=== workflow step helpers ==="

# run_step <out-var-file> <cmd...> — runs with a fresh $GITHUB_OUTPUT; the
# combined stdout+stderr lands in "$1.log". Returns the step's rc.
run_step() {
  local out_file="$1"
  shift
  : > "$out_file"
  local rc=0
  GITHUB_OUTPUT="$out_file" "$@" > "$out_file.log" 2>&1 || rc=$?
  return "$rc"
}

test_sentinel_check() {
  echo "Test: sentinel-check.sh — skip only when HEAD is the bot's sync commit"
  local work out rc
  work=$(new_repo)
  out="$work/gh-output"

  rc=0
  ( cd "$work" && run_step "$out" "$SENTINEL_SCRIPT" ) || rc=$?
  assert_eq "0" "$rc" "exits 0 on an ordinary head"
  assert_eq "skip=false" "$(cat "$out")" "ordinary head → skip=false"

  git -C "$work" commit -q --allow-empty -m "[doc-superpowers] sync PR-12 release notes (abc1234)"
  rc=0
  ( cd "$work" && run_step "$out" "$SENTINEL_SCRIPT" ) || rc=$?
  assert_eq "0" "$rc" "exits 0 on a sentinel head"
  assert_eq "skip=true" "$(cat "$out")" "sentinel head → skip=true"

  git -C "$work" commit -q --allow-empty -m 'Revert "[doc-superpowers] sync PR-12 release notes (abc1234)"'
  rc=0
  ( cd "$work" && run_step "$out" "$SENTINEL_SCRIPT" ) || rc=$?
  assert_eq "skip=false" "$(cat "$out")" "sentinel text not at subject start → skip=false"
}

test_write_context() {
  echo "Test: write-context.sh — writes context.json and new_commits_len (new, not full, commits)"
  local work shim out rc=0
  work=$(new_repo)
  git -C "$work" checkout -q -b feat/x
  commit_file "$work" a.txt a "feat: a"
  commit_file "$work" RELEASE-NOTES.next/PR-21.md "$(printf '%s\n' '<!-- doc-superpowers:fragment PR-21 -->' \
    '<!-- doc-superpowers:hash deadbeef -->' '### Added' '- a')" "[doc-superpowers] sync PR-21 release notes"
  commit_file "$work" b.txt b "feat: b"
  commit_file "$work" c.txt c "feat: c"
  shim=$(gh_shim '{"number": 21, "body": "", "headRefName": "feat/x", "baseRefName": "main"}')
  out="$work/gh-output"
  ( cd "$work" && PATH="$shim:$PATH" PR_NUMBER=21 BASE_REF=main run_step "$out" "$WRITE_CONTEXT_SCRIPT" ) || rc=$?
  assert_eq "0" "$rc" "exits 0"
  assert_eq $'new_commits_len=2\nrun=true' "$(cat "$out")" "new_commits_len (2 since the fragment sync, of 4) and run=true written to GITHUB_OUTPUT"
  assert_json_field "$(cat "$work/.doc-pr-release/context.json" 2>/dev/null)" '.pr_number' "21" \
    "context.json written under .doc-pr-release/"

  rc=0
  ( cd "$work" && PATH="$shim:$PATH" PR_NUMBER=0 BASE_REF=main run_step "$out" "$WRITE_CONTEXT_SCRIPT" ) || rc=$?
  assert_true "extract-context failure fails the step (rc=$rc)" test "$rc" -ne 0
  assert_eq "" "$(cat "$out")" "no output written when extraction fails (so no later step runs)"

  # Nothing new since the last sync: run=false.
  commit_file "$work" RELEASE-NOTES.next/PR-21.md "$(printf '%s\n' '<!-- doc-superpowers:fragment PR-21 -->' \
    '<!-- doc-superpowers:hash deadbeef -->' '### Added' '- a, b, c')" "[doc-superpowers] sync PR-21 release notes"
  rc=0
  ( cd "$work" && PATH="$shim:$PATH" PR_NUMBER=21 BASE_REF=main run_step "$out" "$WRITE_CONTEXT_SCRIPT" ) || rc=$?
  assert_eq $'0|new_commits_len=0\nrun=false' "$rc|$(cat "$out")" "no new commits: run=false"

  # I-9: a no-notes fragment a human wrote (not sealed) opts the PR out.
  commit_file "$work" d.txt d "feat: d"
  commit_file "$work" RELEASE-NOTES.next/PR-21.md "$(printf '%s\n' '<!-- doc-superpowers:fragment PR-21 -->' \
    '<!-- doc-superpowers:no-notes -->')" "docs: no release notes for this PR"
  commit_file "$work" e.txt e "feat: e"
  rc=0
  ( cd "$work" && PATH="$shim:$PATH" PR_NUMBER=21 BASE_REF=main run_step "$out" "$WRITE_CONTEXT_SCRIPT" ) || rc=$?
  assert_eq "0|run=false" "$rc|$(sed -n 's/^\(run=.*\)/\1/p' "$out")" "a hand-written no-notes fragment: run=false (opted out)"
  assert_contains "$(cat "$out.log")" "no-notes" "…and the log says why"
  # The bot's own (sealed) no-notes fragment does not opt out: new work may need notes.
  sealed_fragment "$work/RELEASE-NOTES.next/PR-21.md" 21 $'<!-- doc-superpowers:no-notes -->\n'
  git -C "$work" add RELEASE-NOTES.next && git -C "$work" commit -q -m "[doc-superpowers] sync PR-21 release notes"
  commit_file "$work" f.txt f "feat: f"
  rc=0
  ( cd "$work" && PATH="$shim:$PATH" PR_NUMBER=21 BASE_REF=main run_step "$out" "$WRITE_CONTEXT_SCRIPT" ) || rc=$?
  assert_eq "0|run=true" "$rc|$(sed -n 's/^\(run=.*\)/\1/p' "$out")" "a sealed no-notes fragment + new work: run=true"
}

test_resolve_auth() {
  echo "Test: resolve-auth.sh — OAuth wins, API key falls back, neither fails"
  local dir out rc
  dir=$(harness_mktemp_d auth)
  out="$dir/gh-output"

  rc=0
  OAUTH=tok API_KEY= run_step "$out" "$AUTH_SCRIPT" || rc=$?
  assert_eq "0" "$rc" "OAuth only → exits 0"
  assert_eq "use_oauth=true" "$(cat "$out")" "OAuth only → use_oauth=true"
  assert_not_contains "$(cat "$out.log")" "::notice::" "OAuth only → no both-set notice"

  rc=0
  OAUTH=tok API_KEY=key run_step "$out" "$AUTH_SCRIPT" || rc=$?
  assert_eq "use_oauth=true" "$(cat "$out")" "both set → OAuth wins"
  assert_contains "$(cat "$out.log")" "::notice::Both CLAUDE_CODE_OAUTH_TOKEN and ANTHROPIC_API_KEY are set" \
    "both set → notice"

  rc=0
  OAUTH= API_KEY=key run_step "$out" "$AUTH_SCRIPT" || rc=$?
  assert_eq "0" "$rc" "API key only → exits 0"
  assert_eq "use_oauth=false" "$(cat "$out")" "API key only → use_oauth=false"

  rc=0
  OAUTH= API_KEY= run_step "$out" "$AUTH_SCRIPT" || rc=$?
  assert_eq "1" "$rc" "neither set → exits 1"
  assert_contains "$(cat "$out.log")" "::error::Neither CLAUDE_CODE_OAUTH_TOKEN nor ANTHROPIC_API_KEY" \
    "neither set → ::error:: annotation"
  assert_eq "" "$(cat "$out")" "neither set → no output written"
}

test_verify_fragment() {
  echo "Test: verify-fragment.sh — fails closed when the agent produced nothing"
  local work out rc
  work=$(new_repo)
  out="$work/gh-output"

  rc=0
  ( cd "$work" && PR_NUMBER=31 run_step "$out" "$VERIFY_SCRIPT" ) || rc=$?
  assert_eq "1" "$rc" "no sync commit and no fragment → exits 1"
  assert_contains "$(cat "$out.log")" "silently skipped" "no-fragment case explains itself"

  rc=0
  ( cd "$work" && PR_NUMBER=31 SUPERSEDED=true run_step "$out" "$VERIFY_SCRIPT" ) || rc=$?
  assert_eq "0" "$rc" "superseded (someone pushed during the run; nothing committed) → exits 0"

  sealed_fragment "$work/RELEASE-NOTES.next/PR-31.md" 31 $'### Added\n- thing\n'
  rc=0
  ( cd "$work" && PR_NUMBER=31 run_step "$out" "$VERIFY_SCRIPT" ) || rc=$?
  assert_eq "0" "$rc" "existing fragment, no sync commit (agent no-op / human edit) → exits 0"

  ( cd "$work" && git add RELEASE-NOTES.next && git commit -q -m "[doc-superpowers] sync PR-31 release notes (abc1234)" )
  rc=0
  ( cd "$work" && PR_NUMBER=31 run_step "$out" "$VERIFY_SCRIPT" ) || rc=$?
  assert_eq "0" "$rc" "sync commit with its sealed fragment → exits 0"

  # I-9: the sync commit's fragment must carry a matching hash.
  write_fragment_file "$work" 31 "wrong hash"
  ( cd "$work" && git add RELEASE-NOTES.next && git commit -q -m "[doc-superpowers] sync PR-31 release notes (bad0000)" )
  rc=0
  ( cd "$work" && PR_NUMBER=31 run_step "$out" "$VERIFY_SCRIPT" ) || rc=$?
  assert_eq "1" "$rc" "sync commit whose fragment hash does not match → exits 1"

  ( cd "$work" && git rm -q RELEASE-NOTES.next/PR-31.md && git commit -q -m "[doc-superpowers] sync PR-31 release notes (def5678)" )
  rc=0
  ( cd "$work" && PR_NUMBER=31 run_step "$out" "$VERIFY_SCRIPT" ) || rc=$?
  assert_eq "1" "$rc" "sync commit but fragment missing on disk → exits 1"
}

test_release_precheck() {
  echo "Test: precheck.sh (doc-release) — skip only when nothing is unreleased"
  local work out rc
  local DOC_TOOLS="$DOC_TOOLS_SCRIPT"
  export DOC_TOOLS
  work=$(new_repo)
  out="$work/gh-output"

  rc=0
  ( cd "$work" && run_step "$out" "$PRECHECK_SCRIPT" ) || rc=$?
  assert_eq "0" "$rc" "no tags → exits 0"
  assert_eq "skip=false" "$(cat "$out")" "no tags (first release) → skip=false"

  git -C "$work" tag v1.0.0
  rc=0
  ( cd "$work" && run_step "$out" "$PRECHECK_SCRIPT" ) || rc=$?
  assert_eq "skip=true" "$(cat "$out")" "HEAD is the last tag → skip=true"

  commit_file "$work" a.txt a "feat: a"
  commit_file "$work" b.txt b "fix: b"
  rc=0
  ( cd "$work" && run_step "$out" "$PRECHECK_SCRIPT" ) || rc=$?
  assert_eq "skip=false" "$(cat "$out")" "commits after the tag → skip=false"
  assert_contains "$(cat "$out.log")" "2 commits since v1.0.0" "reports the unreleased count"

  # I-9: only a release tag (v[0-9]*) is the last release, not any tag.
  git -C "$work" tag deploy-marker
  rc=0
  ( cd "$work" && run_step "$out" "$PRECHECK_SCRIPT" ) || rc=$?
  assert_eq "0|skip=false" "$rc|$(cat "$out")" "a non-release tag at HEAD does not skip"
  assert_contains "$(cat "$out.log")" "2 commits since v1.0.0" "…the last release is still v1.0.0"

  # I-9: skip on the exact subject of the bot's own release-notes commit
  # (rebase-, squash- or merge-merged), and only on it.
  local subj
  for subj in "[doc-superpowers] draft release notes" "[doc-superpowers] draft release notes (#12)" \
      "Merge pull request #12 from octo/doc-superpowers/release-notes-9876"; do
    git -C "$work" commit -q --allow-empty -m "$subj"
    rc=0
    ( cd "$work" && run_step "$out" "$PRECHECK_SCRIPT" ) || rc=$?
    assert_eq "0|skip=true" "$rc|$(cat "$out")" "HEAD '$subj' → skip=true"
  done
  git -C "$work" commit -q --allow-empty -m "feat: squash of PR 5 (#5)" -m $'* feat: x\n* [doc-superpowers] sync PR-5 release notes (abc1234)'
  rc=0
  ( cd "$work" && run_step "$out" "$PRECHECK_SCRIPT" ) || rc=$?
  assert_eq "0|skip=false" "$rc|$(cat "$out")" "a squash commit whose body lists the bot's sync commits → skip=false"
}

test_release_precheck_needs_the_last_release_merged() {
  # I-9: consumption is recorded by deleting fragments in the release commit;
  # a release whose commit never reached this branch would be re-consumed.
  echo "Test: precheck.sh (doc-release) — refuses while an earlier release's commit has not reached the branch"
  local work out rc
  work=$(new_repo)
  out="$work/gh-output"
  git -C "$work" tag v0.9.0
  sealed_fragment "$work/RELEASE-NOTES.next/PR-1.md" 1 $'### Added\n- one\n'
  git -C "$work" add -A && git -C "$work" commit -q -m "PR-1"
  git -C "$work" checkout -q -b release/1.0
  git -C "$work" rm -q RELEASE-NOTES.next/PR-1.md
  git -C "$work" commit -q -m "release: v1.0.0"
  git -C "$work" tag v1.0.0
  git -C "$work" checkout -q main
  commit_file "$work" a.txt a "feat: a"
  rc=0
  ( cd "$work" && DOC_TOOLS="$DOC_TOOLS_SCRIPT" run_step "$out" "$PRECHECK_SCRIPT" ) || rc=$?
  assert_eq "1" "$rc" "the v1.0.0 release commit is not on this branch: exits 1"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error::"
  assert_contains "$(cat "$out.log")" "v1.0.0" "…naming the release"
  git -C "$work" merge -q --no-ff --no-edit -m "Merge release/1.0" release/1.0
  commit_file "$work" b.txt b "feat: b"
  rc=0
  ( cd "$work" && DOC_TOOLS="$DOC_TOOLS_SCRIPT" run_step "$out" "$PRECHECK_SCRIPT" ) || rc=$?
  assert_eq "0|skip=false" "$rc|$(cat "$out")" "once the release branch is merged: exits 0"
  # Fix round 1: only the refusal (exit 3) is diagnosed as an unmerged
  # release; any other failure of the tool is reported as a failure.
  local stub
  stub=$(harness_mktemp_d stub)
  printf '#!/bin/sh\necho "stub: some other failure" >&2\nexit 1\n' > "$stub/dt1"
  printf '#!/bin/sh\necho "stub: refused" >&2\nexit 3\n' > "$stub/dt3"
  chmod +x "$stub/dt1" "$stub/dt3"
  rc=0
  ( cd "$work" && DOC_TOOLS="$stub/dt1" run_step "$out" "$PRECHECK_SCRIPT" ) || rc=$?
  assert_eq "1" "$rc" "fragments merge fails (exit 1): exits 1 …"
  assert_contains "$(cat "$out.log")" "fragments merge failed (exit 1" "…reporting the failure"
  assert_not_contains "$(cat "$out.log")" "earlier release" "…not as an unmerged release"
  rc=0
  ( cd "$work" && DOC_TOOLS="$stub/dt3" run_step "$out" "$PRECHECK_SCRIPT" ) || rc=$?
  assert_eq "1" "$rc" "fragments merge refuses (exit 3): exits 1 …"
  assert_contains "$(cat "$out.log")" "an earlier release has not reached this branch" "…naming the cause"
}

test_sentinel_check
test_write_context
test_resolve_auth
test_verify_fragment
test_release_precheck
test_release_precheck_needs_the_last_release_merged

# ============================================================================
# Workflow templates: YAML validity, structure, and wiring
# ============================================================================
echo
echo "=== workflow templates ==="

# Name of an available YAML parser, or empty if there is none.
#
# PyYAML is present on the ubuntu runner but NOT on the macOS one; Ruby's psych
# is stdlib and present on both runner images, so it is the fallback. The
# lookup runs with the caller's real HOME so a per-user PyYAML install is still
# found despite the harness's private HOME.
_yaml_parser() {
  if HOME="$_HARNESS_REAL_HOME" python3 -c 'import yaml' >/dev/null 2>&1; then
    echo python3
  elif command -v ruby >/dev/null 2>&1 && ruby -ryaml -e 'exit 0' >/dev/null 2>&1; then
    echo ruby
  fi
}
YAML_PARSER=$(_yaml_parser)

# No parser → a loud, counted SKIP locally. CI sets
# DOC_SP_REQUIRE_YAML_PARSER=1 (tests.yml), which turns the SKIP into a FAIL so
# a missing parser can never become a silent CI pass.
yaml_unavailable() {
  if [ -n "$YAML_PARSER" ]; then
    return 1
  fi
  if [ "${DOC_SP_REQUIRE_YAML_PARSER:-0}" = "1" ]; then
    TESTS_RUN=$((TESTS_RUN + 1))
    FAIL=$((FAIL + 1))
    # shellcheck disable=SC2059
    printf "${RED}  FAIL${NC}: %s — no YAML parser (need python3 with PyYAML, or ruby) and DOC_SP_REQUIRE_YAML_PARSER=1\n" "$1"
  else
    record_skip "$1 — no YAML parser (need python3 with PyYAML, or ruby)"
  fi
  return 0
}

# _yaml_parse <file> — prints the parser's own error on failure.
_yaml_parse() {
  case "$YAML_PARSER" in
    python3) HOME="$_HARNESS_REAL_HOME" python3 -c 'import sys,yaml; yaml.safe_load(open(sys.argv[1]))' "$1" 2>&1 ;;
    ruby)    ruby -ryaml -e 'YAML.load_file(ARGV[0])' "$1" 2>&1 ;;
    *)       echo "no YAML parser selected"; return 1 ;;
  esac
}

# _yaml_get <file> <dotted.key.path> — scalar as text, other values as JSON.
_yaml_get() {
  case "$YAML_PARSER" in
    python3) HOME="$_HARNESS_REAL_HOME" python3 -c '
import json, sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
for k in sys.argv[2].split("."):
    d = d[k]
print(d if isinstance(d, str) else json.dumps(d))' "$1" "$2" 2>&1 ;;
    ruby) ruby -ryaml -rjson -e '
d = YAML.load_file(ARGV[0])
ARGV[1].split(".").each { |k| d = d[k] }
puts(d.is_a?(String) ? d : d.to_json)' "$1" "$2" 2>&1 ;;
  esac
}

# _yaml_runs <file> — one JSON object per step with a run: key:
# {"job":…, "step":…, "run":…}
_yaml_runs() {
  case "$YAML_PARSER" in
    python3) HOME="$_HARNESS_REAL_HOME" python3 -c '
import json, sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
for job, spec in d["jobs"].items():
    for st in spec.get("steps", []):
        if "run" in st:
            print(json.dumps({"job": job, "step": st.get("name", ""), "run": st["run"]}))' "$1" 2>&1 ;;
    ruby) ruby -ryaml -rjson -e '
d = YAML.load_file(ARGV[0])
d["jobs"].each do |job, spec|
  (spec["steps"] || []).each do |st|
    puts({"job" => job, "step" => (st["name"] || ""), "run" => st["run"]}.to_json) if st.key?("run")
  end
end' "$1" 2>&1 ;;
  esac
}

test_workflow_yaml_placeholders() {
  echo "Test: installer substitutes __BASE_BRANCH__ + __VERSION__ + __MARKETPLACE_URL__ in all AI workflow templates"
  yaml_unavailable "workflow_yaml_placeholders" && return 0
  echo "  (YAML parser: $YAML_PARSER)"
  local tmp f name parse_err fail=0 detail=""
  tmp=$(harness_mktemp_d yaml)
  for f in "$TEMPLATE_DIR"/doc-*.yml; do
    name=$(basename "$f")
    sed -e 's/__BASE_BRANCH__/main/g' -e 's/__VERSION__/9.9.9/g' -e 's/__PLUGIN_COMMIT__/abc/g' -e 's/__CRON_SCHEDULE__/0 0 * * 0/g' -e 's/__CI_STRICT__/false/g' -e 's/__COVERAGE_STRICT__/0/g' \
      -e 's|__MARKETPLACE_URL__|https://git.example.com/acme/doc-superpowers.git|g' "$f" > "$tmp/$name"
    if grep -E '__BASE_BRANCH__|__VERSION__|__CRON_SCHEDULE__|__CI_STRICT__|__COVERAGE_STRICT__|__MARKETPLACE_URL__|__PLUGIN_COMMIT__' "$tmp/$name" >/dev/null; then
      detail="${detail}    $name still contains an unsubstituted placeholder"$'\n'
      fail=1
    fi
    if ! parse_err=$(_yaml_parse "$tmp/$name"); then
      detail="${detail}    $name does not parse as YAML after substitution: $parse_err"$'\n'
      fail=1
    fi
  done
  [ "$fail" -eq 0 ] || printf '%s' "$detail"
  assert_eq "0" "$fail" "workflow_yaml_placeholders (every template substitutes and parses)"
}

test_workflow_structure_guards() {
  echo "Test: template structure guards that no run: body can express"
  yaml_unavailable "workflow_structure_guards" && return 0
  # Cancelling an in-flight run between `git commit` and `git push` leaves an
  # orphan local commit (see the template comment); must stay false.
  assert_eq "false" "$(_yaml_get "$TEMPLATE_DIR/doc-pr-release.yml" concurrency.cancel-in-progress)" \
    "doc-pr-release.yml: concurrency.cancel-in-progress is false"
  # The job-level guard stops the bot's own release-notes commit from
  # re-running the release job — by its exact subject: a `contains` over the
  # whole message also skipped a release branch cut at a squash commit that
  # merely lists the bot's sync commits (I-9).
  local rif
  rif=$(_yaml_get "$TEMPLATE_DIR/doc-release.yml" jobs.release-notes.if)
  assert_contains "$rif" "!startsWith(github.event.head_commit.message, '[doc-superpowers] draft release notes')" \
    "doc-release.yml: release-notes job skips the bot's own release-notes commit"
  assert_not_contains "$rif" "contains(" "doc-release.yml: …and only that commit (no substring match)"
}

test_workflow_helper_wiring() {
  echo "Test: every run: step of every template is one shipped helper call (no untested inline body)"
  yaml_unavailable "workflow_helper_wiring" && return 0
  local tpl name line step run cmd dir bad=""
  for tpl in "$TEMPLATE_DIR"/doc-*.yml; do
    name=$(basename "$tpl")
    while IFS= read -r line; do
      step=$(jq -r '.step' <<<"$line")
      run=$(jq -r '.run' <<<"$line")
      cmd=${run%%[[:space:]]*}
      # prepare-agent.sh's pre-agent snapshot of a step script runs as
      # "$RUNNER_TEMP"/doc-superpowers-steps/<name>.sh.
      case "$cmd" in
        '"$RUNNER_TEMP"/doc-superpowers-steps/'*.sh) cmd=".github/scripts/${cmd#'"$RUNNER_TEMP"/'}" ;;
      esac
      case "$cmd" in
        .github/scripts/*/*.sh)
          dir=${cmd#.github/scripts/}
          [ -x "$TEMPLATE_DIR/$dir" ] || bad="${bad}    $name / $step: $cmd has no executable source at scripts/hooks/ci/$dir"$'\n'
          case "$run" in
            *$'\n'?* | *'&&'* | *';'* | *'|'*) bad="${bad}    $name / $step: more than one command around the helper call"$'\n' ;;
          esac
          ;;
        *)
          # One sanctioned inline step: the pre-checkout resolver (tested
          # below straight from the template).
          case "$name / $step" in
            "doc-pr-release.yml / Resolve PR number and head ref") ;;
            *) bad="${bad}    $name / $step: inline run: body (extract it into a tested helper)"$'\n' ;;
          esac
          ;;
      esac
    done < <(_yaml_runs "$tpl")
  done
  [ -z "$bad" ] || printf '%s' "$bad"
  assert_eq "" "$bad" "every template's run: steps resolve to shipped helpers"
}

test_resolve_pr_inline_step() {
  echo "Test: doc-pr-release.yml 'Resolve PR number and head ref' (inline; runs before checkout)"
  yaml_unavailable "resolve_pr_inline_step" && return 0
  local dir body out rc shim
  dir=$(harness_mktemp_d resolve-pr)
  body="$dir/step.sh"
  _yaml_runs "$TEMPLATE_DIR/doc-pr-release.yml" \
    | jq -r 'select(.step == "Resolve PR number and head ref") | .run' > "$body"
  assert_contains "$(cat "$body")" 'echo "number=${number}" >> "$GITHUB_OUTPUT"' "inline body extracted from the template"
  out="$dir/gh-output"
  shim=$(gh_shim '{"headRefName": "feat/from-gh"}')
  # gh --jq is applied by the real gh; the shim answers with its result:
  # "<isCrossRepository> <headRefName>".
  printf '#!/usr/bin/env bash\necho "false feat/from-gh"\n' > "$shim/gh"

  rc=0
  PR_FROM_EVENT=5 PR_FROM_INPUT= HEAD_REF_FROM_EVENT=feat/ev run_step "$out" "$BASH_BIN" -e "$body" || rc=$?
  assert_eq "0" "$rc" "pull_request event → exits 0"
  assert_eq $'number=5\nhead_ref=feat/ev' "$(cat "$out")" "pull_request event → number + head ref from the event"

  rc=0
  PR_FROM_EVENT=5 PR_FROM_INPUT=9 HEAD_REF_FROM_EVENT=feat/ev run_step "$out" "$BASH_BIN" -e "$body" || rc=$?
  assert_eq $'number=5\nhead_ref=feat/ev' "$(cat "$out")" "event number wins over a dispatch input"

  rc=0
  PATH="$shim:$PATH" GITHUB_REPOSITORY=o/r PR_FROM_EVENT= PR_FROM_INPUT=7 HEAD_REF_FROM_EVENT= \
    run_step "$out" "$BASH_BIN" -e "$body" || rc=$?
  assert_eq "0" "$rc" "workflow_dispatch → exits 0"
  assert_eq $'number=7\nhead_ref=feat/from-gh' "$(cat "$out")" "workflow_dispatch → input number, head ref via gh"

  rc=0
  PR_FROM_EVENT= PR_FROM_INPUT= HEAD_REF_FROM_EVENT= run_step "$out" "$BASH_BIN" -e "$body" || rc=$?
  assert_eq "1" "$rc" "no PR number → exits 1"
  assert_contains "$(cat "$out.log")" "Could not determine PR number" "no PR number → explains"

  printf '#!/usr/bin/env bash\necho\n' > "$shim/gh"
  rc=0
  PATH="$shim:$PATH" GITHUB_REPOSITORY=o/r PR_FROM_EVENT= PR_FROM_INPUT=7 HEAD_REF_FROM_EVENT= \
    run_step "$out" "$BASH_BIN" -e "$body" || rc=$?
  assert_eq "1" "$rc" "gh resolves no head ref → exits 1"
  assert_contains "$(cat "$out.log")" "Could not resolve head ref for PR #7" "empty head ref → explains"

  # FW S-M3: a fork's PR number (workflow_dispatch): its branch name would
  # check out and push to this repository's unrelated same-named branch.
  printf '#!/usr/bin/env bash\necho "true main"\n' > "$shim/gh"
  rc=0
  PATH="$shim:$PATH" GITHUB_REPOSITORY=o/r PR_FROM_EVENT= PR_FROM_INPUT=8 HEAD_REF_FROM_EVENT= \
    run_step "$out" "$BASH_BIN" -e "$body" || rc=$?
  assert_eq "1" "$rc" "workflow_dispatch with a fork's PR → exits 1"
  assert_contains "$(cat "$out.log")" "comes from a fork" "…saying why"
  assert_not_contains "$(cat "$out")" "head_ref=" "…and resolves no head ref"
  assert_contains "$(cat "$body")" "isCrossRepository" "the step asks gh whether the PR is cross-repository"
}

test_workflow_yaml_placeholders
test_workflow_structure_guards
test_workflow_helper_wiring
test_resolve_pr_inline_step

# ============================================================================
# CI templates as the installer renders them (I-8)
# ============================================================================
echo
echo "=== CI templates as installed (I-8) ==="

INSTALLER="$REPO_ROOT/scripts/hooks/install.sh"
# A PATH whose `bash` is $BASH_BIN: the installed helpers and the vendored
# doc-tools.sh start `bash` by name (#!/usr/bin/env bash).
_BASH_PATH_DIR=$(harness_mktemp_d bashpath)
ln -s "$(type -P "$BASH_BIN" || printf '%s' "$BASH_BIN")" "$_BASH_PATH_DIR/bash"
BASH_PATH="$_BASH_PATH_DIR:$PATH"

# installed_repo <install args…>: new_repo with the installer run in it;
# echoes its path. Returns 1 (the installer's output on stderr) on failure.
installed_repo() {
  local dir log rc=0
  dir=$(new_repo)
  log=$(harness_mktemp install-log)
  ( cd "$dir" && PATH="$BASH_PATH" "$BASH_BIN" "$INSTALLER" install "$@" ) > "$log" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    { echo "  installed_repo: install $* exited $rc:"; sed 's/^/    /' "$log"; } >&2
    return 1
  fi
  printf '%s' "$dir"
}

# _yaml_json <file> — the whole document as JSON. YAML 1.1 reads the `on:`
# key as `true`, so triggers are (.on // .true).
_yaml_json() {
  case "$YAML_PARSER" in
    python3) HOME="$_HARNESS_REAL_HOME" python3 -c 'import json, sys, yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1]))))' "$1" ;;
    ruby) ruby -ryaml -rjson -e 'puts YAML.load_file(ARGV[0]).to_json' "$1" ;;
  esac
}

AI_WORKFLOWS="doc-audit-update doc-review-pr doc-release doc-spec-verify doc-pr-full-cycle doc-pr-release"
# The action and its base-action, which the push-triggered workflows use.
AI_USES="anthropics/claude-code-action"
ALL_REPO=$(installed_repo --all --workflows=all) || ALL_REPO=""
# --workflows=all skips doc-ledger-publish on a host without
# docs/ledger/config.json (final review OPS-I2), and never installs
# doc-index-resolve (design 2026-11-17 R2); named, they install: every
# template is then on disk.
if [ -n "$ALL_REPO" ]; then
  ( cd "$ALL_REPO" && PATH="$BASH_PATH" "$BASH_BIN" "$INSTALLER" install --ci --workflows=doc-ledger-publish,doc-index-resolve ) > /dev/null 2>&1 || ALL_REPO=""
fi

# _need_all_repo <label>: a FAIL, and 1, when the install --all fixture failed.
_need_all_repo() {
  [ -n "$ALL_REPO" ] && return 0
  assert_true "$1: install --all --workflows=all succeeded" false
  return 1
}

# The claude-code-action steps of <workflow file>, one JSON object per line:
# {wf, job, step, if, with}.
_ai_steps() {
  _yaml_json "$1" | jq -c --arg wf "$(basename "$1" .yml)" --arg u "$AI_USES" '
    .jobs | to_entries[] | .key as $job | .value.steps[]?
    | select((.uses // "") | startswith($u))
    | {wf: $wf, job: $job, step: (.name // ""), if: (.if // ""), with: (.with // {})}'
}

# jq: the entries of claude_args' --allowedTools "<csv>" ([] when absent).
# shellcheck disable=SC2016  # jq program
_JQ_TOOLS='def tools: (.with.claude_args // "") | [capture("--allowedTools[ =]\"(?<t>[^\"]*)\"").t] | (.[0] // "")
  | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != ""));'

test_i8_writers_check_out_the_branch() {
  echo "Test: every template that commits to a branch checks out the branch (a queued run starts from its tip), not the event commit"
  yaml_unavailable "i8_writers_check_out_the_branch" && return 0
  _need_all_repo "i8_writers_check_out_the_branch" || return 0
  local wf ref
  for wf in doc-audit-update doc-pr-full-cycle doc-pr-release; do
    ref=$(_yaml_json "$ALL_REPO/.github/workflows/$wf.yml" | jq -r \
      '[.jobs[].steps[]? | select((.uses // "") | startswith("actions/checkout@")) | .with.ref // ""] | first // ""')
    case "$ref" in
      *github.ref_name* | *github.head_ref* | *steps.pr.outputs.head_ref*)
        assert_true "$wf: checkout ref is the branch ($ref)" true ;;
      *) assert_true "$wf: checkout ref is the branch (got '$ref')" false ;;
    esac
  done
}

test_i8_installed_no_placeholder() {
  echo "Test: install --all --workflows=all — no __PLACEHOLDER__ survives in a workflow or a shipped helper"
  _need_all_repo "i8_installed_no_placeholder" || return 0
  local hits
  hits=$(grep -rlE '__[A-Z][A-Z0-9_]*__' "$ALL_REPO/.github/workflows" "$ALL_REPO/.github/scripts/doc-superpowers-steps" \
    "$ALL_REPO/.github/scripts/doc-pr-release" 2>/dev/null || true)
  assert_eq "" "$hits" "no placeholder in the installed workflows or helpers"
}

test_i8_ai_steps_runnable_and_scoped() {
  echo "Test: every installed AI step passes github_token, the pinned plugin, a scoped --allowedTools and --max-turns (GH #5)"
  yaml_unavailable "i8_ai_steps_runnable_and_scoped" && return 0
  _need_all_repo "i8_ai_steps_runnable_and_scoped" || return 0
  local wf line out bad="" n=0
  for wf in $AI_WORKFLOWS; do
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      n=$((n + 1))
      # shellcheck disable=SC2016  # jq program
      out=$(jq -r "$_JQ_TOOLS"'
        "\(.wf) / \(.job) / \(.step)" as $id
        | ( (if (.wf != "doc-audit-update" and .wf != "doc-release") and .with.github_token != "${{ github.token }}" then "github_token is not ${{ github.token }}" else empty end),
            (if ((.with.plugins // "") | split("\n") | map(gsub("^\\s+|\\s+$"; "")) | any(. == "doc-superpowers@doc-superpowers")) | not
             then "plugins does not install doc-superpowers@doc-superpowers" else empty end),
            (if ((.with.plugin_marketplaces // "") | test("^\\$\\{\\{ *steps\\.[A-Za-z0-9_-]+\\.outputs\\.marketplace *\\}\\}$")) | not
             then "plugin_marketplaces is not the pinned checkout (steps.<id>.outputs.marketplace)" else empty end),
            (if ((.with.claude_args // "") | test("--max-turns[ =][0-9]+")) | not then "claude_args has no --max-turns" else empty end),
            (if (tools | length) == 0 then "claude_args has no --allowedTools \"…\" list" else empty end),
            (tools[] | select(. == "Bash" or . == "*" or test("^Bash\\((\\*|:\\*)?\\)$") or test("git (commit|push)") or test("commit-and-push"))
             | "unscoped or committing tool: \(.)")
          ) | "    \($id): \(.)"' <<<"$line")
      [ -z "$out" ] || bad="$bad$out"$'\n'
    done < <(_ai_steps "$ALL_REPO/.github/workflows/$wf.yml")
  done
  [ -z "$bad" ] || printf '%s' "$bad"
  assert_eq "" "$bad" "AI steps can run (token, pinned plugin) and are least-privilege (scoped tools, turn cap)"
  assert_eq "7" "$n" "7 AI steps checked (6 templates; doc-review-pr has a PR job and a comment job)"
  assert_eq "" "$(grep -l 'id-token' "$ALL_REPO"/.github/workflows/*.yml || true)" "no workflow asks for id-token (GH #5 is fixed with github_token)"
  # One grep per file: a spaced $ALL_REPO must not word-split into the file list.
  local unpinned=""
  for wf in $AI_WORKFLOWS; do
    grep -q 'DOC_SUPERPOWERS_VERSION: "v' "$ALL_REPO/.github/workflows/$wf.yml" 2>/dev/null || unpinned="$unpinned $wf"
  done
  assert_eq "" "$unpinned" "every AI workflow carries the installed version its plugin step pins"
}

test_i8_every_job_has_a_timeout() {
  echo "Test: every job of every installed workflow has timeout-minutes"
  yaml_unavailable "i8_every_job_has_a_timeout" && return 0
  _need_all_repo "i8_every_job_has_a_timeout" || return 0
  local f out bad="" n=0
  for f in "$ALL_REPO"/.github/workflows/doc-*.yml; do
    n=$((n + 1))
    out=$(_yaml_json "$f" | jq -r --arg wf "$(basename "$f")" \
      '.jobs | to_entries[] | select((.value["timeout-minutes"] | type) != "number") | "    \($wf) / \(.key)"')
    [ -z "$out" ] || bad="$bad$out"$'\n'
  done
  [ -z "$bad" ] || printf '%s' "$bad"
  assert_eq "" "$bad" "no job without timeout-minutes"
  assert_eq "11" "$n" "11 installed workflows checked"
}

test_i8_pins_carry_exact_versions() {
  echo "Test: every uses: is a SHA pin with its exact version comment"
  _need_all_repo "i8_pins_carry_exact_versions" || return 0
  local f l bad=""
  for f in "$ALL_REPO"/.github/workflows/doc-*.yml; do
    while IFS= read -r l; do
      case "$l" in
        *"uses: actions/checkout@34e114876b0b11c390a56381ad16ebd13914f8d5 # v4.3.1") ;;
        *"uses: actions/github-script@f28e40c7f34bde8b3046d885e986cb6290c5673b # v7.1.0") ;;
        *"uses: anthropics/claude-code-action@1eddb334cfa79fdb21ecbe2180ca1a016e8e7d47 # v1.0.88") ;;
        *"uses: anthropics/claude-code-action/base-action@1eddb334cfa79fdb21ecbe2180ca1a016e8e7d47 # v1.0.88") ;;
        *) bad="${bad}    $(basename "$f"):$l"$'\n' ;;
      esac
    done < <(grep -E '^[[:space:]]*(-[[:space:]]+)?uses:' "$f")
  done
  [ -z "$bad" ] || printf '%s' "$bad"
  assert_eq "" "$bad" "checkout # v4.3.1, github-script # v7.1.0, claude-code-action # v1.0.88"
}

test_i8_freshness_workflows_read_the_report_file() {
  echo "Test: the freshness workflows pass only scalars through step outputs; github-script reads the report from a file"
  yaml_unavailable "i8_freshness_workflows_read_the_report_file" && return 0
  _need_all_repo "i8_freshness_workflows_read_the_report_file" || return 0
  local wf json envs scripts runs
  for wf in doc-freshness-pr doc-freshness-schedule; do
    json=$(_yaml_json "$ALL_REPO/.github/workflows/$wf.yml")
    envs=$(jq -r '[.jobs[].steps[] | (.env // {}) | to_entries[] | .value | tostring] | join("\n")' <<<"$json")
    assert_not_contains "$envs" "outputs.result" "$wf: no step reads an index-sized outputs.result"
    assert_not_contains "$envs" "outputs.files" "$wf: no step reads a PR-sized outputs.files"
    scripts=$(jq -r '[.jobs[].steps[] | select((.uses // "") | startswith("actions/github-script@")) | .with.script] | join("\n")' <<<"$json")
    assert_contains "$scripts" "fs.readFileSync(process.env.REPORT" "$wf: github-script reads the report file"
    assert_contains "$scripts" "github.paginate(" "$wf: github-script reads every page"
    assert_contains "$scripts" "github-actions[bot]" "$wf: github-script only touches the bot's own comment/issue"
    runs=$(jq -r '[.jobs[].steps[] | .run // empty] | join("\n")' <<<"$json")
    assert_contains "$runs" ".github/scripts/doc-superpowers-steps/freshness-check.sh" "$wf: the check is the tested helper"
    assert_not_contains "$runs" "GITHUB_OUTPUT" "$wf: no inline body writes step outputs"
  done
  json=$(_yaml_json "$ALL_REPO/.github/workflows/doc-freshness-pr.yml")
  local cif
  cif=$(jq -r '.jobs[].steps[] | select((.uses // "") | startswith("actions/github-script@")) | .if' <<<"$json")
  assert_contains "$cif" "!cancelled()" "doc-freshness-pr: the comment is upserted even when STRICT failed the check step"
  assert_contains "$cif" "github.event.pull_request.head.repo.full_name == github.repository" \
    "doc-freshness-pr: no comment attempt on a fork PR (read-only token)"
  assert_contains "$(jq -r '[.jobs[].steps[] | .with.script // empty] | join("\n")' <<<"$json")" "doc-superpowers:freshness-report" \
    "doc-freshness-pr: the comment is found by its hidden marker"
}

test_i8_schedule_closes_only_after_a_good_check() {
  echo "Test: doc-freshness-schedule creates/closes the issue only after a successful check"
  yaml_unavailable "i8_schedule_closes_only_after_a_good_check" && return 0
  _need_all_repo "i8_schedule_closes_only_after_a_good_check" || return 0
  local json close_if create_if
  json=$(_yaml_json "$ALL_REPO/.github/workflows/doc-freshness-schedule.yml")
  close_if=$(jq -r '.jobs[].steps[] | select(.name == "Close issue if all clear") | .if' <<<"$json")
  create_if=$(jq -r '.jobs[].steps[] | select(.name == "Create or update issue") | .if' <<<"$json")
  assert_contains "$close_if" "steps.freshness.outputs.status == 'ok'" "close: gated on a successful check"
  assert_contains "$close_if" "steps.freshness.outputs.count == '0'" "close: …and nothing stale or missing"
  assert_contains "$create_if" "steps.freshness.outputs.status == 'ok'" "create/update: gated on a successful check"
}

test_i8_review_pr_split() {
  echo "Test: doc-review-pr — a fixed-prompt pull_request job and a tag-mode job for @claude PR comments"
  yaml_unavailable "i8_review_pr_split" && return 0
  _need_all_repo "i8_review_pr_split" || return 0
  local json
  json=$(_yaml_json "$ALL_REPO/.github/workflows/doc-review-pr.yml")
  assert_eq "1" "$(jq --arg c "github.event_name == 'pull_request'" --arg u "$AI_USES" \
    '[.jobs[] | select((.if // "") | contains($c)) | .steps[]? | select((.uses // "") | startswith($u)) | select((.with.prompt // "") != "")] | length' <<<"$json")" \
    "one job, gated on pull_request events, runs a fixed prompt"
  assert_eq "1" "$(jq --arg at "'@claude'" --arg u "$AI_USES" \
    '[.jobs[] | select((.if // "") | contains("github.event.issue.pull_request") and contains($at))
      | .steps[]? | select((.uses // "") | startswith($u)) | select(.with | has("prompt") | not)] | length' <<<"$json")" \
    "one job, gated on a PR comment mentioning @claude, runs tag mode (no prompt:)"
  assert_eq "true" "$(jq '(.on // .true) | has("issue_comment")' <<<"$json")" "issue_comment still triggers it"
}

test_i8_same_repo_guard() {
  echo "Test: every PR-triggered AI job runs only for same-repository PRs"
  yaml_unavailable "i8_same_repo_guard" && return 0
  _need_all_repo "i8_same_repo_guard" || return 0
  local wf out bad=""
  for wf in doc-review-pr doc-spec-verify doc-pr-full-cycle doc-pr-release; do
    out=$(_yaml_json "$ALL_REPO/.github/workflows/$wf.yml" | jq -r --arg wf "$wf" --arg u "$AI_USES" \
      --arg g "github.event.pull_request.head.repo.full_name == github.repository" --arg sr "same_repo == 'true'" '
      .jobs | to_entries[] | .key as $job | .value as $j
      | select([$j.steps[]? | (.uses // "") | startswith($u)] | any)
      | if (($j.if // "") | contains("github.event.issue.pull_request")) then
          if ([$j.steps[] | (.run // "") | startswith(".github/scripts/doc-superpowers-steps/pr-guard.sh")] | any)
             and ([$j.steps[] | select((.uses // "") | startswith($u)) | (.if // "") | contains($sr)] | all)
          then empty else "    \($wf) / \($job): comment job without the pr-guard.sh same-repository check" end
        elif (($j.if // "") | contains($g)) then empty
        else "    \($wf) / \($job): no same-repository guard in the job if:" end')
    [ -z "$out" ] || bad="$bad$out"$'\n'
  done
  [ -z "$bad" ] || printf '%s' "$bad"
  assert_eq "" "$bad" "fork PRs never reach an AI step (no secrets, no push)"
}

test_i8_one_write_group_per_branch() {
  echo "Test: the templates that commit to a branch share one non-cancelling concurrency group per branch"
  yaml_unavailable "i8_one_write_group_per_branch" && return 0
  _need_all_repo "i8_one_write_group_per_branch" || return 0
  local wf json g groups=""
  for wf in doc-audit-update doc-pr-full-cycle doc-pr-release; do
    json=$(_yaml_json "$ALL_REPO/.github/workflows/$wf.yml")
    g=$(jq -r '.concurrency.group // ""' <<<"$json")
    assert_eq "false" "$(jq -r '.concurrency["cancel-in-progress"] | tostring' <<<"$json")" "$wf: cancel-in-progress false"
    assert_contains "$g" "doc-superpowers-write-" "$wf: the shared write group ($g)"
    assert_eq "max" "$(jq -r '.concurrency.queue // ""' <<<"$json")" \
      "$wf: queue: max (pending runs of the three wait in order instead of cancelling each other)"
    assert_true "$wf: a comment tells GHES users without concurrency queue support to drop the key" \
      grep -qE '^[[:space:]]*#.*(GHES|GitHub Enterprise Server).*queue' "$ALL_REPO/.github/workflows/$wf.yml"
    groups="$groups$g"$'\n'
  done
  assert_eq "1" "$(printf '%s' "$groups" | sort -u | grep -c .)" "one group expression for all three"
}

test_i8_no_code_path_filters() {
  echo "Test: no AI template hard-codes code paths; the doc-scoped ones gate in the job on check-freshness --code-refs-from"
  yaml_unavailable "i8_no_code_path_filters" && return 0
  _need_all_repo "i8_no_code_path_filters" || return 0
  local wf json out bad=""
  for wf in $AI_WORKFLOWS; do
    json=$(_yaml_json "$ALL_REPO/.github/workflows/$wf.yml")
    assert_eq "[]" "$(jq -c '[(.on // .true) | .. | objects | select(has("paths")) | .paths] | add // []' <<<"$json")" "$wf: no paths: trigger filter"
    assert_eq "[]" "$(jq -c '[(.on // .true) | .. | objects | select(has("paths-ignore")) | .["paths-ignore"][]] | map(select(startswith("RELEASE-NOTES") | not))' <<<"$json")" \
      "$wf: paths-ignore names only the release-notes files"
  done
  for wf in doc-audit-update doc-review-pr doc-spec-verify doc-pr-full-cycle; do
    out=$(_yaml_json "$ALL_REPO/.github/workflows/$wf.yml" | jq -r --arg wf "$wf" --arg u "$AI_USES" '
      .jobs | to_entries[]
      | select((.value.if // "") | contains("github.event.issue.pull_request") | not)
      | .key as $job | .value.steps as $s
      | ([$s | to_entries[] | select((.value.uses // "") | startswith($u)) | .key] | first) as $ai
      | select($ai != null)
      | ([$s | to_entries[] | select((.value.run // "") | startswith(".github/scripts/doc-superpowers-steps/freshness-check.sh scope")) | .key] | first) as $sc
      | if $sc == null or $sc > $ai then "    \($wf) / \($job): no freshness-check.sh scope step before the AI step"
        elif (($s[$ai].if // "") | contains("steps.\($s[$sc].id).outputs.")) | not then "    \($wf) / \($job): the AI step is not gated on the scope step"
        else empty end')
    [ -z "$out" ] || bad="$bad$out"$'\n'
  done
  [ -z "$bad" ] || printf '%s' "$bad"
  assert_eq "" "$bad" "the doc-scoped AI jobs run only when the change touches an indexed doc or its code"
}

# How a template runs prepare-agent.sh's pre-agent snapshot of the checker
# (the agent can edit the checkout's copy; it runs before the commit step).
CHECKER_RUN='"$RUNNER_TEMP"/doc-superpowers-steps/commit-changes.sh'

test_i8_commit_is_a_deterministic_step() {
  echo "Test: the writing templates commit in a deterministic step after the agent that asserts the diff paths"
  yaml_unavailable "i8_commit_is_a_deterministic_step" && return 0
  _need_all_repo "i8_commit_is_a_deterministic_step" || return 0
  local wf out bad=""
  for wf in doc-audit-update doc-pr-full-cycle doc-release; do
    out=$(_yaml_json "$ALL_REPO/.github/workflows/$wf.yml" | jq -r --arg wf "$wf" --arg u "$AI_USES" --arg cc "$CHECKER_RUN" '
      .jobs | to_entries[] | .key as $job | .value.steps as $s
      | ([$s | to_entries[] | select((.value.uses // "") | startswith($u)) | .key] | first) as $ai
      | select($ai != null)
      | ([$s | to_entries[] | select((.value.run // "") | startswith(".github/scripts/doc-superpowers-steps/prepare-agent.sh")) | .key] | first) as $prep
      | ([$s | to_entries[] | select(.key > $ai) | .value.run // ""
          | select(startswith($cc + " ")) | select(contains("--check-only") | not)] | length) as $n
      | if $n != 1 then "    \($wf) / \($job): \($n) snapshot commit-changes.sh step(s) after the AI step (want 1)"
        elif $prep == null or $prep > $ai then "    \($wf) / \($job): no prepare-agent.sh (the checker snapshot) before the AI step"
        else empty end')
    [ -z "$out" ] || bad="$bad$out"$'\n'
  done
  out=$(_yaml_json "$ALL_REPO/.github/workflows/doc-pr-release.yml" | jq -r --arg u "$AI_USES" --arg cc "$CHECKER_RUN" '
    .jobs | to_entries[] | .key as $job | .value.steps as $s
    | ([$s | to_entries[] | select((.value.uses // "") | startswith($u)) | .key] | first) as $ai
    | select($ai != null)
    | ([$s | to_entries[] | select((.value.run // "") | startswith($cc + " --check-only")) | .key] | first) as $chk
    | ([$s | to_entries[] | select((.value.run // "") | startswith(".github/scripts/doc-pr-release/commit-and-push.sh")) | .key] | first) as $cp
    | ([$s | to_entries[] | select((.value.run // "") | startswith(".github/scripts/doc-superpowers-steps/prepare-agent.sh")) | .key] | first) as $prep
    | if $chk == null or $cp == null or $chk < $ai or $cp < $chk then "    doc-pr-release / \($job): want the AI step, then the snapshot commit-changes.sh --check-only, then commit-and-push.sh"
      elif $prep == null or $prep > $chk then "    doc-pr-release / \($job): prepare-agent.sh (the checker snapshot) does not run before the --check-only step"
      elif (($s[$ai].with.prompt // "") | contains("commit-and-push.sh")) then "    doc-pr-release / \($job): the prompt still has the agent run commit-and-push.sh"
      elif ($s[$cp].env // {}) as $e | ($e.GIT_CONFIG_COUNT != "2" or $e.GIT_CONFIG_KEY_0 != "core.hooksPath" or $e.GIT_CONFIG_VALUE_0 != "/dev/null"
            or $e.GIT_CONFIG_KEY_1 != "core.fsmonitor" or $e.GIT_CONFIG_VALUE_1 != "false")
        then "    doc-pr-release / \($job): commit-and-push.sh runs git with the hooks and fsmonitor the agent could have planted"
      else empty end')
  [ -z "$out" ] || bad="$bad$out"$'\n'
  [ -z "$bad" ] || printf '%s' "$bad"
  assert_eq "" "$bad" "no agent commits or pushes; a checked step does"
}

test_i8_installed_no_placeholder
test_i8_writers_check_out_the_branch
test_i8_ai_steps_runnable_and_scoped
test_i8_every_job_has_a_timeout
test_i8_pins_carry_exact_versions
test_i8_freshness_workflows_read_the_report_file
test_i8_schedule_closes_only_after_a_good_check
test_i8_review_pr_split
test_i8_same_repo_guard
test_i8_one_write_group_per_branch
test_i8_no_code_path_filters
test_i8_commit_is_a_deterministic_step

# ============================================================================
# I-8 step helpers, run as a workflow step runs them
# ============================================================================
echo
echo "=== I-8 step helpers ==="

# run_installed <repo> <out> [VAR=value…] -- <script> [args…]: run <script>
# the way a workflow step does: cwd the checkout, `bash` on PATH is
# $BASH_BIN, a fresh $GITHUB_OUTPUT (<out>) and $RUNNER_TEMP (<out>.tmp);
# stdout+stderr land in <out>.log. Returns the step's exit code.
run_installed() {
  local repo="$1" out="$2" envs=() rc=0
  shift 2
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    envs+=("$1")
    shift
  done
  [ "$#" -gt 0 ] && shift
  : > "$out"
  rm -rf "$out.tmp"
  mkdir -p "$out.tmp"
  ( cd "$repo" && env PATH="$BASH_PATH" GITHUB_OUTPUT="$out" RUNNER_TEMP="$out.tmp" ${envs[@]+"${envs[@]}"} "$BASH_BIN" "$@" ) \
    > "$out.log" 2>&1 || rc=$?
  return "$rc"
}

# _out <GITHUB_OUTPUT file> <key>: the last value written for <key>.
_out() {
  sed -n "s/^$2=//p" "$1" | tail -n 1
}

# The lines of a step-output file that are not one key=value line: a heredoc
# (key<<EOF), anything else that is not key=, or a value too big to be a scalar.
# A value may hold spaces — $RUNNER_TEMP, and so a report path, can.
_out_bad_lines() {
  awk '!/^[a-z_]+=/ || length($0) > 4096' "$1"
}

FRESHNESS=.github/scripts/doc-superpowers-steps/freshness-check.sh

# freshness_repo: the CI tier installed; docs/a.md cites src/, docs/b.md
# cites lib/, both verified at the base commit; the head commit changes
# src/a.js and deletes docs/b.md (its index entry left behind). Echoes the
# path; the two SHAs are in .git/fx-base and .git/fx-head.
freshness_repo() {
  local dir
  dir=$(installed_repo --ci) || return 1
  (
    cd "$dir" || exit 1
    mkdir -p docs src lib
    echo a > src/a.js
    echo b > lib/b.js
    echo '# A' > docs/a.md
    echo '# B' > docs/b.md
    git add -A && git commit -q -m "base files"
    printf 'docs/a.md:src/:arch\ndocs/b.md:lib/:arch\n' | PATH="$BASH_PATH" .github/scripts/doc-tools.sh build-index >/dev/null 2>&1
    PATH="$BASH_PATH" .github/scripts/doc-tools.sh update-index docs/a.md docs/b.md >/dev/null 2>&1
    git add -A && git commit -q -m "base"
    git rev-parse HEAD > .git/fx-base
    echo a2 > src/a.js
    git rm -q docs/b.md
    git commit -q -a -m "head"
    git rev-parse HEAD > .git/fx-head
  ) || return 1
  printf '%s' "$dir"
}

test_i8_freshness_gate() {
  echo "Test: freshness-check.sh gate — stale AND missing counted for the PR's changes; a tool failure is never '0 stale'"
  local repo out rng rc report
  repo=$(freshness_repo) || { assert_true "freshness fixture" false; return 0; }
  out="$(harness_mktemp_d step)/out"
  rng="$(cat "$repo/.git/fx-base")...$(cat "$repo/.git/fx-head")"

  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_STRICT=0 -- "$FRESHNESS" gate || rc=$?
  assert_eq "0" "$rc" "not STRICT: exits 0"
  assert_eq "ok|1|1|2" "$(_out "$out" status)|$(_out "$out" stale)|$(_out "$out" missing)|$(_out "$out" count)" \
    "status ok; the stale doc (its code changed) and the missing one (deleted by the change) both count"
  report=$(_out "$out" report)
  assert_eq "docs/a.md=stale docs/b.md=missing" \
    "$(jq -r '[.docs | to_entries[] | "\(.key)=\(.value.status)"] | join(" ")' "$report" 2>/dev/null)" \
    "the report file holds exactly the stale and missing docs"
  assert_eq "$out.tmp/freshness.json" "$(ls "$out.tmp/freshness.json" 2>/dev/null)" "the raw result is \$RUNNER_TEMP/freshness.json"
  assert_eq "" "$(_out_bad_lines "$out")" "every step output is one key=value line (no heredoc, nothing index-sized)"

  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_STRICT=1 -- "$FRESHNESS" gate || rc=$?
  assert_eq "1" "$rc" "STRICT: 2 docs out of date fail the step"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error:: annotation"
  assert_eq "ok|2" "$(_out "$out" status)|$(_out "$out" count)" "…after writing the outputs (the PR comment still runs)"

  rc=0
  run_installed "$repo" "$out" RANGE="$(cat "$repo/.git/fx-base")...$(cat "$repo/.git/fx-base")" DOC_SUPERPOWERS_STRICT=1 -- "$FRESHNESS" gate || rc=$?
  assert_eq "0|ok|0" "$rc|$(_out "$out" status)|$(_out "$out" count)" "STRICT, a change that touches no indexed doc or code: passes with count 0"

  echo '{broken' > "$repo/docs/.doc-index.json"
  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_STRICT=0 -- "$FRESHNESS" gate || rc=$?
  assert_eq "0" "$rc" "tool failure, not STRICT: exits 0 …"
  assert_contains "$(cat "$out.log")" "::warning::" "…with a ::warning::"
  assert_eq "failed|" "$(_out "$out" status)|$(_out "$out" count)" "…status failed and NO count (never '0 stale')"
  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_STRICT=1 -- "$FRESHNESS" gate || rc=$?
  assert_eq "1" "$rc" "tool failure, STRICT: exits 1 …"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error::"
  assert_eq "failed|" "$(_out "$out" status)|$(_out "$out" count)" "…status failed, no count"
  git -C "$repo" checkout -q -- docs/.doc-index.json

  mv "$repo/.github/scripts/doc-tools.sh" "$repo/.github/scripts/doc-tools.sh.off"
  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_STRICT=1 -- "$FRESHNESS" gate || rc=$?
  assert_eq "1|failed" "$rc|$(_out "$out" status)" "STRICT, the vendored doc-tools.sh missing: a failure, not a pass"
  mv "$repo/.github/scripts/doc-tools.sh.off" "$repo/.github/scripts/doc-tools.sh"

  ( cd "$repo" && git rm -q docs/.doc-index.json && git commit -q -m "drop the index" )
  rc=0
  run_installed "$repo" "$out" RANGE="$(cat "$repo/.git/fx-base")...$(git -C "$repo" rev-parse HEAD)" DOC_SUPERPOWERS_STRICT=1 -- "$FRESHNESS" gate || rc=$?
  assert_eq "1|failed" "$rc|$(_out "$out" status)" "STRICT, a change that deletes the index: a failure, not 'no index'"

  local bare
  bare=$(installed_repo --ci) || { assert_true "bare fixture" false; return 0; }
  rc=0
  run_installed "$bare" "$out" DOC_SUPERPOWERS_STRICT=1 -- "$FRESHNESS" gate || rc=$?
  assert_eq "0|no-index" "$rc|$(_out "$out" status)" "a repository that never ran init: status no-index, exits 0"
}

test_i8_freshness_output_is_bounded() {
  echo "Test: freshness-check.sh — the step outputs stay a few scalars however large the report (the E2BIG fix)"
  local repo out rc i map
  repo=$(installed_repo --ci) || { assert_true "fixture" false; return 0; }
  (
    cd "$repo" || exit 1
    mkdir -p docs src
    echo a > src/a.js
    map=""
    i=1
    while [ "$i" -le 60 ]; do
      printf '# Doc %s\n' "$i" > "docs/doc-with-a-long-descriptive-name-$i.md"
      map="${map}docs/doc-with-a-long-descriptive-name-$i.md:src/:architecture"$'\n'
      i=$((i + 1))
    done
    git add -A && git commit -q -m base
    printf '%s' "$map" | PATH="$BASH_PATH" .github/scripts/doc-tools.sh build-index >/dev/null 2>&1
    # shellcheck disable=SC2046  # the doc list
    PATH="$BASH_PATH" .github/scripts/doc-tools.sh update-index $(cd docs && ls doc-*.md | sed 's|^|docs/|') >/dev/null 2>&1
    git add -A && git commit -q -m index
    git rev-parse HEAD > .git/fx-base
    echo a2 > src/a.js
    git commit -q -a -m change
  ) || { assert_true "fixture" false; return 0; }
  out="$(harness_mktemp_d step)/out"
  rc=0
  run_installed "$repo" "$out" RANGE="$(cat "$repo/.git/fx-base")...HEAD" DOC_SUPERPOWERS_STRICT=0 -- "$FRESHNESS" gate || rc=$?
  assert_eq "0|60" "$rc|$(_out "$out" stale)" "60 stale docs found"
  assert_true "the report file is large ($(wc -c < "$(_out "$out" report)" 2>/dev/null) bytes)" \
    test "$(wc -c < "$(_out "$out" report)" 2>/dev/null || echo 0)" -gt 6000
  assert_true "\$GITHUB_OUTPUT stays small ($(wc -c < "$out") bytes, ≤ 400)" test "$(wc -c < "$out")" -le 400
}

test_i8_freshness_audit() {
  echo "Test: freshness-check.sh audit — the whole index; a tool failure always fails the run (the issue is never closed on it)"
  local repo out rc
  repo=$(freshness_repo) || { assert_true "freshness fixture" false; return 0; }
  out="$(harness_mktemp_d step)/out"
  rc=0
  run_installed "$repo" "$out" -- "$FRESHNESS" audit || rc=$?
  assert_eq "0|ok|1|1|2" "$rc|$(_out "$out" status)|$(_out "$out" stale)|$(_out "$out" missing)|$(_out "$out" count)" \
    "the whole index: 1 stale + 1 missing"
  echo '{broken' > "$repo/docs/.doc-index.json"
  rc=0
  run_installed "$repo" "$out" -- "$FRESHNESS" audit || rc=$?
  assert_eq "1|failed|" "$rc|$(_out "$out" status)|$(_out "$out" count)" "a tool failure: exits 1, status failed, no count"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error::"
}

test_i8_freshness_scope() {
  echo "Test: freshness-check.sh scope — the AI jobs' gate: docs the change touches (by code ref or by path); fails closed"
  local repo out rc rng
  repo=$(freshness_repo) || { assert_true "freshness fixture" false; return 0; }
  out="$(harness_mktemp_d step)/out"
  rng="$(cat "$repo/.git/fx-base")...$(cat "$repo/.git/fx-head")"
  rc=0
  run_installed "$repo" "$out" RANGE="$rng" -- "$FRESHNESS" scope || rc=$?
  assert_eq "0|ok|2" "$rc|$(_out "$out" status)|$(_out "$out" affected)" "docs/a.md (cites changed code) and docs/b.md (changed itself) are affected"
  rc=0
  run_installed "$repo" "$out" RANGE="$rng" SCOPE_DOCS='^docs/specs/(.*/)?SPEC-[^/]*\.md$' -- "$FRESHNESS" scope || rc=$?
  assert_eq "0|0" "$rc|$(_out "$out" affected)" "SCOPE_DOCS narrows it: no spec is affected"
  assert_contains "$(cat "$out.log")" "::notice::" "…and the skip is announced"
  rc=0
  run_installed "$repo" "$out" RANGE="$(cat "$repo/.git/fx-base")...$(cat "$repo/.git/fx-base")" -- "$FRESHNESS" scope || rc=$?
  assert_eq "0|0" "$rc|$(_out "$out" affected)" "an empty change affects nothing"
  rc=0
  run_installed "$repo" "$out" RANGE="...$(cat "$repo/.git/fx-head")" -- "$FRESHNESS" scope || rc=$?
  assert_eq "0|2" "$rc|$(_out "$out" affected)" "no base (a manual run): the whole index is in scope"
  rc=0
  run_installed "$repo" "$out" RANGE="nosuchref...$(cat "$repo/.git/fx-head")" -- "$FRESHNESS" scope || rc=$?
  assert_eq "1|failed|" "$rc|$(_out "$out" status)|$(_out "$out" affected)" "an unresolvable range fails closed (no affected output)"
  echo '{broken' > "$repo/docs/.doc-index.json"
  rc=0
  run_installed "$repo" "$out" RANGE="$rng" -- "$FRESHNESS" scope || rc=$?
  assert_eq "1|failed|" "$rc|$(_out "$out" status)|$(_out "$out" affected)" "a tool failure fails closed (the AI step never runs on a guess)"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error::"
}

# marketplace_remote <version>: a bare repository (a file:// URL) holding the
# plugin's manifests at <version>, tagged v<version> — plus v9.0.0 on the same
# commit, whose manifests do not say 9.0.0. Echoes the URL.
marketplace_remote() {
  local dir
  dir=$(harness_mktemp_d market)
  (
    git init -q -b main "$dir/src" 2>/dev/null || { git init -q "$dir/src" && git -C "$dir/src" symbolic-ref HEAD refs/heads/main; }
    cd "$dir/src" || exit 1
    git config user.email t@t.com
    git config user.name t
    mkdir -p .claude-plugin
    printf '{"name": "doc-superpowers", "plugins": [{"name": "doc-superpowers", "source": "./"}]}\n' > .claude-plugin/marketplace.json
    printf '{"name": "doc-superpowers", "version": "%s"}\n' "$1" > .claude-plugin/plugin.json
    git add -A && git -c commit.gpgsign=false commit -q -m plugin
    git tag "v$1"
    git tag v9.0.0
    git init -q --bare "$dir/market.git"
    git push -q "$dir/market.git" main --tags
  ) >/dev/null 2>&1 || return 1
  printf 'file://%s' "$dir/market.git"
}

test_i8_prepare_agent() {
  echo "Test: prepare-agent.sh — the plugin marketplace at exactly the installed version's tag, and the checkout's head"
  local url repo out rc mp v pin
  url=$(marketplace_remote 1.2.3) || { assert_true "marketplace fixture" false; return 0; }
  pin=$(git --git-dir="${url#file://}" rev-parse 'v1.2.3^{commit}')
  repo=$(new_repo)
  out="$(harness_mktemp_d step)/out"
  rc=0
  run_installed "$repo" "$out" DOC_SUPERPOWERS_VERSION=v1.2.3 DOC_SUPERPOWERS_COMMIT="$pin" DOC_SUPERPOWERS_MARKETPLACE_URL="$url" -- "$STEPS_DIR/prepare-agent.sh" || rc=$?
  assert_eq "0" "$rc" "the installed version's tag → exits 0"
  mp=$(_out "$out" marketplace)
  case "$mp" in
    "$out.tmp"/*) assert_true "the marketplace is an absolute path under \$RUNNER_TEMP" true ;;
    *) assert_true "the marketplace is an absolute path under \$RUNNER_TEMP (got '$mp')" false ;;
  esac
  assert_file_exists "$mp/.claude-plugin/marketplace.json" "…holding the marketplace manifest"
  assert_eq "1.2.3" "$(jq -r .version "$mp/.claude-plugin/plugin.json" 2>/dev/null)" "…at the pinned version"
  assert_eq "$(git -C "$repo" rev-parse HEAD)" "$(_out "$out" head)" "head = the checkout's HEAD before the agent runs"
  assert_eq "$out.tmp/doc-superpowers-steps/commit-changes.sh" "$(_out "$out" checker)" \
    "checker = the commit checker snapshotted under \$RUNNER_TEMP before the agent runs"
  assert_true "…a byte copy of commit-changes.sh" cmp -s "$STEPS_DIR/commit-changes.sh" "$out.tmp/doc-superpowers-steps/commit-changes.sh"
  assert_true "…executable" test -x "$out.tmp/doc-superpowers-steps/commit-changes.sh"
  for v in vunknown v1.2 ""; do
    rc=0
    run_installed "$repo" "$out" DOC_SUPERPOWERS_VERSION="$v" DOC_SUPERPOWERS_MARKETPLACE_URL="$url" -- "$STEPS_DIR/prepare-agent.sh" || rc=$?
    assert_eq "1|" "$rc|$(_out "$out" marketplace)" "version '$v' is not a release: exits 1, no marketplace"
    assert_contains "$(cat "$out.log")" "::error::" "version '$v': an ::error:: says why"
  done
  rc=0
  run_installed "$repo" "$out" DOC_SUPERPOWERS_VERSION=v2.0.0 DOC_SUPERPOWERS_COMMIT="$pin" DOC_SUPERPOWERS_MARKETPLACE_URL="$url" -- "$STEPS_DIR/prepare-agent.sh" || rc=$?
  assert_eq "1|" "$rc|$(_out "$out" marketplace)" "no such tag: exits 1, no marketplace"
  rc=0
  run_installed "$repo" "$out" DOC_SUPERPOWERS_VERSION=v9.0.0 DOC_SUPERPOWERS_COMMIT="$pin" DOC_SUPERPOWERS_MARKETPLACE_URL="$url" -- "$STEPS_DIR/prepare-agent.sh" || rc=$?
  assert_eq "1|" "$rc|$(_out "$out" marketplace)" "a tag whose manifests name another version: exits 1"
  assert_contains "$(cat "$out.log")" "1.2.3" "…naming the version found"
  # No default: the URL is the workflow's env, rendered by the installer.
  rc=0
  run_installed "$repo" "$out" DOC_SUPERPOWERS_VERSION=v1.2.3 DOC_SUPERPOWERS_COMMIT="$pin" -- "$STEPS_DIR/prepare-agent.sh" || rc=$?
  assert_eq "1|" "$rc|$(_out "$out" marketplace)" "no DOC_SUPERPOWERS_MARKETPLACE_URL: exits 1, no marketplace"
  assert_contains "$(cat "$out.log")" "::error::doc-superpowers: DOC_SUPERPOWERS_MARKETPLACE_URL is not set" "…an ::error:: names the missing env"
  assert_contains "$(cat "$out.log")" "install --ci" "…and the re-install that renders it"
  # The tag is only a name: the installed commit is what runs with the job's
  # secrets, so a tag moved after the install stops here, before any of it runs.
  for v in "" nothex "$(printf 'a%.0s' 1 2 3)"; do
    rc=0
    run_installed "$repo" "$out" DOC_SUPERPOWERS_VERSION=v1.2.3 DOC_SUPERPOWERS_COMMIT="$v" DOC_SUPERPOWERS_MARKETPLACE_URL="$url" -- "$STEPS_DIR/prepare-agent.sh" || rc=$?
    assert_eq "1|" "$rc|$(_out "$out" marketplace)" "commit pin '$v' is not a commit: exits 1, no marketplace"
    assert_contains "$(cat "$out.log")" "install --ci" "commit pin '$v': the ::error:: names the re-install that renders it"
  done
  rc=0
  run_installed "$repo" "$out" DOC_SUPERPOWERS_VERSION=v1.2.3 DOC_SUPERPOWERS_COMMIT=0123456789abcdef0123456789abcdef01234567 DOC_SUPERPOWERS_MARKETPLACE_URL="$url" -- "$STEPS_DIR/prepare-agent.sh" || rc=$?
  assert_eq "1|" "$rc|$(_out "$out" marketplace)" "the tag at another commit than the installed one: exits 1, no marketplace"
  assert_contains "$(cat "$out.log")" "$pin" "…naming the commit the tag holds now"
  assert_contains "$(cat "$out.log")" "0123456789abcdef0123456789abcdef01234567" "…and the installed one"
  assert_eq "" "$(find "$out.tmp" -name plugin.json 2>/dev/null)" "…and no fetched copy of the plugin is left behind"
}

test_templates_keep_no_git_token_on_disk() {
  echo "Test: no workflow leaves the job's token in .git/config: checkouts persist none, the AI action adds none, the steps that push get it in their env"
  local wf bad=""
  for wf in "$ALL_REPO"/.github/workflows/*.yml; do
    bad="$bad$(_yaml_json "$wf" | jq -r --arg wf "${wf##*/}" --arg u "$AI_USES" '
      .jobs | to_entries[] | .key as $job | .value.steps[]
      | if ((.uses // "") | startswith("actions/checkout@")) and (.with["persist-credentials"] != false)
        then "\($wf) / \($job): a checkout without persist-credentials: false\n"
        elif ((.uses // "") | startswith($u + "@")) and ((.with.use_commit_signing | tostring) != "true")
        then "\($wf) / \($job): the AI action without use_commit_signing (it would write the token into the remote URL)\n"
        elif ((.run // "") | test("commit-changes\\.sh --allow|commit-and-push\\.sh|ledger-publish\\.sh|index-resolve\\.sh")) and (.env.DOC_SUPERPOWERS_GIT_TOKEN != "${{ github.token }}") and ((.run // "") | test("--check-only") | not)
        then "\($wf) / \($job): a step that pushes without DOC_SUPERPOWERS_GIT_TOKEN\n"
        else empty end')"
  done
  assert_eq "" "$bad" "every checkout, AI step and pushing step"
  # On a PR event the action fetches the base branch itself (and tag mode the
  # PR branch) before the agent starts: on a private repository that needs the
  # helper. A push or dispatch run fetches nothing.
  local helper
  bad=""
  for wf in doc-review-pr doc-spec-verify doc-pr-full-cycle doc-pr-release; do
    bad="$bad$(_yaml_json "$ALL_REPO/.github/workflows/$wf.yml" | jq -r --arg wf "$wf" --arg u "$AI_USES" '
      .jobs | to_entries[] | .key as $job | .value.steps[] | select((.uses // "") | startswith($u))
      | if .env.DOC_SUPERPOWERS_GIT_TOKEN != "${{ github.token }}" or .env.GIT_CONFIG_COUNT != "2"
           or .env.GIT_CONFIG_KEY_1 != "credential.${{ github.server_url }}.helper"
        then "\($wf) / \($job): the AI step cannot fetch on a private repository\n" else empty end')"
  done
  assert_eq "" "$bad" "every AI step on a PR event has the credential helper"
  # The same helper text as the step scripts' block, so one test covers both.
  helper=$(_yaml_json "$ALL_REPO/.github/workflows/doc-review-pr.yml" | jq -r --arg u "$AI_USES" \
    '.jobs.respond.steps[] | select((.uses // "") | startswith($u)) | .env.GIT_CONFIG_VALUE_1')
  assert_contains "$(_git_token_block "$STEPS_DIR/commit-changes.sh")" "$helper" "…the same helper as the step scripts' block"
}

# The block between the marker lines, as the scripts that push carry it.
_git_token_block() {
  sed -n '/^# doc-superpowers:git-token$/,/^# \/doc-superpowers:git-token$/p' "$1"
}

test_git_token_helper_answers_only_for_the_jobs_host() {
  echo "Test: the steps that push read the token from their env, for the job's own host only"
  local block f out
  block=$(_git_token_block "$STEPS_DIR/commit-changes.sh")
  assert_true "commit-changes.sh holds the block" test -n "$block"
  for f in "$HELPERS_DIR/commit-and-push.sh" "$STEPS_DIR/ledger-publish.sh" "$STEPS_DIR/index-resolve.sh"; do
    assert_eq "$block" "$(_git_token_block "$f")" "${f##*/} holds the same bytes"
  done
  local repo probe
  repo=$(new_repo)
  probe() {
    ( cd "$repo" && DOC_SUPERPOWERS_GIT_TOKEN=tok-123 GITHUB_SERVER_URL=https://github.com GIT_TERMINAL_PROMPT=0 \
      "$BASH_BIN" -c "$block"$'\n''printf "protocol=https\nhost=%s\n\n" "$0" | git credential fill' "$1" 2>/dev/null )
  }
  assert_contains "$(probe github.com)" "password=tok-123" "the job's host gets the token"
  assert_not_contains "$(probe evil.example)" "tok-123" "another host never does (a redirected remote)"
  git -C "$repo" config credential.helper '!f() { echo password=from-repo-config; }; f'
  assert_contains "$(probe github.com)" "password=tok-123" "a helper in the checkout's config is not asked first"
  # doc-pr-release's commit step sets core.hooksPath the same way: it stays.
  out=$(cd "$repo" && DOC_SUPERPOWERS_GIT_TOKEN=tok-123 GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null \
    "$BASH_BIN" -c "$block"$'\n''git config core.hooksPath; printf "protocol=https\nhost=github.com\n\n" | git credential fill' 2>/dev/null)
  assert_contains "$out" "/dev/null" "entries the step's env already holds are kept"
  assert_contains "$out" "password=tok-123" "…and the token is still answered"
  out=$(cd "$repo" && env -u DOC_SUPERPOWERS_GIT_TOKEN "$BASH_BIN" -c "$block"$'\n''echo "count=${GIT_CONFIG_COUNT:-none}"')
  assert_eq "count=none" "$out" "no token in the env: git is left as it is"
}

test_templates_pin_jq_before_any_step_script() {
  echo "Test: every job runs install-jq.sh before anything else from .github/scripts"
  local wf bad=""
  for wf in "$ALL_REPO"/.github/workflows/*.yml; do
    bad="$bad$(_yaml_json "$wf" | jq -r --arg wf "${wf##*/}" '
      .jobs | to_entries[] | .key as $job
      | [.value.steps[] | .run // "" | select(contains(".github/scripts/"))] as $r
      | select($r | length > 0)
      | if $r[0] != ".github/scripts/doc-superpowers-steps/install-jq.sh"
        then "\($wf) / \($job): first runs \($r[0][0:70])\n" else empty end')"
  done
  assert_eq "" "$bad" "install-jq.sh is each job's first step script"
}

# A fake curl (writes <bytes>, or fails with "fail") and a jq the "download" is
# not, so a run reaches the checksum.
_fake_jq_tools() {
  local d="$1" what="$2"
  mkdir -p "$d"
  cat > "$d/curl" <<EOF
#!/bin/sh
[ "$what" != fail ] || exit 22
out=
while [ \$# -gt 0 ]; do [ "\$1" = -o ] && out=\$2; shift; done
cat "$d/bytes" > "\$out"
EOF
  printf '#!/bin/sh\necho jq-1.7.1\n' > "$d/jq"
  chmod +x "$d/curl" "$d/jq"
}

test_install_jq() {
  echo "Test: install-jq.sh — the pinned jq, verified, on the job's PATH; a wrong checksum always stops the job"
  local repo out d rc copy sum
  repo=$(new_repo)
  out="$(harness_mktemp_d step)/out"
  d=$(harness_mktemp_d fakejq)
  _fake_jq_tools "$d" ok
  printf 'tampered' > "$d/bytes"
  : > "$out.path"
  rc=0
  run_installed "$repo" "$out" PATH="$d:$BASH_PATH" GITHUB_PATH="$out.path" -- "$STEPS_DIR/install-jq.sh" || rc=$?
  assert_eq "1" "$rc" "bytes that do not match the pinned checksum: exits 1"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error::"
  assert_eq "" "$(cat "$out.path")" "…and nothing joins the PATH"
  assert_eq "" "$(find "$out.tmp" -type f -perm -u+x 2>/dev/null)" "…and nothing executable is left"

  # The real checksums name real builds, so a run that passes them is checked
  # on a copy whose table names the fake build's own digest.
  printf '#!/bin/sh\necho jq-1.8.2\n' > "$d/bytes"
  sum=$(sha256sum < "$d/bytes" 2>/dev/null || shasum -a 256 < "$d/bytes")
  sum=${sum%% *}
  copy="$d/install-jq.sh"
  sed -E "s/sum=[0-9a-f]{64}/sum=$sum/" "$STEPS_DIR/install-jq.sh" > "$copy"
  : > "$out.path"
  rc=0
  run_installed "$repo" "$out" PATH="$d:$BASH_PATH" GITHUB_PATH="$out.path" -- "$copy" || rc=$?
  assert_eq "0" "$rc" "the pinned checksum: exits 0"
  assert_eq "jq-1.8.2" "$("$(cat "$out.path")/jq" --version 2>/dev/null)" "…the verified jq's directory joins the PATH"
  case "$(cat "$out.path")" in
    "$out.tmp"/*) assert_true "…under \$RUNNER_TEMP" true ;;
    *) assert_true "…under \$RUNNER_TEMP (got '$(cat "$out.path")')" false ;;
  esac

  # A build that passes the checksum and is not the pinned version: refused.
  printf '#!/bin/sh\necho jq-1.6\n' > "$d/bytes"
  sum=$(sha256sum < "$d/bytes" 2>/dev/null || shasum -a 256 < "$d/bytes")
  sed -E "s/sum=[0-9a-f]{64}/sum=${sum%% *}/" "$STEPS_DIR/install-jq.sh" > "$copy"
  : > "$out.path"
  rc=0
  run_installed "$repo" "$out" PATH="$d:$BASH_PATH" GITHUB_PATH="$out.path" -- "$copy" || rc=$?
  assert_eq "1|" "$rc|$(cat "$out.path")" "a build naming another version: exits 1, nothing on the PATH"

  # The download itself failing is an outage, not an attack: the runner's jq
  # carries on with a warning, unless the workflow is strict.
  _fake_jq_tools "$d" fail
  : > "$out.path"
  rc=0
  run_installed "$repo" "$out" PATH="$d:$BASH_PATH" GITHUB_PATH="$out.path" -- "$STEPS_DIR/install-jq.sh" || rc=$?
  assert_eq "0|" "$rc|$(cat "$out.path")" "a failed download: exits 0, the PATH unchanged"
  assert_contains "$(cat "$out.log")" "::warning::" "…with a ::warning::"
  rc=0
  run_installed "$repo" "$out" PATH="$d:$BASH_PATH" GITHUB_PATH="$out.path" DOC_SUPERPOWERS_STRICT=1 -- "$STEPS_DIR/install-jq.sh" || rc=$?
  assert_eq "1" "$rc" "…under DOC_SUPERPOWERS_STRICT=1: exits 1"

  # Already the pinned version: nothing to fetch.
  printf '#!/bin/sh\necho jq-1.8.2\n' > "$d/jq"
  : > "$out.path"
  rc=0
  run_installed "$repo" "$out" PATH="$d:$BASH_PATH" GITHUB_PATH="$out.path" -- "$STEPS_DIR/install-jq.sh" || rc=$?
  assert_eq "0|" "$rc|$(cat "$out.path")" "the runner's jq is the pinned version: exits 0, no download"

  # A platform with no pinned build.
  printf '#!/bin/sh\necho jq-1.7.1\n' > "$d/jq"
  printf '#!/bin/sh\ncase "$1" in -s) echo Plan9 ;; *) echo mips ;; esac\n' > "$d/uname"
  chmod +x "$d/uname"
  rc=0
  run_installed "$repo" "$out" PATH="$d:$BASH_PATH" GITHUB_PATH="$out.path" -- "$STEPS_DIR/install-jq.sh" || rc=$?
  assert_eq "0" "$rc" "no pinned build for this platform: exits 0"
  assert_contains "$(cat "$out.log")" "::warning::" "…with a ::warning::"
}

test_ai_steps_use_an_action_their_triggers_can_reach() {
  echo "Test: a workflow triggered by push uses base-action: the full action throws on a push event, so its agent would never run"
  local wf
  for wf in doc-audit-update doc-release; do
    assert_eq "true" "$(_yaml_json "$ALL_REPO/.github/workflows/$wf.yml" | jq '(.on // .true) | has("push")')" "$wf runs on push"
    assert_eq "base-action" "$(_yaml_json "$ALL_REPO/.github/workflows/$wf.yml" | jq -r --arg u "$AI_USES" \
      '[.jobs[].steps[] | select((.uses // "") | startswith($u)) | .uses | capture("claude-code-action(?:/(?<b>[a-z-]+))?@") | .b // "action"] | unique | join(",")')" \
      "…through base-action"
    assert_eq "" "$(_yaml_json "$ALL_REPO/.github/workflows/$wf.yml" | jq -r --arg u "$AI_USES" \
      '.jobs[].steps[] | select((.uses // "") | startswith($u)) | .with | keys[] | select(. == "github_token" or . == "use_commit_signing")')" \
      "…passing it no input it does not have"
  done
  for wf in doc-review-pr doc-spec-verify doc-pr-full-cycle doc-pr-release; do
    assert_eq "action" "$(_yaml_json "$ALL_REPO/.github/workflows/$wf.yml" | jq -r --arg u "$AI_USES" \
      '[.jobs[].steps[] | select((.uses // "") | startswith($u)) | .uses | capture("claude-code-action(?:/(?<b>[a-z-]+))?@") | .b // "action"] | unique | join(",")')" \
      "$wf (PR events): the full action"
  done
}

test_pr_event_commit_steps_expect_the_actions_restore() {
  echo "test: an AI step on a PR event checks its change with --action-config; a base-action step does not"
  local t
  for t in doc-pr-full-cycle doc-pr-release; do
    assert_contains "$(grep 'commit-changes.sh' "$TEMPLATE_DIR/$t.yml")" "--action-config" "$t: the action restores config paths on its PR events"
  done
  for t in doc-audit-update doc-release; do
    assert_not_contains "$(grep 'commit-changes.sh' "$TEMPLATE_DIR/$t.yml")" "--action-config" "$t: base-action restores nothing"
  done
}

test_pr_prompts_survive_the_actions_shallow_fetch() {
  echo "Test: the action's own --depth=1 fetch makes the clone shallow before the agent starts, so a PR's prompt names a merge base found before it"
  local repo out rc base head mb wf
  repo=$(new_repo)
  mb=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" checkout -q -b feature
  git -C "$repo" commit -q --allow-empty -m feature
  head=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" checkout -q main
  git -C "$repo" commit -q --allow-empty -m "base moved on"
  base=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" checkout -q feature
  local url pin
  url=$(marketplace_remote 1.2.3) || { assert_true "marketplace fixture" false; return 0; }
  pin=$(git --git-dir="${url#file://}" rev-parse 'v1.2.3^{commit}')
  out="$(harness_mktemp_d step)/out"
  rc=0
  run_installed "$repo" "$out" DOC_SUPERPOWERS_VERSION=v1.2.3 DOC_SUPERPOWERS_COMMIT="$pin" DOC_SUPERPOWERS_MARKETPLACE_URL="$url" BASE_SHA="$base" HEAD_SHA="$head" -- "$STEPS_DIR/prepare-agent.sh" || rc=$?
  assert_eq "0" "$rc" "prepare-agent.sh with a PR's two commits: exits 0"
  assert_eq "$mb" "$(_out "$out" merge_base)" "merge_base= the commit the branch forked from"
  rc=0
  run_installed "$repo" "$out" DOC_SUPERPOWERS_VERSION=v1.2.3 DOC_SUPERPOWERS_COMMIT="$pin" DOC_SUPERPOWERS_MARKETPLACE_URL="$url" -- "$STEPS_DIR/prepare-agent.sh" || rc=$?
  assert_eq "0|" "$rc|$(_out "$out" merge_base)" "not a PR's job: no merge_base"
  for wf in doc-review-pr doc-spec-verify doc-pr-full-cycle; do
    assert_not_contains "$(_yaml_json "$ALL_REPO/.github/workflows/$wf.yml" | jq -r '[.jobs[].steps[].with.prompt // empty] | join("\n")')" "base.sha" \
      "$wf: the prompt does not range from the base's tip"
    assert_contains "$(_yaml_json "$ALL_REPO/.github/workflows/$wf.yml" | jq -r '[.jobs[].steps[].with.prompt // empty] | join("\n")')" 'steps.plugin.outputs.merge_base' \
      "$wf: …but the merge base found before the agent"
  done
}

test_shipped_files_name_no_personal_url() {
  echo "Test: no template, step script, helper or vendored tool names the plugin owner's GitHub account (a project receives them all)"
  local owner hits
  owner=$(jq -r '.repository' "$REPO_ROOT/.claude-plugin/plugin.json" | sed -E 's#^https://github\.com/([^/]+)/.*#\1#')
  assert_true "fixture: plugin.json names a GitHub owner ($owner)" test -n "$owner"
  hits=$(grep -rliF -- "$owner" "$REPO_ROOT/scripts/hooks/ci" "$REPO_ROOT/scripts/doc-tools.sh" \
    "$REPO_ROOT/scripts/ledger" "$REPO_ROOT/scripts/adapters" 2>/dev/null || true)
  assert_eq "" "$hits" "nothing install --ci ships names $owner (the marketplace URL is rendered at install time)"
}

# cc_fixture: origin_and_clone plus, on feature (pushed), an index whose keys
# are docs/d.md, docs/e.md, docs/f.md and README.md. Echoes the parent dir.
cc_fixture() {
  local dir
  dir=$(origin_and_clone)
  (
    cd "$dir/clone" || exit 1
    mkdir -p docs src
    echo '# D' > docs/d.md
    echo '# E' > docs/e.md
    echo '# F' > docs/f.md
    echo '# R' > README.md
    echo 'x' > src/x.js
    printf '{"version": 3, "docs": {"docs/d.md": {"code_refs": ["src/"]}, "docs/e.md": {"code_refs": []}, "docs/f.md": {"code_refs": []}, "README.md": {"code_refs": []}}}\n' > docs/.doc-index.json
    git add -A && git -c commit.gpgsign=false commit -q -m docs
    git push -q origin feature
  ) >/dev/null 2>&1 || return 1
  printf '%s' "$dir"
}

# _cc_reset <dir>: the clone back at origin's feature, clean (for the next case).
_cc_reset() {
  git -C "$1/clone" fetch -q origin 2>/dev/null
  git -C "$1/clone" reset -q --hard origin/feature
  git -C "$1/clone" clean -qfdx
}

test_i8_commit_changes() {
  echo "Test: commit-changes.sh — commits and pushes only allowed paths; refuses an agent commit or any other path"
  local dir clone out rc head cc="$STEPS_DIR/commit-changes.sh"
  local args=(--allow docs/ --allow-index-keys --message "[doc-superpowers] update stale docs" --push-to feature)
  dir=$(cc_fixture) || { assert_true "fixture" false; return 0; }
  clone="$dir/clone"
  out="$(harness_mktemp_d step)/out"
  head=$(git -C "$clone" rev-parse HEAD)

  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "0|false|false" "$rc|$(_out "$out" changed)|$(_out "$out" committed)" "nothing changed: exits 0, no commit"
  assert_eq "$head" "$(git -C "$dir/origin.git" rev-parse feature)" "…nothing pushed"

  echo '# D2' > "$clone/docs/d.md"
  echo '# R2' > "$clone/README.md"
  echo '# N' > "$clone/docs/new.md"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "0|true|true" "$rc|$(_out "$out" changed)|$(_out "$out" committed)" "docs/ and an indexed doc: committed"
  assert_eq "[doc-superpowers] update stale docs" "$(git -C "$dir/origin.git" log -1 --format=%s feature)" "…and pushed with the given subject"
  assert_eq "README.md docs/d.md docs/new.md" \
    "$(git -C "$dir/origin.git" show --name-only --format= feature | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')" "…exactly those paths"

  # Deletions: one the agent staged (git rm — doc-release's consumed
  # fragments), one only in the work tree; a staged file of the workflow's
  # scratch (ignored) stays out of the commit.
  head=$(git -C "$clone" rev-parse HEAD)
  git -C "$clone" rm -q docs/e.md
  rm -f "$clone/docs/f.md"
  mkdir -p "$clone/.scratch"
  echo '{}' > "$clone/.scratch/context.json"
  git -C "$clone" add -f .scratch/context.json
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" --ignore .scratch/ || rc=$?
  assert_eq "0|true" "$rc|$(_out "$out" committed)" "a staged (git rm) and a work-tree deletion: committed"
  assert_eq "D	docs/e.md D	docs/f.md" \
    "$(git -C "$dir/origin.git" show --name-status --format= feature | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')" \
    "…exactly the two deletions (the staged scratch file is not in the commit)"
  assert_eq "A  .scratch/context.json" "$(git -C "$clone" status --porcelain -- .scratch)" "…and stays staged, uncommitted"
  _cc_reset "$dir"

  head=$(git -C "$clone" rev-parse HEAD)
  echo 'y' > "$clone/src/x.js"
  echo '# D3' > "$clone/docs/d.md"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1" "$rc" "a change outside the allowed paths: exits 1"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error:: …"
  assert_contains "$(cat "$out.log")" "src/x.js" "…naming the path"
  assert_eq "$head|$head" "$(git -C "$clone" rev-parse HEAD)|$(git -C "$dir/origin.git" rev-parse feature)" "…nothing committed or pushed"
  _cc_reset "$dir"

  echo 'y' > "$clone/src/y.md"
  jq '.docs["src/y.md"] = {code_refs: []}' "$clone/docs/.doc-index.json" > "$clone/docs/.doc-index.json.new" \
    && mv "$clone/docs/.doc-index.json.new" "$clone/docs/.doc-index.json"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1" "$rc" "a key the agent added to the index does not authorize its path (only HEAD's keys count)"
  _cc_reset "$dir"

  ( cd "$clone" && echo z > z.txt && git add z.txt && git -c commit.gpgsign=false commit -q -m "agent commit" )
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1" "$rc" "HEAD moved (the agent committed): exits 1"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error::"
  _cc_reset "$dir"

  mkdir -p "$clone/.scratch" "$clone/.scratch-x"
  echo '{}' > "$clone/.scratch/context.json"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" --check-only --allow docs/d.md --ignore .scratch || rc=$?
  assert_eq "0|false" "$rc|$(_out "$out" changed)" "--check-only, only ignored scratch: nothing changed"
  echo 'x' > "$clone/.scratch-x/other"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" --check-only --allow docs/d.md --ignore .scratch || rc=$?
  assert_eq "1" "$rc" "--ignore .scratch is the directory .scratch/, not every path starting .scratch (.scratch-x/ is a violation)"
  rm -rf "$clone/.scratch-x"
  echo '# D4' > "$clone/docs/d.md"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" --check-only --allow docs/d.md --ignore .scratch/ || rc=$?
  assert_eq "0|true" "$rc|$(_out "$out" changed)" "--check-only, an allowed change: exits 0, changed=true …"
  assert_eq "$head" "$(git -C "$clone" rev-parse HEAD)" "…and commits nothing"
  _cc_reset "$dir"

  # On a PR event the action puts these paths back to the base branch's copy
  # before the agent runs: a PR that changes them shows them as changed.
  mkdir -p "$clone/.claude"
  echo x > "$clone/.claude/settings.json"
  echo x > "$clone/.mcp.json"
  echo x > "$clone/.claude.json"
  echo x > "$clone/.gitmodules"
  echo x > "$clone/.ripgreprc"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" --check-only --allow docs/d.md || rc=$?
  assert_eq "1" "$rc" "without --action-config the action's restored paths are a violation"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" --check-only --allow docs/d.md --action-config || rc=$?
  assert_eq "0|false" "$rc|$(_out "$out" changed)" "--action-config: the paths the action restores are no violation, and no change"
  echo x > "$clone/.mcp.json.bak"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" --check-only --allow docs/d.md --action-config || rc=$?
  assert_eq "1" "$rc" "…those paths exactly: .mcp.json.bak is a violation"
  rm -f "$clone/.mcp.json.bak"
  echo '# D5' > "$clone/docs/d.md"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" --action-config || rc=$?
  assert_eq "0|true" "$rc|$(_out "$out" committed)" "--action-config with an allowed change: committed"
  assert_eq "docs/d.md" "$(git -C "$clone" show --name-only --format= HEAD)" "…only the allowed path: the restored copies never reach the branch"
  head=$(git -C "$clone" rev-parse HEAD)
  rm -rf "$clone/.claude" "$clone/.mcp.json" "$clone/.claude.json" "$clone/.gitmodules" "$clone/.ripgreprc"

  # Hooks and an fsmonitor the agent could plant in .git never run.
  local marks="$dir/marks" evil="$dir/evil-hooks"
  mkdir -p "$marks" "$evil"
  for h in pre-commit commit-msg post-commit pre-push; do
    printf '#!/bin/sh\ntouch "%s/%s"\nexit 1\n' "$marks" "$h" > "$clone/.git/hooks/$h"
    chmod +x "$clone/.git/hooks/$h"
  done
  printf '#!/bin/sh\ntouch "%s/fsmonitor"\nexit 1\n' "$marks" > "$dir/fsmon"
  chmod +x "$dir/fsmon"
  git -C "$clone" config core.fsmonitor "$dir/fsmon"
  echo '# D6' > "$clone/docs/d.md"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "0|true" "$rc|$(_out "$out" committed)" "planted .git hooks (exit 1) and core.fsmonitor: the commit still goes through"
  assert_eq "" "$(ls "$marks")" "…and none of them ran"
  git -C "$clone" config core.hooksPath "$evil"
  cp "$clone/.git/hooks/pre-commit" "$evil/pre-commit"
  head=$(git -C "$clone" rev-parse HEAD)
  echo '# D7' > "$clone/docs/d.md"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "0|" "$rc|$(ls "$marks")" "a planted core.hooksPath is overridden too"
  git -C "$clone" config --unset core.hooksPath
  git -C "$clone" config --unset core.fsmonitor
  rm -f "$clone"/.git/hooks/pre-commit "$clone"/.git/hooks/commit-msg "$clone"/.git/hooks/post-commit "$clone"/.git/hooks/pre-push
  _cc_reset "$dir"

  # The branch moved during the run. Superseded (exit 0, nothing committed)
  # only when someone other than doc-superpowers pushed: a queued run of the
  # write group starts from the branch tip, so doc-superpowers' own commits
  # moving it mid-run are never a reason to drop this run's work.
  _seed_push() { # <file> <subject>
    (
      cd "$dir/seed" || exit 1
      git fetch -q origin 2>/dev/null
      git reset -q --hard origin/feature
      echo "$1" > "$1.txt"
      git add "$1.txt"
      git -c commit.gpgsign=false commit -q -m "$2"
      git push -q origin HEAD:feature
    ) >/dev/null 2>&1
  }
  local tip
  head=$(git -C "$clone" rev-parse HEAD)
  _seed_push human "human push"
  tip=$(git -C "$dir/origin.git" rev-parse feature)
  echo '# D5' > "$clone/docs/d.md"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "0|true|false|true" "$rc|$(_out "$out" changed)|$(_out "$out" committed)|$(_out "$out" superseded)" \
    "someone pushed to the branch during the run: superseded, exits 0, no commit"
  assert_contains "$(cat "$out.log")" "superseded: feature received new commits during this run (${head:0:12}..${tip:0:12})" \
    "…with a notice that says what happened"
  assert_not_contains "$(cat "$out.log")" "newer run" "…and claims no newer run (doc-pr-full-cycle has none)"
  assert_not_contains "$(cat "$out.log")" "::error::" "…and no error"
  assert_eq "$tip|$head" "$(git -C "$dir/origin.git" rev-parse feature)|$(git -C "$clone" rev-parse HEAD)" \
    "…the newer tip is kept, nothing committed or pushed"
  _cc_reset "$dir"

  head=$(git -C "$clone" rev-parse HEAD)
  _seed_push bot1 "[doc-superpowers] sync PR-7 release notes (abc1234)"
  _seed_push bot2 "[doc-superpowers] update stale docs"
  tip=$(git -C "$dir/origin.git" rev-parse feature)
  echo '# D5b' > "$clone/docs/d.md"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1|" "$rc|$(_out "$out" superseded)" \
    "the branch moved only by [doc-superpowers] commits: a visible failure (exit 1), not a green discard"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error:: annotation"
  assert_eq "$tip|$head" "$(git -C "$dir/origin.git" rev-parse feature)|$(git -C "$clone" rev-parse HEAD)" \
    "…nothing committed or pushed"
  _cc_reset "$dir"

  head=$(git -C "$clone" rev-parse HEAD)
  _seed_push bot3 "[doc-superpowers] sync PR-8 release notes (def5678)"
  _seed_push human2 "fix: a human change"
  echo '# D5c' > "$clone/docs/d.md"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "0|true" "$rc|$(_out "$out" superseded)" "a doc-superpowers commit and a human one in the range: superseded"
  _cc_reset "$dir"

  # A branch reset behind the checkout: no commit in head..tip says who moved
  # it, so that is a failure too.
  head=$(git -C "$clone" rev-parse HEAD)
  git -C "$dir/origin.git" update-ref refs/heads/feature "$(git -C "$clone" rev-parse HEAD~1)"
  echo '# D5d' > "$clone/docs/d.md"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1|" "$rc|$(_out "$out" superseded)" "the branch moved behind the checkout (head..tip empty): exits 1, not superseded"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error::"
  git -C "$dir/origin.git" update-ref refs/heads/feature "$head"
  _cc_reset "$dir"

  # origin cannot be asked: the ::error:: annotation reaches the log (it was
  # swallowed by the command substitution that called err).
  head=$(git -C "$clone" rev-parse HEAD)
  local url
  url=$(git -C "$clone" remote get-url origin)
  git -C "$clone" remote set-url origin "$dir/no-such-origin.git"
  echo '# D5e' > "$clone/docs/d.md"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1" "$rc" "origin cannot be asked for the branch: exits 1"
  assert_contains "$(cat "$out.log")" "::error::doc-superpowers: cannot ask origin for feature" "…and the ::error:: annotation is printed"
  git -C "$clone" remote set-url origin "$url"
  _cc_reset "$dir"

  # A push that fails for another reason is a failure.
  head=$(git -C "$clone" rev-parse HEAD)
  git -C "$clone" remote set-url --push origin "$dir/no-such-remote.git"
  echo '# D8' > "$clone/docs/d.md"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1|" "$rc|$(_out "$out" superseded)" "a push that fails while the branch is still at the checkout: exits 1, not 'superseded'"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error::"
  git -C "$clone" remote set-url --delete --push origin "$dir/no-such-remote.git"
  _cc_reset "$dir"

  local shim
  shim=$(harness_mktemp_d gh-pr)
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/calls"\necho https://github.com/o/r/pull/9\n' "$shim" > "$shim/gh"
  chmod +x "$shim/gh"
  echo '# D9' > "$clone/docs/d.md"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" PATH="$shim:$BASH_PATH" -- "$cc" --allow docs/ \
    --message "[doc-superpowers] draft release notes" --push-to doc-superpowers/release-notes-1 --open-pr feature || rc=$?
  assert_eq "0|true" "$rc|$(_out "$out" committed)" "--open-pr: committed to a new branch …"
  assert_eq "[doc-superpowers] draft release notes" "$(git -C "$dir/origin.git" log -1 --format=%s doc-superpowers/release-notes-1 2>/dev/null)" "…pushed"
  assert_contains "$(cat "$shim/calls" 2>/dev/null)" "pr create --base feature --head doc-superpowers/release-notes-1" "…and a PR opened against the base"
  _cc_reset "$dir"
  echo '# D10' > "$clone/docs/d.md"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" PATH="$shim:$BASH_PATH" -- "$cc" --allow docs/ \
    --message "[doc-superpowers] draft release notes" --push-to doc-superpowers/release-notes-1 --open-pr feature || rc=$?
  assert_eq "1" "$rc" "--open-pr onto a branch that already exists: exits 1 (it only ever creates one)"
  _cc_reset "$dir"

  # The branch was deleted (the PR merged) while the run waited: nothing to recreate.
  git -C "$dir/origin.git" update-ref -d refs/heads/feature
  echo '# D11' > "$clone/docs/d.md"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "0|false" "$rc|$(_out "$out" committed)" "the target branch is gone: exits 0, commits nothing …"
  assert_eq "" "$(git -C "$dir/origin.git" for-each-ref refs/heads/feature)" "…and does not recreate it"
}

test_i8_pr_guard() {
  echo "Test: pr-guard.sh — a PR comment runs the agent only for a same-repository PR"
  local repo out rc shim
  repo=$(new_repo)
  out="$(harness_mktemp_d step)/out"
  shim=$(harness_mktemp_d gh-guard)
  printf '#!/usr/bin/env bash\n[ "${FAKE_GH_RC:-0}" = 0 ] || exit "$FAKE_GH_RC"\nprintf "%%s\\n" "$FAKE_HEAD_REPO"\n' > "$shim/gh"
  chmod +x "$shim/gh"
  rc=0
  run_installed "$repo" "$out" PATH="$shim:$BASH_PATH" GITHUB_REPOSITORY=o/r PR_NUMBER=5 FAKE_HEAD_REPO=o/r -- "$STEPS_DIR/pr-guard.sh" || rc=$?
  assert_eq "0|true" "$rc|$(_out "$out" same_repo)" "same repository: same_repo=true"
  rc=0
  run_installed "$repo" "$out" PATH="$shim:$BASH_PATH" GITHUB_REPOSITORY=o/r PR_NUMBER=5 FAKE_HEAD_REPO=fork/r -- "$STEPS_DIR/pr-guard.sh" || rc=$?
  assert_eq "0|false" "$rc|$(_out "$out" same_repo)" "a fork: same_repo=false …"
  assert_contains "$(cat "$out.log")" "::notice::" "…announced"
  rc=0
  run_installed "$repo" "$out" PATH="$shim:$BASH_PATH" GITHUB_REPOSITORY=o/r PR_NUMBER=5 FAKE_GH_RC=1 -- "$STEPS_DIR/pr-guard.sh" || rc=$?
  assert_eq "1|" "$rc|$(_out "$out" same_repo)" "gh fails: exits 1, no answer"
  rc=0
  run_installed "$repo" "$out" PATH="$shim:$BASH_PATH" GITHUB_REPOSITORY=o/r PR_NUMBER=abc FAKE_HEAD_REPO=o/r -- "$STEPS_DIR/pr-guard.sh" || rc=$?
  assert_eq "1|" "$rc|$(_out "$out" same_repo)" "a non-numeric PR number: exits 1"
}

test_i8_freshness_gate
test_i8_freshness_output_is_bounded
test_i8_freshness_audit
test_i8_freshness_scope
test_i8_prepare_agent
test_shipped_files_name_no_personal_url
test_templates_keep_no_git_token_on_disk
test_templates_pin_jq_before_any_step_script
test_ai_steps_use_an_action_their_triggers_can_reach
test_pr_event_commit_steps_expect_the_actions_restore
test_pr_prompts_survive_the_actions_shallow_fetch
test_install_jq
test_git_token_helper_answers_only_for_the_jobs_host
test_i8_commit_changes
test_i8_pr_guard

# ============================================================================
# I-9: the fragment producer (extract-context, commit-and-push, update-pr-body)
# ============================================================================
echo
echo "=== I-9 fragment producer ==="

test_i9_extract_context_watermark_is_the_recorded_checkout() {
  # The old rebase-retry left sentinels on top of commits pushed mid-run; the
  # sentinel records the checkout it was drafted from, and that — not the
  # last commit touching the fragment — is where "new" starts.
  echo "Test: I-9 extract-context — new_commits start at the checkout the last sentinel recorded; bot commits are not PR work"
  local work shim out rc s form
  for form in trailer subject; do
    work=$(new_repo)
    git -C "$work" checkout -q -b feature/x
    commit_file "$work" a.txt a "feat: a"
    commit_file "$work" b.txt b "feat: b"
    s=$(git -C "$work" rev-parse HEAD)
    commit_file "$work" c.txt c "feat: mid-run push"
    sealed_fragment "$work/RELEASE-NOTES.next/PR-42.md" 42 $'### Added\n- a, b\n'
    git -C "$work" add RELEASE-NOTES.next
    if [ "$form" = trailer ]; then
      git -C "$work" commit -q -m "[doc-superpowers] sync PR-42 release notes (${s:0:7})" -m "Doc-Superpowers-Drafted-From: $s"
    else
      git -C "$work" commit -q -m "[doc-superpowers] sync PR-42 release notes (${s:0:7})"
    fi
    commit_file "$work" d.txt d "feat: d"
    shim=$(gh_shim '{"number": 42, "body": "", "headRefName": "feature/x", "baseRefName": "main"}')
    out="$work/ctx.json"
    rc=0
    run_extract "$work" "$shim" 42 "$out" || rc=$?
    assert_eq "0" "$rc" "($form) exits 0"
    assert_eq "feat: mid-run push|feat: d" "$(subjects "$out" new_commits)" \
      "($form) new_commits = everything after the recorded checkout (the mid-run push included)"
    assert_eq "feat: a|feat: b|feat: mid-run push|feat: d" "$(subjects "$out" full_commits)" \
      "($form) full_commits leaves out the bot's sync commit"
  done
}

test_i9_extract_context_hash_state() {
  echo "Test: I-9 extract-context — existing_fragment_hash_valid and existing_fragment_no_notes are computed, not left to the agent"
  local work
  work=$(new_repo)
  git -C "$work" checkout -q -b feat/x
  sealed_fragment "$work/RELEASE-NOTES.next/PR-9.md" 9 $'### Added\n- nine\n'
  local shim out rc=0
  shim=$(gh_shim '{"number": 9, "body": "", "headRefName": "feat/x", "baseRefName": "main"}')
  out="$work/ctx.json"
  run_extract "$work" "$shim" 9 "$out" || rc=$?
  assert_eq "0|true|false|false" \
    "$rc|$(jq -r '.existing_fragment_hash_valid' "$out" 2>/dev/null)|$(jq -r '.existing_fragment_no_notes' "$out" 2>/dev/null)|$(jq -r '.existing_fragment_corrupt' "$out" 2>/dev/null)" \
    "a sealed fragment: hash valid, not no-notes, not corrupt"
  printf '<!-- doc-superpowers:fragment PR-9 -->\n<!-- doc-superpowers:hash deadbeef -->\n### Added\n- nine\n' > "$work/RELEASE-NOTES.next/PR-9.md"
  rc=0
  run_extract "$work" "$shim" 9 "$out" || rc=$?
  assert_eq "0|false" "$rc|$(jq -r '.existing_fragment_hash_valid' "$out" 2>/dev/null)" "a hand-edited fragment: hash not valid"
  sealed_fragment "$work/RELEASE-NOTES.next/PR-9.md" 9 $'<!-- doc-superpowers:no-notes -->\n'
  rc=0
  run_extract "$work" "$shim" 9 "$out" || rc=$?
  assert_eq "0|true|true" "$rc|$(jq -r '.existing_fragment_no_notes' "$out" 2>/dev/null)|$(jq -r '.existing_fragment_hash_valid' "$out" 2>/dev/null)" \
    "the no-notes marker: no_notes true"
  rm -f "$work/RELEASE-NOTES.next/PR-9.md"
  rc=0
  run_extract "$work" "$shim" 9 "$out" || rc=$?
  assert_eq "0|false|false" "$rc|$(jq -r '.existing_fragment_hash_valid' "$out" 2>/dev/null)|$(jq -r '.existing_fragment_no_notes' "$out" 2>/dev/null)" \
    "no fragment: both false"
}

test_i9_extract_context_never_reads_a_symlink() {
  echo "Test: I-9 extract-context — a fragment that is a symbolic link is corrupt and never read"
  local work shim out rc=0
  work=$(new_repo)
  git -C "$work" checkout -q -b feat/x
  printf 'TOP-SECRET-TOKEN\n' > "$work/secret.txt"
  mkdir -p "$work/RELEASE-NOTES.next"
  ln -s ../secret.txt "$work/RELEASE-NOTES.next/PR-5.md"
  shim=$(gh_shim '{"number": 5, "body": "", "headRefName": "feat/x", "baseRefName": "main"}')
  out="$work/ctx.json"
  run_extract "$work" "$shim" 5 "$out" || rc=$?
  assert_eq "0|true|null" "$rc|$(jq -r '.existing_fragment_corrupt' "$out" 2>/dev/null)|$(jq -r '.existing_fragment' "$out" 2>/dev/null)" \
    "exits 0; corrupt, not read"
  assert_not_contains "$(cat "$out")" "TOP-SECRET" "the link target never reaches context.json"
}

test_i9_extract_context_large_payloads() {
  # Payloads go to jq through files, never argv: one argument is capped at
  # 128 KiB on Linux and argv+env at ~1 MiB on macOS.
  echo "Test: I-9 extract-context — a 1.2 MB PR body and a 600 KB fragment (E2BIG through argv)"
  local work json shim out rc=0 big
  work=$(new_repo)
  git -C "$work" checkout -q -b feat/x
  commit_file "$work" a.txt a "feat: a"
  json=$(harness_mktemp big-pr)
  big=$(harness_mktemp big-body)
  head -c 1200000 /dev/zero | tr '\0' 'x' > "$big"
  jq -n --rawfile b "$big" '{number: 7, body: $b, headRefName: "feat/x", baseRefName: "main"}' > "$json"
  sealed_fragment "$work/RELEASE-NOTES.next/PR-7.md" 7 "$(printf '### Added\n'; head -c 600000 /dev/zero | tr '\0' 'y'; printf '\n')"
  shim=$(gh_shim_file "$json")
  out="$work/ctx.json"
  run_extract "$work" "$shim" 7 "$out" || rc=$?
  assert_eq "0" "$rc" "exits 0 (stderr: $(head -c 200 "$out.err" 2>/dev/null))"
  assert_eq "1200000|false|true" \
    "$(jq -r '.pr_body | length' "$out" 2>/dev/null)|$(jq -r '.existing_fragment_corrupt' "$out" 2>/dev/null)|$(jq -r '.existing_fragment_hash_valid' "$out" 2>/dev/null)" \
    "the whole body and the fragment reach context.json"
}

# cp_run <clone> <out> <pr> [VAR=value…]: commit-and-push.sh as the step runs it.
cp_run() {
  local clone="$1" out="$2" pr="$3" rc=0
  shift 3
  : > "$out"
  ( cd "$clone" && env GITHUB_OUTPUT="$out" GITHUB_HEAD_REF=feature "$@" "$COMMIT_SCRIPT" "$pr" ) > "$out.log" 2>&1 || rc=$?
  return "$rc"
}

test_i9_commit_never_restores_a_force_push() {
  # The P1: a human force-pushes away a commit (here one that leaked a
  # secret) while the run drafts. The old fast-forward push and its rebase
  # retry both put it back.
  echo "Test: I-9 commit-and-push — a force-push during the run is never undone"
  local dir out rc tip
  dir=$(origin_and_clone)
  out="$dir/gh-output"
  ( cd "$dir/seed" && echo leak > secret.txt && git add secret.txt && git -c commit.gpgsign=false commit -q -m "oops: secret" && git push -q origin feature )
  git -C "$dir/clone" pull -q origin feature
  # Removed: the branch is reset behind the checkout.
  git -C "$dir/origin.git" update-ref refs/heads/feature "$(git -C "$dir/clone" rev-parse HEAD~1)"
  tip=$(git -C "$dir/origin.git" rev-parse feature)
  write_fragment_file "$dir/clone" 11 thing
  rc=0
  cp_run "$dir/clone" "$out" 11 || rc=$?
  assert_eq "1" "$rc" "the branch was reset behind the checkout: exits 1 (a visible refusal)"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error::"
  assert_eq "$tip" "$(git -C "$dir/origin.git" rev-parse feature)" "…and the removed commit is not pushed back"
  # Rewritten: the secret commit replaced by an amended one.
  (
    cd "$dir/seed" && git fetch -q origin && git reset -q --hard origin/feature
    echo fixed > fixed.txt && git add fixed.txt && git -c commit.gpgsign=false commit -q -m "fix: without the secret"
    git push -q origin HEAD:feature
  )
  tip=$(git -C "$dir/origin.git" rev-parse feature)
  rc=0
  cp_run "$dir/clone" "$out" 11 || rc=$?
  assert_eq "0" "$rc" "the branch was rewritten with new work: superseded, exits 0"
  assert_contains "$(cat "$out")" "superseded=true" "…superseded=true"
  assert_eq "$tip" "$(git -C "$dir/origin.git" rev-parse feature)" "…and nothing is pushed on top of it"
  assert_true "…the secret never returns to the branch" test -z "$(git -C "$dir/origin.git" log --format=%s feature | grep -x 'oops: secret' || true)"
}

test_i9_commit_moved_only_by_the_bot() {
  echo "Test: I-9 commit-and-push — the branch moved only by [doc-superpowers] commits: exit 1 (commit-changes.sh's rule)"
  local dir out rc=0
  dir=$(origin_and_clone)
  out="$dir/gh-output"
  ( cd "$dir/seed" && echo x > x.txt && git add x.txt && git -c commit.gpgsign=false commit -q -m "[doc-superpowers] update stale docs" && git push -q origin feature )
  write_fragment_file "$dir/clone" 12 thing
  cp_run "$dir/clone" "$out" 12 || rc=$?
  assert_eq "1|" "$rc|$(sed -n 's/^superseded=//p' "$out")" "exits 1, not superseded"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error::"
}

test_i9_commit_seals_the_fragment() {
  echo "Test: I-9 commit-and-push — writes the line-2 hash itself and records the checkout in the sentinel"
  local dir out rc=0 head f
  dir=$(origin_and_clone)
  out="$dir/gh-output"
  head=$(git -C "$dir/clone" rev-parse HEAD)
  f="$dir/clone/RELEASE-NOTES.next/PR-13.md"
  mkdir -p "$(dirname "$f")"
  printf '<!-- doc-superpowers:fragment PR-13 -->\n<!-- doc-superpowers:hash -->\n### Added\n- thirteen\n' > "$f"
  cp_run "$dir/clone" "$out" 13 || rc=$?
  assert_eq "0" "$rc" "exits 0 (log: $(head -c 300 "$out.log"))"
  git -C "$dir/origin.git" show feature:RELEASE-NOTES.next/PR-13.md > "$dir/pushed.md" 2>/dev/null || true
  assert_eq "<!-- doc-superpowers:hash $(_payload_sha "$dir/pushed.md") -->" "$(sed -n 2p "$dir/pushed.md")" \
    "the pushed fragment's line 2 is the hash of lines 3+"
  assert_eq $'<!-- doc-superpowers:fragment PR-13 -->\n### Added\n- thirteen' "$(sed 2d "$dir/pushed.md")" "…and the rest is as written"
  assert_true "the sync subject is the sentinel form" grep -qE "$SENTINEL_SUBJECT_RE" <<<"$(git -C "$dir/origin.git" log -1 --format=%s feature)"
  assert_contains "$(git -C "$dir/origin.git" log -1 --format=%B feature)" "Doc-Superpowers-Drafted-From: $head" \
    "…and records the checkout it was drafted from"
  assert_contains "$(cat "$out")" "committed=true" "committed=true in GITHUB_OUTPUT"
  # Line 2 left out altogether: inserted.
  printf '<!-- doc-superpowers:fragment PR-13 -->\n### Added\n- thirteen, reworded\n' > "$f"
  rc=0
  cp_run "$dir/clone" "$out" 13 || rc=$?
  git -C "$dir/origin.git" show feature:RELEASE-NOTES.next/PR-13.md > "$dir/pushed.md" 2>/dev/null || true
  assert_eq "0|<!-- doc-superpowers:hash $(_payload_sha "$dir/pushed.md") -->|- thirteen, reworded" \
    "$rc|$(sed -n 2p "$dir/pushed.md")|$(sed -n 4p "$dir/pushed.md")" "no hash line written: one is inserted"
}

test_i9_commit_never_overwrites_a_hand_edit() {
  echo "Test: I-9 commit-and-push — never overwrites a fragment a human edited (its hash no longer matches)"
  local dir out rc head before
  dir=$(origin_and_clone)
  out="$dir/gh-output"
  (
    cd "$dir/clone" || exit 1
    mkdir -p RELEASE-NOTES.next
    printf '<!-- doc-superpowers:fragment PR-14 -->\n<!-- doc-superpowers:hash 0000 -->\n### Added\n- worded by a human\n' > RELEASE-NOTES.next/PR-14.md
    git add RELEASE-NOTES.next && git -c commit.gpgsign=false commit -q -m "docs: my own wording" && git push -q origin feature
  )
  head=$(git -C "$dir/clone" rev-parse HEAD)
  before=$(hash_file "$dir/clone/RELEASE-NOTES.next/PR-14.md")
  rc=0
  cp_run "$dir/clone" "$out" 14 || rc=$?
  assert_eq "0|$before" "$rc|$(hash_file "$dir/clone/RELEASE-NOTES.next/PR-14.md")" \
    "left alone: exits 0 and the file is not re-sealed"
  printf '<!-- doc-superpowers:fragment PR-14 -->\n<!-- doc-superpowers:hash -->\n### Added\n- the bot rewrote it\n' > "$dir/clone/RELEASE-NOTES.next/PR-14.md"
  rc=0
  cp_run "$dir/clone" "$out" 14 || rc=$?
  assert_eq "1" "$rc" "rewritten by the agent: refused (exit 1)"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error::"
  assert_eq "$head|$head" "$(git -C "$dir/clone" rev-parse HEAD)|$(git -C "$dir/origin.git" rev-parse feature)" "…nothing committed or pushed"
}

test_i9_commit_refuses_a_malformed_fragment() {
  echo "Test: I-9 commit-and-push — a wrong line-1 marker, an empty body or a symbolic link is refused"
  local dir out rc head f
  dir=$(origin_and_clone)
  out="$dir/gh-output"
  head=$(git -C "$dir/clone" rev-parse HEAD)
  f="$dir/clone/RELEASE-NOTES.next/PR-15.md"
  mkdir -p "$(dirname "$f")"
  printf '<!-- doc-superpowers:fragment PR-51 -->\n<!-- doc-superpowers:hash -->\n### Added\n- x\n' > "$f"
  rc=0; cp_run "$dir/clone" "$out" 15 || rc=$?
  assert_eq "1" "$rc" "line 1 names another PR: exits 1"
  printf '<!-- doc-superpowers:fragment PR-15 -->\n<!-- doc-superpowers:hash -->\n\n' > "$f"
  rc=0; cp_run "$dir/clone" "$out" 15 || rc=$?
  assert_eq "1" "$rc" "no notes under the markers: exits 1"
  rm -f "$f"
  ln -s ../seed.txt "$f"
  rc=0; cp_run "$dir/clone" "$out" 15 || rc=$?
  assert_eq "1" "$rc" "a symbolic link: exits 1"
  assert_eq "$head" "$(git -C "$dir/origin.git" rev-parse feature)" "nothing pushed"
}

test_i9_pr_release_queued_behind_itself() {
  # T9 hand-off: run(P1) checked out before P2 landed. It used to rebase its
  # fragment onto P2 and push, so run(P2) found a sentinel at HEAD and skipped
  # — the fragment never saw P2. Now run(P1) is superseded and run(P2)
  # drafts from the tip.
  echo "Test: I-9 two queued pr-release runs — the fragment ends up drafted from the final tip"
  local dir out rc p2 shim clone2
  dir=$(origin_and_clone)
  out="$dir/gh-output"
  shim=$(gh_shim '{"number": 3, "body": "", "headRefName": "feature", "baseRefName": "main"}')
  ( cd "$dir/seed" && echo b > b.txt && git add b.txt && git -c commit.gpgsign=false commit -q -m "feat: b (P2)" && git push -q origin feature )
  p2=$(git -C "$dir/origin.git" rev-parse feature)
  # run(P1): its checkout predates P2.
  write_fragment_file "$dir/clone" 3 "a only"
  rc=0; cp_run "$dir/clone" "$out" 3 || rc=$?
  assert_eq "0|$p2" "$rc|$(git -C "$dir/origin.git" rev-parse feature)" "run(P1): superseded, pushes nothing"
  # run(P2): checks out the tip.
  clone2="$dir/clone2"
  git clone -q --branch feature "$dir/origin.git" "$clone2"
  git -C "$clone2" config user.email t@t.com
  git -C "$clone2" config user.name t
  rc=0; ( cd "$clone2" && run_step "$out" "$SENTINEL_SCRIPT" ) || rc=$?
  assert_eq "skip=false" "$(cat "$out")" "run(P2): HEAD is P2, not a sentinel — it drafts"
  rc=0; run_extract "$clone2" "$shim" 3 "$dir/ctx.json" || rc=$?
  assert_eq "0|feat: a|feat: b (P2)" "$rc|$(subjects "$dir/ctx.json" new_commits)" "run(P2): new_commits carry P2"
  write_fragment_file "$clone2" 3 "a and b"
  rc=0; cp_run "$clone2" "$out" 3 || rc=$?
  assert_eq "0" "$rc" "run(P2): commits and pushes"
  assert_contains "$(git -C "$dir/origin.git" log -1 --format=%B feature)" "Doc-Superpowers-Drafted-From: $p2" "the pushed fragment was drafted from P2"
  assert_eq "$p2" "$(git -C "$dir/origin.git" rev-parse feature~1)" "…and sits directly on P2"
  # A later push: the watermark is P2, so only the new commit is new.
  ( cd "$dir/seed" && git fetch -q origin && git reset -q --hard origin/feature && echo c > c.txt && git add c.txt && git -c commit.gpgsign=false commit -q -m "feat: c (P3)" && git push -q origin HEAD:feature )
  git -C "$clone2" pull -q origin feature
  rc=0; run_extract "$clone2" "$shim" 3 "$dir/ctx.json" || rc=$?
  assert_eq "0|feat: c (P3)" "$rc|$(subjects "$dir/ctx.json" new_commits)" "the next run: only P3 is new"
}

test_i9_update_pr_body_order_and_fences() {
  echo "Test: I-9 update-pr-body — END before START is refused; markers inside code fences are ignored"
  local body out rc=0
  body=$'intro\n<!-- doc-superpowers:end -->\nmiddle\n<!-- doc-superpowers:start -->\noutro'
  out=$(printf 'x' | DOC_SUPERPOWERS_DRY_RUN=1 DOC_SUPERPOWERS_EXISTING_BODY="$body" "$UPDATE_SCRIPT" 1 2>&1) || rc=$?
  assert_eq "1" "$rc" "END before START: exits 1"
  assert_contains "$out" "before" "…saying the markers are out of order"
  body=$'How to use it:\n```\n<!-- doc-superpowers:start -->\nexample\n<!-- doc-superpowers:end -->\n```\nend of prose'
  rc=0
  out=$(printf 'managed' | DOC_SUPERPOWERS_DRY_RUN=1 DOC_SUPERPOWERS_EXISTING_BODY="$body" "$UPDATE_SCRIPT" 1 2>&1) || rc=$?
  assert_eq "0" "$rc" "only fenced markers: exits 0"
  assert_eq "$body"$'\n\n<!-- doc-superpowers:start -->\nmanaged\n<!-- doc-superpowers:end -->' "$out" \
    "…the fenced example is left intact and a new section is appended"
  body=$'~~~\necho "<!-- doc-superpowers:start -->"\n~~~\n<!-- doc-superpowers:start -->\nold\n<!-- doc-superpowers:end -->'
  rc=0
  out=$(printf 'new' | DOC_SUPERPOWERS_DRY_RUN=1 DOC_SUPERPOWERS_EXISTING_BODY="$body" "$UPDATE_SCRIPT" 1 2>&1) || rc=$?
  assert_eq "0" "$rc" "a fenced mid-line marker is not an error"
  assert_eq $'~~~\necho "<!-- doc-superpowers:start -->"\n~~~\n<!-- doc-superpowers:start -->\nnew\n<!-- doc-superpowers:end -->' "$out" \
    "…and only the real section is replaced"
}

test_i9_pr_release_template() {
  echo "Test: I-9 doc-pr-release.yml — gated on run == 'true'; the agent computes no hash; verify knows 'superseded'"
  yaml_unavailable "i9_pr_release_template" && return 0
  local json gates ai tools prompt verify_env
  json=$(_yaml_json "$TEMPLATE_DIR/doc-pr-release.yml")
  assert_eq "" "$(jq -r '[.jobs[].steps[] | .if // empty | select(contains("new_commits_len"))] | join(" ; ")' <<<"$json")" \
    "no step gates on new_commits_len (a skipped context step left it '', and '' != '0' ran the agent)"
  gates=$(jq -r '[.jobs[].steps[] | select(.id != "pr" and .id != "sentinel" and .id != "context")
    | select((.uses // "") | startswith("actions/checkout@") | not)
    | select((.run // "") | endswith("install-jq.sh") | not) | (.if // "none")] | unique | join(" ; ")' <<<"$json")
  assert_eq "steps.context.outputs.run == 'true'" "$gates" "every step after the context step runs only when run == 'true'"
  ai=$(jq -c --arg u "$AI_USES" '[.jobs[].steps[] | select((.uses // "") | startswith($u))][0]' <<<"$json")
  tools=$(jq -r "$_JQ_TOOLS"' tools | join(",")' <<<"$ai")
  prompt=$(jq -r '.with.prompt' <<<"$ai")
  for t in sha256sum shasum tail openssl; do
    assert_not_contains "$tools" "Bash($t" "the agent is not given $t (commit-and-push.sh seals the fragment)"
  done
  for t in sha256sum shasum "tail -n" openssl; do
    assert_not_contains "$prompt" "$t" "the prompt does not ask for $t"
  done
  assert_contains "$prompt" ".existing_fragment_hash_valid" "the prompt reads the computed hash state"
  assert_contains "$prompt" "doc-superpowers:no-notes" "the prompt knows the explicit no-notes state"
  assert_eq "commit" "$(jq -r '.jobs[].steps[] | select((.run // "") | startswith(".github/scripts/doc-pr-release/commit-and-push.sh")) | .id' <<<"$json")" \
    "the commit step has id: commit"
  verify_env=$(jq -r '.jobs[].steps[] | select((.run // "") | startswith(".github/scripts/doc-superpowers-steps/verify-fragment.sh")) | .env.SUPERSEDED // ""' <<<"$json")
  assert_eq '${{ steps.commit.outputs.superseded }}' "$verify_env" "verify-fragment gets the commit step's superseded output"
}

test_i9_pr_release_template

test_i9_extract_context_watermark_is_the_recorded_checkout
test_i9_extract_context_hash_state
test_i9_extract_context_never_reads_a_symlink
test_i9_extract_context_large_payloads
test_i9_commit_never_restores_a_force_push
test_i9_commit_moved_only_by_the_bot
test_i9_commit_seals_the_fragment
test_i9_commit_never_overwrites_a_hand_edit
test_i9_commit_refuses_a_malformed_fragment
test_i9_pr_release_queued_behind_itself
test_i9_update_pr_body_order_and_fences

test_i9_update_pr_body_unclosed_fence() {
  # Fix round 1: a body ending inside an unclosed fence hid the markers, so
  # every run appended one more section (inside the code block).
  echo "Test: I-9 update-pr-body — an unclosed fence: refused rather than appended; a section before it is still replaced"
  local body out rc=0 again
  body=$'Repro:\n```\nstack trace line 1\nstack trace line 2'
  out=$(printf 'managed' | DOC_SUPERPOWERS_DRY_RUN=1 DOC_SUPERPOWERS_EXISTING_BODY="$body" "$UPDATE_SCRIPT" 1 2>&1) || rc=$?
  assert_eq "1" "$rc" "no section and an unclosed fence: exits 1 (nothing appended)"
  assert_contains "$out" "unclosed code fence" "…saying why"
  body=$'<!-- doc-superpowers:start -->\nold\n<!-- doc-superpowers:end -->\nRepro:\n```\nstack trace'
  rc=0
  out=$(printf 'new' | DOC_SUPERPOWERS_DRY_RUN=1 DOC_SUPERPOWERS_EXISTING_BODY="$body" "$UPDATE_SCRIPT" 1 2>&1) || rc=$?
  assert_eq $'0|<!-- doc-superpowers:start -->\nnew\n<!-- doc-superpowers:end -->\nRepro:\n```\nstack trace' "$rc|$out" \
    "a section before the unclosed fence is replaced in place"
  rc=0
  again=$(printf 'new' | DOC_SUPERPOWERS_DRY_RUN=1 DOC_SUPERPOWERS_EXISTING_BODY="$out" "$UPDATE_SCRIPT" 1 2>&1) || rc=$?
  assert_eq "0|$out" "$rc|$again" "…and a second run changes nothing (one section, idempotent)"
}

test_i9_fence_parser_is_one_parser() {
  # doc-tools.sh is vendored as one self-contained file, so it keeps its own
  # copy of update-pr-body.sh's fence parser: the same text, and the same
  # verdicts on the same fixtures.
  echo "Test: I-9 the fence parser of doc-tools.sh and update-pr-body.sh — identical text, identical verdicts"
  local a b fx opener closer fenced closes dir list secs problem body out rc dt_fenced dt_closes ub_fenced ub_closes
  a=$(sed -n '/^# --- fence parser (/,/^# --- end fence parser$/p' "$REPO_ROOT/scripts/doc-tools.sh" 2>/dev/null) || a=""
  b=$(sed -n '/^# --- fence parser (/,/^# --- end fence parser$/p' "$HELPERS_DIR/update-pr-body.sh" 2>/dev/null) || b=""
  assert_true "doc-tools.sh carries the marked fence parser" test -n "$a"
  assert_eq "$a" "$b" "update-pr-body.sh carries it byte for byte"
  # <opener>|<closer>|<is the line after the opener fenced>|<does the closer close it>
  for fx in '```|```|y|y' '~~~|~~~|y|y' '````|```|y|n' '```|````|y|y' '```js|```|y|y' '  ```|```|y|y' \
            '~~~|```|y|n' '```|``` x|y|n' '``` `x`|```|n|-'; do
    opener=${fx%%|*}; fx=${fx#*|}; closer=${fx%%|*}; fx=${fx#*|}; fenced=${fx%%|*}; closes=${fx#*|}
    dir=$(harness_mktemp_d fence)
    mkdir -p "$dir/RELEASE-NOTES.next"
    printf '<!-- doc-superpowers:fragment PR-1 -->\n<!-- doc-superpowers:hash -->\n### Added\n- a\n%s\n### Inside\n%s\n' \
      "$opener" "$closer" > "$dir/RELEASE-NOTES.next/PR-1.md"
    list=$(cd "$dir" && "$DOC_TOOLS_SCRIPT" fragments list 2>/dev/null) || list="[]"
    secs=$(jq -r '.[0].sections | join(",")' <<<"$list")
    problem=$(jq -r '.[0].problem // ""' <<<"$list")
    dt_fenced=y; [ "$secs" = "Added" ] || dt_fenced=n
    dt_closes=y; [ "$problem" != "an unclosed code fence" ] || dt_closes=n
    body=$(printf 'intro\n%s\n<!-- doc-superpowers:start -->\nold\n<!-- doc-superpowers:end -->\n%s' "$opener" "$closer")
    rc=0
    out=$(printf 'new' | DOC_SUPERPOWERS_DRY_RUN=1 DOC_SUPERPOWERS_EXISTING_BODY="$body" "$UPDATE_SCRIPT" 1 2>&1) || rc=$?
    ub_fenced=n; ub_closes=y
    case "$out" in *$'\nold\n'*) ub_fenced=y ;; esac
    if [ "$rc" -ne 0 ]; then ub_fenced=y; ub_closes=n; fi
    assert_eq "$fenced|$fenced" "$dt_fenced|$ub_fenced" "'$opener' … '$closer': both see the next line as fenced=$fenced"
    if [ "$closes" != "-" ]; then
      assert_eq "$closes|$closes" "$dt_closes|$ub_closes" "'$opener' … '$closer': both see it closed=$closes"
    fi
  done
}

test_i9_hash_line_rule_is_one_rule() {
  echo "Test: I-9 the line-2 hash-line rule — one form in fragment-lib.sh and doc-tools.sh, same verdicts"
  local lib="$HELPERS_DIR/fragment-lib.sh" n v1 v2 fx line want lib_says dt_says dir list
  for n in HASH_LINE_RE HASH_RE; do
    v1=$(sed -n "s/^FRAG_${n}=//p" "$lib" 2>/dev/null) || v1=""
    v2=$(sed -n "s/^_FRAG_${n}=//p" "$REPO_ROOT/scripts/doc-tools.sh" 2>/dev/null) || v2=""
    assert_true "fragment-lib.sh defines FRAG_$n" test -n "$v1"
    assert_eq "$v1" "$v2" "doc-tools.sh's _FRAG_$n is byte-identical"
  done
  # <line 2>|<is it a hash line>
  for fx in '<!-- doc-superpowers:hash -->|y' '<!-- doc-superpowers:hash abc123 -->|y' \
            '<!-- doc-superpowers:hash a>b -->|y' '<!-- doc-superpowers:hash abc -->  |y' \
            '<!-- doc-superpowers:hash x y -->|n' '<!-- doc-superpowers:hash-->|n' \
            '<!-- doc-superpowers:hashes abc -->|n' '<!-- doc-superpowers:hash abc --> x|n'; do
    line=${fx%|*}; want=${fx##*|}
    lib_says=$("$BASH_BIN" -c '. "$1"; if frag_is_hash_line "$(frag_trimmed "$2")"; then echo y; else echo n; fi' _ "$lib" "$line" 2>/dev/null) \
      || lib_says="<fragment-lib.sh failed>"
    dir=$(harness_mktemp_d hashline)
    mkdir -p "$dir/RELEASE-NOTES.next"
    printf '<!-- doc-superpowers:fragment PR-1 -->\n%s\n### Added\n- x\n' "$line" > "$dir/RELEASE-NOTES.next/PR-1.md"
    list=$(cd "$dir" && "$DOC_TOOLS_SCRIPT" fragments list 2>/dev/null) || list="[]"
    # Not a hash line: it is the first line of the notes — text before the first heading.
    dt_says=y; [ "$(jq -r '.[0].problem // ""' <<<"$list")" != "text before the first ### heading" ] || dt_says=n
    assert_eq "$want|$want" "$lib_says|$dt_says" "line 2 '$line': a hash line=$want for the helpers and the consumer"
  done
}

test_i9_fragment_lib_ships_with_the_helpers() {
  echo "Test: I-9 fragment-lib.sh ships wherever the doc-pr-release helpers do, and the installed helpers find it"
  local repo rc out
  repo=$(new_repo)
  rc=0
  ( cd "$repo" && "$DOC_TOOLS_SCRIPT" tools install --helper doc-pr-release >/dev/null 2>&1 ) || rc=$?
  assert_eq "0" "$rc" "tools install --helper doc-pr-release exits 0"
  assert_file_exists "$repo/.github/scripts/doc-pr-release/fragment-lib.sh" "…and ships fragment-lib.sh"
  _need_all_repo "i9_fragment_lib_ships_with_the_helpers" || return 0
  assert_file_exists "$ALL_REPO/.github/scripts/doc-pr-release/fragment-lib.sh" "install --ci (doc-pr-release) ships fragment-lib.sh"
  out="$(harness_mktemp_d step)/out"
  rc=0
  run_installed "$ALL_REPO" "$out" PR_NUMBER=5 -- .github/scripts/doc-superpowers-steps/verify-fragment.sh || rc=$?
  assert_eq "1" "$rc" "the installed verify-fragment.sh runs (no fragment: exit 1) …"
  assert_contains "$(cat "$out.log")" "silently skipped" "…for the right reason, having sourced ../doc-pr-release/fragment-lib.sh"
  rc=0
  run_installed "$ALL_REPO" "$out" -- .github/scripts/doc-pr-release/commit-and-push.sh 5 || rc=$?
  assert_eq "0" "$rc" "the installed commit-and-push.sh runs (no fragment: exit 0) …"
  assert_contains "$(cat "$out.log")" "No fragment" "…having sourced both of its libraries"
}

test_i9_commit_rejected_push() {
  # Fix round 1: the path after origin rejects the push. A pre-receive hook
  # on origin does what a concurrent writer would (move or delete the
  # branch) and rejects this push.
  echo "Test: I-9 commit-and-push — a rejected push: branch deleted → 0; moved by someone → superseded; by the bot → 1; unchanged → 1"
  local dir out rc head human bot c
  dir=$(origin_and_clone)
  out="$dir/gh-output"
  (
    cd "$dir/seed" || exit 1
    git fetch -q origin && git reset -q --hard origin/feature
    echo h > h.txt && git add h.txt && git -c commit.gpgsign=false commit -q -m "fix: a human push"
    git push -q origin HEAD:refs/heads/human-side
    git reset -q --hard HEAD~1
    echo b > b.txt && git add b.txt && git -c commit.gpgsign=false commit -q -m "[doc-superpowers] update stale docs"
    git push -q origin HEAD:refs/heads/bot-side
  ) >/dev/null 2>&1
  human=$(git -C "$dir/origin.git" rev-parse human-side)
  bot=$(git -C "$dir/origin.git" rev-parse bot-side)
  head=$(git -C "$dir/clone" rev-parse HEAD)
  printf '#!/bin/sh\nunset GIT_QUARANTINE_PATH GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES\ncase "$(cat "%s/hook-action" 2>/dev/null)" in\n  delete) git update-ref -d refs/heads/feature ;;\n  human) git update-ref refs/heads/feature %s ;;\n  bot) git update-ref refs/heads/feature %s ;;\nesac\necho "pre-receive: rejected by the test" >&2\nexit 1\n' \
    "$dir" "$human" "$bot" > "$dir/origin.git/hooks/pre-receive"
  chmod +x "$dir/origin.git/hooks/pre-receive"
  for c in delete human bot none; do
    git -C "$dir/origin.git" update-ref refs/heads/feature "$head"
    git -C "$dir/clone" reset -q --hard "$head"
    git -C "$dir/clone" clean -qfd
    echo "$c" > "$dir/hook-action"
    write_fragment_file "$dir/clone" 21 thing
    rc=0
    cp_run "$dir/clone" "$out" 21 || rc=$?
    case "$c" in
      delete)
        assert_eq "0|committed=false|" "$rc|$(grep '^committed=' "$out" | tail -n 1)|$(git -C "$dir/origin.git" for-each-ref refs/heads/feature)" \
          "rejected, the branch deleted meanwhile: exit 0, nothing pushed, not recreated"
        assert_contains "$(cat "$out.log")" "was deleted at origin during this run" "…with a notice" ;;
      human)
        assert_eq "0|superseded=true|$human" "$rc|$(grep '^superseded=' "$out" | tail -n 1)|$(git -C "$dir/origin.git" rev-parse feature)" \
          "rejected, someone pushed meanwhile: superseded, exit 0, their tip kept" ;;
      bot)
        assert_eq "1|$bot" "$rc|$(git -C "$dir/origin.git" rev-parse feature)" \
          "rejected, moved only by a [doc-superpowers] commit: exit 1"
        assert_contains "$(cat "$out.log")" "::error::" "…with an ::error::" ;;
      none)
        assert_eq "1|$head" "$rc|$(git -C "$dir/origin.git" rev-parse feature)" \
          "rejected while the branch is still at the checkout: exit 1, nothing forced"
        assert_contains "$(cat "$out.log")" "failed while the branch was still at the checkout" "…saying so" ;;
    esac
  done
}

test_i9_update_pr_body_unclosed_fence
test_i9_fence_parser_is_one_parser
test_i9_hash_line_rule_is_one_rule
test_i9_fragment_lib_ships_with_the_helpers
test_i9_commit_rejected_push


# --- Final review fix wave (CI) ----------------------------------------------

test_fw_superseded_fails_for_full_cycle() {
  # F2: superseded ends green only where the superseding push runs the
  # workflow again (doc-audit-update on push, doc-pr-release on synchronize).
  # doc-pr-full-cycle runs only when the PR is opened: its superseded run fails.
  echo "Test: FW S-I3 commit-changes.sh --superseded-fails: someone's push during the run fails it (re-run), nothing committed"
  local dir clone out rc head tip cc="$STEPS_DIR/commit-changes.sh"
  local args=(--allow docs/ --allow-index-keys --message "[doc-superpowers] pr docs: review, update, diagrams, sync" --push-to feature)
  dir=$(cc_fixture) || { assert_true "fixture" false; return 0; }
  clone="$dir/clone"
  out="$(harness_mktemp_d step)/out"
  head=$(git -C "$clone" rev-parse HEAD)
  (
    cd "$dir/seed" || exit 1
    git fetch -q origin 2>/dev/null
    git reset -q --hard origin/feature
    echo human > human.txt
    git add human.txt
    git -c commit.gpgsign=false commit -q -m "human push"
    git push -q origin HEAD:feature
  ) >/dev/null 2>&1
  tip=$(git -C "$dir/origin.git" rev-parse feature)
  echo '# D9' > "$clone/docs/d.md"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" --superseded-fails || rc=$?
  assert_eq "1|true|false|true" "$rc|$(_out "$out" changed)|$(_out "$out" committed)|$(_out "$out" superseded)" \
    "--superseded-fails: someone pushed during the run → exits 1 (superseded=true, no commit)"
  assert_contains "$(cat "$out.log")" "::error::doc-superpowers: superseded: feature received new commits during this run (${head:0:12}..${tip:0:12}); nothing was committed" \
    "…an ::error:: that says what happened"
  assert_contains "$(cat "$out.log")" "Re-run this workflow" "…and asks for a re-run"
  assert_eq "$tip|$head" "$(git -C "$dir/origin.git" rev-parse feature)|$(git -C "$clone" rev-parse HEAD)" \
    "…the newer tip is kept, nothing committed or pushed"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "0|true" "$rc|$(_out "$out" superseded)" "without the flag: superseded ends green (exit 0), as before"
  _cc_reset "$dir"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" --allow docs/ --check-only --superseded-fails || rc=$?
  assert_eq "2" "$rc" "--superseded-fails with --check-only: a usage error (exit 2)"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" --allow docs/ --message m --push-to new-branch --open-pr feature --superseded-fails || rc=$?
  assert_eq "2" "$rc" "--superseded-fails with --open-pr (a new branch cannot be superseded): exit 2"
}

test_fw_templates_superseded_policy() {
  echo "Test: FW S-I3 only doc-pr-full-cycle (runs on 'opened' only) passes --superseded-fails"
  local wf run
  for wf in doc-audit-update doc-pr-full-cycle doc-release; do
    run=$(grep -E '^[[:space:]]*run: .*commit-changes\.sh' "$TEMPLATE_DIR/$wf.yml" || true)
    assert_true "$wf: its commit step runs commit-changes.sh" test -n "$run"
    case "$wf" in
      doc-pr-full-cycle) assert_contains "$run" "--superseded-fails" "$wf: a superseded run fails (nothing re-runs it)" ;;
      *) assert_not_contains "$run" "--superseded-fails" "$wf: a superseded run ends green (the push re-runs it, or none can supersede)" ;;
    esac
  done
  assert_true "doc-pr-full-cycle triggers on opened only" grep -qE '^[[:space:]]*types: \[opened\]$' "$TEMPLATE_DIR/doc-pr-full-cycle.yml"
  # S-M5: a corrupt fragment (a symlink, >1 MiB: existing_fragment is null)
  # is left alone too, not overwritten under "Otherwise write".
  assert_true "doc-pr-release's Step 1 keys the hands-off branch on existing_fragment_corrupt alone" \
    grep -qF 'If `.existing_fragment_corrupt` is true, or `.existing_fragment` is' "$TEMPLATE_DIR/doc-pr-release.yml"
  # S-M2: doc-audit-update skips Dependabot (no secrets) and its own commits by
  # subject prefix (a squash commit listing them is work like any other).
  assert_true "doc-audit-update skips Dependabot's pushes" grep -qF "github.actor != 'dependabot[bot]'" "$TEMPLATE_DIR/doc-audit-update.yml"
  assert_true "…and matches its own commits by prefix" grep -qF "!startsWith(github.event.head_commit.message, '[doc-superpowers]')" "$TEMPLATE_DIR/doc-audit-update.yml"
  assert_true "…never by substring" test -z "$(grep -F "contains(github.event.head_commit.message, '[doc-superpowers]')" "$TEMPLATE_DIR/doc-audit-update.yml" || true)"
}

test_fw_commit_refuses_what_the_release_would_skip() {
  echo "Test: FW S-M6 commit-and-push — a fragment the release would skip (text before ###, a ## heading, an unclosed fence) is refused before sealing"
  local dir out rc head f case_body
  dir=$(origin_and_clone)
  out="$dir/gh-output"
  head=$(git -C "$dir/clone" rev-parse HEAD)
  f="$dir/clone/RELEASE-NOTES.next/PR-16.md"
  mkdir -p "$(dirname "$f")"
  for case_body in $'Intro text.\n### Added\n- x\n' $'## Notes\n### Added\n- x\n' $'### Fixed\n- y\n```\nopen fence\n'; do
    printf '<!-- doc-superpowers:fragment PR-16 -->\n<!-- doc-superpowers:hash -->\n%s' "$case_body" > "$f"
    rc=0
    cp_run "$dir/clone" "$out" 16 || rc=$?
    assert_eq "1" "$rc" "'$(head -n 1 <<<"$case_body")…': refused (exit 1)"
    assert_contains "$(cat "$out.log")" "would be skipped by the release" "…saying the release would skip it"
    assert_eq "$head|$head" "$(git -C "$dir/clone" rev-parse HEAD)|$(git -C "$dir/origin.git" rev-parse feature)" "…nothing committed or pushed"
    assert_eq "" "$(sed -n 2p "$f" | sed -n '/hash [0-9a-f]\{64\}/p')" "…and the file is not sealed"
  done
  printf '<!-- doc-superpowers:fragment PR-16 -->\n<!-- doc-superpowers:hash -->\n### Added\n- fine\n' > "$f"
  rc=0
  cp_run "$dir/clone" "$out" 16 || rc=$?
  assert_eq "0" "$rc" "a well-formed fragment: committed (log: $(head -c 300 "$out.log"))"
  printf '<!-- doc-superpowers:fragment PR-16 -->\n<!-- doc-superpowers:hash -->\n<!-- doc-superpowers:no-notes -->\n' > "$f"
  rc=0
  cp_run "$dir/clone" "$out" 16 || rc=$?
  assert_eq "0" "$rc" "a no-notes fragment: committed"
}

test_fw_precheck_untagged_release() {
  # P-I2: the latest version in RELEASE-NOTES.md without its tag. The nearest
  # tag (v1.0.0) took the untagged v1.1.0 release's commits for unreleased.
  echo "Test: FW P-I2 precheck.sh — an untagged release is still the last release (the commit that added its heading)"
  local work out rc stub rel
  work=$(new_repo)
  out="$work/gh-output"
  stub=$(harness_mktemp_d dtstub)
  printf '#!/bin/sh\necho "$*" >> "%s/args"\n' "$stub" > "$stub/dt"
  chmod +x "$stub/dt"
  commit_file "$work" RELEASE-NOTES.md $'# Release Notes\n\n## v1.0.0 (2026-01-01)\n\n- first' "release: v1.0.0"
  git -C "$work" tag v1.0.0
  commit_file "$work" a.txt a "feat!: drop the old API"
  commit_file "$work" RELEASE-NOTES.md $'# Release Notes\n\n## v1.1.0 (2026-02-01)\n\n- second\n\n## v1.0.0 (2026-01-01)\n\n- first' "release: v1.1.0"
  rel=$(git -C "$work" rev-parse HEAD)
  rc=0
  ( cd "$work" && DOC_TOOLS="$stub/dt" run_step "$out" "$PRECHECK_SCRIPT" ) || rc=$?
  assert_eq "0|skip=true" "$rc|$(cat "$out")" "HEAD is the untagged v1.1.0 release commit → skip=true"
  assert_contains "$(cat "$out.log")" "v1.1.0" "…naming the release"
  commit_file "$work" b.txt b "fix: b"
  : > "$stub/args"
  rc=0
  ( cd "$work" && DOC_TOOLS="$stub/dt" run_step "$out" "$PRECHECK_SCRIPT" ) || rc=$?
  assert_eq "0|skip=false" "$rc|$(cat "$out")" "one commit after it → skip=false"
  assert_contains "$(cat "$out.log")" "1 commits since v1.1.0" "…one unreleased commit, not the feat! before the release"
  assert_eq "fragments merge $rel HEAD" "$(cat "$stub/args")" "…and fragments merge starts at the release commit (never v1.0.0 or ROOT)"
  # Tagged: the tag wins.
  git -C "$work" tag v1.1.0 "$rel"
  : > "$stub/args"
  ( cd "$work" && DOC_TOOLS="$stub/dt" run_step "$out" "$PRECHECK_SCRIPT" ) || true
  assert_eq "fragments merge v1.1.0 HEAD" "$(cat "$stub/args")" "once tagged, the range starts at the tag"
  # A version heading inside a code fence is not an entry.
  work=$(new_repo)
  commit_file "$work" RELEASE-NOTES.md $'# Release Notes\n\n```\n## v9.9.9\n```' "docs: example"
  commit_file "$work" c.txt c "feat: c"
  : > "$stub/args"
  rc=0
  ( cd "$work" && DOC_TOOLS="$stub/dt" run_step "$out" "$PRECHECK_SCRIPT" ) || rc=$?
  assert_eq "0|skip=false|fragments merge ROOT HEAD" "$rc|$(cat "$out")|$(cat "$stub/args")" \
    "no version entry (a fenced heading is none) and no tag: the first release, from ROOT"
}

test_fw_release_branch_per_attempt() {
  echo "Test: FW 318 doc-release names its branch per run attempt, and the precheck skips a merge of either form"
  local work out rc subj
  assert_true "BRANCH carries github.run_attempt" \
    grep -qF 'BRANCH: doc-superpowers/release-notes-${{ github.run_id }}-${{ github.run_attempt }}' "$TEMPLATE_DIR/doc-release.yml"
  work=$(new_repo)
  out="$work/gh-output"
  for subj in "Merge pull request #12 from octo/doc-superpowers/release-notes-9876-2" \
      "Merge pull request #12 from octo/doc-superpowers/release-notes-9876"; do
    git -C "$work" commit -q --allow-empty -m "$subj"
    rc=0
    ( cd "$work" && DOC_TOOLS="$DOC_TOOLS_SCRIPT" run_step "$out" "$PRECHECK_SCRIPT" ) || rc=$?
    assert_eq "0|skip=true" "$rc|$(cat "$out")" "HEAD '$subj' → skip=true"
  done
}

test_fw_freshness_scope_quoted_names() {
  # S-M1: git quotes a name holding '"', a backslash or a tab even with
  # core.quotePath=false, and a quoted name matches no ref: the doc citing
  # it went unjudged. The scope step lists the change with `git diff -z`.
  echo "Test: FW S-M1 freshness-check.sh scope — a changed file whose name git quotes still reaches the doc citing it"
  local dir out rc base head
  dir=$(installed_repo --ci) || { assert_true "freshness fixture" false; return 0; }
  (
    cd "$dir" || exit 1
    mkdir -p docs src
    echo a > src/a.js
    echo '# A' > docs/a.md
    git add -A && git commit -q -m "base files"
    printf 'docs/a.md:src/:arch\n' | PATH="$BASH_PATH" .github/scripts/doc-tools.sh build-index >/dev/null 2>&1
    PATH="$BASH_PATH" .github/scripts/doc-tools.sh update-index docs/a.md >/dev/null 2>&1
    git add -A && git commit -q -m "base"
    git rev-parse HEAD > .git/fx-base
    echo q > 'src/we"ird.js'
    git add -A && git commit -q -m "head"
    git rev-parse HEAD > .git/fx-head
  ) || { assert_true "freshness fixture commits" false; return 0; }
  base=$(cat "$dir/.git/fx-base")
  head=$(cat "$dir/.git/fx-head")
  out="$(harness_mktemp_d step)/out"
  rc=0
  run_installed "$dir" "$out" RANGE="$base...$head" -- "$FRESHNESS" scope || rc=$?
  assert_eq "0|ok|1" "$rc|$(_out "$out" status)|$(_out "$out" affected)" "src/we\"ird.js changed: docs/a.md (cites src/) is affected"
}

echo
echo "=== Final review fix wave (CI) ==="
test_fw_superseded_fails_for_full_cycle
test_fw_templates_superseded_policy
test_fw_commit_refuses_what_the_release_would_skip
test_fw_precheck_untagged_release
test_fw_release_branch_per_attempt
test_fw_freshness_scope_quoted_names

# ============================================================================
# Spec claims in CI: claims-check.sh, the claims job, the schedule step
# ============================================================================
echo
echo "=== Spec claims (CI) ==="

CK_STEP="$STEPS_DIR/claims-check.sh"

test_schedule_timeout_raised() {
  echo "Test: doc-freshness-schedule.yml — the audit job's timeout covers the claims runs (30 minutes)"
  yaml_unavailable "schedule_timeout_raised" && return 0
  assert_eq "30" "$(_yaml_get "$TEMPLATE_DIR/doc-freshness-schedule.yml" jobs.audit-freshness.timeout-minutes)" \
    "jobs.audit-freshness.timeout-minutes == 30"
  assert_true "…with a comment saying why" \
    grep -qE '^[[:space:]]*#.*promote --reverify --all' "$TEMPLATE_DIR/doc-freshness-schedule.yml"
}

test_spec_verify_claims_job_structure() {
  echo "Test: doc-spec-verify.yml — a claims job (no AI): spec-verify's guard, least privilege, the step script, the amendments step"
  yaml_unavailable "spec_verify_claims_job_structure" && return 0
  local json job
  json=$(_yaml_json "$TEMPLATE_DIR/doc-spec-verify.yml")
  job=$(jq -c '.jobs.claims // empty' <<<"$json")
  assert_true "doc-spec-verify.yml has a job 'claims'" test -n "$job"
  [ -n "$job" ] || return 0
  assert_eq '{"contents":"read","pull-requests":"write"}' "$(jq -cS '.permissions' <<<"$job")" \
    "permissions: exactly contents: read, pull-requests: write"
  assert_eq "$(jq -r '.jobs["spec-verify"].if' <<<"$json")" "$(jq -r '.if' <<<"$job")" "the same if: guard as spec-verify"
  assert_eq "ubuntu-latest|20" "$(jq -r '"\(.["runs-on"])|\(.["timeout-minutes"])"' <<<"$job")" "runs-on ubuntu-latest, timeout-minutes 20"
  assert_eq "0" "$(jq -r '[.steps[] | select((.uses // "") | startswith("actions/checkout@")) | .with["fetch-depth"]][0]' <<<"$job")" \
    "checkout with fetch-depth: 0"
  # The job runs the PR's own code (its adapters) and needs no git
  # credentials: the checkout must not leave the token in .git/config.
  assert_eq "false" "$(jq -r '[.steps[] | select((.uses // "") | startswith("actions/checkout@")) | .with["persist-credentials"]][0]' <<<"$job")" \
    "checkout with persist-credentials: false (the PR's adapters run in this job)"
  assert_eq "0" "$(jq --arg u "$AI_USES" '[.steps[] | select((.uses // "") | startswith($u))] | length' <<<"$job")" "no AI step"
  assert_eq ".github/scripts/doc-superpowers-steps/claims-check.sh pr" \
    "$(jq -r '.steps[] | select(.id == "claims") | .run' <<<"$job")" "step id claims runs claims-check.sh pr"
  assert_eq '${{ github.event.pull_request.base.sha }}...${{ github.event.pull_request.head.sha }}' \
    "$(jq -r '.steps[] | select(.id == "claims") | .env.RANGE' <<<"$job")" "…with RANGE <PR base>...<PR head>"
  local amend
  amend=$(jq -c '[.steps[] | select((.run // "") | startswith(".github/scripts/doc-pr-release/update-pr-body.sh"))][0] // empty' <<<"$job")
  assert_true "a following step runs update-pr-body.sh" test -n "$amend"
  [ -n "$amend" ] || return 0
  assert_contains "$(jq -r '.if' <<<"$amend")" "steps.claims.outputs.amendments_count != '0'" "…only when there are amendments"
  assert_contains "$(jq -r '.if' <<<"$amend")" "hashFiles('.github/scripts/doc-pr-release/update-pr-body.sh') != ''" \
    "…and only when update-pr-body.sh is installed"
  assert_eq "spec-claims" "$(jq -r '.env.DOC_SUPERPOWERS_SECTION' <<<"$amend")" "…into the named section spec-claims"
  assert_eq '${{ github.token }}' "$(jq -r '.env.GH_TOKEN' <<<"$amend")" "…with GH_TOKEN"
  assert_contains "$(jq -r '.run' <<<"$amend")" '"$AMENDMENTS"' "…reading the amendments file"
  assert_true "a comment tells hosts to add their test-environment setup before the claims step" \
    grep -qiE '^[[:space:]]*#.*test-environment setup' "$TEMPLATE_DIR/doc-spec-verify.yml"
  # update-pr-body.sh is doc-pr-release.yml's to ship: the claims job only
  # uses it when it is there (hashFiles), so installing doc-spec-verify alone
  # ships the step scripts and not the producer helpers.
  local repo
  repo=$(installed_repo --ci --workflows=doc-spec-verify) || { assert_true "install --ci --workflows=doc-spec-verify" false; return 0; }
  assert_true "doc-spec-verify alone: claims-check.sh vendored executable" \
    test -x "$repo/.github/scripts/doc-superpowers-steps/claims-check.sh"
  assert_true "…and no producer helpers (no RELEASE-NOTES.next/ either)" \
    test ! -e "$repo/.github/scripts/doc-pr-release" -a ! -e "$repo/RELEASE-NOTES.next"
  assert_true "with --workflows=all: update-pr-body.sh is there for the claims job" \
    test -x "$ALL_REPO/.github/scripts/doc-pr-release/update-pr-body.sh"
}

# Review step 3c (claims run, claims validate) runs the PR's own adapters,
# which no CI agent may do, and spec-verify's tools do not grant the claims
# verbs: the prompt sends step 3c to the non-AI claims job instead (P0-1).
test_spec_verify_agent_leaves_claims_to_claims_job() {
  echo "Test: doc-spec-verify.yml — the AI step skips review step 3c (the claims job is that check) and is granted no claims verb"
  yaml_unavailable "spec_verify_agent_leaves_claims_to_claims_job" && return 0
  local json ai tools prompt
  json=$(_yaml_json "$TEMPLATE_DIR/doc-spec-verify.yml")
  ai=$(jq -c --arg u "$AI_USES" '[.jobs["spec-verify"].steps[] | select((.uses // "") | startswith($u))][0] // empty' <<<"$json")
  assert_true "the spec-verify job has an AI step" test -n "$ai"
  [ -n "$ai" ] || return 0
  tools=$(jq -r "$_JQ_TOOLS"' tools | join(",")' <<<"$ai")
  prompt=$(jq -r '.with.prompt' <<<"$ai")
  assert_contains "$tools" "Bash(.github/scripts/doc-tools.sh status:*)" "precondition: the tools read (status is granted)"
  assert_contains "$prompt" "spec-verify --mode=review" "the prompt runs review mode"
  assert_contains "$prompt" "Skip review step 3c (Claims)" "…and tells the agent to skip step 3c"
  assert_contains "$prompt" '`claims` job runs' "…because this workflow's claims job runs the claims checks"
  assert_not_contains "$tools" "doc-tools.sh claims" "no claims verb is granted (they run the PR's own adapters)"
  assert_true "the claims job is in the same workflow" test -n "$(jq -c '.jobs.claims // empty' <<<"$json")"
}

test_schedule_close_requires_claims_ok() {
  echo "Test: doc-freshness-schedule.yml — the claims step; the issue opens on claims findings and closes only with claims disabled or ok"
  yaml_unavailable "schedule_close_requires_claims_ok" && return 0
  local json close_if create_if step
  json=$(_yaml_json "$TEMPLATE_DIR/doc-freshness-schedule.yml")
  step=$(jq -c '.jobs["audit-freshness"].steps as $s
    | ($s | to_entries | map(select(.value.id == "freshness")) | .[0].key) as $f
    | ($s | to_entries | map(select(.value.id == "claims")) | .[0]) as $c
    | if $c == null then empty else $c.value + {after_freshness: ($c.key > $f)} end' <<<"$json")
  assert_true "a step with id claims" test -n "$step"
  [ -n "$step" ] || return 0
  assert_eq ".github/scripts/doc-superpowers-steps/claims-check.sh scheduled|true|false|origin/__BASE_BRANCH__" \
    "$(jq -r '"\(.run)|\(.after_freshness)|\(.["continue-on-error"])|\(.env.BASE_REF)"' <<<"$step")" \
    "claims-check.sh scheduled, after the freshness step, continue-on-error false, BASE_REF origin/__BASE_BRANCH__"
  close_if=$(jq -r '.jobs[].steps[] | select(.name == "Close issue if all clear") | .if' <<<"$json")
  create_if=$(jq -r '.jobs[].steps[] | select(.name == "Create or update issue") | .if' <<<"$json")
  assert_contains "$close_if" "steps.claims.outputs.status" "close: reads the claims status"
  assert_contains "$close_if" "steps.claims.outputs.status == 'disabled'" "…disabled may close"
  assert_contains "$close_if" "steps.claims.outputs.status == 'ok'" "…ok may close"
  assert_contains "$create_if" "steps.claims.outputs.status == 'findings'" "create/update: also on claims findings"
}

# node_unavailable <label>: as test-spec-status-model.sh's — no node is a
# loud SKIP locally, a FAIL under DOC_SP_REQUIRE_NODE=1 (tests.yml).
node_unavailable() {
  command -v node >/dev/null 2>&1 && return 1
  if [ "${DOC_SP_REQUIRE_NODE:-0}" = "1" ]; then
    TESTS_RUN=$((TESTS_RUN + 1))
    FAIL=$((FAIL + 1))
    # shellcheck disable=SC2059
    printf "${RED}  FAIL${NC}: %s — node not found and DOC_SP_REQUIRE_NODE=1\n" "$1"
  else
    record_skip "$1 — node not found (install Node.js to run it)"
  fi
  return 0
}

# The issue body doc-freshness-schedule.yml's github-script wrote in 3.1.0
# for <report> (one stale doc, one missing), dated 2026-01-05T00:00:00.000Z.
SCHEDULE_BODY_310='<!-- doc-superpowers:freshness-audit -->
## Stale Documentation Report

**1 stale, 1 missing doc(s)** detected:

- `docs/a.md` — code changed (3 commits behind)
- `docs/b.md` — missing (indexed, file gone)

### How to fix
1. Open Claude Code in this repo
2. Run `/doc-superpowers update`
3. Review and commit the changes

---
*Generated by doc-superpowers scheduled audit*
*Last checked: 2026-01-05T00:00:00.000Z*'

# schedule_issue_body <dir> [ENV=value…]: run the "Create or update issue"
# step's script under node, with github/context mocked (no open issue) and
# the clock fixed; prints the body it creates.
schedule_issue_body() {
  local dir="$1"
  shift
  _yaml_json "$TEMPLATE_DIR/doc-freshness-schedule.yml" \
    | jq -r '.jobs[].steps[] | select(.name == "Create or update issue") | .with.script' > "$dir/script.js"
  cat > "$dir/run.js" <<'JS'
const fs = require('fs');
const RealDate = Date;
global.Date = class extends RealDate { constructor(...a) { super(...(a.length ? a : ['2026-01-05T00:00:00.000Z'])); } };
const body = fs.readFileSync(process.argv[2], 'utf8');
let created = null;
const github = {
  paginate: async () => [],
  rest: { issues: { listForRepo: () => {}, update: async (o) => { created = o.body; }, create: async (o) => { created = o.body; } } },
};
const context = { repo: { owner: 'o', repo: 'r' } };
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
new AsyncFunction('require', 'github', 'context', 'process', body)(require, github, context, process)
  .then(() => { process.stdout.write(created === null ? '<no issue>' : created); })
  .catch((e) => { console.error(e); process.exit(1); });
JS
  env "$@" node "$dir/run.js" "$dir/script.js"
}

test_schedule_issue_body_claims_section() {
  echo "Test: doc-freshness-schedule.yml's issue body — byte-identical to 3.1.0's with claims disabled; a ### Spec claims section on findings"
  yaml_unavailable "schedule_issue_body_claims_section" && return 0
  node_unavailable "schedule_issue_body_claims_section" && return 0
  local dir body
  dir=$(harness_mktemp_d issue-body)
  printf '%s' '{"summary":{"stale":1,"missing":1},"docs":{"docs/a.md":{"status":"stale","reason":"code changed","commits_behind":3},"docs/b.md":{"status":"missing"}}}' > "$dir/report.json"
  jq -n '[{verb: "validate", exit: 0, findings: [], advisories: []},
          {verb: "run", exit: 1, findings: [{check: "run", claim: "SPEC-AUTH-001#token-ttl", doc: "docs/specs/SPEC-AUTH-001-token.md",
            message: "assert-fail: a built claim must pass its check"}], advisories: [], judge_sample: ["SPEC-AUTH-001#judge-a"]}]' > "$dir/claims.json"
  body=$(schedule_issue_body "$dir" REPORT="$dir/report.json" CLAIMS_STATUS=disabled CLAIMS_FINDINGS=0 CLAIMS_REPORT= JUDGE_SAMPLE=) || true
  assert_eq "$SCHEDULE_BODY_310" "$body" "claims disabled: the 3.1.0 body, byte for byte"
  body=$(schedule_issue_body "$dir" REPORT="$dir/report.json" CLAIMS_STATUS=ok CLAIMS_FINDINGS=0 CLAIMS_REPORT="$dir/claims.json" JUDGE_SAMPLE=SPEC-AUTH-001#judge-a) || true
  assert_eq "$SCHEDULE_BODY_310" "$body" "claims ok: no claims section either"
  body=$(schedule_issue_body "$dir" REPORT="$dir/report.json" CLAIMS_STATUS=findings CLAIMS_FINDINGS=1 CLAIMS_REPORT="$dir/claims.json" JUDGE_SAMPLE=SPEC-AUTH-001#judge-a) || true
  assert_contains "$body" $'\n### Spec claims\n' "claims findings: a ### Spec claims section"
  assert_contains "$body" "1 finding(s)" "…with the count"
  assert_contains "$body" "assert-fail: a built claim must pass its check" "…the finding"
  assert_contains "$body" "SPEC-AUTH-001#token-ttl" "…naming its claim"
  assert_contains "$body" "SPEC-AUTH-001#judge-a" "…and the judge sample"
  assert_contains "$body" "**1 stale, 1 missing doc(s)** detected:" "…after the freshness report"
  body=$(schedule_issue_body "$dir" REPORT= CLAIMS_STATUS=findings CLAIMS_FINDINGS=1 CLAIMS_REPORT="$dir/claims.json" JUDGE_SAMPLE=) || true
  assert_contains "$body" "### Spec claims" "claims findings with no freshness report (no doc index): the issue still carries them"
}

# --- claims-check.sh -----------------------------------------------------------
#
# The claims fixture (a trimmed copy of test-spec-claims.sh's): one governing
# spec, SPEC-AUTH-001, with one claim bound to a /bin/sh stub runner adapter
# (tools/claims/runner: `list` cats list.jsonl; `run [--root <dir>] <node>…`
# passes a node when <dir>/<file> holds the needle line of its checks row —
# node<TAB>file<TAB>line, matched whole with grep -xF — and assert-fails it
# otherwise; STUB_EXIT=<n> makes it exit n, which the claims verbs read as
# indeterminate), and its non-vacuity mutant 900 → 1800, all committed on
# main. The stub is a fixture, not code under test, so it is
# interpreter-neutral; doc-tools runs through its $BASH_BIN shim.

CK_DOC=docs/specs/SPEC-AUTH-001-token.md
CK_SIDECAR=docs/spec-claims/SPEC-AUTH-001.json
CK_ID="SPEC-AUTH-001#token-ttl"
CK_NODE="tests/test_token.py::test_ttl"
CK_PLAN=docs/superpowers/plans/2026-01-01-ttl.md
CK_FINAL=docs/spec-claims/gates/2026-01-01-ttl/final.json
CK_PLAN_B=docs/superpowers/plans/2026-02-01-b.md
CK_FINAL_B=docs/spec-claims/gates/2026-02-01-b/final.json

# shellcheck disable=SC2016  # the stub's own expansions
CK_STUB_SH='#!/bin/sh
dir=$(cd "$(dirname "$0")" && pwd)
sub=${1:-}
[ $# -eq 0 ] || shift
case $sub in
  list) cat "$dir/list.jsonl" ;;
  run)
    root=.
    if [ "${1:-}" = --root ]; then root=$2; shift 2; fi
    for node in "$@"; do
      check=$(N="$node" awk -F "	" "\$1 == ENVIRON[\"N\"] { print \$2 \"	\" \$3; exit }" "$dir/checks")
      if [ -z "$check" ]; then outcome=not-found
      else
        file=${check%%"	"*}
        needle=${check#*"	"}
        if grep -qxF -- "$needle" "$root/$file"; then outcome=pass; else outcome=assert-fail; fi
      fi
      printf "{\"node\":\"%s\",\"outcome\":\"%s\",\"reason\":null}\n" "$node" "$outcome"
    done
    ;;
esac
exit "${STUB_EXIT:-0}"
'

# ck_dt <args…>: the repo's doc-tools.sh (its $BASH_BIN shim), stdin closed;
# output discarded. Returns its exit code.
ck_dt() {
  "$DOC_TOOLS_SCRIPT" "$@" </dev/null >/dev/null 2>&1
}

# ck_ok <what> <args…>: ck_dt that must exit 0; otherwise says so on stderr
# and returns its code (the fixture builders run in subshells: their caller
# counts the failure).
ck_ok() {
  local what="$1" rc=0
  shift
  ck_dt "$@" || rc=$?
  [ "$rc" -eq 0 ] || echo "  fixture: $what exited $rc" >&2
  return "$rc"
}

# ck_jset <file> <jq-filter>: rewrite a JSON file in place.
ck_jset() {
  local tmp
  tmp=$(harness_mktemp ck-jset)
  jq "$2" "$1" > "$tmp" && cat "$tmp" > "$1"
}

# ck_base: in the cwd (a new_repo), the claims fixture committed on main.
ck_base() {
  mkdir -p docs/specs docs/issues docs/spec-claims src/auth tools/claims
  cat > "$CK_DOC" <<'EOF'
# SPEC-AUTH-001: Token lifetimes

**Status**: Draft
**Created**: 2026-10-10

## Summary

How long issued tokens stay valid.

## Requirements

- Access tokens expire after 15 minutes.
- Refresh tokens are single-use.
EOF
  printf 'TTL_SECONDS = 900\n' > src/auth/token.py
  printf '# Token TTL\n\n**Status**: Open\n\nBuild the 15-minute expiry (%s).\n' "$CK_ID" > docs/issues/token-ttl.md
  printf '%s' "$CK_STUB_SH" > tools/claims/runner
  chmod 755 tools/claims/runner
  jq -nc --arg id "$CK_ID" --arg n "$CK_NODE" \
    '{id: $id, node: $n, file: ($n | split("::")[0]), in_gate: true, subject_imports_ok: true, when: null}' > tools/claims/list.jsonl
  printf '%s\t%s\t%s\n' "$CK_NODE" src/auth/token.py "TTL_SECONDS = 900" > tools/claims/checks
  printf '%s\n' '{"schema":1,"base":"main","runners":{"stub":{"adapter":"tools/claims/runner","paths":["src/","tests/"]}}}' \
    > docs/spec-claims/config.json
  jq -n --arg id "$CK_ID" --arg n "$CK_NODE" '{schema: 1, doc: "docs/specs/SPEC-AUTH-001-token.md", claims: [{
      id: $id, quote: "Access tokens expire after 15 minutes",
      states: "An issued access token is rejected 15 minutes after issue.", kind: "behaviour",
      subject: ["src/auth/token.py"], status: "unbuilt", enforced_by: "test", test: {runner: "stub", node: $n},
      nonvacuity: {mutant: {file: "src/auth/token.py", find: "TTL_SECONDS = 900", replace: "TTL_SECONDS = 1800"}},
      promotion: null, tracker: "docs/issues/token-ttl.md", frozen_at: null, restates: [], rulings: []}]}' > "$CK_SIDECAR"
  ck_ok "claims render" claims render
  git add -A && git commit -qm "claims fixture"
}

# ck_repo: a new_repo with the claims fixture on main, then a feature branch
# where the claim is promoted (claims promote: built, its verdict in this
# clone's store) and committed. Echoes the path; main's SHA is in .git/ck-base.
ck_repo() {
  local dir
  dir=$(new_repo)
  (
    cd "$dir" || exit 1
    ck_base
    git rev-parse HEAD > .git/ck-base
    git checkout -qb feature
    ck_ok "claims promote" claims promote "$CK_ID" || exit 1
    git add -A && git commit -qm "promote $CK_ID"
  ) || return 1
  printf '%s' "$dir"
}

# ck_amend_ttl [<record>]: the claim's DOC-STALE amendment to 30 minutes (the
# sentence struck, an AMENDED block, the quote re-anchored, new states, a
# ruling naming <record> — default the tracker), the code at 1800, and the
# stub's needle and the mutant following the code. Nothing is staged.
ck_amend_ttl() {
  local tmp
  tmp=$(harness_mktemp ck-doc)
  awk '$0 == "- Access tokens expire after 15 minutes." {
         print "- ~~Access tokens expire after 15 minutes.~~"
         print "> ⚠️ **AMENDED 2026-10-12 — ttl.** Access tokens expire after 30 minutes."
         next }
       { print }' "$CK_DOC" > "$tmp" && cat "$tmp" > "$CK_DOC"
  jq --arg r "${1:-docs/issues/token-ttl.md}" '.claims[0].quote = "Access tokens expire after 30 minutes"
    | .claims[0].states = "An issued access token is rejected 30 minutes after issue."
    | .claims[0].rulings += [{date: "2026-10-12", direction: "DOC-STALE", by: "doc-owner", record: $r,
        reason: "The TTL was renegotiated."}]
    | .claims[0].nonvacuity.mutant.find = "TTL_SECONDS = 1800"
    | .claims[0].nonvacuity.mutant.replace = "TTL_SECONDS = 900"' "$CK_SIDECAR" > "$tmp" && cat "$tmp" > "$CK_SIDECAR"
  printf 'TTL_SECONDS = 1800\n' > src/auth/token.py
  printf '%s\t%s\t%s\n' "$CK_NODE" src/auth/token.py "TTL_SECONDS = 1800" > tools/claims/checks
}

# ck_plan <path>: the two-chunk plan building the claim (chunk 1 names it on
# its Claims line, chunk 2 none), each chunk with its claims gate, the final
# gate last; the Specs lists name SPEC-AUTH-001 as target.
ck_plan() {
  mkdir -p "$(dirname "$1")"
  # shellcheck disable=SC2016  # Markdown backticks
  printf '%s\n' '# Token TTL Implementation Plan' '' '**Goal:** Build the 15-minute access-token expiry.' '' \
    '**Spec:** docs/specs/SPEC-AUTH-001-token.md' '' '---' '' '## Chunk 1: Expiry' '' '### Task 1: Expire access tokens' '' \
    '**Files:**' '- Modify: `src/auth/token.py:1-1`' '- Test: `tests/unit/test_token.py`' '' "**Claims:** $CK_ID" '' \
    '- [ ] **Step 1: Write the failing test**' '' '### Task 2: Claims gate (chunk 1)' '' '- [ ] **Step 1: Run the claims gate**' '' \
    '### Task 3: Update governing specs for this chunk' '' \
    '**Specs** (roles copied from `--specs`; `infer` = resolve against `git diff` when this task runs):' \
    '- docs/specs/SPEC-AUTH-001-token.md — target' '' '- [ ] **Step 1: Update spec status (guarded)**' '' \
    '## Chunk 2: Docs' '' '### Task 4: Document the expiry' '' '**Files:**' '- Modify: `docs/guides/tokens.md`' '' \
    '**Claims:** none — documentation only' '' '### Task 5: Claims gate (chunk 2)' '' '- [ ] **Step 1: Run the claims gate**' '' \
    '### Task 6: Update governing specs for this chunk' '' \
    '**Specs** (roles copied from `--specs`; `infer` = resolve against `git diff` when this task runs):' \
    '- docs/specs/SPEC-AUTH-001-token.md — target' '' '- [ ] **Step 1: Update spec status (guarded)**' '' \
    '### Task 7: Final claims gate' '' '- [ ] **Step 1: Attest the final gate**' '' \
    '### Task 8: Finalize all governing specs' '' \
    '**Specs** (roles copied from `--specs`; `infer` = resolve against `git diff` when this task runs):' \
    '- docs/specs/SPEC-AUTH-001-token.md — target' '' '- [ ] **Step 1: Advance implemented specs (scope-gated)**' > "$1"
}

# ck_converged_repo: the plan converged on a feature branch as the Final
# claims gate sequence leaves it, every record committed: the plan on main;
# then promote, both chunk gates, the code moved to 1800 (the final gate red),
# the DOC-STALE amendment citing final.json, the re-promotion, the green final
# gate. Built once, into CK_CONVERGED (call it outside $(…)); tests clone
# it. main's SHA is in .git/ck-base.
CK_CONVERGED=""
ck_converged_repo() {
  [ -z "$CK_CONVERGED" ] || return 0
  local dir
  dir=$(new_repo)
  (
    cd "$dir" || exit 1
    ck_base
    ck_plan "$CK_PLAN"
    git add -A && git commit -qm "the plan"
    git rev-parse HEAD > .git/ck-base
    git checkout -qb feature
    ck_ok "promote" claims promote "$CK_ID" || exit 1
    git add -A && git commit -qm "promote"
    ck_ok "gate 1" claims gate --plan "$CK_PLAN" --chunk 1 || exit 1
    git add -A && git commit -qm "the chunk 1 gate record"
    ck_ok "gate 2" claims gate --plan "$CK_PLAN" --chunk 2 || exit 1
    git add -A && git commit -qm "the chunk 2 gate record"
    printf 'TTL_SECONDS = 1800\n' > src/auth/token.py
    git commit -qam "TTL 30 minutes"
    ck_dt claims attest --plan "$CK_PLAN" --final || true
    ck_amend_ttl "$CK_FINAL"
    git add -A && git commit -qm "DOC-STALE: the TTL is 30 minutes"
    ck_ok "re-promote" claims promote "$CK_ID" || exit 1
    git add -A && git commit -qm "re-promote"
    ck_ok "final gate" claims attest --plan "$CK_PLAN" --final || exit 1
    git add -A && git commit -qm "the final gate record"
  ) || return 1
  CK_CONVERGED="$dir"
}

# ck_clone <repo>: a fresh clone of <repo>'s feature branch (an empty verdict
# store), its base SHA copied to .git/ck-base. Echoes the path.
ck_clone() {
  local c
  c="$(harness_mktemp_d ck-clone)/clone"
  git clone -q -b feature "$1" "$c" && cp "$1/.git/ck-base" "$c/.git/ck-base" || return 1
  # A clone does not copy the source's local identity, and this suite runs with no global
  # config: a test that commits in the clone fails wherever git cannot guess an email.
  git -C "$c" config user.email t@t.com && git -C "$c" config user.name t || return 1
  printf '%s' "$c"
}

# ck_wrapper <dir>: a doc-tools.sh wrapper at <dir>/doc-tools.sh logging each
# call's argv (one line, space-joined) to <dir>/argv, then running the repo's
# doc-tools.sh. Echoes its path.
ck_wrapper() {
  printf '#!/bin/sh\necho "$*" >> "%s/argv"\nexec "%s" "$@"\n' "$1" "$DOC_TOOLS_SCRIPT" > "$1/doc-tools.sh"
  : > "$1/argv"
  chmod 755 "$1/doc-tools.sh"
  printf '%s' "$1/doc-tools.sh"
}

# ck_run <repo> <out> <mode> [ENV=value…]: claims-check.sh <mode> as the step
# runs it (run_installed), DOC_TOOLS the logging wrapper (its log is
# <out>.argv); pr mode gets RANGE <ck-base>...HEAD. Sets CK_RC.
ck_run() {
  local repo="$1" out="$2" mode="$3" wdir range=()
  shift 3
  wdir=$(harness_mktemp_d ck-wrap)
  ck_wrapper "$wdir" >/dev/null
  if [ "$mode" = pr ]; then
    range=("RANGE=$(cat "$repo/.git/ck-base" 2>/dev/null || git -C "$repo" rev-parse HEAD)...$(git -C "$repo" rev-parse HEAD)")
  fi
  CK_RC=0
  run_installed "$repo" "$out" DOC_TOOLS="$wdir/doc-tools.sh" ${range[@]+"${range[@]}"} "$@" -- "$CK_STEP" "$mode" || CK_RC=$?
  cp "$wdir/argv" "$out.argv"
}

test_claims_check_disabled() {
  echo "Test: claims-check.sh — no docs/spec-claims/: status disabled, exit 0, doc-tools never called"
  local repo out mode
  repo=$(new_repo)
  out="$(harness_mktemp_d step)/out"
  for mode in pr scheduled; do
    ck_run "$repo" "$out" "$mode" BASE_REF=main
    assert_eq "0|disabled|0|0" "$CK_RC|$(_out "$out" status)|$(_out "$out" findings)|$(_out "$out" amendments_count)" \
      "$mode: rc 0, status disabled, findings 0, amendments_count 0"
    assert_eq "" "$(cat "$out.argv")" "$mode: no doc-tools call"
  done
  local rc=0
  ( cd "$repo" && env -u GITHUB_OUTPUT "$BASH_BIN" "$CK_STEP" pr ) >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "no GITHUB_OUTPUT: usage, exit 2"
  rc=0
  ( cd "$repo" && GITHUB_OUTPUT="$out" "$BASH_BIN" "$CK_STEP" bogus ) >/dev/null 2>&1 || rc=$?
  assert_eq "2" "$rc" "an unknown mode: usage, exit 2"
}

test_claims_check_pr_empty_store_converged_plan_passes() {
  echo "Test: claims-check.sh pr — a plan converged locally (DOC-STALE, re-promotion), final.json in RANGE, in a fresh clone: ok"
  local repo out
  ck_converged_repo || { assert_true "converged fixture" false; return 0; }
  repo=$(ck_clone "$CK_CONVERGED") || { assert_true "clone" false; return 0; }
  out="$(harness_mktemp_d step)/out"
  assert_true "precondition: the clone has no verdict store" test ! -d "$repo/.git/spec-claims"
  ck_run "$repo" "$out" pr
  assert_eq "0|ok|0" "$CK_RC|$(_out "$out" status)|$(_out "$out" findings)" "rc 0, status ok, findings 0"
  assert_contains "$(cat "$out.argv")" "claims attest --plan $CK_PLAN --final" "the plan was attested"
  assert_eq "unverifiable-here" \
    "$(jq -r '[.[] | .advisories[]? | select(.check != "V8") | .code] | unique | join(" ")' "$(_out "$out" report)" 2>/dev/null)" \
    "…the empty store gives unverifiable-here advisories, never findings"
  assert_eq "$out.tmp/claims-report.json" "$(_out "$out" report)" "report is \$RUNNER_TEMP/claims-report.json"
  assert_eq "3" "$(jq '[.[] | .verb] | length' "$(_out "$out" report)" 2>/dev/null)" "…an array of the 3 verdicts (validate, run, attest)"
  assert_eq "" "$(_out_bad_lines "$out")" "every step output is one key=value line"
}

test_claims_check_pr_findings_exit_1() {
  echo "Test: claims-check.sh pr — a red built claim: findings=1, exit 1"
  local repo out
  repo=$(ck_repo) || { assert_true "claims fixture" false; return 0; }
  out="$(harness_mktemp_d step)/out"
  ck_run "$repo" "$out" pr
  assert_eq "0|ok|0" "$CK_RC|$(_out "$out" status)|$(_out "$out" findings)" "precondition: the promoted claim, green: ok"
  ( cd "$repo" && printf 'TTL_SECONDS = 9000\n' > src/auth/token.py && git commit -qam "TTL 9000" )
  ck_run "$repo" "$out" pr
  assert_eq "1|findings|1" "$CK_RC|$(_out "$out" status)|$(_out "$out" findings)" "the source moved: rc 1, status findings, findings 1"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error::"
  assert_contains "$(cat "$out.log")" "a built claim must pass its check" "…and the finding in the log"
  assert_eq "assert-fail: a built claim must pass its check" \
    "$(jq -r '[.[] | .findings[]? | .message] | join("|")' "$(_out "$out" report)" 2>/dev/null)" "the report holds the one finding"
}

test_claims_check_pr_indeterminate_warns() {
  echo "Test: claims-check.sh pr — an adapter that fails: indeterminate, a ::warning:: and exit 0; STRICT exits 1"
  local repo out
  repo=$(ck_repo) || { assert_true "claims fixture" false; return 0; }
  out="$(harness_mktemp_d step)/out"
  ck_run "$repo" "$out" pr STUB_EXIT=3
  assert_eq "0|indeterminate|0" "$CK_RC|$(_out "$out" status)|$(_out "$out" findings)" "rc 0, status indeterminate, findings 0"
  assert_contains "$(cat "$out.log")" "::warning::" "…with a ::warning::"
  ck_run "$repo" "$out" pr STUB_EXIT=3 DOC_SUPERPOWERS_STRICT=1
  assert_eq "1|indeterminate" "$CK_RC|$(_out "$out" status)" "DOC_SUPERPOWERS_STRICT=1: exit 1"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error::"
  ck_run "$repo" "$out" pr DOC_TOOLS=/nonexistent/doc-tools.sh
  assert_eq "0|indeterminate" "$CK_RC|$(_out "$out" status)" "doc-tools.sh missing: indeterminate, never ok"
  ck_run "$repo" "$out" pr "RANGE=nosuchref...HEAD"
  assert_eq "0|indeterminate" "$CK_RC|$(_out "$out" status)" "an unresolvable RANGE: indeterminate, never ok"
}

test_claims_check_pr_amendments_file() {
  echo "Test: claims-check.sh pr — a DOC-STALE ruling in range: amendments_count=1, the Markdown batch in the amendments file"
  local repo out f
  repo=$(ck_repo) || { assert_true "claims fixture" false; return 0; }
  out="$(harness_mktemp_d step)/out"
  ck_run "$repo" "$out" pr
  f=$(_out "$out" amendments)
  assert_eq "0|$out.tmp/claims-amendments.md" "$(_out "$out" amendments_count)|$f" "no ruling: amendments_count 0, the file \$RUNNER_TEMP/claims-amendments.md"
  assert_eq "" "$(cat "$f" 2>/dev/null || echo "<missing>")" "…empty"
  ( cd "$repo" && ck_amend_ttl && git add -A && git commit -qm "DOC-STALE: 30 minutes" && ck_dt claims promote "$CK_ID" \
    && git add -A && git commit -qm "re-promote" ) || { assert_true "amendment fixture" false; return 0; }
  ck_run "$repo" "$out" pr
  f=$(_out "$out" amendments)
  assert_eq "1" "$(_out "$out" amendments_count)" "one DOC-STALE ruling: amendments_count 1"
  assert_eq "## Spec amendments (1)" "$(head -n 1 "$f" 2>/dev/null)" "…the file starts '## Spec amendments (1)'"
  assert_contains "$(cat "$f" 2>/dev/null)" "### $CK_ID — DOC-STALE" "…with the ruling's row"
  assert_contains "$(cat "$f" 2>/dev/null)" "**Reason:** The TTL was renegotiated." "…and its reason"
}

test_claims_check_pr_passes_pr_base() {
  echo "Test: claims-check.sh pr — every claims call passes --base <the left side of RANGE>"
  local repo out base calls
  ck_converged_repo || { assert_true "converged fixture" false; return 0; }
  repo=$(ck_clone "$CK_CONVERGED") || { assert_true "clone" false; return 0; }
  out="$(harness_mktemp_d step)/out"
  base=$(cat "$repo/.git/ck-base")
  ck_run "$repo" "$out" pr
  calls=$(grep '^claims ' "$out.argv" || true)
  assert_eq "5" "$(grep -c . <<<"$calls")" \
    "5 claims calls: validate, run, attest, rulings (json), rulings (markdown) ($(tr '\n' ';' <<<"$calls"))"
  assert_eq "" "$(grep -vF -- "--base $base" <<<"$calls" || true)" "each one with --base $base"
  assert_eq "" "$(grep -v '^claims ' "$out.argv" || true)" "no other doc-tools call"
  assert_eq "claims validate --all|claims run --all|claims attest --plan $CK_PLAN --final" \
    "$(grep -E '^claims (validate|run|attest) ' <<<"$calls" | sed 's/ --base .*//' | paste -sd '|' -)" "in order: validate, run, attest"
  assert_contains "$calls" "claims rulings --range $base..$(git -C "$repo" rev-parse HEAD)" "rulings over <merge-base>..<head>"
}

test_claims_check_pr_attests_only_plans_changed_in_range() {
  echo "Test: claims-check.sh pr — only a plan whose file or final.json the PR changes is attested"
  local repo out report
  ck_converged_repo || { assert_true "converged fixture" false; return 0; }
  repo=$(ck_clone "$CK_CONVERGED") || { assert_true "clone" false; return 0; }
  (
    cd "$repo" || exit 1
    # Both plans Completed, each with a final.json, on main.
    awk 'NR == 2 { print; print "**Status**: Completed"; next } { print }' "$CK_PLAN" > .git/ck-plan && cat .git/ck-plan > "$CK_PLAN"
    cp "$CK_PLAN" "$CK_PLAN_B"
    mkdir -p "$(dirname "$CK_FINAL_B")"
    cp "$CK_FINAL" "$CK_FINAL_B"
    git add -A && git commit -qm "both plans completed"
    git branch -f main HEAD
    git rev-parse HEAD > .git/ck-base
    # The PR: plan B edited; a ruling on SPEC-AUTH-001 (which plan A governs)
    # made outside any plan.
    printf '\nA note.\n' >> "$CK_PLAN_B"
    ck_jset "$CK_SIDECAR" '.claims[0].states = "An issued access token is rejected 30 minutes after issue, refresh included."
      | .claims[0].rulings += [{date: "2026-10-13", direction: "DOC-STALE", by: "doc-owner",
          record: "docs/issues/token-ttl.md", reason: "Refresh is included."}]'
    git add -A && git commit -qm "the PR"
  ) || { assert_true "two-plan fixture" false; return 0; }
  out="$(harness_mktemp_d step)/out"
  ck_run "$repo" "$out" pr
  assert_contains "$(cat "$out.argv")" "claims attest --plan $CK_PLAN_B --final" "plan B (its file changed) is attested"
  assert_not_contains "$(cat "$out.argv")" "attest --plan $CK_PLAN " "plan A (untouched) is not"
  report=$(_out "$out" report)
  assert_eq "$CK_FINAL_B" "$(jq -r '[.[] | select(.verb == "attest") | .record] | join(" ")' "$report" 2>/dev/null)" \
    "the report's one attest verdict is plan B's"
  assert_eq "0" "$(jq --arg a "2026-01-01-ttl" '[.[] | .findings[]? | tostring | select(contains($a))] | length' "$report" 2>/dev/null)" \
    "no finding attributed to plan A"
  # Without the RANGE filter plan A would carry the ruling as a silent
  # reconciliation: the filter is what keeps it off plan A.
  local rc=0 v
  v=$(cd "$repo" && "$DOC_TOOLS_SCRIPT" claims attest --plan "$CK_PLAN" --base "$(cat .git/ck-base)" </dev/null 2>/dev/null) || rc=$?
  assert_contains "$(jq -r '.findings[]?.message' <<<"$v" 2>/dev/null)" "silent reconciliation" \
    "precondition: attesting plan A here would report the ruling against it"
}

test_claims_check_scheduled_reports_judge_sample() {
  echo "Test: claims-check.sh scheduled — run --scheduled --judge-sample 3, promote --reverify --all, validate --all; judge_sample; never exit 1 on findings"
  local repo out calls
  repo=$(ck_repo) || { assert_true "claims fixture" false; return 0; }
  (
    cd "$repo" || exit 1
    for s in b a; do
      ck_jset "$CK_SIDECAR" ".claims += [{id: \"SPEC-AUTH-001#judge-$s\", quote: \"Refresh tokens are single-use\",
        states: \"Reviewed by a person.\", kind: \"behaviour\", subject: [\"src/auth/token.py\"], status: \"unbuilt\",
        enforced_by: \"judge\", why_not_mechanical: \"a person reads it\", test: null, nonvacuity: null, promotion: null,
        tracker: \"docs/issues/token-ttl.md\", frozen_at: null, restates: [], rulings: []}]"
    done
    ck_ok "claims render" claims render || exit 1
    git add -A && git commit -qm "two judge claims"
  ) || { assert_true "judge fixture" false; return 0; }
  out="$(harness_mktemp_d step)/out"
  ck_run "$repo" "$out" scheduled BASE_REF=main
  assert_eq "0|ok|0" "$CK_RC|$(_out "$out" status)|$(_out "$out" findings)" "rc 0, status ok, findings 0"
  assert_eq "SPEC-AUTH-001#judge-a,SPEC-AUTH-001#judge-b" "$(_out "$out" judge_sample | tr ',' '\n' | sort | paste -sd , -)" \
    "judge_sample: the judge claims, comma-separated"
  calls=$(sed 's/ --base main$//' "$out.argv")
  assert_eq "claims run --all --scheduled --judge-sample 3|claims promote --reverify --all|claims validate --all" \
    "$(paste -sd '|' - <<<"$calls")" "the three calls, in order"
  assert_eq "" "$(grep -vF -- "--base main" "$out.argv" || true)" "…each with --base \$BASE_REF"
  ( cd "$repo" && printf 'TTL_SECONDS = 9000\n' > src/auth/token.py && git commit -qam "TTL 9000" )
  ck_run "$repo" "$out" scheduled BASE_REF=main
  assert_eq "0|findings" "$CK_RC|$(_out "$out" status)" "a red claim: status findings, still exit 0 (the issue step reports it)"
  # run (a built claim must pass) and promote --reverify (not green) report
  # the red claim under two checks: two findings, each counted once.
  assert_eq "2" "$(_out "$out" findings)" "…findings 2: run's and promote --reverify's"
  ck_run "$repo" "$out" scheduled BASE_REF=main DOC_TOOLS=/nonexistent/doc-tools.sh
  assert_eq "1" "$CK_RC" "nothing could run (doc-tools.sh missing): exit 1"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error::"
}

test_schedule_timeout_raised
test_spec_verify_claims_job_structure
test_spec_verify_agent_leaves_claims_to_claims_job
test_schedule_close_requires_claims_ok
test_schedule_issue_body_claims_section
test_claims_check_disabled
test_claims_check_pr_empty_store_converged_plan_passes
test_claims_check_pr_findings_exit_1
test_claims_check_pr_indeterminate_warns
test_claims_check_pr_amendments_file
test_claims_check_pr_passes_pr_base
test_claims_check_pr_attests_only_plans_changed_in_range
test_claims_check_scheduled_reports_judge_sample

# --- Task 28 review fixes ------------------------------------------------------

test_claims_check_pr_deleted_claims_dir_fails() {
  echo "Test: claims-check.sh pr — a PR deleting docs/spec-claims/ (present at its base) is a finding, never 'disabled'"
  local repo out
  repo=$(ck_repo) || { assert_true "claims fixture" false; return 0; }
  out="$(harness_mktemp_d step)/out"
  ( cd "$repo" && git rm -rq docs/spec-claims && git commit -qm "drop the claims" )
  ck_run "$repo" "$out" pr
  assert_eq "1|findings|1|0" "$CK_RC|$(_out "$out" status)|$(_out "$out" findings)|$(_out "$out" amendments_count)" \
    "rc 1, status findings, findings 1, amendments_count 0"
  assert_contains "$(cat "$out.log")" "::error::doc-superpowers: this change deletes docs/spec-claims/, present at the base" "…with an ::error::"
  assert_eq "" "$(cat "$out.argv")" "…and no doc-tools call"
  ck_run "$repo" "$out" scheduled BASE_REF=main
  assert_eq "0|disabled" "$CK_RC|$(_out "$out" status)" "scheduled (no RANGE): the checkout's own tree decides, disabled"
  # A project that never had docs/spec-claims/: still inert.
  local never
  never=$(new_repo)
  ( cd "$never" && git rev-parse HEAD > .git/ck-base && echo x > x.txt && git add x.txt && git commit -qm x )
  ck_run "$never" "$out" pr
  assert_eq "0|disabled|0" "$CK_RC|$(_out "$out" status)|$(_out "$out" findings)" "never had docs/spec-claims/: rc 0, disabled"
  ck_run "$never" "$out" pr "RANGE=nosuchref...HEAD"
  assert_eq "0|disabled" "$CK_RC|$(_out "$out" status)" "…an unresolvable RANGE there too (nothing to check, nothing to fail)"
}

# gha_if <if-expression> <freshness status> <count> <claims status>: the
# expression evaluated under node, with steps.freshness / steps.claims outputs
# set (GitHub's operators && || == != and quoted strings are JavaScript's).
gha_if() {
  node -e '
    const [expr, fs, count, cs] = process.argv.slice(1);
    const steps = { freshness: { outputs: { status: fs, count } }, claims: { outputs: { status: cs } } };
    process.stdout.write(String(Boolean(new Function("steps", "return (" + expr + ");")(steps))));' "$@"
}

test_schedule_close_no_index_claims_ok() {
  echo "Test: doc-freshness-schedule.yml — which runs close (or open) the issue, the if: expressions evaluated"
  yaml_unavailable "schedule_close_no_index_claims_ok" && return 0
  node_unavailable "schedule_close_no_index_claims_ok" && return 0
  local json close_if create_if row want got bad=""
  json=$(_yaml_json "$TEMPLATE_DIR/doc-freshness-schedule.yml")
  close_if=$(jq -r '.jobs[].steps[] | select(.name == "Close issue if all clear") | .if' <<<"$json")
  create_if=$(jq -r '.jobs[].steps[] | select(.name == "Create or update issue") | .if' <<<"$json")
  # <freshness status> <count> <claims status> <close?> <create?>
  for row in "ok 0 disabled true false" "ok 0 ok true false" "ok 0 findings false true" "ok 0 indeterminate false false" \
             "ok 2 ok false true" "ok 2 disabled false true" \
             "no-index - ok true false" "no-index - disabled false false" "no-index - findings false true" \
             "no-index - indeterminate false false"; do
    # shellcheck disable=SC2086  # five words
    set -- $row
    [ "$2" = - ] && set -- "$1" "" "$3" "$4" "$5"
    got="$(gha_if "$close_if" "$1" "$2" "$3") $(gha_if "$create_if" "$1" "$2" "$3")"
    want="$4 $5"
    [ "$got" = "$want" ] || bad="$bad    freshness=$1 count=${2:-''} claims=$3: close/create $got, want $want"$'\n'
  done
  [ -z "$bad" ] || printf '%s' "$bad"
  assert_eq "" "$bad" "close: freshness ok+0 with claims disabled/ok, or no-index with claims ok; inert no-index never closes"
}

# ck_fake_dt <dir>: a stand-in doc-tools.sh at <dir>/doc-tools.sh. Every
# claims verb but rulings prints a verdict with the same one finding (exit 1;
# with FAKE_CLEAN=1 none, exit 0); rulings prints {results: []} and exits
# $FAKE_RULINGS_EXIT (default 0), carrying it as .exit. Echoes its path.
ck_fake_dt() {
  # shellcheck disable=SC2016  # the stand-in's own expansions
  printf '%s\n' '#!/bin/sh' \
    'if [ "$2" = rulings ]; then printf "{\"verb\":\"rulings\",\"enabled\":true,\"exit\":%s,\"results\":[]}\n" "${FAKE_RULINGS_EXIT:-0}"; exit "${FAKE_RULINGS_EXIT:-0}"; fi' \
    'if [ "${FAKE_CLEAN:-0}" = 1 ]; then printf "{\"verb\":\"%s\",\"enabled\":true,\"exit\":0,\"findings\":[],\"advisories\":[],\"indeterminate\":[]}\n" "$2"; exit 0; fi' \
    'printf "{\"verb\":\"%s\",\"enabled\":true,\"exit\":1,\"findings\":[{\"check\":\"V3\",\"claim\":\"SPEC-AUTH-001#token-ttl\",\"message\":\"the same red claim\"}],\"advisories\":[],\"indeterminate\":[]}\n" "$2"' \
    'exit 1' > "$1/doc-tools.sh"
  chmod 755 "$1/doc-tools.sh"
  printf '%s' "$1/doc-tools.sh"
}

test_claims_check_findings_counted_once() {
  echo "Test: claims-check.sh — the same finding from several calls counts once; a rulings run that could not run is indeterminate"
  local repo out fake
  repo=$(ck_repo) || { assert_true "claims fixture" false; return 0; }
  out="$(harness_mktemp_d step)/out"
  fake=$(ck_fake_dt "$(harness_mktemp_d fake-dt)")
  ck_run "$repo" "$out" scheduled BASE_REF=main DOC_TOOLS="$fake"
  assert_eq "0|findings|1" "$CK_RC|$(_out "$out" status)|$(_out "$out" findings)" \
    "scheduled: run, promote and validate report one identical finding: findings 1"
  assert_eq "1" "$(grep -c 'the same red claim' "$out.log")" "…listed once in the log"
  assert_eq "3" "$(jq 'length' "$(_out "$out" report)" 2>/dev/null)" "…the report keeps all three verdicts"
  ck_run "$repo" "$out" pr DOC_TOOLS="$fake"
  assert_eq "1|findings|1" "$CK_RC|$(_out "$out" status)|$(_out "$out" findings)" "pr: validate and run report it: findings 1"
  ck_run "$repo" "$out" pr DOC_TOOLS="$fake" FAKE_CLEAN=1 FAKE_RULINGS_EXIT=2
  assert_eq "0|indeterminate|0" "$CK_RC|$(_out "$out" status)|$(_out "$out" amendments_count)" \
    "claims rulings exits 2 with parseable JSON: indeterminate, amendments_count 0"
  ck_run "$repo" "$out" pr DOC_TOOLS="$fake" FAKE_CLEAN=1
  assert_eq "0|ok" "$CK_RC|$(_out "$out" status)" "…and exit 0: ok (the stand-in is sound)"
}

# ck_fence_plan <stem> <line>…: in the cwd, plan docs/superpowers/plans/<stem>.md
# holding the lines, and a gate-record dir for it with no final.json (so
# claims-check.sh attests the plan only when it reads it as Completed).
ck_fence_plan() {
  local stem="$1"
  shift
  mkdir -p docs/superpowers/plans "docs/spec-claims/gates/$stem"
  printf '%s\n' "# Plan $stem" '' "$@" > "docs/superpowers/plans/$stem.md"
  printf '{}\n' > "docs/spec-claims/gates/$stem/chunk-1.json"
}

test_claims_check_pr_completed_pairs_fences_like_the_plan_parser() {
  echo "Test: claims-check.sh pr — Completed is read outside code fences paired the CommonMark way, as the plan parser reads it"
  local repo out fake_dir fake argv stem
  repo=$(new_repo)
  (
    cd "$repo" || exit 1
    mkdir -p docs/spec-claims
    printf '%s\n' '{"schema":1,"base":"main"}' > docs/spec-claims/config.json
    git add -A && git commit -qm "claims enabled"
    git rev-parse HEAD > .git/ck-base
    git checkout -qb feature
    # Not Completed: the line sits inside a fence (claims_fence_kinds' pairing:
    # a closer is the opener's character, a run at least as long, no info
    # string; the opener may be indented by spaces or tabs).
    ck_fence_plan nested '````markdown' '```' '**Status**: Completed' '```' '````'
    ck_fence_plan tilde '~~~~markdown' '~~~' '**Status**: Completed' '~~~~'
    ck_fence_plan mixed '```markdown' '~~~' '**Status**: Completed' '~~~' '```'
    ck_fence_plan info-closer '```' '```js' '**Status**: Completed' '```'
    ck_fence_plan tab-indented $'\t```' '**Status**: Completed' $'\t```'
    ck_fence_plan fenced '```' '**Status**: Completed' '```'
    # Completed: the line is outside every fence (a backtick run whose info
    # string holds a backtick opens none), a tab after the colon included.
    ck_fence_plan nested-then '````markdown' '```' '**Status**: Draft' '```' '````' '' '**Status**: Completed'
    ck_fence_plan backtick-info '``` a`b' '**Status**: Completed'
    ck_fence_plan tab-value $'**Status**:\tCompleted'
    ck_fence_plan plain '**Status**: Completed'
    printf '%s\n' '---' 'status: completed' '---' '# Plan front-matter' > docs/superpowers/plans/front-matter.md
    mkdir -p docs/spec-claims/gates/front-matter
    printf '{}\n' > docs/spec-claims/gates/front-matter/chunk-1.json
    git add -A && git commit -qm "the plans"
  ) || { assert_true "fence-plan fixture" false; return 0; }
  # A stand-in doc-tools (clean verdicts), its argv logged: only the plans
  # claims-check.sh selects matter here.
  fake_dir=$(harness_mktemp_d fence-dt)
  fake=$(ck_fake_dt "$fake_dir")
  printf '#!/bin/sh\necho "$*" >> "%s/argv"\nexec "%s" "$@"\n' "$fake_dir" "$fake" > "$fake_dir/log.sh"
  chmod 755 "$fake_dir/log.sh"
  : > "$fake_dir/argv"
  out="$(harness_mktemp_d step)/out"
  ck_run "$repo" "$out" pr DOC_TOOLS="$fake_dir/log.sh" FAKE_CLEAN=1
  assert_eq "0|ok" "$CK_RC|$(_out "$out" status)" "the stand-in run: rc 0, status ok"
  argv=$(cat "$fake_dir/argv")
  for stem in nested tilde mixed info-closer tab-indented fenced; do
    assert_not_contains "$argv" "claims attest --plan docs/superpowers/plans/$stem.md --final" \
      "$stem: the Completed line is fenced, so the plan is not attested"
  done
  for stem in nested-then backtick-info tab-value plain front-matter; do
    assert_contains "$argv" "claims attest --plan docs/superpowers/plans/$stem.md --final" \
      "$stem: Completed outside every fence, so the plan is attested"
  done
}

test_claims_check_pr_deleted_claims_dir_fails
test_schedule_close_no_index_claims_ok
test_claims_check_findings_counted_once
test_claims_check_pr_completed_pairs_fences_like_the_plan_parser

# ============================================================================
# doc-ledger-publish.yml and its step (3.3.0 Task 17)
# ============================================================================
echo
echo "=== doc-ledger-publish ==="

test_ledger_publish_template() {
  echo "Test: doc-ledger-publish.yml — every 30 minutes and workflow_dispatch, one job: contents: write (pull-requests and issues read for the adapters), one publisher at a time, a timeout, the publish step with the helper set it needs"
  yaml_unavailable "ledger_publish_template" && return 0
  local dir json
  dir=$(installed_repo --ci --workflows=doc-ledger-publish) || { assert_true "install --ci --workflows=doc-ledger-publish" false; return 0; }
  json=$(_yaml_json "$dir/.github/workflows/doc-ledger-publish.yml")
  assert_eq '["*/30 * * * *"]' "$(jq -c '[(.on // .true).schedule[].cron]' <<<"$json")" "scheduled every 30 minutes"
  assert_eq "true" "$(jq '(.on // .true) | has("workflow_dispatch")' <<<"$json")" "…and by hand"
  assert_eq '{"contents":"write","issues":"read","pull-requests":"read"}' "$(jq -cS '[.jobs[].permissions] | first' <<<"$json")" \
    "permissions: contents write, pull-requests and issues read, nothing else"
  assert_eq "1|null" "$(jq -r '"\(.jobs | length)|\(.permissions)"' <<<"$json")" "one job, no workflow-level permissions"
  assert_eq "doc-ledger-publish|false" "$(jq -r '"\(.concurrency.group)|\(.concurrency["cancel-in-progress"])"' <<<"$json")" \
    "one publisher at a time, never cancelled midway (a second run queues)"
  assert_eq "number" "$(jq -r '[.jobs[]["timeout-minutes"] | type] | first' <<<"$json")" "the job has a timeout"
  assert_eq ".github/scripts/doc-superpowers-steps/install-jq.sh" "$(jq -r '[.jobs[].steps[] | select(.run != null)] | first | .run' <<<"$json")" "the jq pin first"
  json=$(jq 'del(.jobs[].steps[] | select((.run // "") | endswith("install-jq.sh")))' <<<"$json")
  assert_eq "1" "$(jq '[.jobs[].steps[] | select(.run != null)] | length' <<<"$json")" "then one run: step"
  assert_eq ".github/scripts/doc-superpowers-steps/ledger-publish.sh|.github/scripts/ledger/lib.sh" \
    "$(jq -r '[.jobs[].steps[] | select(.run != null)] | first | "\(.run | rtrimstr("\n"))|\(.env.LEDGER_HELPERS)"' <<<"$json")" \
    "…the publish step script, told where the vendored ledger helper set is"
  assert_eq '${{ github.token }}' "$(jq -r '[.jobs[].steps[] | select(.run != null)] | first | .env.GH_TOKEN' <<<"$json")" \
    "…with the job token for gh (the reference adapters)"
  assert_eq "0" "$(jq '[.jobs[].steps[] | select((.uses // "") | startswith("actions/checkout@")) | .with["fetch-depth"]] | first' <<<"$json")" \
    "the checkout has the full history (git first-add dates)"
}

test_ledger_publish_step() {
  echo "Test: ledger-publish.sh — no ledger config: inert, exit 0 (no helper set is vendored there); the config but no vendored helper set: ::error::, exit 1; a publish that fails: its exit code, ::error::; the vendored tier publishes the views branch"
  local dir remote out rc
  dir=$(installed_repo --ci --workflows=doc-ledger-publish) || { assert_true "install --ci --workflows=doc-ledger-publish" false; return 0; }
  out="$(harness_mktemp_d lp-step)/out"
  local step=.github/scripts/doc-superpowers-steps/ledger-publish.sh
  # Not enabled: the inert line, exit 0 — install --ci vendored no helper
  # set without the config (final review OPS-I1).
  assert_true "no config: no ledger helper set vendored" test ! -e "$dir/.github/scripts/ledger"
  rc=0
  run_installed "$dir" "$out" LEDGER_HELPERS=.github/scripts/ledger/lib.sh -- "$step" || rc=$?
  assert_eq "0" "$rc" "no docs/ledger/config.json: exit 0"
  assert_contains "$(cat "$out.log")" "ledger: not enabled (no docs/ledger/config.json)" "…the inert line"
  # Enabled, with a remote: the views branch is published.
  remote=$(harness_mktemp_d lp-remote)
  git init -q --bare "$remote/origin.git"
  (
    cd "$dir"
    mkdir -p docs/issues docs/ledger
    printf '{}\n' > docs/ledger/config.json
    printf '%s\n' '{"schema":"ledger-registry/1","ledgers":[{"id":"app","title":"App","kind":"service","status":"active"}]}' > docs/ledger/ledgers.json
    printf '%s\n' '---' 'key: app-1' 'ledger: app' 'status: Open' 'severity: P2' 'summary: Published from CI' '---' '# a' > docs/issues/a.md
    git add -A && git commit -qm "ledger: enable"
    git remote add origin "$remote/origin.git"
    git push -q origin main
  )
  # The config, no helper set yet: refused before doc-tools.sh runs.
  rc=0
  run_installed "$dir" "$out" LEDGER_HELPERS=.github/scripts/ledger/lib.sh -- "$step" || rc=$?
  assert_eq "1" "$rc" "the config but no vendored ledger helper set: exit 1"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error:: line"
  assert_contains "$(cat "$out.log")" "install --ci" "…naming the fix"
  ( cd "$dir" && PATH="$BASH_PATH" "$BASH_BIN" "$INSTALLER" install --ci --workflows=doc-ledger-publish ) > /dev/null 2>&1
  assert_true "install --ci on the ledger host vendors the set" test -f "$dir/.github/scripts/ledger/lib.sh"
  rc=0
  run_installed "$dir" "$out" LEDGER_HELPERS=.github/scripts/ledger/lib.sh -- "$step" || rc=$?
  assert_eq "0" "$rc" "the vendored tier publishes: exit 0 ($(tail -n 2 "$out.log" | tr '\n' ' '))"
  assert_contains "$(cat "$out.log")" "published" "…saying so"
  assert_true "…the views branch is on the remote" git -C "$remote/origin.git" rev-parse -q --verify refs/heads/doc-ledger-views
  # A publish that fails (no such remote): its exit code, with an ::error::.
  git -C "$dir" remote remove origin
  rc=0
  run_installed "$dir" "$out" LEDGER_HELPERS=.github/scripts/ledger/lib.sh -- "$step" || rc=$?
  assert_eq "2" "$rc" "publish could not run: its exit code (2)"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error:: line"
  # No config and no set: inert, exit 0.
  rm -rf "$dir/.github/scripts/ledger" "$dir/docs/ledger/config.json"
  rc=0
  run_installed "$dir" "$out" LEDGER_HELPERS=.github/scripts/ledger/lib.sh -- "$step" || rc=$?
  assert_eq "0" "$rc" "no config, no helper set: inert, exit 0"
  assert_contains "$(cat "$out.log")" "ledger: not enabled (no docs/ledger/config.json)" "…the inert line"
}

test_ledger_publish_template
test_ledger_publish_step

# ============================================================================
# doc-index-resolve.yml's step (design 2026-11-17, R3–R8)
# ============================================================================
echo
echo "=== doc-index-resolve ==="

IR_STEP=.github/scripts/doc-superpowers-steps/index-resolve.sh

# _ir_gh_shim <dir>: a `gh` that answers `gh api` from fixture files in <dir>
# and logs each call (calls.log: one line of arguments):
#   pulls.json            the open pull requests (the listing)
#   pull-<n>.json         GET pulls/<n>; pull-<n>.<k>.json answers the k-th GET
#   comments-<n>.json     GET issues/<n>/comments (default [])
#   fail-list, fail-dispatch, fail-comment   that call exits 1
# A POST of a comment saves its body to posted-<n>.json, a PATCH to
# patched-<id>.json; a dispatch logs dispatch <file> <ref> to dispatches.log.
_ir_gh_shim() {
  local d="$1"
  mkdir -p "$d/bin"
  cat > "$d/bin/gh" <<SHIM
#!/usr/bin/env bash
F="$d"
SHIM
  cat >> "$d/bin/gh" <<'SHIM'
printf '%s\n' "$*" >> "$F/calls.log"
[ "$1" = api ] || { echo "gh shim: only gh api" >&2; exit 2; }
shift
method=GET
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method="$2"; shift 2 ;;
    --paginate) shift ;;
    --input) shift 2 ;;
    -f) args+=("$2"); shift 2 ;;
    *) path="$1"; shift ;;
  esac
done
case "$method $path" in
  "GET repos/"*"/pulls?"*)
    [ ! -e "$F/fail-list" ] || exit 1
    cat "$F/pulls.json" ;;
  "GET repos/"*"/pulls/"*)
    n="${path##*/}"
    k=$(( $(cat "$F/get-$n.count" 2>/dev/null || echo 0) + 1 ))
    echo "$k" > "$F/get-$n.count"
    if [ -f "$F/pull-$n.$k.json" ]; then cat "$F/pull-$n.$k.json"; else cat "$F/pull-$n.json"; fi ;;
  "GET repos/"*"/issues/"*"/comments"*)
    n="${path#*/issues/}"; n="${n%%/*}"
    if [ -f "$F/comments-$n.json" ]; then cat "$F/comments-$n.json"; else echo '[]'; fi ;;
  "POST repos/"*"/issues/"*"/comments")
    [ ! -e "$F/fail-comment" ] || exit 1
    n="${path#*/issues/}"; n="${n%%/*}"
    cat > "$F/posted-$n.json"; echo '{}' ;;
  "PATCH repos/"*"/issues/comments/"*)
    [ ! -e "$F/fail-comment" ] || exit 1
    cat > "$F/patched-${path##*/}.json"; echo '{}' ;;
  "POST repos/"*"/actions/workflows/"*"/dispatches")
    [ ! -e "$F/fail-dispatch" ] || exit 1
    w="${path%/dispatches}"; w="${w##*/}"
    echo "dispatch $w ${args[*]}" >> "$F/dispatches.log" ;;
  *) echo "gh shim: unexpected $method $path" >&2; exit 2 ;;
esac
SHIM
  chmod +x "$d/bin/gh"
}

# _ir_index <a.md refs> <b.md refs> <stamp>: a doc index on one line (so any
# two edits of it conflict as text), with three entries.
_ir_index() {
  jq -cn --arg a "$1" --arg b "$2" --arg t "$3" '{schema_version: 2, generated_at: $t, docs: {
    "docs/a.md": {doc_type: "spec", code_refs: [$a], last_verified: null},
    "docs/b.md": {doc_type: "spec", code_refs: [$b], last_verified: null},
    "docs/c.md": {doc_type: "spec", code_refs: ["src/c/"], last_verified: null}}}'
}

# _ir_fixture: a checkout with doc-index-resolve installed (IR_DIR), its bare
# origin (IR_REMOTE) holding main, and a gh shim (IR_GH). main holds the index
# and README.md.
_ir_fixture() {
  IR_DIR=$(installed_repo --ci --workflows=doc-index-resolve) || return 1
  IR_REMOTE="$(harness_mktemp_d ir-remote)/origin.git"
  IR_GH=$(harness_mktemp_d ir-gh)
  _ir_gh_shim "$IR_GH"
  git init -q --bare "$IR_REMOTE"
  (
    cd "$IR_DIR"
    mkdir -p docs
    _ir_index src/a/ src/b/ t0 > docs/.doc-index.json
    printf 'line one\n' > README.md
    git add -A && git commit -qm "base"
    git remote add origin "$IR_REMOTE"
    git push -q origin main
  )
}

# _ir_branch <name> <a.md refs | -> <b.md refs | -> [<README line>]: a branch
# off main's current commit with the index edited (- keeps an entry) and,
# given a line, README.md's first line; pushed to origin.
_ir_branch() {
  (
    cd "$IR_DIR"
    git checkout -q -b "$1" main
    local a b
    a=$(git show main:docs/.doc-index.json | jq -r '.docs["docs/a.md"].code_refs[0]')
    b=$(git show main:docs/.doc-index.json | jq -r '.docs["docs/b.md"].code_refs[0]')
    [ "$2" = - ] || a="$2"
    [ "$3" = - ] || b="$3"
    if [ "$2" != - ] || [ "$3" != - ]; then
      _ir_index "$a" "$b" "t-$1" > docs/.doc-index.json
    fi
    [ -z "${4:-}" ] || printf '%s\n' "$4" > README.md
    printf '%s\n' "$1" > "branch-$1.txt"
    git add -A
    git commit -qm "$1"
    git push -q origin "$1"
    git checkout -q main
  )
}

# _ir_base <b.md refs> [<README line>]: a new commit on main (the base moved),
# pushed to origin.
_ir_base() {
  (
    cd "$IR_DIR"
    local a
    a=$(jq -r '.docs["docs/a.md"].code_refs[0]' docs/.doc-index.json)
    _ir_index "$a" "$1" t-base > docs/.doc-index.json
    [ -z "${2:-}" ] || printf '%s\n' "$2" > README.md
    git commit -qam "base moves"
    git push -q origin main
  )
}

# _ir_pr <n> <branch> [<mergeable: true|false|null>] [<jq edit>]: pull-<n>.json
# for the branch's tip on origin, and the listing (pulls.json) rebuilt from
# every pull-<n>.json.
_ir_pr() {
  local sha
  sha=$(git -C "$IR_REMOTE" rev-parse -q --verify "refs/heads/$2" || echo 0000000000000000000000000000000000000000)
  jq -n --argjson n "$1" --arg ref "$2" --arg sha "$sha" --argjson m "${3:-false}" \
    '{number: $n, state: "open", mergeable: $m, base: {ref: "main"}, labels: [],
      head: {ref: $ref, sha: $sha, repo: {full_name: "o/r"}}} | '"${4:-.}" > "$IR_GH/pull-$1.json"
  # One page per pull request: the step reads every page (--paginate).
  local f
  : > "$IR_GH/pulls.json"
  for f in "$IR_GH"/pull-*.json; do
    case "${f##*/}" in
      pull-*.*.json) continue ;;
    esac
    jq -c '[del(.mergeable)]' "$f" >> "$IR_GH/pulls.json"
  done
}

# _ir_run <out> [VAR=value…]: the step, as the workflow runs it.
_ir_run() {
  local out="$1"
  shift
  run_installed "$IR_DIR" "$out" PATH="$IR_GH/bin:$BASH_PATH" GH_TOKEN=x GITHUB_REPOSITORY=o/r BASE_BRANCH=main \
    RESOLVE_RETRY_SECONDS=0 GITHUB_STEP_SUMMARY="$out.summary" "$@" -- "$IR_STEP"
}

test_index_resolve_template() {
  echo "Test: doc-index-resolve.yml — a push to the base and workflow_dispatch (one optional pr), never a pull_request event; one job: contents, pull-requests and actions write, one run at a time never cancelled, a timeout, the pinned checkout with no persisted token and full history, the jq pin, then the step with its env"
  yaml_unavailable "index_resolve_template" && return 0
  local dir json
  dir=$(installed_repo --ci --workflows=doc-index-resolve --resolve-test-workflow=tests.yml --resolve-test-pr-input=pr --resolve-pr-runs=approved) \
    || { assert_true "install --ci --workflows=doc-index-resolve" false; return 0; }
  assert_eq "# doc-superpowers workflow v1" "$(head -n 1 "$dir/.github/workflows/doc-index-resolve.yml")" "the workflow marker on line 1"
  json=$(_yaml_json "$dir/.github/workflows/doc-index-resolve.yml")
  assert_eq '["main"]' "$(jq -c '(.on // .true).push.branches' <<<"$json")" "runs on a push to the base branch"
  assert_eq "pr|false|string" "$(jq -r '(.on // .true).workflow_dispatch.inputs | keys[0] + "|" + (.pr.required | tostring) + "|" + .pr.type' <<<"$json")" \
    "…and by hand, with one optional pr input"
  assert_eq "push,workflow_dispatch" "$(jq -r '(.on // .true) | keys | join(",")' <<<"$json")" "no other trigger (no pull_request, no pull_request_target)"
  assert_eq '{"actions":"write","contents":"write","pull-requests":"write"}' "$(jq -cS '[.jobs[].permissions] | first' <<<"$json")" \
    "permissions: contents, pull-requests and actions write, nothing else"
  assert_eq "1|null" "$(jq -r '"\(.jobs | length)|\(.permissions)"' <<<"$json")" "one job, no workflow-level permissions"
  assert_eq "doc-index-resolve|false" "$(jq -r '"\(.concurrency.group)|\(.concurrency["cancel-in-progress"])"' <<<"$json")" \
    "one run at a time, never cancelled midway"
  assert_eq "number" "$(jq -r '[.jobs[]["timeout-minutes"] | type] | first' <<<"$json")" "the job has a timeout"
  assert_eq "false|0" "$(jq -r '[.jobs[].steps[] | select((.uses // "") | startswith("actions/checkout@"))] | first | "\(.with["persist-credentials"])|\(.with["fetch-depth"])"' <<<"$json")" \
    "the checkout persists no token and has the full history"
  assert_eq ".github/scripts/doc-superpowers-steps/install-jq.sh" "$(jq -r '[.jobs[].steps[] | select(.run != null)] | first | .run' <<<"$json")" "the jq pin first"
  json=$(jq 'del(.jobs[].steps[] | select((.run // "") | endswith("install-jq.sh")))' <<<"$json")
  assert_eq "1" "$(jq '[.jobs[].steps[] | select(.run != null)] | length' <<<"$json")" "then one run: step"
  # shellcheck disable=SC2016  # the workflow's literal expressions
  assert_eq '.github/scripts/doc-superpowers-steps/index-resolve.sh|main|${{ inputs.pr }}|tests.yml|pr|approved|${{ github.token }}|${{ github.token }}' \
    "$(jq -r '[.jobs[].steps[] | select(.run != null)] | first | "\(.run | rtrimstr("\n"))|\(.env.BASE_BRANCH)|\(.env.PR)|\(.env.TEST_WORKFLOW)|\(.env.TEST_PR_INPUT)|\(.env.RESOLVE_PR_RUNS)|\(.env.DOC_SUPERPOWERS_GIT_TOKEN)|\(.env.GH_TOKEN)"' <<<"$json")" \
    "…the step, with the base, the dispatch input, the recorded test workflow and its pull request input, the recorded pr runs choice, and the job token for git and gh"
}

test_index_resolve_usage_errors() {
  echo "Test: index-resolve.sh — a missing base branch or repository, a pull request number that is not one, or a test workflow that is no file name: exit 3, nothing listed"
  _ir_fixture || { assert_true "fixture" false; return 0; }
  local out rc
  out="$(harness_mktemp_d ir)/out"
  rc=0; _ir_run "$out" BASE_BRANCH= || rc=$?
  assert_eq "3" "$rc" "no BASE_BRANCH: exit 3"
  rc=0; _ir_run "$out" GITHUB_REPOSITORY=nope || rc=$?
  assert_eq "3" "$rc" "a GITHUB_REPOSITORY that is not owner/name: exit 3"
  rc=0; _ir_run "$out" PR=12x || rc=$?
  assert_eq "3" "$rc" "PR=12x: exit 3"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error:: line"
  rc=0; _ir_run "$out" TEST_WORKFLOW=../x.yml || rc=$?
  assert_eq "3" "$rc" "TEST_WORKFLOW=../x.yml: exit 3"
  assert_true "nothing was listed" test ! -e "$IR_GH/calls.log"
}

test_index_resolve_merges_an_index_only_conflict() {
  echo "Test: index-resolve.sh — a pull request whose only conflict is the doc index: merged with the driver (first parent the head), pushed with a lease, the test workflow dispatched on the branch, one marked comment"
  _ir_fixture || { assert_true "fixture" false; return 0; }
  local out rc head tip merged body
  out="$(harness_mktemp_d ir)/out"
  _ir_branch topic src/a/new/ -
  _ir_base src/b/new/
  head=$(git -C "$IR_REMOTE" rev-parse refs/heads/topic)
  _ir_pr 5 topic false
  rc=0; _ir_run "$out" TEST_WORKFLOW=tests.yml || rc=$?
  assert_eq "0" "$rc" "exit 0 ($(tail -n 3 "$out.log" | tr '\n' ' '))"
  tip=$(git -C "$IR_REMOTE" rev-parse refs/heads/topic)
  assert_eq "$head" "$(git -C "$IR_REMOTE" rev-parse "$tip^1")" "the merge's first parent is the head that was read (a fast-forward)"
  assert_eq "$(git -C "$IR_REMOTE" rev-parse refs/heads/main)" "$(git -C "$IR_REMOTE" rev-parse "$tip^2")" "…its second parent the base"
  merged=$(git -C "$IR_REMOTE" show "$tip:docs/.doc-index.json")
  assert_eq "src/a/new/|src/b/new/|src/c/" "$(jq -r '[.docs[].code_refs[0]] | join("|")' <<<"$merged")" "the index is merged entry by entry: both sides' edits are in it"
  assert_eq "" "$(git -C "$IR_REMOTE" show "$tip:docs/.doc-index.json" | grep -E '^(<<<<<<<|>>>>>>>)' || true)" "…with no conflict markers"
  assert_contains "$(cat "$out.log")" "PR #5" "one line for the pull request"
  assert_contains "$(grep 'PR #5' "$out.log")" "merged" "…saying it merged"
  assert_eq "dispatch tests.yml ref=topic" "$(cat "$IR_GH/dispatches.log" 2>/dev/null)" "the test workflow is dispatched on the branch, with no inputs (none named)"
  body=$(jq -r .body "$IR_GH/posted-5.json" 2>/dev/null || true)
  assert_contains "$body" "<!-- doc-superpowers:index-resolve -->" "one comment, carrying the marker"
  assert_contains "$body" "${tip:0:7}" "…naming the merge commit"
  assert_contains "$body" "tests.yml" "…and the checks it started"
  assert_contains "$body" "other checks" "…and that the pull request's other checks wait for the next push"
  assert_contains "$body" "git pull" "…and the author's next step"
  assert_eq "Merge branch 'main' into topic|Only the doc index (docs/.doc-index.json) conflicted; doc-superpowers' index merge driver merged it (doc-index-resolve)." \
    "$(git -C "$IR_REMOTE" log -1 --format='%s|%b' "$tip" | sed '/^$/d')" "an index-only merge: the message is as before"
  assert_eq "**doc-index-resolve merged \`main\` into this branch** (merge commit $tip). The only conflict was the doc index (\`docs/.doc-index.json\`), which doc-superpowers' index merge driver merged entry by entry." \
    "$(sed -n 2p <<<"$body")" "…and so is the comment"
  assert_contains "$(cat "$out.summary" 2>/dev/null)" "#5" "the run's summary lists it"
  assert_eq "" "$(git -C "$IR_DIR" status --porcelain)" "the checkout is left clean (no merge in progress)"
  assert_eq "" "$(git -C "$IR_DIR" config --get merge.doc-index.driver || true)" "…and its config names no driver (a temporary one was used)"
  # GitHub now reports it as mergeable: not touched.
  _ir_pr 5 topic true
  rc=0; _ir_run "$out" TEST_WORKFLOW=tests.yml || rc=$?
  assert_eq "0" "$rc" "a mergeable pull request: exit 0"
  assert_contains "$(grep 'PR #5' "$out.log")" "not touched" "…not touched"
  assert_eq "$tip" "$(git -C "$IR_REMOTE" rev-parse refs/heads/topic)" "…and its branch is not pushed"
}

test_index_resolve_checks_without_a_test_workflow() {
  echo "Test: index-resolve.sh — no test workflow recorded: nothing dispatched, and the comment asks for a push (an empty commit works) or a close and reopen, never a re-run (a re-run checks the original commit); a dispatch that fails: the same, saying the workflow could not be started; one started: the pull request's other checks wait for the next push"
  _ir_fixture || { assert_true "fixture" false; return 0; }
  local out rc body
  out="$(harness_mktemp_d ir)/out"
  _ir_branch one src/a/1/ -
  _ir_branch two src/a/2/ -
  _ir_base src/b/new/
  _ir_pr 1 one false
  rc=0; _ir_run "$out" TEST_WORKFLOW= || rc=$?
  assert_eq "0" "$rc" "exit 0"
  assert_true "nothing dispatched" test ! -e "$IR_GH/dispatches.log"
  body=$(jq -r .body "$IR_GH/posted-1.json" 2>/dev/null || true)
  assert_contains "$body" "git commit --allow-empty" "the comment asks for a push: an empty commit works"
  assert_contains "$body" "close and reopen" "…or a close and reopen of the pull request"
  assert_not_contains "$body" "re-run" "…and never a re-run, which checks the original commit"
  rm -f "$IR_GH/pull-1.json"
  _ir_pr 2 two false
  : > "$IR_GH/fail-dispatch"
  rc=0; _ir_run "$out" TEST_WORKFLOW=tests.yml || rc=$?
  assert_eq "0" "$rc" "a failed dispatch after a push: exit 0 (the merge landed)"
  body=$(jq -r .body "$IR_GH/posted-2.json" 2>/dev/null || true)
  assert_contains "$body" "could not be started" "…and the comment says the checks could not be started"
  assert_contains "$body" "git commit --allow-empty" "…and asks for a push"
  assert_not_contains "$body" "re-run" "…not a re-run"
  assert_contains "$(cat "$out.log")" "::warning::" "…with a warning in the run log"
}

# _ir_checks_line <out> <n> <env…>: pull request <n>, on branch b<n> (made
# before the base moved), resolved with <env…> alone; prints the comment's
# "- Checks:" line.
_ir_checks_line() {
  local out="$1" n="$2" rc
  shift 2
  _ir_pr "$n" "b$n" false
  rc=0; _ir_run "$out" "$@" || rc=$?
  [ "$rc" = 0 ] || echo "exit $rc"
  jq -r .body "$IR_GH/posted-$n.json" 2>/dev/null | grep '^- Checks: ' || true
  rm -f "$IR_GH/pull-$n.json" "$IR_GH/dispatches.log" "$IR_GH/fail-dispatch"
}

test_index_resolve_checks_by_default_are_unchanged() {
  echo "Test: index-resolve.sh — RESOLVE_PR_RUNS unset or empty: each checks sentence is as before (none dispatched, one started, one that could not be started)"
  _ir_fixture || { assert_true "fixture" false; return 0; }
  local out push line
  out="$(harness_mktemp_d ir)/out"
  _ir_branch b1 src/a/1/ -
  _ir_branch b2 src/a/2/ -
  _ir_branch b3 src/a/3/ -
  _ir_base src/b/new/
  push="Before you merge, push a commit (\`git pull\`, then \`git commit --allow-empty -m 'Run the checks'\` and \`git push\`), or close and reopen the pull request."
  line=$(_ir_checks_line "$out" 1 TEST_WORKFLOW=)
  assert_eq "- Checks: A push by the workflow token starts no workflow, so this merge has no checks yet. $push" "$line" "none dispatched"
  line=$(_ir_checks_line "$out" 2 TEST_WORKFLOW=tests.yml)
  assert_eq "- Checks: The \`tests.yml\` workflow was started on this branch for the merge. The pull request's other checks start on your next push." "$line" "one started"
  : > "$IR_GH/fail-dispatch"
  line=$(_ir_checks_line "$out" 3 TEST_WORKFLOW=tests.yml RESOLVE_PR_RUNS=)
  assert_eq "- Checks: The \`tests.yml\` workflow could not be started for the merge (the resolver's run log says why). $push" "$line" "one not started (RESOLVE_PR_RUNS empty)"
}

test_index_resolve_checks_when_runs_are_approved() {
  echo "Test: index-resolve.sh — RESOLVE_PR_RUNS=approved: the comment says the merge's own checks start once the workflow approves them, and asks for no push, empty commit or close and reopen, whatever was dispatched; any other value: exit 3"
  _ir_fixture || { assert_true "fixture" false; return 0; }
  local out approved line body rc
  out="$(harness_mktemp_d ir)/out"
  _ir_branch b1 src/a/1/ -
  _ir_branch b2 src/a/2/ -
  _ir_branch b3 src/a/3/ -
  _ir_base src/b/new/
  approved="This merge's own checks start once the workflow approves them; pull before your next push."
  line=$(_ir_checks_line "$out" 1 TEST_WORKFLOW= RESOLVE_PR_RUNS=approved)
  assert_eq "- Checks: $approved" "$line" "none dispatched: the approved sentence alone"
  body=$(jq -r .body "$IR_GH/posted-1.json" 2>/dev/null || true)
  assert_not_contains "$body" "allow-empty" "…no empty commit"
  assert_not_contains "$body" "Before you merge, push a commit" "…no push for checks"
  assert_not_contains "$body" "close and reopen" "…no close and reopen"
  assert_not_contains "$body" "no checks yet" "…and never that the merge has no checks"
  line=$(_ir_checks_line "$out" 2 TEST_WORKFLOW=tests.yml RESOLVE_PR_RUNS=approved)
  assert_eq "- Checks: The \`tests.yml\` workflow was started on this branch for the merge. $approved" "$line" "one started: the approved sentence"
  body=$(jq -r .body "$IR_GH/posted-2.json" 2>/dev/null || true)
  assert_not_contains "$body" "start on your next push" "…not that the other checks start on the next push"
  assert_not_contains "$body" "allow-empty" "…and no empty commit"
  : > "$IR_GH/fail-dispatch"
  line=$(_ir_checks_line "$out" 3 TEST_WORKFLOW=tests.yml RESOLVE_PR_RUNS=approved)
  assert_eq "- Checks: The \`tests.yml\` workflow could not be started for the merge (the resolver's run log says why). $approved" "$line" "one not started: the approved sentence, no push"
  rc=0; _ir_run "$out" RESOLVE_PR_RUNS=yes || rc=$?
  assert_eq "3" "$rc" "RESOLVE_PR_RUNS=yes: exit 3"
  assert_contains "$(cat "$out.log")" "--resolve-pr-runs" "…naming the install option"
}

test_index_resolve_left_out_and_not_touched() {
  echo "Test: index-resolve.sh — a fork, another base, the no-index-resolve label, a head that is the base, a mergeable one, one whose state stays unknown: no merge, no comment, each listed; unknown then conflicting: considered"
  _ir_fixture || { assert_true "fixture" false; return 0; }
  local out rc l
  out="$(harness_mktemp_d ir)/out"
  _ir_branch fork src/a/f/ -
  _ir_branch other src/a/o/ -
  _ir_branch labelled src/a/l/ -
  _ir_branch clean - -
  _ir_branch unknown src/a/u/ -
  _ir_branch late src/a/late/ -
  _ir_base src/b/new/
  _ir_pr 1 fork false '.head.repo.full_name = "someone/r"'
  _ir_pr 2 other false '.base.ref = "develop"'
  _ir_pr 3 labelled false '.labels = [{name: "docs"}, {name: "no-index-resolve"}]'
  _ir_pr 4 main false
  _ir_pr 5 clean true
  _ir_pr 6 unknown null
  _ir_pr 7 late false
  cp "$IR_GH/pull-7.json" "$IR_GH/pull-7.2.json"
  jq '.mergeable = null' "$IR_GH/pull-7.2.json" > "$IR_GH/pull-7.1.json"
  rc=0; _ir_run "$out" || rc=$?
  assert_eq "0" "$rc" "exit 0 ($(tail -n 3 "$out.log" | tr '\n' ' '))"
  l=$(cat "$out.log")
  assert_contains "$(grep 'PR #1 ' <<<"$l")" "left out" "the fork: left out"
  assert_contains "$(grep 'PR #1 ' <<<"$l")" "fork" "…as a fork"
  assert_contains "$(grep 'PR #2 ' <<<"$l")" "another base" "another base: left out"
  assert_contains "$(grep 'PR #3 ' <<<"$l")" "no-index-resolve" "the label: left out"
  assert_contains "$(grep 'PR #4 ' <<<"$l")" "base" "a head that is the base: left out"
  assert_contains "$(grep 'PR #5 ' <<<"$l")" "not touched" "mergeable: not touched"
  assert_contains "$(grep 'PR #6 ' <<<"$l")" "unknown" "still unknown after the retry: left out"
  assert_eq "2" "$(cat "$IR_GH/get-6.count")" "…asked twice (one retry)"
  assert_contains "$(grep 'PR #7 ' <<<"$l")" "merged" "unknown, then conflicting: considered, and merged"
  for n in 1 2 3 4 5 6; do
    assert_true "PR #$n: no comment" test ! -e "$IR_GH/posted-$n.json"
  done
  assert_eq "$(git -C "$IR_DIR" rev-parse fork)" "$(git -C "$IR_REMOTE" rev-parse refs/heads/fork)" "the fork's branch is not pushed"
  assert_contains "$(cat "$out.summary")" "#1" "the run's summary lists the left-out ones"
  assert_contains "$(cat "$out.summary")" "#6" "…the unknown one too"
}

test_index_resolve_skips_what_the_driver_cannot_fix() {
  echo "Test: index-resolve.sh — another file conflicts, or the driver cannot settle an entry: skipped, nothing pushed, one comment naming the reason and the local fix; the head moved since GitHub named it: left out, nothing pushed, a line in the log and no comment (it would overwrite an earlier notice)"
  _ir_fixture || { assert_true "fixture" false; return 0; }
  local out rc l n body
  out="$(harness_mktemp_d ir)/out"
  _ir_branch readme src/a/r/ - "line from the branch"
  _ir_branch driver - src/b/branch/
  _ir_branch moved src/a/m/ -
  _ir_base src/b/new/ "line from the base"
  _ir_pr 1 readme false
  _ir_pr 2 driver false
  _ir_pr 3 moved false '.head.sha = "0123456789abcdef0123456789abcdef01234567"'
  rc=0; _ir_run "$out" || rc=$?
  assert_eq "0" "$rc" "skips are no failure: exit 0 ($(tail -n 3 "$out.log" | tr '\n' ' '))"
  l=$(cat "$out.log")
  for n in 1 2; do
    assert_contains "$(grep "PR #$n " <<<"$l")" "skipped" "PR #$n: skipped"
    assert_true "PR #$n: one comment" test -f "$IR_GH/posted-$n.json"
    body=$(jq -r .body "$IR_GH/posted-$n.json" 2>/dev/null || true)
    assert_contains "$body" "<!-- doc-superpowers:index-resolve -->" "PR #$n: the comment carries the marker"
    assert_contains "$body" "git merge origin/main" "PR #$n: …and the local command"
    assert_contains "$body" "/doc-superpowers hooks install --git" "PR #$n: …in a clone with the driver registered, by the skill's command"
    assert_contains "$body" "doc-superpowers hooks install --git\` in a terminal" "PR #$n: …or the terminal's"
    assert_not_contains "$body" "scripts/hooks/install.sh" "PR #$n: …never a path a consumer lacks"
  done
  assert_contains "$(jq -r .body "$IR_GH/posted-1.json")" "README.md" "another file conflicts: the comment names it"
  assert_contains "$(jq -r .body "$IR_GH/posted-2.json")" "merge driver" "the driver's conflict: the comment says so"
  assert_contains "$(grep "PR #3 " <<<"$l")" "left out" "the head moved: left out"
  assert_contains "$(grep "PR #3 " <<<"$l")" "moved" "…the log line says it moved"
  assert_true "…and no comment" test ! -e "$IR_GH/posted-3.json"
  assert_contains "$(cat "$out.summary")" "#3" "…the run's summary lists it"
  for b in readme driver moved; do
    assert_eq "$(git -C "$IR_DIR" rev-parse "$b")" "$(git -C "$IR_REMOTE" rev-parse "refs/heads/$b")" "$b: nothing pushed"
  done
  assert_eq "" "$(git -C "$IR_DIR" status --porcelain)" "the checkout is left clean"
}

test_index_resolve_refuses_a_dropped_entry_and_workflow_files() {
  echo "Test: index-resolve.sh — a merged index missing an entry both sides keep, or a merge that brings a file under .github/workflows/: skipped, nothing pushed"
  _ir_fixture || { assert_true "fixture" false; return 0; }
  local out rc drv
  out="$(harness_mktemp_d ir)/out"
  _ir_branch drop src/a/d/ -
  _ir_base src/b/new/
  # A driver that "merges" by dropping docs/c.md, which all three sides hold.
  drv="$IR_DIR/.github/scripts/doc-superpowers-steps/merge-doc-index.sh"
  cp "$drv" "$IR_GH/real-driver.sh"
  printf '%s\n' '#!/usr/bin/env bash' 'jq -c '\''del(.docs["docs/c.md"])'\'' "$2" > "$2.x" && mv "$2.x" "$2"' > "$drv"
  _ir_pr 1 drop false
  rc=0; _ir_run "$out" || rc=$?
  assert_eq "0" "$rc" "exit 0 ($(tail -n 3 "$out.log" | tr '\n' ' '))"
  assert_contains "$(grep 'PR #1 ' "$out.log")" "skipped" "a dropped entry: skipped"
  assert_contains "$(jq -r .body "$IR_GH/posted-1.json" 2>/dev/null)" "docs/c.md" "…the comment names the entry"
  assert_eq "$(git -C "$IR_DIR" rev-parse drop)" "$(git -C "$IR_REMOTE" rev-parse refs/heads/drop)" "…nothing pushed"
  cp "$IR_GH/real-driver.sh" "$drv"
  # The base adds a workflow file: the job token cannot push it.
  (
    cd "$IR_DIR"
    mkdir -p .github/workflows
    printf 'name: x\n' > .github/workflows/new.yml
    git add .github/workflows/new.yml && git commit -qm "a workflow" && git push -q origin main
  )
  rm -f "$IR_GH/posted-1.json"
  rc=0; _ir_run "$out" || rc=$?
  assert_eq "0" "$rc" "exit 0"
  assert_contains "$(grep 'PR #1 ' "$out.log")" "skipped" "a workflow file in the merge: skipped"
  assert_contains "$(jq -r .body "$IR_GH/posted-1.json" 2>/dev/null)" ".github/workflows/" "…the comment says why"
  assert_eq "$(git -C "$IR_DIR" rev-parse drop)" "$(git -C "$IR_REMOTE" rev-parse refs/heads/drop)" "…nothing pushed"
}

test_index_resolve_refused_push() {
  echo "Test: index-resolve.sh — a push the remote refuses: a branch that moved meanwhile is left out (log only, no comment), one that did not move (a protected branch, a ruleset) is failed, exit 2, with a comment naming the refusal, the local command and the label that opts out; a failure stops no other pull request"
  _ir_fixture || { assert_true "fixture" false; return 0; }
  local out rc
  out="$(harness_mktemp_d ir)/out"
  _ir_branch refuse src/a/x/ -
  _ir_branch move src/a/y/ -
  _ir_branch fine src/a/z/ -
  _ir_base src/b/new/
  git -C "$IR_REMOTE" rev-parse refs/heads/main > "$IR_REMOTE/moved-to"
  cat > "$IR_REMOTE/hooks/pre-receive" <<'HOOK'
#!/bin/sh
while read -r old new ref; do
  case "$ref" in
    refs/heads/refuse) echo "refused by the test hook" >&2; exit 1 ;;
    refs/heads/move)
      env -u GIT_QUARANTINE_PATH -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES \
        git update-ref refs/heads/move "$(cat moved-to)"
      echo "moved by the test hook" >&2; exit 1 ;;
  esac
done
exit 0
HOOK
  chmod +x "$IR_REMOTE/hooks/pre-receive"
  _ir_pr 1 refuse false
  _ir_pr 2 move false
  _ir_pr 3 fine false
  rc=0; _ir_run "$out" || rc=$?
  assert_eq "2" "$rc" "a failed pull request: exit 2"
  assert_contains "$(grep 'PR #1 ' "$out.log")" "failed" "refused, not moved: failed"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error:: line"
  body=$(jq -r .body "$IR_GH/posted-1.json" 2>/dev/null || true)
  assert_contains "$body" "<!-- doc-superpowers:index-resolve -->" "…and a comment, so the author hears of it"
  assert_contains "$body" "refused" "…naming the refusal"
  assert_contains "$body" "git merge origin/main" "…the local command"
  assert_contains "$body" "no-index-resolve" "…and the label that opts out"
  assert_eq "$(cat "$IR_REMOTE/moved-to")" "$(git -C "$IR_REMOTE" rev-parse refs/heads/move)" "precondition: the hook moved the branch and refused the push"
  assert_contains "$(grep 'PR #2 ' "$out.log")" "left out" "refused, moved: left out"
  assert_contains "$(grep 'PR #2 ' "$out.log")" "moved" "…the log line says the branch moved"
  assert_true "…and no comment" test ! -e "$IR_GH/posted-2.json"
  assert_contains "$(grep 'PR #3 ' "$out.log")" "merged" "the next pull request is still merged"
}

test_index_resolve_updates_its_own_comment() {
  echo "Test: index-resolve.sh — a pull request with the resolver's comment (github-actions[bot]'s, marked) gets it updated, not a second one; a marked comment by a person or by another bot is not the resolver's; RESOLVE_BOT_LOGIN names another login"
  _ir_fixture || { assert_true "fixture" false; return 0; }
  local out rc
  out="$(harness_mktemp_d ir)/out"
  _ir_branch mine src/a/1/ - "line from the branch"
  _ir_branch theirs src/a/2/ - "line from the branch"
  _ir_base src/b/new/ "line from the base"
  _ir_pr 1 mine false
  _ir_pr 2 theirs false
  printf '%s\n' '[{"id": 11, "user": {"login": "a", "type": "User"}, "body": "hi"}]' \
    '[{"id": 12, "user": {"login": "github-actions[bot]", "type": "Bot"}, "body": "<!-- doc-superpowers:index-resolve -->\nold"}]' > "$IR_GH/comments-1.json"
  printf '%s\n' '[{"id": 21, "user": {"login": "a", "type": "User"}, "body": "<!-- doc-superpowers:index-resolve --> quoted"}]' > "$IR_GH/comments-2.json"
  rc=0; _ir_run "$out" || rc=$?
  assert_eq "0" "$rc" "exit 0 ($(tail -n 3 "$out.log" | tr '\n' ' '))"
  assert_true "the Bot's marked comment (on the second page) is updated" test -f "$IR_GH/patched-12.json"
  assert_true "…and no second comment is posted" test ! -e "$IR_GH/posted-1.json"
  assert_contains "$(jq -r .body "$IR_GH/patched-12.json" 2>/dev/null)" "README.md" "…with the new text"
  assert_true "a person's marked comment is left alone" test ! -e "$IR_GH/patched-21.json"
  assert_true "…and the resolver posts its own" test -f "$IR_GH/posted-2.json"
  # Another bot's marked comment is not the resolver's: only the login
  # github-actions[bot] (RESOLVE_BOT_LOGIN overrides it) is.
  rm -f "$IR_GH"/posted-*.json "$IR_GH"/patched-*.json
  printf '%s\n' '[{"id": 13, "user": {"login": "other-app[bot]", "type": "Bot"}, "body": "<!-- doc-superpowers:index-resolve -->\nnot ours"}]' > "$IR_GH/comments-1.json"
  rc=0; _ir_run "$out" || rc=$?
  assert_eq "0" "$rc" "another bot's marked comment: exit 0"
  assert_true "…another bot's marked comment is left alone" test ! -e "$IR_GH/patched-13.json"
  assert_true "…and the resolver posts its own" test -f "$IR_GH/posted-1.json"
  rm -f "$IR_GH"/posted-*.json
  rc=0; _ir_run "$out" 'RESOLVE_BOT_LOGIN=other-app[bot]' || rc=$?
  assert_true "RESOLVE_BOT_LOGIN names the resolver's login: that comment is updated" test -f "$IR_GH/patched-13.json"
  : > "$IR_GH/fail-comment"
  rm -f "$IR_GH/posted-2.json"
  rc=0; _ir_run "$out" || rc=$?
  assert_eq "2" "$rc" "a comment that cannot be written: exit 2 (the author was not told)"
}

test_index_resolve_one_pull_request() {
  echo "Test: index-resolve.sh — PR=<n> (workflow_dispatch): only that pull request, read by its number"
  _ir_fixture || { assert_true "fixture" false; return 0; }
  local out rc
  out="$(harness_mktemp_d ir)/out"
  _ir_branch one src/a/1/ -
  _ir_branch two src/a/2/ -
  _ir_base src/b/new/
  _ir_pr 1 one false
  _ir_pr 2 two false
  rc=0; _ir_run "$out" PR=2 || rc=$?
  assert_eq "0" "$rc" "exit 0 ($(tail -n 3 "$out.log" | tr '\n' ' '))"
  assert_contains "$(grep 'PR #2 ' "$out.log")" "merged" "PR #2 is merged"
  assert_eq "" "$(grep 'PR #1 ' "$out.log" || true)" "PR #1 is not looked at"
  assert_eq "" "$(grep 'pulls?' "$IR_GH/calls.log" || true)" "…and no listing is read"
  assert_eq "$(git -C "$IR_DIR" rev-parse one)" "$(git -C "$IR_REMOTE" rev-parse refs/heads/one)" "PR #1's branch is not pushed"
}

test_index_resolve_dispatch_names_the_pull_request() {
  echo "Test: index-resolve.sh — TEST_PR_INPUT=<name>: the dispatch carries inputs[<name>]=<the pull request's number>, and nothing else of it; without TEST_WORKFLOW nothing is dispatched; an input name that is none: exit 3"
  _ir_fixture || { assert_true "fixture" false; return 0; }
  local out rc
  out="$(harness_mktemp_d ir)/out"
  _ir_branch one src/a/1/ -
  _ir_branch two src/a/2/ -
  _ir_base src/b/new/
  _ir_pr 7 one false '.title = "a title"'
  rc=0; _ir_run "$out" TEST_WORKFLOW=tests.yml TEST_PR_INPUT=pr || rc=$?
  assert_eq "0" "$rc" "exit 0 ($(tail -n 3 "$out.log" | tr '\n' ' '))"
  assert_eq "dispatch tests.yml ref=one inputs[pr]=7" "$(cat "$IR_GH/dispatches.log" 2>/dev/null)" "the dispatch names the pull request by its number"
  rm -f "$IR_GH/pull-7.json" "$IR_GH/dispatches.log"
  _ir_pr 8 two false
  rc=0; _ir_run "$out" TEST_WORKFLOW= TEST_PR_INPUT=pr || rc=$?
  assert_eq "0" "$rc" "an input without a test workflow: exit 0"
  assert_true "…and nothing is dispatched" test ! -e "$IR_GH/dispatches.log"
  rc=0; _ir_run "$out" TEST_WORKFLOW=tests.yml 'TEST_PR_INPUT=a b' || rc=$?
  assert_eq "3" "$rc" "TEST_PR_INPUT='a b': exit 3"
}

test_index_resolve_one_bad_answer_stops_no_other() {
  echo "Test: index-resolve.sh — gh answers one pull request with something that is not JSON (a 200 all the same): that one fails, the next is still merged, exit 2 (errexit stops no run midway)"
  _ir_fixture || { assert_true "fixture" false; return 0; }
  local out rc
  out="$(harness_mktemp_d ir)/out"
  _ir_branch bad src/a/1/ -
  _ir_branch good src/a/2/ -
  _ir_base src/b/new/
  _ir_pr 1 bad false
  _ir_pr 2 good false
  printf '<html>not JSON</html>\n' > "$IR_GH/pull-1.json"
  rc=0; _ir_run "$out" || rc=$?
  assert_eq "2" "$rc" "one pull request failed: exit 2 ($(tail -n 3 "$out.log" | tr '\n' ' '))"
  assert_contains "$(grep 'PR #1 ' "$out.log")" "failed" "the one gh answered badly: failed"
  assert_contains "$(grep 'PR #2 ' "$out.log")" "merged" "…and the next is still merged"
  assert_contains "$(tail -n 1 "$out.log")" "1 merged" "…and the run ends with its count line"
}

# --- cite line numbers (design 2026-11-18, R1, R5, R6) -------------------------

# _ir_seq <word> <from> <to>: the lines "<word> <k>", one per k.
_ir_seq() {
  local k
  for ((k = $2; k <= $3; k++)); do printf '%s %s\n' "$1" "$k"; done
}

# _ir_dt <args…>: the doc-tools.sh vendored in IR_DIR, run there.
_ir_dt() {
  (cd "$IR_DIR" && PATH="$BASH_PATH" "$BASH_BIN" .github/scripts/doc-tools.sh "$@")
}

# _ir_stamp <time>: docs/a.md's last_verified in IR_DIR's index set to <time>,
# so the two sides of a merge order (the driver keeps the newer record).
_ir_stamp() {
  jq --arg t "$1" '.docs["docs/a.md"].last_verified = $t' "$IR_DIR/docs/.doc-index.json" > "$IR_DIR/docs/.x" \
    && mv "$IR_DIR/docs/.x" "$IR_DIR/docs/.doc-index.json"
}

# _ir_cite_fixture: _ir_fixture, then a main whose index entries are real:
# built and re-baselined with the vendored doc-tools.sh (content_hash,
# code_oids, last_verified 2026-11-01). docs/a.md cites src/app/server.py
# ("server 1" to "server 20"); docs/notes.md cites it too, unindexed.
_ir_cite_fixture() {
  _ir_fixture || return 1
  (
    cd "$IR_DIR"
    mkdir -p src/app src/b src/c
    _ir_seq server 1 20 > src/app/server.py
    printf 'b\n' > src/b/b.txt
    printf 'c\n' > src/c/c.txt
    printf '%s\n' '# A' '' 'The handler is `src/app/server.py:5-7`, then `src/app/server.py:12`.' '' 'The end.' > docs/a.md
    printf 'b\n' > docs/b.md
    printf 'c\n' > docs/c.md
    printf '%s\n' 'A note on `src/app/server.py:12`.' > docs/notes.md
    git add -A && git commit -qm "docs and code"
    printf '%s\n' docs/a.md:src/app/server.py:spec docs/b.md:src/b/:spec docs/c.md:src/c/:spec \
      | _ir_dt build-index --force
    _ir_dt update-index docs/a.md docs/b.md docs/c.md
    _ir_stamp 2026-11-01T00:00:00Z
    git add -A && git commit -qm "the index" && git push -q origin main
  ) > /dev/null 2>&1
}

# _ir_cite_side <branch> <server.py> <a.md> <stamp | -> [<notes.md>]: a
# commit on <branch> (new from main, or main itself) with these files,
# docs/a.md re-baselined and stamped (-: not re-baselined); pushed.
_ir_cite_side() {
  (
    cd "$IR_DIR"
    if [ "$1" = main ]; then git checkout -q main; else git checkout -q -b "$1" main; fi
    printf '%s\n' "$2" > src/app/server.py
    printf '%s\n' "$3" > docs/a.md
    [ -z "${5:-}" ] || printf '%s\n' "$5" > docs/notes.md
    if [ "$4" != - ]; then
      _ir_dt update-index docs/a.md
      _ir_stamp "$4"
    fi
    git add -A && git commit -qm "$1: code and cites" && git push -q origin "$1"
    git checkout -q main
  ) > /dev/null 2>&1
}

# The moves: a branch adds three lines at the top of server.py, main two after
# its line 8. Base line 5 is the branch's 8, main's 5 and the merge's 8; base
# line 12 is the branch's 15, main's 14 and the merge's 17.
IR_HEAD_CODE="$(_ir_seq head 1 3; _ir_seq server 1 20)"
IR_MAIN_CODE="$(_ir_seq server 1 8; _ir_seq main 1 2; _ir_seq server 9 20)"
_ir_doc() { printf '%s\n' '# A' '' "The handler is \`src/app/server.py:$1\`, then \`src/app/server.py:$2\`." '' 'The end.'; }

test_index_resolve_recomputes_cite_lines() {
  echo "Test: index-resolve.sh — the only other conflict is cite numbers in an indexed doc: merged and pushed with the lease, the doc at the merged lines, re-recorded current with the newer last_verified, every entry kept, the doc named in the message and comment"
  _ir_cite_fixture || { assert_true "fixture" false; return 0; }
  local out rc head tip body fresh
  out="$(harness_mktemp_d ir)/out"
  _ir_cite_side topic "$IR_HEAD_CODE" "$(_ir_doc 8-10 15)" 2026-11-05T00:00:00Z
  _ir_cite_side main "$IR_MAIN_CODE" "$(_ir_doc 5-7 14)" 2026-11-10T00:00:00Z
  head=$(git -C "$IR_REMOTE" rev-parse refs/heads/topic)
  _ir_pr 5 topic false
  # As in Actions (GITHUB_ACTIONS, CI): the merged code moved docs/a.md's
  # ref and its text changed with the cites, so the re-record is an edit and
  # needs no reason (update-index's CI gate never attests).
  rc=0; _ir_run "$out" GITHUB_ACTIONS=true CI=true || rc=$?
  assert_eq "0" "$rc" "exit 0 ($(tail -n 3 "$out.log" | tr '\n' ' '))"
  assert_not_contains "$(cat "$out.log")" "unchanged-because" "the cite re-record asks for no reason"
  assert_contains "$(grep 'PR #5' "$out.log")" "merged" "PR #5 is merged"
  tip=$(git -C "$IR_REMOTE" rev-parse refs/heads/topic)
  assert_eq "null" "$(git -C "$IR_REMOTE" show "$tip:docs/.doc-index.json" | jq -c '.docs["docs/a.md"].attested')" \
    "the re-recorded entry carries no attested stamp"
  assert_eq "$head" "$(git -C "$IR_REMOTE" rev-parse "$tip^1")" "the merge's first parent is the head (pushed with the lease)"
  assert_eq "$(git -C "$IR_REMOTE" rev-parse refs/heads/main)" "$(git -C "$IR_REMOTE" rev-parse "$tip^2")" "…its second parent the base"
  assert_eq "$(_ir_doc 8-10 17)" "$(git -C "$IR_REMOTE" show "$tip:docs/a.md")" "docs/a.md cites the merged lines"
  assert_eq "$(printf '%s\n' "$IR_HEAD_CODE" | sed -n 1,3p; _ir_seq server 1 8; _ir_seq main 1 2; _ir_seq server 9 20)" \
    "$(git -C "$IR_REMOTE" show "$tip:src/app/server.py")" "…and the code is both sides' code"
  fresh=$(_ir_dt check-freshness --tree "$tip" 2>/dev/null)
  assert_eq "current|false" "$(jq -r '.docs["docs/a.md"] | "\(.status)|\(.doc_modified)"' <<<"$fresh")" \
    "doc-freshness reads the re-recorded doc current on the pushed head"
  assert_eq "2026-11-10T00:00:00Z" "$(git -C "$IR_REMOTE" show "$tip:docs/.doc-index.json" | jq -r '.docs["docs/a.md"].last_verified')" \
    "…and its last_verified is the newer side's"
  assert_eq "docs/a.md docs/b.md docs/c.md" "$(git -C "$IR_REMOTE" show "$tip:docs/.doc-index.json" | jq -r '.docs | keys | join(" ")')" \
    "the merged index keeps every entry"
  assert_contains "$(git -C "$IR_REMOTE" log -1 --format=%B "$tip")" "docs/a.md" "the merge commit's message names the doc"
  assert_contains "$(git -C "$IR_REMOTE" log -1 --format=%B "$tip")" "2 cites" "…and the number of cites"
  body=$(jq -r .body "$IR_GH/posted-5.json" 2>/dev/null || true)
  assert_contains "$body" "docs/a.md" "the comment names the doc"
  assert_contains "$body" "2 cites" "…and the number of cites"
  assert_eq "" "$(git -C "$IR_DIR" status --porcelain)" "the checkout is left clean"
  assert_eq "1" "$(git -C "$IR_DIR" worktree list | wc -l | tr -d ' ')" "…and no worktree is left"
}

test_index_resolve_recomputes_cite_lines_without_an_index_conflict() {
  echo "Test: index-resolve.sh — only a doc conflicts, in cite numbers, and the index does not: merged with the recomputed lines and the re-record; the comment and message say only the docs conflicted"
  _ir_cite_fixture || { assert_true "fixture" false; return 0; }
  local out rc tip body fresh
  out="$(harness_mktemp_d ir)/out"
  # main's record is made against the files topic will hold: topic then
  # leaves the index as it is, fresh, and only main writes it.
  (
    cd "$IR_DIR"
    printf '%s\n' "$IR_HEAD_CODE" > src/app/server.py
    _ir_doc 8-10 15 > docs/a.md
    _ir_dt update-index docs/a.md
    _ir_stamp 2026-11-05T00:00:00Z
    git checkout -q -- src/app/server.py docs/a.md
    git commit -qam "a record ahead of its files" && git push -q origin main
  ) > /dev/null 2>&1
  _ir_cite_side topic "$IR_HEAD_CODE" "$(_ir_doc 8-10 15)" -
  _ir_cite_side main "$IR_MAIN_CODE" "$(_ir_doc 5-7 14)" 2026-11-10T00:00:00Z
  assert_eq "" "$(git -C "$IR_DIR" diff main~1 topic -- docs/.doc-index.json)" "the fixture: topic leaves the index as it is"
  _ir_pr 5 topic false
  rc=0; _ir_run "$out" || rc=$?
  assert_eq "0" "$rc" "exit 0 ($(tail -n 3 "$out.log" | tr '\n' ' '))"
  assert_contains "$(grep 'PR #5' "$out.log")" "merged" "PR #5 is merged"
  tip=$(git -C "$IR_REMOTE" rev-parse refs/heads/topic)
  assert_eq "$(_ir_doc 8-10 17)" "$(git -C "$IR_REMOTE" show "$tip:docs/a.md")" "docs/a.md cites the merged lines"
  fresh=$(_ir_dt check-freshness --tree "$tip" 2>/dev/null)
  assert_eq "current|false" "$(jq -r '.docs["docs/a.md"] | "\(.status)|\(.doc_modified)"' <<<"$fresh")" \
    "the re-recorded doc reads current on the pushed head"
  assert_eq "2026-11-10T00:00:00Z" "$(git -C "$IR_REMOTE" show "$tip:docs/.doc-index.json" | jq -r '.docs["docs/a.md"].last_verified')" \
    "…with the newer side's last_verified"
  assert_contains "$(git -C "$IR_REMOTE" log -1 --format=%B "$tip")" "Only the cite line numbers in docs/a.md conflicted" "the message names the doc as the only conflict"
  body=$(jq -r .body "$IR_GH/posted-5.json" 2>/dev/null || true)
  assert_contains "$body" 'The only conflicts were the cite line numbers in `docs/a.md`' "…and so does the comment"
  assert_eq "1" "$(git -C "$IR_DIR" worktree list | wc -l | tr -d ' ')" "no worktree is left"
}

test_index_resolve_skips_docs_it_cannot_recompute() {
  echo "Test: index-resolve.sh — a text conflict in a doc, a conflict in a doc the index does not key, a doc modified since its record: each skipped, one comment naming the doc, nothing pushed"
  _ir_cite_fixture || { assert_true "fixture" false; return 0; }
  local out rc l n body
  out="$(harness_mktemp_d ir)/out"
  # The wording changes too: a text difference.
  _ir_cite_side text "$IR_HEAD_CODE" "$(_ir_doc 8-10 15 | sed 's/The handler is/The handlers are/')" 2026-11-05T00:00:00Z
  # Only docs/notes.md, which the index does not key, conflicts.
  _ir_cite_side notes "$IR_HEAD_CODE" "$(_ir_doc 5-7 12)" - 'A note on `src/app/server.py:15`.'
  # Re-baselined, then edited: modified since its record on the head.
  _ir_cite_side modified "$IR_HEAD_CODE" "$(_ir_doc 8-10 15)" 2026-11-05T00:00:00Z
  (cd "$IR_DIR" && git checkout -q modified && printf 'More.\n' >> docs/a.md && git commit -qam "an edit" \
    && git push -q origin modified && git checkout -q main)
  _ir_cite_side main "$IR_MAIN_CODE" "$(_ir_doc 5-7 14)" 2026-11-10T00:00:00Z 'A note on `src/app/server.py:14`.'
  _ir_pr 1 text false
  _ir_pr 2 notes false
  _ir_pr 3 modified false
  rc=0; _ir_run "$out" || rc=$?
  assert_eq "0" "$rc" "skips are no failure: exit 0 ($(tail -n 3 "$out.log" | tr '\n' ' '))"
  l=$(cat "$out.log")
  for n in 1 2 3; do
    assert_contains "$(grep "PR #$n " <<<"$l")" "skipped" "PR #$n: skipped"
  done
  body=$(jq -r .body "$IR_GH/posted-1.json" 2>/dev/null || true)
  assert_contains "$body" '`docs/a.md`' "a text conflict: the comment names the doc"
  assert_contains "$body" "more than cite numbers" "…and why"
  assert_contains "$body" "line 3 of the head's version" "…and the block's line in the head's version (R6)"
  body=$(jq -r .body "$IR_GH/posted-2.json" 2>/dev/null || true)
  assert_contains "$body" '`docs/notes.md`' "a doc the index does not key: the comment names it"
  body=$(jq -r .body "$IR_GH/posted-3.json" 2>/dev/null || true)
  assert_contains "$body" '`docs/a.md`' "a doc modified since its record: the comment names it"
  assert_contains "$body" "current" "…and why"
  for b in text notes modified; do
    assert_eq "$(git -C "$IR_DIR" rev-parse "$b")" "$(git -C "$IR_REMOTE" rev-parse "refs/heads/$b")" "$b: nothing pushed"
  done
  assert_eq "1" "$(git -C "$IR_DIR" worktree list | wc -l | tr -d ' ')" "no worktree is left"
}

test_index_resolve_skips_a_doc_not_fresh_on_either_side() {
  echo "Test: index-resolve.sh — a doc stale but not modified on the head, or modified since its record on the base: skipped, the comment naming the doc and the side"
  _ir_cite_fixture || { assert_true "fixture" false; return 0; }
  local out rc body
  out="$(harness_mktemp_d ir)/out"
  # The head re-baselines, then changes the code again: stale, not modified.
  _ir_cite_side stale "$IR_HEAD_CODE" "$(_ir_doc 8-10 15)" 2026-11-05T00:00:00Z
  (cd "$IR_DIR" && git checkout -q stale && printf 'head extra\n' >> src/app/server.py && git commit -qam "code after the record" \
    && git push -q origin stale && git checkout -q main)
  _ir_cite_side fresh "$IR_HEAD_CODE" "$(_ir_doc 8-10 15)" 2026-11-05T00:00:00Z
  _ir_cite_side main "$IR_MAIN_CODE" "$(_ir_doc 5-7 14)" 2026-11-10T00:00:00Z
  assert_eq "stale|false" "$(_ir_dt check-freshness --tree stale 2>/dev/null | jq -r '.docs["docs/a.md"] | "\(.status)|\(.doc_modified)"')" \
    "the fixture: docs/a.md is stale and unmodified on the head"
  _ir_pr 1 stale false
  rc=0; _ir_run "$out" || rc=$?
  assert_eq "0" "$rc" "exit 0 ($(tail -n 3 "$out.log" | tr '\n' ' '))"
  assert_contains "$(grep 'PR #1 ' "$out.log")" "skipped" "stale on the head: skipped"
  body=$(jq -r .body "$IR_GH/posted-1.json" 2>/dev/null || true)
  assert_contains "$body" '`docs/a.md` does not read current' "…the comment names the doc"
  assert_contains "$body" "on the head" "…and the head"
  assert_eq "$(git -C "$IR_DIR" rev-parse stale)" "$(git -C "$IR_REMOTE" rev-parse refs/heads/stale)" "…nothing pushed"
  # main edits the doc after its record: modified on the base.
  (cd "$IR_DIR" && printf 'More.\n' >> docs/a.md && git commit -qam "an edit after the record" && git push -q origin main)
  rm -f "$IR_GH/pull-1.json"
  _ir_pr 2 fresh false
  rc=0; _ir_run "$out" || rc=$?
  assert_eq "0" "$rc" "exit 0 ($(tail -n 3 "$out.log" | tr '\n' ' '))"
  assert_contains "$(grep 'PR #2 ' "$out.log")" "skipped" "modified on the base: skipped"
  body=$(jq -r .body "$IR_GH/posted-2.json" 2>/dev/null || true)
  assert_contains "$body" '`docs/a.md` does not read current' "…the comment names the doc"
  assert_contains "$body" 'on `main`' "…and the base branch"
  assert_eq "$(git -C "$IR_DIR" rev-parse fresh)" "$(git -C "$IR_REMOTE" rev-parse refs/heads/fresh)" "…nothing pushed"
}

test_index_resolve_update_index_fails_in_the_worktree() {
  echo "Test: index-resolve.sh — update-index fails in the worktree: exit 1 is a skip with a comment, above 1 a failure (exit 2, no comment); the worktree goes either way, nothing pushed"
  _ir_cite_fixture || { assert_true "fixture" false; return 0; }
  local out rc code dt
  out="$(harness_mktemp_d ir)/out"
  _ir_cite_side topic "$IR_HEAD_CODE" "$(_ir_doc 8-10 15)" 2026-11-05T00:00:00Z
  _ir_cite_side main "$IR_MAIN_CODE" "$(_ir_doc 5-7 14)" 2026-11-10T00:00:00Z
  _ir_pr 1 topic false
  # A shim for the step's doc-tools.sh: update-index exits <code>, the rest
  # is the vendored copy.
  dt="$IR_DIR/.github/scripts/doc-tools.sh"
  cp "$dt" "$IR_DIR/.github/scripts/doc-tools.real.sh"
  for code in 1 2; do
    printf '%s\n' '#!/usr/bin/env bash' \
      "if [ \"\$1\" = update-index ]; then echo 'update-index: refused (shim)' >&2; exit $code; fi" \
      'exec bash "$(dirname "$0")/doc-tools.real.sh" "$@"' > "$dt"
    rm -f "$IR_GH/posted-1.json"
    rc=0; _ir_run "$out" || rc=$?
    if [ "$code" = 1 ]; then
      assert_eq "0" "$rc" "update-index exit 1: exit 0 ($(tail -n 3 "$out.log" | tr '\n' ' '))"
      assert_contains "$(grep 'PR #1 ' "$out.log")" "skipped" "…skipped"
      assert_contains "$(jq -r .body "$IR_GH/posted-1.json" 2>/dev/null)" "update-index could not re-record" "…the comment says why"
    else
      assert_eq "2" "$rc" "update-index exit 2: the step exits 2"
      assert_contains "$(grep 'PR #1 ' "$out.log")" "failed" "…the pull request failed"
      assert_true "…with no comment" test ! -e "$IR_GH/posted-1.json"
    fi
    assert_contains "$(cat "$out.log")" "update-index: refused (shim)" "…update-index ran (its output is in the log)"
    assert_eq "1" "$(git -C "$IR_DIR" worktree list | wc -l | tr -d ' ')" "…and its worktree is gone"
    assert_eq "$(git -C "$IR_DIR" rev-parse topic)" "$(git -C "$IR_REMOTE" rev-parse refs/heads/topic)" "…nothing pushed"
  done
  mv "$IR_DIR/.github/scripts/doc-tools.real.sh" "$dt"
}

test_index_resolve_worktree_git_cannot_remove() {
  echo "Test: index-resolve.sh — git cannot remove the re-record's worktree: its directory goes, prune drops it, and the next pull request in the run adds its own"
  _ir_cite_fixture || { assert_true "fixture" false; return 0; }
  local out rc real l
  out="$(harness_mktemp_d ir)/out"
  _ir_cite_side one "$IR_HEAD_CODE" "$(_ir_doc 8-10 15)" 2026-11-05T00:00:00Z
  _ir_cite_side two "$IR_HEAD_CODE" "$(_ir_doc 8-10 15)" 2026-11-05T00:00:00Z
  _ir_cite_side main "$IR_MAIN_CODE" "$(_ir_doc 5-7 14)" 2026-11-10T00:00:00Z
  _ir_pr 1 one false
  _ir_pr 2 two false
  # A git on the step's PATH that refuses only to remove a worktree.
  real=$(command -v git)
  printf '%s\n' '#!/usr/bin/env bash' '[ "$1" = worktree ] && [ "$2" = remove ] && exit 1' \
    "exec \"$real\" \"\$@\"" > "$IR_GH/bin/git"
  chmod +x "$IR_GH/bin/git"
  rc=0; _ir_run "$out" || rc=$?
  rm -f "$IR_GH/bin/git"
  assert_eq "0" "$rc" "exit 0 ($(tail -n 3 "$out.log" | tr '\n' ' '))"
  l=$(cat "$out.log")
  assert_contains "$(grep 'PR #1 ' <<<"$l")" "merged" "PR #1 is merged"
  assert_contains "$(grep 'PR #2 ' <<<"$l")" "merged" "PR #2 is merged too: its worktree add was not refused"
  assert_eq "1" "$(git -C "$IR_DIR" worktree list | wc -l | tr -d ' ')" "no worktree is left registered"
}

test_index_resolve_doc_not_a_regular_file() {
  echo "Test: index-resolve.sh — a cite-numbers doc that is executable on the head (mode 100755): not a doc it rewrites, skipped as another file"
  _ir_cite_fixture || { assert_true "fixture" false; return 0; }
  local out rc
  out="$(harness_mktemp_d ir)/out"
  _ir_cite_side topic "$IR_HEAD_CODE" "$(_ir_doc 8-10 15)" 2026-11-05T00:00:00Z
  (cd "$IR_DIR" && git checkout -q topic && chmod +x docs/a.md && git update-index --chmod=+x docs/a.md && git commit -qm "an executable doc" \
    && git push -q origin topic && git checkout -q main)
  _ir_cite_side main "$IR_MAIN_CODE" "$(_ir_doc 5-7 14)" 2026-11-10T00:00:00Z
  _ir_pr 1 topic false
  rc=0; _ir_run "$out" || rc=$?
  assert_eq "0" "$rc" "exit 0 ($(tail -n 3 "$out.log" | tr '\n' ' '))"
  assert_contains "$(grep 'PR #1 ' "$out.log")" "skipped" "skipped"
  assert_contains "$(jq -r .body "$IR_GH/posted-1.json" 2>/dev/null)" 'Files other than the doc index conflict: `docs/a.md`' "…as another file"
  assert_eq "$(git -C "$IR_DIR" rev-parse topic)" "$(git -C "$IR_REMOTE" rev-parse refs/heads/topic)" "…nothing pushed"
}

test_index_resolve_cite_lines_with_a_workflow_file() {
  echo "Test: index-resolve.sh — a cite-numbers-only doc conflict in a merge that brings a workflow file: still skipped"
  _ir_cite_fixture || { assert_true "fixture" false; return 0; }
  local out rc
  out="$(harness_mktemp_d ir)/out"
  _ir_cite_side topic "$IR_HEAD_CODE" "$(_ir_doc 8-10 15)" 2026-11-05T00:00:00Z
  _ir_cite_side main "$IR_MAIN_CODE" "$(_ir_doc 5-7 14)" 2026-11-10T00:00:00Z
  (
    cd "$IR_DIR"
    mkdir -p .github/workflows
    printf 'name: x\n' > .github/workflows/new.yml
    git add .github/workflows/new.yml && git commit -qm "a workflow" && git push -q origin main
  )
  _ir_pr 1 topic false
  rc=0; _ir_run "$out" || rc=$?
  assert_eq "0" "$rc" "exit 0 ($(tail -n 3 "$out.log" | tr '\n' ' '))"
  assert_contains "$(grep 'PR #1 ' "$out.log")" "skipped" "skipped"
  assert_contains "$(jq -r .body "$IR_GH/posted-1.json" 2>/dev/null)" ".github/workflows/" "…the comment says why"
  assert_eq "$(git -C "$IR_DIR" rev-parse topic)" "$(git -C "$IR_REMOTE" rev-parse refs/heads/topic)" "…nothing pushed"
}

test_index_resolve_listing_fails() {
  echo "Test: index-resolve.sh — the pull requests cannot be listed: ::error::, exit 2"
  _ir_fixture || { assert_true "fixture" false; return 0; }
  local out rc
  out="$(harness_mktemp_d ir)/out"
  : > "$IR_GH/fail-list"
  echo '[]' > "$IR_GH/pulls.json"
  rc=0; _ir_run "$out" || rc=$?
  assert_eq "2" "$rc" "exit 2"
  assert_contains "$(cat "$out.log")" "::error::" "…with an ::error:: line"
}

test_index_resolve_template
test_index_resolve_usage_errors
test_index_resolve_merges_an_index_only_conflict
test_index_resolve_checks_without_a_test_workflow
test_index_resolve_checks_by_default_are_unchanged
test_index_resolve_checks_when_runs_are_approved
test_index_resolve_left_out_and_not_touched
test_index_resolve_skips_what_the_driver_cannot_fix
test_index_resolve_refuses_a_dropped_entry_and_workflow_files
test_index_resolve_refused_push
test_index_resolve_updates_its_own_comment
test_index_resolve_one_pull_request
test_index_resolve_dispatch_names_the_pull_request
test_index_resolve_one_bad_answer_stops_no_other
test_index_resolve_listing_fails
test_index_resolve_recomputes_cite_lines
test_index_resolve_recomputes_cite_lines_without_an_index_conflict
test_index_resolve_skips_docs_it_cannot_recompute
test_index_resolve_cite_lines_with_a_workflow_file
test_index_resolve_skips_a_doc_not_fresh_on_either_side
test_index_resolve_update_index_fails_in_the_worktree
test_index_resolve_worktree_git_cannot_remove
test_index_resolve_doc_not_a_regular_file


# ============================================================================
# cite-resolve.sh, which recomputes the cites of one doc whose conflict is
# only cite line numbers (design 2026-11-18, R2–R4)
# ============================================================================
echo
echo "=== cite-resolve ==="

CR_SCRIPT="$(bash_bin_shim "$STEPS_DIR/cite-resolve.sh")"

# _cr_seq <word> <from> <to>: the lines "<word> <k>", one per k.
_cr_seq() {
  local k
  for ((k = $2; k <= $3; k++)); do printf '%s %s\n' "$1" "$k"; done
}

# _cr_repo <doc>: a repository (CR_DIR) whose main holds the merge base:
# src/app/server.py ("server 1" to "server 20"), src/app/util.py ("util 1" to
# "util 10") and docs/a.md holding <doc>. Branch pr, the pull request's head,
# starts there too (a branch named head is HEAD on a case-insensitive disk).
_cr_repo() {
  CR_DIR=$(new_repo) || return 1
  mkdir -p "$CR_DIR/src/app" "$CR_DIR/docs"
  _cr_seq server 1 20 > "$CR_DIR/src/app/server.py"
  _cr_seq util 1 10 > "$CR_DIR/src/app/util.py"
  printf '%s\n' "$1" > "$CR_DIR/docs/a.md"
  git -C "$CR_DIR" add -A && git -C "$CR_DIR" commit -q -m base && git -C "$CR_DIR" branch pr
}

# _cr_commit <branch> <path> <content>: a commit on <branch> in which <path>
# holds <content> and a newline.
_cr_commit() {
  git -C "$CR_DIR" checkout -q "$1" && mkdir -p "$CR_DIR/$(dirname "$2")" \
    && printf '%s\n' "$3" > "$CR_DIR/$2" && git -C "$CR_DIR" add -A && git -C "$CR_DIR" commit -q -m "$1: $2"
}

# _cr_run <out> [<arg>…]: merges pr and main with git merge-tree and runs
# cite-resolve.sh on docs/a.md: the doc, pr, main, the merged tree and
# the doc's stage 1, 2 and 3 blobs; or on the given arguments. Its stdout goes
# to <out>, its stderr to <out>.err. Returns its exit code.
_cr_run() {
  local out="$1" mt rc=0
  shift
  if [ $# -eq 0 ]; then
    mt=$(git -C "$CR_DIR" merge-tree --write-tree pr main) || true
    set -- docs/a.md "$(git -C "$CR_DIR" rev-parse pr)" "$(git -C "$CR_DIR" rev-parse main)" "$(sed -n 1p <<<"$mt")" \
      "$(_cr_stage 1 <<<"$mt")" "$(_cr_stage 2 <<<"$mt")" "$(_cr_stage 3 <<<"$mt")"
  fi
  (cd "$CR_DIR" && "$CR_SCRIPT" "$@") > "$out" 2> "$out.err" || rc=$?
  return "$rc"
}

# _cr_stage <n>: docs/a.md's stage <n> blob in merge-tree's output (stdin).
_cr_stage() {
  awk -F'\t' -v n="$1" '$2 == "docs/a.md" { split($1, f, " "); if (f[3] == n) print f[2] }'
}

# The code moves of most cases: pr adds three lines at the top of
# server.py, main two after its line 8. Base line 5 is pr's 8, main's 5 and
# the merge's 8; base line 12 is pr's 15, main's 14 and the merge's 17.
_cr_moves() {
  _cr_commit pr src/app/server.py "$(_cr_seq head 1 3; _cr_seq server 1 20)"
  _cr_commit main src/app/server.py "$(_cr_seq server 1 8; _cr_seq main 1 2; _cr_seq server 9 20)"
}

test_cite_resolve_moves_every_form() {
  echo "Test: cite-resolve.sh — a full cite, a range, a list item and a continuation each move to the merged lines of their content; the rest of the doc is kept"
  local out rc
  out="$(harness_mktemp_d cr)/out"
  _cr_repo '# A

The handler is `src/app/server.py:5-7`, then `src/app/server.py:12`.
Both: `src/app/server.py:5-7, 12`.
Again: `src/app/server.py:5`, `:12`.

The helper is `src/app/util.py:3`.' || { assert_true "fixture" false; return 0; }
  _cr_moves
  _cr_commit pr docs/a.md '# A

The handler is `src/app/server.py:8-10`, then `src/app/server.py:15`.
Both: `src/app/server.py:8-10, 15`.
Again: `src/app/server.py:8`, `:15`.

The helper is `src/app/util.py:3`.'
  _cr_commit main docs/a.md '# A

The handler is `src/app/server.py:5-7`, then `src/app/server.py:14`.
Both: `src/app/server.py:5-7, 14`.
Again: `src/app/server.py:5`, `:14`.

The helper is `src/app/util.py:3`.'
  rc=0; _cr_run "$out" || rc=$?
  assert_eq "0" "$rc" "exit 0 ($(cat "$out.err"))"
  assert_eq '# A

The handler is `src/app/server.py:8-10`, then `src/app/server.py:17`.
Both: `src/app/server.py:8-10, 17`.
Again: `src/app/server.py:8`, `:17`.

The helper is `src/app/util.py:3`.' "$(cat "$out")" "the doc, its cites at the merged lines"
  assert_eq "6" "$(cat "$out.err")" "stderr: the number of cites recomputed"
  # Bytes, not $(cat), which drops trailing newlines: the doc above plus
  # exactly one final newline, as docs/a.md has.
  printf '%s\n' "$(cat "$out")" > "$out.want"
  assert_true "the output ends in the doc's one final newline" cmp -s "$out.want" "$out"
}

test_cite_resolve_path_on_an_earlier_line() {
  echo "Test: cite-resolve.sh — a continuation takes its path from an earlier line of the same paragraph"
  local out rc
  out="$(harness_mktemp_d cr)/out"
  _cr_repo 'The writer lives in `src/app/server.py`
(write at `:12`).' || { assert_true "fixture" false; return 0; }
  _cr_moves
  _cr_commit pr docs/a.md 'The writer lives in `src/app/server.py`
(write at `:15`).'
  _cr_commit main docs/a.md 'The writer lives in `src/app/server.py`
(write at `:14`).'
  rc=0; _cr_run "$out" || rc=$?
  assert_eq "0" "$rc" "exit 0 ($(cat "$out.err"))"
  assert_eq 'The writer lives in `src/app/server.py`
(write at `:17`).' "$(cat "$out")" "the continuation names the merged line"
}

test_cite_resolve_bare_file_name() {
  echo "Test: cite-resolve.sh — a bare file name resolves to the one tracked file with that name"
  local out rc
  out="$(harness_mktemp_d cr)/out"
  _cr_repo 'The loop is `server.py:12`.' || { assert_true "fixture" false; return 0; }
  _cr_moves
  _cr_commit pr docs/a.md 'The loop is `server.py:15`.'
  _cr_commit main docs/a.md 'The loop is `server.py:14`.'
  rc=0; _cr_run "$out" || rc=$?
  assert_eq "0" "$rc" "exit 0 ($(cat "$out.err"))"
  assert_eq 'The loop is `server.py:17`.' "$(cat "$out")" "server.py is src/app/server.py"
}

test_cite_resolve_digit_outside_a_cite() {
  echo "Test: cite-resolve.sh — a digit difference outside a cite is a text difference: exit 1, naming the doc and the block's line in the head's version"
  local out rc
  out="$(harness_mktemp_d cr)/out"
  _cr_repo '# A

Intro.

3 loops at `src/app/server.py:12`.' || { assert_true "fixture" false; return 0; }
  _cr_moves
  _cr_commit pr docs/a.md '# A

Intro.

3 loops at `src/app/server.py:15`.'
  # main also adds two lines above the block, which pr does not have.
  _cr_commit main docs/a.md '# A

Intro.
More.
More still.

4 loops at `src/app/server.py:14`.'
  rc=0; _cr_run "$out" || rc=$?
  assert_eq "1" "$rc" "exit 1"
  assert_contains "$(cat "$out.err")" '`docs/a.md`' "the reason names the doc"
  assert_contains "$(cat "$out.err")" "line 5 of the head's version" "…and the block's line in the head's version"
  assert_eq "1" "$(wc -l < "$out.err" | tr -d ' ')" "…on one line"
  assert_eq "" "$(cat "$out")" "nothing on stdout"
}

test_cite_resolve_ambiguous() {
  echo "Test: cite-resolve.sh — code duplicated with equal context five lines out: exit 1, ambiguous"
  local out rc
  out="$(harness_mktemp_d cr)/out"
  _cr_repo 'The copy is `src/app/server.py:6-8`.' || { assert_true "fixture" false; return 0; }
  _cr_commit main src/app/server.py "$(_cr_seq dup 1 13; _cr_seq server 1 10)"
  git -C "$CR_DIR" branch -f pr main
  _cr_commit pr src/app/server.py "$(_cr_seq head 1 3; _cr_seq dup 1 13; _cr_seq server 1 10)"
  _cr_commit pr docs/a.md 'The copy is `src/app/server.py:9-11`.'
  _cr_commit main src/app/server.py "$(_cr_seq dup 1 13; _cr_seq server 1 10; _cr_seq dup 1 13)"
  _cr_commit main docs/a.md 'The copy is `src/app/server.py:29-31`.'
  rc=0; _cr_run "$out" || rc=$?
  assert_eq "1" "$rc" "exit 1"
  assert_contains "$(cat "$out.err")" "more than once" "the reason: the lines match more than once"
}

test_cite_resolve_sides_land_apart() {
  echo "Test: cite-resolve.sh — the two sides' cites land on different merged lines: exit 1"
  local out rc
  out="$(harness_mktemp_d cr)/out"
  _cr_repo 'The loop is `src/app/server.py:12`.' || { assert_true "fixture" false; return 0; }
  _cr_moves
  _cr_commit pr docs/a.md 'The loop is `src/app/server.py:15`.'
  # main's 13 is "server 11": main moved the cite to another line.
  _cr_commit main docs/a.md 'The loop is `src/app/server.py:13`.'
  rc=0; _cr_run "$out" || rc=$?
  assert_eq "1" "$rc" "exit 1"
  assert_contains "$(cat "$out.err")" "different lines" "the reason: the sides land on different lines"
}

test_cite_resolve_unanchored_outside_the_blocks() {
  echo "Test: cite-resolve.sh — a cite outside the blocks that no side anchors in the merged code: exit 1"
  local out rc
  out="$(harness_mktemp_d cr)/out"
  _cr_repo 'The loop is `src/app/server.py:12`.

The start is `src/app/server.py:8`.' || { assert_true "fixture" false; return 0; }
  # Both sides add lines above base line 8: its line 8 names other code on
  # each side and in the merge.
  _cr_commit pr src/app/server.py "$(_cr_seq server 1 2; _cr_seq head 1 3; _cr_seq server 3 20)"
  _cr_commit main src/app/server.py "$(_cr_seq server 1 4; _cr_seq main 1 2; _cr_seq server 5 20)"
  _cr_commit pr docs/a.md 'The loop is `src/app/server.py:15`.

The start is `src/app/server.py:8`.'
  _cr_commit main docs/a.md 'The loop is `src/app/server.py:14`.

The start is `src/app/server.py:8`.'
  rc=0; _cr_run "$out" || rc=$?
  assert_eq "1" "$rc" "exit 1"
  assert_contains "$(cat "$out.err")" '`src/app/server.py:8`' "the reason names the cite"
  assert_contains "$(cat "$out.err")" "not anchored" "…as not anchored"
  assert_contains "$(cat "$out.err")" "line 3 of the head's version" "…at its line in the head's version"
}

test_cite_resolve_range_past_the_end() {
  echo "Test: cite-resolve.sh — a cite range past the end of its file: exit 1"
  local out rc
  out="$(harness_mktemp_d cr)/out"
  _cr_repo 'The loop is `src/app/server.py:12`.' || { assert_true "fixture" false; return 0; }
  _cr_moves
  _cr_commit pr docs/a.md 'The loop is `src/app/server.py:40-42`.'
  _cr_commit main docs/a.md 'The loop is `src/app/server.py:14`.'
  rc=0; _cr_run "$out" || rc=$?
  assert_eq "1" "$rc" "exit 1"
  assert_contains "$(cat "$out.err")" "past the end" "the reason: past the end of the file"
}

test_cite_resolve_prose_port_outside_the_blocks() {
  echo "Test: cite-resolve.sh — outside the blocks, a bare :N with no path in its paragraph (on :8090) names no code: it is text"
  local out rc
  out="$(harness_mktemp_d cr)/out"
  _cr_repo 'The loop is `src/app/server.py:12`.

It listens on :8090.' || { assert_true "fixture" false; return 0; }
  _cr_moves
  _cr_commit pr docs/a.md 'The loop is `src/app/server.py:15`.

It listens on :8090.'
  _cr_commit main docs/a.md 'The loop is `src/app/server.py:14`.

It listens on :8090.'
  rc=0; _cr_run "$out" || rc=$?
  assert_eq "0" "$rc" "exit 0 ($(cat "$out.err"))"
  assert_eq 'The loop is `src/app/server.py:17`.

It listens on :8090.' "$(cat "$out")" "the cite moves; the port is kept"
}

test_cite_resolve_widens_to_one_match() {
  echo "Test: cite-resolve.sh — a cited line that appears twice, with other neighbours one line out: the widened search finds the one"
  local out rc
  out="$(harness_mktemp_d cr)/out"
  _cr_repo 'The loop is `src/app/server.py:12`.' || { assert_true "fixture" false; return 0; }
  _cr_commit main src/app/server.py "$(_cr_seq server 1 2; echo dup; _cr_seq server 4 11; echo dup; _cr_seq server 13 20)"
  git -C "$CR_DIR" branch -f pr main
  _cr_moves
  _cr_commit pr docs/a.md 'The loop is `src/app/server.py:15`.'
  _cr_commit main docs/a.md 'The loop is `src/app/server.py:14`.'
  rc=0; _cr_run "$out" || rc=$?
  assert_eq "0" "$rc" "exit 0 ($(cat "$out.err"))"
  assert_eq 'The loop is `src/app/server.py:17`.' "$(cat "$out")" "the second dup, by its neighbours"
}

test_cite_resolve_no_match() {
  echo "Test: cite-resolve.sh — the head's cited line is not in the merged file: exit 1"
  local out rc
  out="$(harness_mktemp_d cr)/out"
  _cr_repo 'The loop is `src/app/server.py:12`.' || { assert_true "fixture" false; return 0; }
  _cr_commit pr src/app/server.py "$(_cr_seq head 1 3; _cr_seq server 1 20)"
  _cr_commit main src/app/server.py "$(_cr_seq server 1 11; _cr_seq server 13 20)"
  _cr_commit pr docs/a.md 'The loop is `src/app/server.py:15`.'
  _cr_commit main docs/a.md 'The loop is `src/app/server.py:11`.'
  rc=0; _cr_run "$out" || rc=$?
  assert_eq "1" "$rc" "exit 1"
  assert_contains "$(cat "$out.err")" "not in the merged file" "the reason: no match"
}

test_cite_resolve_path_names_other_files() {
  echo "Test: cite-resolve.sh — a bare name that is one file on the head but two on the base branch: exit 1"
  local out rc
  out="$(harness_mktemp_d cr)/out"
  _cr_repo 'The loop is `server.py:12`.' || { assert_true "fixture" false; return 0; }
  _cr_moves
  _cr_commit main lib/server.py "a second server.py"
  _cr_commit pr docs/a.md 'The loop is `server.py:15`.'
  _cr_commit main docs/a.md 'The loop is `server.py:14`.'
  rc=0; _cr_run "$out" || rc=$?
  assert_eq "1" "$rc" "exit 1"
  assert_contains "$(cat "$out.err")" "does not resolve to one file" "the reason: the path"
}

test_cite_resolve_relative_to_the_doc() {
  echo "Test: cite-resolve.sh — a path relative to the doc's directory (../src/…) resolves"
  local out rc
  out="$(harness_mktemp_d cr)/out"
  _cr_repo 'The loop is `../src/app/server.py:12`.' || { assert_true "fixture" false; return 0; }
  _cr_moves
  _cr_commit pr docs/a.md 'The loop is `../src/app/server.py:15`.'
  _cr_commit main docs/a.md 'The loop is `../src/app/server.py:14`.'
  rc=0; _cr_run "$out" || rc=$?
  assert_eq "0" "$rc" "exit 0 ($(cat "$out.err"))"
  assert_eq 'The loop is `../src/app/server.py:17`.' "$(cat "$out")" "resolved from docs/"
}

test_cite_resolve_continuation_stops_at_a_paragraph() {
  echo "Test: cite-resolve.sh — a continuation's path search stops at a blank line and at a heading: exit 1"
  local out rc sep
  for sep in blank heading; do
    out="$(harness_mktemp_d cr)/out"
    if [ "$sep" = blank ]; then
      _cr_repo 'The writer is `src/app/server.py`.

(write at `:12`).' || { assert_true "fixture" false; return 0; }
    else
      _cr_repo '## `src/app/server.py`
(write at `:12`).' || { assert_true "fixture" false; return 0; }
    fi
    _cr_moves
    _cr_commit pr docs/a.md "$(git -C "$CR_DIR" show main:docs/a.md | sed 's/:12`/:15`/')"
    _cr_commit main docs/a.md "$(git -C "$CR_DIR" show main:docs/a.md | sed 's/:12`/:14`/')"
    rc=0; _cr_run "$out" || rc=$?
    assert_eq "1" "$rc" "a $sep line before the continuation: exit 1"
    assert_contains "$(cat "$out.err")" "does not resolve to one file" "…it finds no path"
  done
}

test_cite_resolve_invalid_range() {
  echo "Test: cite-resolve.sh — :0, or a range that ends before it starts: exit 1, an invalid range"
  local out rc cite
  for cite in 0 16-15; do
    out="$(harness_mktemp_d cr)/out"
    _cr_repo 'The loop is `src/app/server.py:12`.' || { assert_true "fixture" false; return 0; }
    _cr_moves
    _cr_commit pr docs/a.md "The loop is \`src/app/server.py:$cite\`."
    _cr_commit main docs/a.md 'The loop is `src/app/server.py:14`.'
    rc=0; _cr_run "$out" || rc=$?
    assert_eq "1" "$rc" ":$cite: exit 1"
    assert_contains "$(cat "$out.err")" "an invalid range" "…an invalid range"
  done
}

test_cite_resolve_usage_and_cannot_run() {
  echo "Test: cite-resolve.sh — a wrong argument count: exit 3; an object the repository does not hold: exit 2"
  local out rc
  out="$(harness_mktemp_d cr)/out"
  _cr_repo 'The loop is `src/app/server.py:12`.' || { assert_true "fixture" false; return 0; }
  rc=0; _cr_run "$out" docs/a.md pr || rc=$?
  assert_eq "3" "$rc" "two arguments: exit 3"
  rc=0; _cr_run "$out" docs/a.md pr main "pr^{tree}" 0123456789012345678901234567890123456789 \
    0123456789012345678901234567890123456789 0123456789012345678901234567890123456789 || rc=$?
  assert_eq "2" "$rc" "a blob the repository does not hold: exit 2"
  assert_contains "$(cat "$out.err")" "cite-resolve.sh: cannot run" "…with a line saying so"
}

test_cite_resolve_moves_every_form
test_cite_resolve_path_on_an_earlier_line
test_cite_resolve_bare_file_name
test_cite_resolve_digit_outside_a_cite
test_cite_resolve_ambiguous
test_cite_resolve_sides_land_apart
test_cite_resolve_unanchored_outside_the_blocks
test_cite_resolve_range_past_the_end
test_cite_resolve_prose_port_outside_the_blocks
test_cite_resolve_widens_to_one_match
test_cite_resolve_no_match
test_cite_resolve_path_names_other_files
test_cite_resolve_relative_to_the_doc
test_cite_resolve_continuation_stops_at_a_paragraph
test_cite_resolve_invalid_range
test_cite_resolve_usage_and_cannot_run

# ============================================================================
# archive-report.sh and the schedule's archive step (report only, D8)
# ============================================================================
echo
echo "=== archive-report.sh ==="

AR_STEP="$STEPS_DIR/archive-report.sh"

# The archive --json result the stub prints: one status candidate, one quiet
# candidate, one blocked candidate (invented docs).
AR_JSON_SOME='{"base":"origin/main","base_commit":"1a2b3c4","base_date":"2026-06-12","quiet_available":true,"quiet_unavailable_reason":null,"quiet_days":30,"ledger_available":null,"ledger_unavailable_reason":null,
"summary":{"status":1,"quiet":1,"blocked":1},
"candidates":[
 {"doc":"docs/plans/2026-01-02-widget-plan.md","doc_type":"plan","reason":"status","status":"Completed","detail":"Completed","dest":"docs/archive/plans/2026-01-02-widget-plan.md","last_change":null,"blocked":null,"mentions":[]},
 {"doc":"docs/plans/2026-01-03-gadget-audit.md","doc_type":"audit","reason":"quiet","status":null,"detail":null,"dest":"docs/archive/plans/2026-01-03-gadget-audit.md","last_change":{"commit":"5d6e7f8","date":"2026-02-01","days":95},"blocked":null,"mentions":[]},
 {"doc":"docs/plans/2026-01-04-sprocket-plan.md","doc_type":"plan","reason":"status","status":"Done","detail":"Done","dest":"docs/archive/plans/2026-01-04-sprocket-plan.md","last_change":null,"blocked":"destination exists","mentions":[]}]}'
# Quiet candidates only, one whose status text holds an @-mention (invented).
AR_JSON_QUIET='{"base":"origin/main","base_commit":"1a2b3c4","base_date":"2026-06-12","quiet_available":true,"quiet_unavailable_reason":null,"quiet_days":30,"ledger_available":null,"ledger_unavailable_reason":null,
"summary":{"status":0,"quiet":1,"blocked":0},
"candidates":[
 {"doc":"docs/plans/2026-01-05-gizmo-plan.md","doc_type":"plan","reason":"quiet","status":"Draft, ask @someone","detail":"Draft, ask @someone","dest":"docs/archive/plans/2026-01-05-gizmo-plan.md","last_change":{"commit":"9a8b7c6","date":"2026-02-02","days":94},"blocked":null,"mentions":[]}]}'
AR_JSON_NONE='{"base":"origin/main","base_commit":"1a2b3c4","base_date":"2026-06-12","quiet_available":false,"quiet_unavailable_reason":"shallow clone","quiet_days":30,"ledger_available":null,"ledger_unavailable_reason":null,"summary":{"status":0,"quiet":0,"blocked":0},"candidates":[]}'

# _ar_repo <json> <exit>: a directory with a doc index and a stub
# .github/scripts/doc-tools.sh that records its arguments in .stub-args and
# prints <json>, exiting <exit>. Echoes the path.
_ar_repo() {
  local dir
  dir=$(harness_mktemp_d ar-repo)
  mkdir -p "$dir/docs" "$dir/.github/scripts"
  printf '{"version":3,"docs":{}}\n' > "$dir/docs/.doc-index.json"
  printf '%s' "$1" > "$dir/stub.json"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" > .stub-args\ncat stub.json\nexit %s\n' "$2" > "$dir/.github/scripts/doc-tools.sh"
  chmod +x "$dir/.github/scripts/doc-tools.sh"
  printf '%s' "$dir"
}

test_archive_report_candidates() {
  echo "Test: archive-report.sh — candidates: status ok, count (status + quiet), the report file, summary rows, exit 0"
  local repo out rc sum
  repo=$(_ar_repo "$AR_JSON_SOME" 0)
  out="$(harness_mktemp_d step)/out"
  sum="$out.summary"
  : > "$sum"
  rc=0
  run_installed "$repo" "$out" BASE_REF=origin/main GITHUB_STEP_SUMMARY="$sum" -- "$AR_STEP" || rc=$?
  assert_eq "0" "$rc" "exits 0"
  assert_eq "archive --json --base origin/main" "$(cat "$repo/.stub-args" 2>/dev/null)" "runs doc-tools.sh archive --json --base \$BASE_REF"
  assert_eq "ok|2|$out.tmp/archive.json" "$(_out "$out" status)|$(_out "$out" count)|$(_out "$out" report)" \
    "status ok, count 2 (the blocked one does not count), report \$RUNNER_TEMP/archive.json"
  assert_eq "$AR_JSON_SOME" "$(cat "$out.tmp/archive.json" 2>/dev/null)" "the report file holds the verb's result"
  assert_eq "" "$(_out_bad_lines "$out")" "every step output is one key=value line"
  local s
  s=$(cat "$sum")
  assert_contains "$s" "### Archive candidates" "the summary has the heading"
  assert_contains "$s" '- `docs/plans/2026-01-02-widget-plan.md` — status: Completed' "…a status row: doc, reason, detail"
  assert_contains "$s" '- `docs/plans/2026-01-03-gadget-audit.md` — quiet: last change 2026-02-01, 95 days ago' "…a quiet row with its last change"
  assert_not_contains "$s" "sprocket" "…no row for the blocked candidate"
  assert_contains "$s" "1 blocked candidate(s)" "…which is counted"
  assert_contains "$s" 'Run locally: `doc-tools.sh archive`' "…the local list"
  assert_contains "$s" 'doc-tools.sh archive --apply <docs>' "…and the --apply line"
  assert_contains "$s" '`doc-tools.sh archive --apply` (the status candidates)' "…with the plain --apply clause (a status candidate is listed)"
  assert_contains "$s" "**2 candidate(s)** (1 by status, 1 quiet), listed only: nothing is moved here." "…the count line"
}

test_archive_report_quiet_only_mention() {
  echo "Test: archive-report.sh — quiet candidates only: no plain --apply clause; an @ in a status text never mentions anyone"
  local repo out rc sum s zw
  zw=$(printf '\342\200\213')
  repo=$(_ar_repo "$AR_JSON_QUIET" 0)
  out="$(harness_mktemp_d step)/out"
  sum="$out.summary"
  : > "$sum"
  rc=0
  run_installed "$repo" "$out" BASE_REF=origin/main GITHUB_STEP_SUMMARY="$sum" -- "$AR_STEP" || rc=$?
  assert_eq "0|ok|1" "$rc|$(_out "$out" status)|$(_out "$out" count)" "exits 0, status ok, count 1"
  s=$(cat "$sum")
  assert_contains "$s" "- \`docs/plans/2026-01-05-gizmo-plan.md\` — quiet: Draft, ask @${zw}someone; last change 2026-02-02, 94 days ago" \
    "the status text's @ is followed by a zero-width space"
  assert_not_contains "$s" "@someone" "…so it never reads as a mention"
  assert_contains "$s" 'then `doc-tools.sh archive --apply <docs>` (a quiet candidate moves only by name).' "…the named --apply line"
  assert_not_contains "$s" '(the status candidates)' "…and no plain --apply clause without a status candidate"
}

test_archive_report_none() {
  echo "Test: archive-report.sh — no candidates: count 0, the summary says none (and why quiet is unavailable)"
  local repo out rc sum s
  repo=$(_ar_repo "$AR_JSON_NONE" 0)
  out="$(harness_mktemp_d step)/out"
  sum="$out.summary"
  : > "$sum"
  rc=0
  run_installed "$repo" "$out" BASE_REF= GITHUB_STEP_SUMMARY="$sum" -- "$AR_STEP" || rc=$?
  assert_eq "0|ok|0" "$rc|$(_out "$out" status)|$(_out "$out" count)" "exits 0, status ok, count 0"
  assert_eq "archive --json" "$(cat "$repo/.stub-args" 2>/dev/null)" "an empty BASE_REF passes no --base (the verb's default)"
  s=$(cat "$sum")
  assert_contains "$s" "### Archive candidates" "the summary has the heading"
  assert_contains "$s" "No archive candidates." "…and says there are none"
  assert_contains "$s" "quiet: unavailable (shallow clone)" "…and why the quiet rule did not run"
  assert_not_contains "$s" "--apply" "…with no --apply line"
}

test_archive_report_error() {
  echo "Test: archive-report.sh — the verb exits 1 (or 2, or prints no JSON): status error, no count, the summary says so, exit 0"
  local repo out rc sum
  repo=$(_ar_repo "$AR_JSON_SOME" 1)
  out="$(harness_mktemp_d step)/out"
  sum="$out.summary"
  : > "$sum"
  rc=0
  run_installed "$repo" "$out" BASE_REF=origin/main GITHUB_STEP_SUMMARY="$sum" -- "$AR_STEP" || rc=$?
  assert_eq "0|error|" "$rc|$(_out "$out" status)|$(_out "$out" count)" "exit 1 from the verb: exits 0, status error, no count"
  assert_contains "$(cat "$sum")" "could not list archive candidates" "…the summary says so"
  assert_contains "$(cat "$out.log")" "::warning::" "…with a ::warning::"
  repo=$(_ar_repo "$AR_JSON_SOME" 2)
  rc=0
  run_installed "$repo" "$out" BASE_REF=origin/main GITHUB_STEP_SUMMARY="$sum" -- "$AR_STEP" || rc=$?
  assert_eq "0|error" "$rc|$(_out "$out" status)" "exit 2 from the verb: status error, exits 0"
  repo=$(_ar_repo 'not json' 0)
  rc=0
  run_installed "$repo" "$out" BASE_REF=origin/main GITHUB_STEP_SUMMARY="$sum" -- "$AR_STEP" || rc=$?
  assert_eq "0|error|" "$rc|$(_out "$out" status)|$(_out "$out" count)" "output that is not archive --json: status error, no count"
  repo=$(_ar_repo "$AR_JSON_SOME" 0)
  rm -f "$repo/docs/.doc-index.json"
  rc=0
  run_installed "$repo" "$out" BASE_REF=origin/main GITHUB_STEP_SUMMARY="$sum" -- "$AR_STEP" || rc=$?
  assert_eq "0|ok|0" "$rc|$(_out "$out" status)|$(_out "$out" count)" "no doc index: status ok, count 0 (nothing to list)"
  assert_true "…and the verb is not run" test ! -e "$repo/.stub-args"
}

# A candidate whose doc path and status text are workflow commands (invented):
# the step may print them to the run's summary, never at a log line's start.
AR_JSON_CMDS='{"base":"origin/main","base_commit":"1a2b3c4","base_date":"2026-06-12","quiet_available":true,"quiet_unavailable_reason":null,"quiet_days":30,"ledger_available":null,"ledger_unavailable_reason":null,
"summary":{"status":1,"quiet":0,"blocked":0},
"candidates":[
 {"doc":"docs/plans/::warning::y.md","doc_type":"plan","reason":"status","status":"::error::x","detail":"::error::x\n::error::nl","dest":"docs/archive/plans/::warning::y.md","last_change":null,"blocked":null,"mentions":[]}]}'

test_archive_report_no_workflow_command_from_doc_text() {
  echo "Test: archive-report.sh — a doc path or status text that is a workflow command never starts a log line"
  local repo out rc sum cmds
  repo=$(_ar_repo "$AR_JSON_CMDS" 0)
  out="$(harness_mktemp_d step)/out"
  sum="$out.summary"
  : > "$sum"
  rc=0
  run_installed "$repo" "$out" BASE_REF=origin/main GITHUB_STEP_SUMMARY="$sum" -- "$AR_STEP" || rc=$?
  assert_eq "0|ok|1" "$rc|$(_out "$out" status)|$(_out "$out" count)" "exits 0, status ok, count 1"
  cmds=$(grep '^::' "$out.log" || true)
  assert_eq "" "$cmds" "the log (stdout and stderr) has no line starting with ::"
  assert_contains "$(cat "$sum")" '- `docs/plans/::warning::y.md` — status: ::error::x ::error::nl' \
    "…while the doc path and the status text do reach the summary (its newline folded to a space)"

  # The error path: the verb prints ::error::z on its own stderr and exits 1.
  # That stderr is the verb's, not this step's: a runner logs it as it is,
  # and the step does not (and cannot) filter it. So this asserts that the
  # step adds no :: line of its own besides its fixed
  # ::warning::doc-superpowers: line, and copies none of it into the summary.
  repo=$(harness_mktemp_d ar-repo)
  mkdir -p "$repo/docs" "$repo/.github/scripts"
  printf '{"version":3,"docs":{}}\n' > "$repo/docs/.doc-index.json"
  printf '#!/bin/sh\necho "::error::z" >&2\nexit 1\n' > "$repo/.github/scripts/doc-tools.sh"
  chmod +x "$repo/.github/scripts/doc-tools.sh"
  : > "$sum"
  rc=0
  run_installed "$repo" "$out" BASE_REF=origin/main GITHUB_STEP_SUMMARY="$sum" -- "$AR_STEP" || rc=$?
  assert_eq "0|error" "$rc|$(_out "$out" status)" "the verb fails: exits 0, status error"
  cmds=$(grep '^::' "$out.log" | grep -v -x '::error::z' | grep -v '^::warning::doc-superpowers: ' || true)
  assert_eq "" "$cmds" "…the only :: lines are the verb's own stderr and the step's fixed warning"
  assert_contains "$(cat "$out.log")" "::warning::doc-superpowers: could not list archive candidates" "…which is there"
  assert_not_contains "$(cat "$sum")" "::error::z" "…and the verb's stderr is not copied into the summary"
}

test_archive_report_real_verb() {
  echo "Test: archive-report.sh — against the vendored doc-tools.sh in an installed repository: a Completed plan is listed"
  local repo out rc sum
  repo=$(installed_repo --ci) || { assert_true "fixture" false; return 0; }
  (
    cd "$repo" || exit 1
    mkdir -p docs/plans
    printf '# Old plan\n\n**Status**: Completed\n' > docs/plans/2026-01-02-old-plan.md
    git add -A && git commit -q -m docs
    printf 'docs/plans/2026-01-02-old-plan.md::plan\n' | PATH="$BASH_PATH" .github/scripts/doc-tools.sh build-index >/dev/null 2>&1
    git add -A && git commit -q -m index
  ) || { assert_true "fixture" false; return 0; }
  out="$(harness_mktemp_d step)/out"
  sum="$out.summary"
  : > "$sum"
  rc=0
  run_installed "$repo" "$out" BASE_REF=HEAD GITHUB_STEP_SUMMARY="$sum" -- "$AR_STEP" || rc=$?
  assert_eq "0|ok|1" "$rc|$(_out "$out" status)|$(_out "$out" count)" "exits 0, status ok, count 1"
  assert_contains "$(cat "$sum")" '- `docs/plans/2026-01-02-old-plan.md` — status: Completed' "the summary lists it"
  assert_true "nothing moved" test -f "$repo/docs/plans/2026-01-02-old-plan.md"
}

test_schedule_archive_step() {
  echo "Test: doc-freshness-schedule.yml — the archive step after claims; the create and close conditions and the permissions unchanged (D8)"
  yaml_unavailable "schedule_archive_step" && return 0
  local json step
  json=$(_yaml_json "$TEMPLATE_DIR/doc-freshness-schedule.yml")
  step=$(jq -c '.jobs["audit-freshness"].steps as $s
    | ($s | to_entries | map(select(.value.id == "claims")) | .[0].key) as $c
    | ($s | to_entries | map(select(.value.name == "Create or update issue")) | .[0].key) as $cr
    | ($s | to_entries | map(select(.value.id == "archive")) | .[0])
    | if . == null then empty else .value + {after_claims: (.key > $c), before_create: (.key < $cr)} end' <<<"$json")
  assert_true "a step with id archive" test -n "$step"
  [ -n "$step" ] || return 0
  assert_eq "List archive candidates|.github/scripts/doc-superpowers-steps/archive-report.sh|true|true|origin/__BASE_BRANCH__" \
    "$(jq -r '"\(.name)|\(.run)|\(.after_claims)|\(.before_create)|\(.env.BASE_REF)"' <<<"$step")" \
    "List archive candidates runs archive-report.sh (one line), after claims, before the issue, BASE_REF origin/__BASE_BRANCH__"
  assert_eq "null" "$(jq -c '.if // null' <<<"$step")" "…on every run"
  assert_eq "(steps.freshness.outputs.status == 'ok' && steps.freshness.outputs.count != '0') || steps.claims.outputs.status == 'findings'" \
    "$(jq -r '.jobs[].steps[] | select(.name == "Create or update issue") | .if' <<<"$json")" "the create condition is unchanged"
  assert_eq "(steps.freshness.outputs.status == 'ok' && steps.freshness.outputs.count == '0' && (steps.claims.outputs.status == 'disabled' || steps.claims.outputs.status == 'ok')) || (steps.freshness.outputs.status == 'no-index' && steps.claims.outputs.status == 'ok')" \
    "$(jq -r '.jobs[].steps[] | select(.name == "Close issue if all clear") | .if' <<<"$json")" "the close condition is unchanged"
  assert_not_contains "$(jq -c '.jobs[].steps[] | select(.name == "Close issue if all clear")' <<<"$json")" "archive" \
    "the close step does not read the archive step"
  assert_eq '{"contents":"read","issues":"write"}' "$(jq -cS '.jobs["audit-freshness"].permissions' <<<"$json")" \
    "permissions unchanged: contents read, issues write"
  local cenv
  cenv=$(jq -c '.jobs[].steps[] | select(.name == "Create or update issue") | .env' <<<"$json")
  assert_eq '${{ steps.archive.outputs.status }}|${{ steps.archive.outputs.report }}' \
    "$(jq -r '"\(.ARCHIVE_STATUS)|\(.ARCHIVE_REPORT)"' <<<"$cenv")" "the create step is passed ARCHIVE_STATUS and ARCHIVE_REPORT"
}

test_schedule_issue_body_archive_section() {
  echo "Test: doc-freshness-schedule.yml's issue body — ### Archive candidates with candidates, nothing without, the error line on error"
  yaml_unavailable "schedule_issue_body_archive_section" && return 0
  node_unavailable "schedule_issue_body_archive_section" && return 0
  local dir body
  dir=$(harness_mktemp_d issue-body)
  printf '%s' '{"summary":{"stale":1,"missing":1},"docs":{"docs/a.md":{"status":"stale","reason":"code changed","commits_behind":3},"docs/b.md":{"status":"missing"}}}' > "$dir/report.json"
  printf '%s' "$AR_JSON_SOME" > "$dir/archive.json"
  printf '%s' "$AR_JSON_NONE" > "$dir/archive-none.json"
  body=$(schedule_issue_body "$dir" REPORT="$dir/report.json" CLAIMS_STATUS=disabled ARCHIVE_STATUS=ok ARCHIVE_REPORT="$dir/archive-none.json") || true
  assert_eq "$SCHEDULE_BODY_310" "$body" "no candidates: the 3.1.0 body, byte for byte"
  body=$(schedule_issue_body "$dir" REPORT="$dir/report.json" CLAIMS_STATUS=disabled ARCHIVE_STATUS= ARCHIVE_REPORT=) || true
  assert_eq "$SCHEDULE_BODY_310" "$body" "no archive step output: the 3.1.0 body"
  body=$(schedule_issue_body "$dir" REPORT="$dir/report.json" CLAIMS_STATUS=disabled ARCHIVE_STATUS=ok ARCHIVE_REPORT="$dir/archive.json") || true
  assert_contains "$body" $'\n### Archive candidates\n' "candidates: a ### Archive candidates section"
  assert_contains "$body" '- `docs/plans/2026-01-02-widget-plan.md` — status: Completed' "…the status row"
  assert_contains "$body" '- `docs/plans/2026-01-03-gadget-audit.md` — quiet: last change 2026-02-01, 95 days ago' "…the quiet row"
  assert_not_contains "$body" "sprocket" "…no blocked row"
  assert_contains "$body" 'doc-tools.sh archive --apply <docs>' "…the --apply line"
  assert_contains "$body" "**1 stale, 1 missing doc(s)** detected:" "…after the freshness report"
  assert_contains "$body" '`doc-tools.sh archive --apply` (the status candidates)' "…with the plain --apply clause (a status candidate is listed)"
  assert_contains "$body" "**2 candidate(s)** (1 by status, 1 quiet), listed only: nothing is moved here." "…the summary's count line, word for word"
  body=$(schedule_issue_body "$dir" REPORT="$dir/report.json" CLAIMS_STATUS=disabled ARCHIVE_STATUS=error ARCHIVE_REPORT=) || true
  assert_contains "$body" "could not list archive candidates" "error: the section says so"
  local zw
  zw=$(printf '\342\200\213')
  printf '%s' "$AR_JSON_QUIET" > "$dir/archive-quiet.json"
  body=$(schedule_issue_body "$dir" REPORT="$dir/report.json" CLAIMS_STATUS=disabled ARCHIVE_STATUS=ok ARCHIVE_REPORT="$dir/archive-quiet.json") || true
  assert_contains "$body" "- \`docs/plans/2026-01-05-gizmo-plan.md\` — quiet: Draft, ask @${zw}someone; last change 2026-02-02, 94 days ago" \
    "quiet only: the status text's @ is followed by a zero-width space"
  assert_not_contains "$body" "@someone" "…so it never reads as a mention"
  assert_not_contains "$body" '(the status candidates)' "…and no plain --apply clause without a status candidate"
  assert_contains "$body" 'then `doc-tools.sh archive --apply <docs>` (a quiet candidate moves only by name).' "…the named --apply line"
}

test_archive_report_candidates
test_archive_report_quiet_only_mention
test_archive_report_none
test_archive_report_error
test_archive_report_no_workflow_command_from_doc_text
test_archive_report_real_verb
test_schedule_archive_step
test_schedule_issue_body_archive_section

# ============================================================================
# Attested stamps: the PR check and its comment list them; an unattended
# run never commits one
# ============================================================================
echo
echo "=== Attested stamps in CI ==="

# The invented reason the fixtures attest with: a backtick, a pipe, HTML, an
# @mention and a #ref, none of which may render in the PR comment.
ATT_REASON='a`b|<x>@u #1'

# attested_repo: the CI tier installed; docs/a.md cites src/, docs/c.md
# lib/, docs/p.md src/, all verified at the base (last_verified set back to
# 2026-01-01 so a stamp at the head differs). The head moves src/ and lib/:
# docs/a.md is attested with ATT_REASON, docs/c.md stamped by hand (an
# attestation written, then deleted: an unexplained stamp), docs/p.md
# edited and re-recorded. Nothing is stale. SHAs in .git/fx-base, fx-head.
attested_repo() {
  local dir
  dir=$(installed_repo --ci) || return 1
  (
    cd "$dir" || exit 1
    dt() { PATH="$BASH_PATH" .github/scripts/doc-tools.sh "$@"; }
    mkdir -p docs src lib
    echo a > src/a.js
    echo b > lib/b.js
    echo '# A' > docs/a.md
    echo '# C' > docs/c.md
    echo '# P' > docs/p.md
    git add -A && git commit -q -m "base files"
    printf 'docs/a.md:src/:arch\ndocs/c.md:lib/:arch\ndocs/p.md:src/:arch\n' | dt build-index >/dev/null 2>&1
    dt update-index docs/a.md docs/c.md docs/p.md >/dev/null 2>&1
    jq '.docs[].last_verified = "2026-01-01T00:00:00Z"' docs/.doc-index.json > docs/.x && mv docs/.x docs/.doc-index.json
    git add -A && git commit -q -m "base"
    git rev-parse HEAD > .git/fx-base
    echo a2 > src/a.js
    echo b2 > lib/b.js
    echo '# P2' > docs/p.md
    git add -A && git commit -q -m "code moves"
    dt update-index docs/a.md --unchanged-because "$ATT_REASON" >/dev/null 2>&1 || exit 1
    dt update-index docs/c.md --unchanged-because "temporary" >/dev/null 2>&1 || exit 1
    jq 'del(.docs["docs/c.md"].attested)' docs/.doc-index.json > docs/.x && mv docs/.x docs/.doc-index.json
    dt update-index docs/p.md >/dev/null 2>&1 || exit 1
    git add -A && git commit -q -m "head"
    git rev-parse HEAD > .git/fx-head
  ) || return 1
  printf '%s' "$dir"
}

test_freshness_gate_lists_attested_stamps() {
  echo "Test: freshness-check.sh gate — the report carries attested and unexplained (none, some, the verb failing); they never change the exit code, strict or not"
  local repo out rc rng report log
  repo=$(attested_repo) || { assert_true "attested fixture" false; return 0; }
  out="$(harness_mktemp_d step)/out"
  rng="$(cat "$repo/.git/fx-base")...$(cat "$repo/.git/fx-head")"

  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_STRICT=1 -- "$FRESHNESS" gate || rc=$?
  assert_eq "0|ok|0" "$rc|$(_out "$out" status)|$(_out "$out" count)" \
    "strict, attestations and no stale doc: exits 0 (attested stamps are report-only)"
  report=$(_out "$out" report)
  assert_eq "docs/a.md" "$(jq -r '[.attested[].doc] | join(",")' "$report" 2>/dev/null)" "report.attested: the attested doc"
  assert_eq "$ATT_REASON" "$(jq -r '.attested[0].reason' "$report" 2>/dev/null)" "…with its reason"
  assert_eq "src/" "$(jq -r '[.attested[0].refs[].ref] | join(",")' "$report" 2>/dev/null)" "…and its refs"
  assert_eq "docs/c.md" "$(jq -r '[.unexplained[].doc] | join(",")' "$report" 2>/dev/null)" \
    "report.unexplained: the hand stamp (the edited doc is in neither list)"
  assert_eq "false" "$(jq -r 'has("attested_error")' "$report" 2>/dev/null)" "no attested_error when the verb ran"
  log=$(cat "$out.log")
  assert_contains "$log" "Attested in this change" "the log has an Attested in this change section"
  assert_contains "$log" "docs/a.md: reason \"a\`b|<x>@u #1\"" "…the reason JSON-quoted after the doc"
  assert_contains "$log" "Unexplained stamps" "…and an Unexplained stamps section"
  assert_eq "" "$(grep -n '^[[:space:]]*::' "$out.log" | grep -v '::notice::' || true)" "no line of the log is a workflow command"

  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_STRICT=0 -- "$FRESHNESS" gate || rc=$?
  assert_eq "0|ok|1|1" "$rc|$(_out "$out" status)|$(jq '.attested | length' "$(_out "$out" report)")|$(jq '.unexplained | length' "$(_out "$out" report)")" \
    "report mode: the same lists, exit 0"

  # None: a range that brings no stamp.
  rc=0
  run_installed "$repo" "$out" RANGE="$(cat "$repo/.git/fx-base")...$(cat "$repo/.git/fx-base")" DOC_SUPERPOWERS_STRICT=1 -- "$FRESHNESS" gate || rc=$?
  report=$(_out "$out" report)
  assert_eq "0|[]|[]" "$rc|$(jq -c '.attested' "$report")|$(jq -c '.unexplained' "$report")" "none: two empty arrays, exit 0"
  assert_not_contains "$(cat "$out.log")" "Attested in this change" "none: no Attested section in the log"
  assert_not_contains "$(cat "$out.log")" "Unexplained stamps" "none: no Unexplained section"

  # The verb failing: the arrays absent, attested_error one line, the verdict unchanged.
  local wrap
  wrap="$(harness_mktemp_d wrap)/doc-tools.sh"
  # shellcheck disable=SC2016  # the wrapper's own expansions
  printf '#!/bin/sh\n[ "$1" = attested ] && { echo "ERROR: attested: invented failure" >&2; exit 1; }\nexec "%s/.github/scripts/doc-tools.sh" "$@"\n' "$repo" > "$wrap"
  chmod +x "$wrap"
  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_STRICT=1 DOC_TOOLS="$wrap" -- "$FRESHNESS" gate || rc=$?
  report=$(_out "$out" report)
  assert_eq "0|ok|0" "$rc|$(_out "$out" status)|$(_out "$out" count)" "the verb failing, strict: the freshness verdict is unchanged (exit 0)"
  assert_eq "false|false" "$(jq -r '"\(has("attested"))|\(has("unexplained"))"' "$report")" "…the arrays are absent"
  assert_eq "ERROR: attested: invented failure" "$(jq -r '.attested_error' "$report")" "…attested_error holds its one line"
  assert_contains "$(cat "$out.log")" "Attested stamps: could not run: ERROR: attested: invented failure" "…and the log says it could not run"

  # PR-controlled keys, reasons and refs never start a log line with "::"
  # (the runner would read a workflow command): the verb's lists, canned.
  jq -n '{range: "x...y", count: 1,
    attested: [{doc: "::error::x", doc_type: null, reason: "r\n::error::x\r::warning::y\u007f", at: "2026-12-05T10:00:00Z",
                refs: [{ref: "::notice::z\n::error::w\r::warning::p", from: null, to: null}]},
               {doc: "docs/a\r::error::x", doc_type: null, reason: "r ::error::x", at: "2026-12-05T10:00:00Z", refs: []},
               {doc: "docs/b ::error::x", doc_type: null, reason: "r", at: "2026-12-05T10:00:00Z", refs: []}],
    unexplained_count: 2,
    unexplained: [{doc: "::warning::u\n::error::v", doc_type: null, last_verified: "2026-12-05T10:00:00Z",
                   refs: [{ref: "::error::r", from: null, to: null}]},
                  {doc: "docs/u\r::warning::p\u007f", doc_type: null, last_verified: "2026-12-05T10:00:00Z",
                   refs: [{ref: "src/\r::error::x", from: null, to: null}]}]}' > "$wrap.json"
  # shellcheck disable=SC2016  # the wrapper's own expansions
  printf '#!/bin/sh\n[ "$1" = attested ] && { cat "%s"; exit 0; }\nexec "%s/.github/scripts/doc-tools.sh" "$@"\n' "$wrap.json" "$repo" > "$wrap"
  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_STRICT=0 DOC_TOOLS="$wrap" -- "$FRESHNESS" gate || rc=$?
  assert_eq "0|::error::x" "$rc|$(jq -r '.attested[0].doc' "$(_out "$out" report)")" "injection fixture: the lists reach the report unchanged"
  assert_contains "$(cat "$out.log")" "Attested in this change" "…and the log sections are printed"
  assert_eq "" "$(tr '\r' '\n' < "$out.log" | grep -n '^[[:space:]]*::' || true)" \
    "no log line starts with :: (a key, reason or ref beginning ::, or after a newline or a carriage return, stays data)"
  assert_eq "0" "$(LC_ALL=C tr -cd '\000-\010\013-\037\177' < "$out.log" | wc -c | tr -d ' ')" \
    "no control character but newline and tab reaches the log (U+0000-U+001F and U+007F print as ?)"
  assert_contains "$(cat "$out.log")" "  - docs/b"$'\xe2\x80\xa8'"::error::x: reason" \
    "U+2028 (not a runner line break) stays inside its labelled line, harmless"

  # Audit and scope modes run no attested verb.
  rc=0
  run_installed "$repo" "$out" RANGE="$rng" -- "$FRESHNESS" scope || rc=$?
  assert_eq "0|false" "$rc|$(jq -r 'has("attested") or has("attested_error")' "$(_out "$out" report)")" "scope mode: no attested lists"
}

# coverage_repo: the CI tier installed; docs/a.md cites src/. The head adds
# other/x.js and other/c<SOH>d.js (uncovered; the second
# holds a control character) and docs/new.md (a doc the index lacks). Nothing
# is stale. SHAs in .git/fx-base, fx-head.
coverage_repo() {
  local dir
  dir=$(installed_repo --ci) || return 1
  (
    cd "$dir" || exit 1
    dt() { PATH="$BASH_PATH" .github/scripts/doc-tools.sh "$@"; }
    mkdir -p docs src
    echo a > src/a.js
    echo '# A' > docs/a.md
    git add -A && git commit -q -m "base files"
    printf 'docs/a.md:src/:arch\n' | dt build-index >/dev/null 2>&1
    dt update-index docs/a.md >/dev/null 2>&1
    git add -A && git commit -q -m "base"
    git rev-parse HEAD > .git/fx-base
    mkdir -p other
    echo x > other/x.js
    echo y > "other/c$(printf '\001')d.js"
    echo '# New' > docs/new.md
    git add -A && git commit -q -m "head"
    git rev-parse HEAD > .git/fx-head
  ) || return 1
  printf '%s' "$dir"
}

test_freshness_gate_lists_coverage() {
  echo "Test: freshness-check.sh gate — the report carries uncovered and unindexed (none, some, the verb failing); report-only, strict or not"
  local repo out rc rng report log wrap
  repo=$(coverage_repo) || { assert_true "coverage fixture" false; return 0; }
  out="$(harness_mktemp_d step)/out"
  rng="$(cat "$repo/.git/fx-base")...$(cat "$repo/.git/fx-head")"

  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_STRICT=1 -- "$FRESHNESS" gate || rc=$?
  report=$(_out "$out" report)
  assert_eq "0|ok|0" "$rc|$(_out "$out" status)|$(_out "$out" count)" "strict, uncovered code and nothing stale: exits 0 (coverage is report-only)"
  assert_eq "2|1" "$(_out "$out" uncovered)|$(_out "$out" unindexed)" "outputs: uncovered=2 unindexed=1"
  assert_eq "other/c"$'\001'"d.js,other/x.js" "$(jq -r '.uncovered | join(",")' "$report")" "report.uncovered: the two uncovered paths, verbatim"
  assert_eq "docs/new.md" "$(jq -r '.unindexed | join(",")' "$report")" "report.unindexed: the new doc"
  assert_eq "false" "$(jq -r 'has("coverage_error")' "$report")" "no coverage_error when the verb ran"
  log=$(cat "$out.log")
  assert_contains "$log" "Uncovered code in this change (no living doc lists it):" "the log has the Uncovered section"
  assert_contains "$log" "  - other/x.js" "…its paths, each prefixed"
  assert_contains "$log" "  - other/c?d.js" "…a control character printed as ?"
  assert_contains "$log" "Docs in this change the index lacks (doc-tools.sh add-entry):" "…and the New docs section"
  assert_contains "$log" "  - docs/new.md" "…with the doc"
  assert_eq "0" "$(LC_ALL=C tr -cd '\000-\010\013-\037\177' < "$out.log" | wc -c | tr -d ' ')" "no control character reaches the log"
  assert_eq "" "$(tr '\r' '\n' < "$out.log" | grep -n '^[[:space:]]*::' | grep -v '::notice::' || true)" "no log line is a workflow command"

  # None: an empty range.
  rc=0
  run_installed "$repo" "$out" RANGE="$(cat "$repo/.git/fx-base")...$(cat "$repo/.git/fx-base")" DOC_SUPERPOWERS_STRICT=1 -- "$FRESHNESS" gate || rc=$?
  report=$(_out "$out" report)
  assert_eq "0|[]|[]|0|0" "$rc|$(jq -c '.uncovered' "$report")|$(jq -c '.unindexed' "$report")|$(_out "$out" uncovered)|$(_out "$out" unindexed)" "none: two empty arrays, counts 0"
  assert_not_contains "$(cat "$out.log")" "Uncovered code in this change" "none: no Uncovered section"
  assert_not_contains "$(cat "$out.log")" "Docs in this change the index lacks" "none: no New docs section"

  # The verb failing: arrays absent, coverage_error one line, verdict unchanged.
  wrap="$(harness_mktemp_d wrap)/doc-tools.sh"
  # shellcheck disable=SC2016  # the wrapper's own expansions
  printf '#!/bin/sh\n[ "$1" = coverage ] && { echo "ERROR: coverage: invented failure" >&2; exit 1; }\nexec "%s/.github/scripts/doc-tools.sh" "$@"\n' "$repo" > "$wrap"
  chmod +x "$wrap"
  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_STRICT=1 DOC_TOOLS="$wrap" -- "$FRESHNESS" gate || rc=$?
  report=$(_out "$out" report)
  assert_eq "0|ok|0" "$rc|$(_out "$out" status)|$(_out "$out" count)" "the verb failing, strict: the verdict is unchanged (exit 0)"
  assert_eq "false|false" "$(jq -r '"\(has("uncovered"))|\(has("unindexed"))"' "$report")" "…the arrays are absent"
  assert_eq "ERROR: coverage: invented failure" "$(jq -r '.coverage_error' "$report")" "…coverage_error holds its one line"
  assert_eq "" "$(_out "$out" uncovered)$(_out "$out" unindexed)" "…and no uncovered or unindexed output"
  assert_contains "$(cat "$out.log")" "Coverage: could not run: ERROR: coverage: invented failure" "…the log says it could not run"

  # Scope mode runs no coverage verb.
  rc=0
  run_installed "$repo" "$out" RANGE="$rng" -- "$FRESHNESS" scope || rc=$?
  assert_eq "0|false" "$rc|$(jq -r 'has("uncovered") or has("coverage_error")' "$(_out "$out" report)")" "scope mode: no coverage lists"
}

test_freshness_check_coverage_strict() {
  echo "Test: freshness-check.sh gate, DOC_SUPERPOWERS_COVERAGE_STRICT=1 — coverage findings or a coverage verb that cannot run fail the check after the outputs; none passes; DOC_SUPERPOWERS_STRICT alone never fails on coverage"
  local repo out rc rng log wrap
  repo=$(coverage_repo) || { assert_true "coverage fixture" false; return 0; }
  out="$(harness_mktemp_d step)/out"
  rng="$(cat "$repo/.git/fx-base")...$(cat "$repo/.git/fx-head")"

  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_STRICT=0 DOC_SUPERPOWERS_COVERAGE_STRICT=1 -- "$FRESHNESS" gate || rc=$?
  log=$(cat "$out.log")
  assert_eq "1|ok|2|1" "$rc|$(_out "$out" status)|$(_out "$out" uncovered)|$(_out "$out" unindexed)" "coverage strict, uncovered code: exit 1, the outputs written first"
  assert_contains "$log" "::error::" "…with an ::error:: line"
  assert_contains "$(grep '::error::' <<<"$log")" "DOC_SUPERPOWERS_COVERAGE_STRICT=1" "…naming the switch"
  assert_contains "$log" "  - other/x.js" "…after the coverage lists are printed"
  assert_eq "1" "$(grep -c '^::error::' <<<"$log")" "…one ::error:: line"

  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_STRICT=1 -- "$FRESHNESS" gate || rc=$?
  assert_eq "0" "$rc" "DOC_SUPERPOWERS_STRICT=1 alone with uncovered code: exit 0"
  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_COVERAGE_STRICT=0 -- "$FRESHNESS" gate || rc=$?
  assert_eq "0" "$rc" "DOC_SUPERPOWERS_COVERAGE_STRICT=0 with uncovered code: exit 0"

  rc=0
  run_installed "$repo" "$out" RANGE="$(cat "$repo/.git/fx-base")...$(cat "$repo/.git/fx-base")" DOC_SUPERPOWERS_COVERAGE_STRICT=1 -- "$FRESHNESS" gate || rc=$?
  assert_eq "0|0|0" "$rc|$(_out "$out" uncovered)|$(_out "$out" unindexed)" "coverage strict, nothing uncovered or unindexed: exit 0"
  assert_not_contains "$(cat "$out.log")" "::error::" "…no ::error::"

  wrap="$(harness_mktemp_d wrap)/doc-tools.sh"
  # shellcheck disable=SC2016  # the wrapper's own expansions
  printf '#!/bin/sh\n[ "$1" = coverage ] && { echo "ERROR: coverage: invented failure" >&2; exit 1; }\nexec "%s/.github/scripts/doc-tools.sh" "$@"\n' "$repo" > "$wrap"
  chmod +x "$wrap"
  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_COVERAGE_STRICT=1 DOC_TOOLS="$wrap" -- "$FRESHNESS" gate || rc=$?
  log=$(cat "$out.log")
  assert_eq "1|ok" "$rc|$(_out "$out" status)" "coverage strict, the coverage verb failing: exit 1 (fails closed), the outputs written"
  assert_contains "$(grep '::error::' <<<"$log")" "coverage check could not run" "…its ::error:: says the coverage check could not run"
  assert_contains "$log" "Coverage: could not run: ERROR: coverage: invented failure" "…after the log line"
  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_STRICT=1 DOC_TOOLS="$wrap" -- "$FRESHNESS" gate || rc=$?
  assert_eq "0" "$rc" "the verb failing under DOC_SUPERPOWERS_STRICT alone: exit 0 (report only)"

  # check-freshness failing never reaches coverage: under coverage strict
  # with a range that fails closed too; without the switch it stays a warning.
  # shellcheck disable=SC2016  # the wrapper's own expansions
  printf '#!/bin/sh\n[ "$1" = check-freshness ] && { echo "ERROR: invented freshness failure" >&2; exit 1; }\nexec "%s/.github/scripts/doc-tools.sh" "$@"\n' "$repo" > "$wrap"
  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_STRICT=0 DOC_SUPERPOWERS_COVERAGE_STRICT=1 DOC_TOOLS="$wrap" -- "$FRESHNESS" gate || rc=$?
  log=$(cat "$out.log")
  assert_eq "1|failed" "$rc|$(_out "$out" status)" "coverage strict, check-freshness failing: exit 1 (fails closed), status failed"
  assert_contains "$(grep '::error::' <<<"$log")" "DOC_SUPERPOWERS_COVERAGE_STRICT=1" "…its ::error:: names the coverage switch"
  assert_not_contains "$log" "the PR is not blocked" "…never says the PR is not blocked"
  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_STRICT=0 DOC_SUPERPOWERS_COVERAGE_STRICT=0 DOC_TOOLS="$wrap" -- "$FRESHNESS" gate || rc=$?
  assert_eq "0|failed" "$rc|$(_out "$out" status)" "check-freshness failing, both switches off: exit 0 (warning), status failed"

  # No range (no PR context): coverage does not run, nothing to judge.
  rc=0
  run_installed "$repo" "$out" DOC_SUPERPOWERS_COVERAGE_STRICT=1 -- "$FRESHNESS" gate || rc=$?
  assert_eq "0|" "$rc|$(_out "$out" uncovered)" "coverage strict without a range: exit 0, no coverage output"
}

test_freshness_strict_error_offers_both_ways() {
  echo "Test: freshness-check.sh gate, strict — the ::error:: offers an update or a recorded reason, not a bare update-index"
  local repo out rc rng log
  repo=$(freshness_repo) || { assert_true "freshness fixture" false; return 0; }
  out="$(harness_mktemp_d step)/out"
  rng="$(cat "$repo/.git/fx-base")...$(cat "$repo/.git/fx-head")"
  rc=0
  run_installed "$repo" "$out" RANGE="$rng" DOC_SUPERPOWERS_STRICT=1 -- "$FRESHNESS" gate || rc=$?
  log=$(grep '::error::' "$out.log" || true)
  assert_eq "1" "$rc" "strict with stale docs: exits 1"
  assert_contains "$log" '--unchanged-because "<why>"' "the error offers --unchanged-because for a doc read and still true"
  assert_contains "$log" "/doc-superpowers update" "…and the update"
  assert_not_contains "$log" "re-verify with doc-tools.sh update-index" "…never a bare update-index re-verify as the fix"
  assert_not_contains "$log" "update-index <doc>)" "…no clause ending in a bare update-index <doc>"
  assert_contains "$log" 'then doc-tools.sh update-index <doc>; a doc you read and found still true: doc-tools.sh update-index <doc> --unchanged-because "<why>".' "…in the hooks' words: edit it, or record why it is still true"
}

# pr_comment <dir> [ENV=value…]: run doc-freshness-pr.yml's "Comment on PR"
# script under node, github/context mocked (no comment yet); prints the body
# it creates, or <no comment>.
pr_comment() {
  local dir="$1"
  shift
  _yaml_json "$TEMPLATE_DIR/doc-freshness-pr.yml" \
    | jq -r '.jobs[].steps[] | select(.name == "Comment on PR") | .with.script' > "$dir/script.js"
  cat > "$dir/run.js" <<'JS'
const fs = require('fs');
const body = fs.readFileSync(process.argv[2], 'utf8');
let created = null;
const github = {
  paginate: async () => [],
  rest: { issues: { listComments: () => {}, updateComment: async (o) => { created = o.body; }, createComment: async (o) => { created = o.body; } } },
};
const context = { repo: { owner: 'o', repo: 'r' }, issue: { number: 7 } };
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
new AsyncFunction('require', 'github', 'context', 'process', body)(require, github, context, process)
  .then(() => { process.stdout.write(created === null ? '<no comment>' : created); })
  .catch((e) => { console.error(e); process.exit(1); });
JS
  env "$@" node "$dir/run.js" "$dir/script.js"
}

test_pr_comment_lists_attested_stamps() {
  echo "Test: doc-freshness-pr.yml's comment — created when only attested or unexplained is non-empty; a reason is one list item in a code span, its backtick replaced, never a table row"
  yaml_unavailable "pr_comment_lists_attested_stamps" && return 0
  node_unavailable "pr_comment_lists_attested_stamps" && return 0
  local dir body item
  dir=$(harness_mktemp_d pr-comment)
  printf '%s' '{"summary":{"stale":0,"missing":0,"affected":1},"docs":{},"attested":[],"unexplained":[]}' > "$dir/none.json"
  body=$(pr_comment "$dir" STATUS=ok REPORT="$dir/none.json") || true
  assert_eq "<no comment>" "$body" "nothing stale and no stamp: no comment created"

  jq -n --arg r "$ATT_REASON" '{summary: {stale: 0, missing: 0, affected: 1}, docs: {},
    attested: [{doc: "docs/a.md", doc_type: "architecture", reason: $r, at: "2026-12-05T10:00:00Z",
                refs: [{ref: "src/", from: "1111111111111111111111111111111111111111", to: "2222222222222222222222222222222222222222"}]}],
    unexplained: []}' > "$dir/att.json"
  body=$(pr_comment "$dir" STATUS=ok REPORT="$dir/att.json") || true
  assert_contains "$body" "<!-- doc-superpowers:freshness-report -->" "only attested non-empty: a comment is created"
  assert_contains "$body" "Attested in this change" "…with an Attested section"
  item=$(grep -F 'docs/a.md' <<<"$body" || true)
  assert_eq "1" "$(grep -c . <<<"$item")" "the attested doc is on one line"
  assert_eq "- \`docs/a.md\`: reason \`a'b|<x>@u #1\`; refs \`src/\`" "$item" \
    "…one list item, the reason in a code span with its backtick replaced by '"
  assert_not_contains "$body" "| \`docs/a.md\`" "…never a table row"
  assert_not_contains "$body" 'a`b' "the raw backtick never reaches the comment"

  jq -n '{summary: {stale: 0, missing: 0, affected: 1}, docs: {}, attested: [],
    unexplained: [{doc: "docs/c.md", doc_type: "architecture", last_verified: "2026-12-05T10:00:00Z",
                   refs: [{ref: "lib/", from: null, to: "3333333333333333333333333333333333333333"}]}]}' > "$dir/un.json"
  body=$(pr_comment "$dir" STATUS=ok REPORT="$dir/un.json") || true
  assert_contains "$body" "Unexplained stamps" "only unexplained non-empty: a comment is created, with an Unexplained section"
  assert_contains "$body" "- \`docs/c.md\`: refs \`lib/\`" "…the doc and its refs in code spans"

  printf '%s' '{"summary":{"stale":0,"missing":0,"affected":1},"docs":{},"attested_error":"ERROR: attested: invented `failure`"}' > "$dir/err.json"
  body=$(pr_comment "$dir" STATUS=ok REPORT="$dir/err.json") || true
  assert_contains "$body" "Attested stamps: could not run: \`ERROR: attested: invented 'failure'\`" \
    "the verb failing: the comment says it could not run, never none"

  # A 1000-character reason: the item shows its first 200 characters and …,
  # still one code span with its backticks replaced; the report keeps it whole.
  local long xs
  xs=$(printf '%*s' 998 '' | tr ' ' x)
  long="\`${xs}|"
  jq -n --arg r "$long" '{summary: {stale: 0, missing: 0, affected: 1}, docs: {},
    attested: [{doc: "docs/a.md", doc_type: "architecture", reason: $r, at: "2026-12-05T10:00:00Z",
                refs: [{ref: "src/", from: null, to: null}]}], unexplained: []}' > "$dir/long.json"
  assert_eq "1000" "$(jq -r '.attested[0].reason | length' "$dir/long.json")" "fixture: a 1000-character reason"
  body=$(pr_comment "$dir" STATUS=ok REPORT="$dir/long.json") || true
  item=$(grep -F 'docs/a.md' <<<"$body" || true)
  assert_eq "- \`docs/a.md\`: reason \`'${xs:0:199}…\`; refs \`src/\`" "$item" \
    "a long reason: capped at 200 characters and …, inside one code span, the backtick replaced"
}

test_pr_comment_lists_coverage() {
  echo "Test: doc-freshness-pr.yml's comment — created when only uncovered or unindexed is non-empty; paths in code spans; 50 shown; an error line"
  yaml_unavailable "pr_comment_lists_coverage" && return 0
  node_unavailable "pr_comment_lists_coverage" && return 0
  local dir body
  dir=$(harness_mktemp_d pr-comment)
  printf '%s' '{"summary":{"stale":0,"missing":0,"affected":1},"docs":{},"uncovered":[],"unindexed":[]}' > "$dir/none.json"
  body=$(pr_comment "$dir" STATUS=ok REPORT="$dir/none.json") || true
  assert_eq "<no comment>" "$body" "nothing stale, no coverage item: no comment created"

  jq -n '{summary: {stale: 0, missing: 0, affected: 1}, docs: {},
    uncovered: ["src/a`b.js", "other/x.js"], unindexed: ["docs/new.md"]}' > "$dir/cov.json"
  body=$(pr_comment "$dir" STATUS=ok REPORT="$dir/cov.json") || true
  assert_contains "$body" "<!-- doc-superpowers:freshness-report -->" "only coverage non-empty: a comment is created"
  assert_contains "$body" "### Uncovered code in this change (2)" "…with the Uncovered heading and count"
  assert_contains "$body" "- \`src/a'b.js\`" "…a path in a code span, its backtick replaced"
  assert_contains "$body" "- \`other/x.js\`" "…each path one item"
  assert_contains "$body" "### Docs in this change the index lacks (1)" "…and the New docs heading"
  assert_contains "$body" "- \`docs/new.md\`" "…with the doc"

  jq -n '{summary: {stale: 0, missing: 0, affected: 1}, docs: {}, uncovered: [range(0;60) | "src/f\(.).js"], unindexed: []}' > "$dir/many.json"
  body=$(pr_comment "$dir" STATUS=ok REPORT="$dir/many.json") || true
  assert_eq "50" "$(grep -c '^- `src/f' <<<"$body")" "60 uncovered: 50 shown"
  assert_contains "$body" "- …and 10 more: see the job log." "…then the more-line"

  printf '%s' '{"summary":{"stale":0,"missing":0,"affected":1},"docs":{},"coverage_error":"ERROR: coverage: invented `failure`"}' > "$dir/err.json"
  body=$(pr_comment "$dir" STATUS=ok REPORT="$dir/err.json") || true
  assert_contains "$body" "Coverage: could not run: \`ERROR: coverage: invented 'failure'\`" "the verb failing: the comment says it could not run, in a created comment"
}

# _cc_cmd_lines <log>: the log's lines, split at \r as well as \n (the runner
# ends a line at either), that start with "::", less the step's own
# ::error::doc-superpowers: line.
_cc_cmd_lines() {
  tr '\r' '\n' < "$1" | grep '^[[:space:]]*::' | grep -v '^::error::doc-superpowers: ' || true
}

# _cc_assert_refused <dir> <out> <head> <message> <line|""> <label>: the
# step's log holds <message> and, unless empty, <line> as a whole line, and
# origin's feature is still <head> (nothing pushed). A refusal checked by its
# exit code alone would also pass on an unrelated failure.
_cc_assert_refused() {
  assert_contains "$(cat "$2.log")" "$4" "$6: the refusal's own message"
  [ -z "$5" ] || assert_true "$6: names '$5' on its own line" grep -qxF -- "$5" "$2.log"
  assert_eq "$3" "$(git -C "$1/origin.git" rev-parse feature)" "$6: nothing pushed"
}
CC_STAMP="added or changed an attested stamp"
CC_PATHS="changed paths this workflow may not commit"

test_commit_changes_refuses_attestations() {
  echo "Test: commit-changes.sh — an attested stamp added or changed by the agent refuses the commit; a removed or unchanged one does not"
  local dir clone out rc head cc="$STEPS_DIR/commit-changes.sh"
  local args=(--allow docs/ --allow-index-keys --message "[doc-superpowers] update stale docs" --push-to feature)
  dir=$(cc_fixture) || { assert_true "fixture" false; return 0; }
  clone="$dir/clone"
  out="$(harness_mktemp_d step)/out"
  # HEAD's index: docs/e.md carries an attested object.
  (
    cd "$clone" || exit 1
    jq '.docs["docs/e.md"].attested = {reason: "invented reason", at: "2026-12-05T10:00:00Z", content_hash: "sha256:aa", refs: {}}' \
      docs/.doc-index.json > docs/.x && mv docs/.x docs/.doc-index.json
    git add -A && git -c commit.gpgsign=false commit -q -m "an attested entry" && git push -q origin feature
  ) >/dev/null 2>&1
  head=$(git -C "$clone" rev-parse HEAD)

  jq '.docs["docs/d.md"].attested = {reason: "agent", at: "2026-12-06T10:00:00Z", content_hash: "sha256:bb", refs: {}}' \
    "$clone/docs/.doc-index.json" > "$clone/docs/.x" && mv "$clone/docs/.x" "$clone/docs/.doc-index.json"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1" "$rc" "an added attested: exits 1"
  _cc_assert_refused "$dir" "$out" "$head" "$CC_STAMP" "  - docs/d.md" "an added attested"
  assert_contains "$(cat "$out.log")" "attested" "…with an ::error:: about the stamp"
  assert_contains "$(cat "$out.log")" "docs/d.md" "…naming the doc"
  assert_eq "$head|$head" "$(git -C "$clone" rev-parse HEAD)|$(git -C "$dir/origin.git" rev-parse feature)" "…nothing committed or pushed"
  _cc_reset "$dir"

  # A key that is a workflow command is printed as data: only the step's own
  # ::error:: line starts with "::".
  jq '.docs["::error::x"] = {code_refs: [], attested: {reason: "agent", at: "2026-12-06T10:00:00Z", content_hash: "sha256:bb", refs: {}}}' \
    "$clone/docs/.doc-index.json" > "$clone/docs/.x" && mv "$clone/docs/.x" "$clone/docs/.doc-index.json"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1" "$rc" "an added attested under the key ::error::x: refused"
  _cc_assert_refused "$dir" "$out" "$head" "$CC_STAMP" "  - ::error::x" "key ::error::x"
  assert_contains "$(cat "$out.log")" "::error::x" "…naming the key"
  assert_eq "" "$(_cc_cmd_lines "$out.log")" "…and no line but the step's own ::error:: starts with ::"
  _cc_reset "$dir"

  # The same with a carriage return in the key (the runner ends a line there too).
  jq '.docs["docs/k\r::error::x"] ={code_refs: [], attested: {reason: "agent", at: "2026-12-06T10:00:00Z", content_hash: "sha256:bb", refs: {}}}' \
    "$clone/docs/.doc-index.json" > "$clone/docs/.x" && mv "$clone/docs/.x" "$clone/docs/.doc-index.json"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1" "$rc" "an added attested under a key holding \\r::error::: refused"
  _cc_assert_refused "$dir" "$out" "$head" "$CC_STAMP" "  - docs/k?::error::x" "key holding \\r"
  assert_eq "" "$(_cc_cmd_lines "$out.log")" "…and split at \\r too, no line but the step's own ::error:: starts with ::"
  _cc_reset "$dir"

  # A refused path that is a workflow command is printed as data too.
  printf 'x\n' > "$clone/::warning::p"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1" "$rc" "a path ::warning::p outside the allowed set: refused"
  _cc_assert_refused "$dir" "$out" "$head" "$CC_PATHS" "  - ::warning::p" "path ::warning::p"
  assert_eq "" "$(_cc_cmd_lines "$out.log")" "…and no line but the step's own ::error:: starts with ::"
  _cc_reset "$dir"

  # Paths holding a carriage return: one refused, one allowed (the Changed list).
  printf 'x\n' > "$clone/x"$'\r'"::warning::p"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1" "$rc" "a refused path holding \\r::warning::: refused"
  _cc_assert_refused "$dir" "$out" "$head" "$CC_PATHS" "" "path holding \\r"
  assert_eq "" "$(_cc_cmd_lines "$out.log")" "…and split at \\r too, no line but the step's own ::error:: starts with ::"
  _cc_reset "$dir"
  printf 'x\n' > "$clone/docs/a"$'\r'"::warning::p"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" --check-only --allow docs/ || rc=$?
  assert_eq "0|true" "$rc|$(_out "$out" changed)" "an allowed path holding \\r::warning::: listed as changed"
  assert_eq "" "$(_cc_cmd_lines "$out.log")" "…and split at \\r too, no line of the Changed list starts with ::"
  _cc_reset "$dir"

  jq '.docs["docs/e.md"].attested.reason = "changed by the agent"' \
    "$clone/docs/.doc-index.json" > "$clone/docs/.x" && mv "$clone/docs/.x" "$clone/docs/.doc-index.json"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1" "$rc" "a changed attested: exits 1"
  _cc_assert_refused "$dir" "$out" "$head" "$CC_STAMP" "  - docs/e.md" "a changed attested"
  _cc_reset "$dir"

  echo '# D2' > "$clone/docs/d.md"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "0|true" "$rc|$(_out "$out" committed)" "an unchanged attested (a doc edit beside it): committed"
  _cc_reset "$dir"

  head=$(git -C "$clone" rev-parse HEAD)
  jq 'del(.docs["docs/e.md"].attested)' \
    "$clone/docs/.doc-index.json" > "$clone/docs/.x" && mv "$clone/docs/.x" "$clone/docs/.doc-index.json"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "0|true" "$rc|$(_out "$out" committed)" "a removed attested (an edit drops it): committed"
  _cc_reset "$dir"

  # A key at HEAD holding a carriage return authorizes no path (as one
  # holding a newline): the path is refused, and printed as data.
  (
    cd "$clone" || exit 1
    jq '.docs["src/k\r::error::x"] = {code_refs: []}' docs/.doc-index.json > docs/.x && mv docs/.x docs/.doc-index.json
    git add -A && git -c commit.gpgsign=false commit -q -m "a key holding a carriage return" && git push -q origin feature
  ) >/dev/null 2>&1
  head=$(git -C "$clone" rev-parse HEAD)
  printf 'x\n' > "$clone/src/k"$'\r'"::error::x"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" --check-only --allow docs/ --allow-index-keys || rc=$?
  assert_eq "1" "$rc" "a HEAD key holding \\r authorizes no path: refused"
  _cc_assert_refused "$dir" "$out" "$head" "$CC_PATHS" "" "a HEAD key holding \\r"
  assert_eq "" "$(_cc_cmd_lines "$out.log")" "…and split at \\r too, no line but the step's own ::error:: starts with ::"
}

test_commit_changes_lets_an_attestation_at_refresh() {
  echo "Test: commit-changes.sh — an unchanged attestation's at refreshed by a plain re-verify (in force) is committed; an at that leaves it inert, a new reason or a new ref to is refused"
  local dir clone out rc head cc="$STEPS_DIR/commit-changes.sh"
  local args=(--allow docs/ --allow-index-keys --message "[doc-superpowers] update stale docs" --push-to feature)
  local o1=1111111111111111111111111111111111111111 o2=2222222222222222222222222222222222222222
  dir=$(cc_fixture) || { assert_true "fixture" false; return 0; }
  clone="$dir/clone"
  out="$(harness_mktemp_d step)/out"
  # HEAD's index: docs/e.md attested and in force (src/ moved o1 -> o2).
  (
    cd "$clone" || exit 1
    jq --arg o1 "$o1" --arg o2 "$o2" '.docs["docs/e.md"] = {code_refs: ["src/"], content_hash: "sha256:aa",
        code_oids: {"src/": $o2}, last_verified: "2026-12-05T10:00:00Z",
        attested: {reason: "invented reason", at: "2026-12-05T10:00:00Z", content_hash: "sha256:aa",
                   refs: {"src/": {from: $o1, to: $o2}}}}' \
      docs/.doc-index.json > docs/.x && mv docs/.x docs/.doc-index.json
    git add -A && git -c commit.gpgsign=false commit -q -m "an attested entry in force" && git push -q origin feature
  ) >/dev/null 2>&1
  head=$(git -C "$clone" rev-parse HEAD)

  _cc_jq() {
    jq "$1" "$clone/docs/.doc-index.json" > "$clone/docs/.x" && mv "$clone/docs/.x" "$clone/docs/.doc-index.json"
  }
  _cc_jq '.docs["docs/e.md"].attested.at = "2026-12-01T10:00:00Z"'
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1" "$rc" "an at-only change that leaves it inert (at < last_verified): refused"
  _cc_assert_refused "$dir" "$out" "$head" "$CC_STAMP" "  - docs/e.md" "an at-only change that leaves it inert (at < last_verified)"
  _cc_reset "$dir"

  _cc_jq '.docs["docs/e.md"] |= (.last_verified = "2026-12-09T10:00:00Z" | .attested.at = "2026-12-09T10:00:00Z"
                                 | .attested.reason = "another invented reason")'
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1" "$rc" "a changed reason (at refreshed beside it): refused"
  _cc_assert_refused "$dir" "$out" "$head" "$CC_STAMP" "  - docs/e.md" "a changed reason (at refreshed beside it)"
  _cc_reset "$dir"

  _cc_jq '.docs["docs/e.md"].attested.refs["src/"].to = "3333333333333333333333333333333333333333"'
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1" "$rc" "a changed ref to alone: refused"
  _cc_assert_refused "$dir" "$out" "$head" "$CC_STAMP" "  - docs/e.md" "a changed ref to alone"
  _cc_reset "$dir"

  # The rest of the attested object must equal HEAD's too; each with at and
  # last_verified refreshed beside it, as a re-verify would.
  local refresh='.docs["docs/e.md"] |= (.last_verified = "2026-12-09T10:00:00Z" | .attested.at = "2026-12-09T10:00:00Z")'
  _cc_jq "$refresh | .docs[\"docs/e.md\"] |= (.code_oids[\"lib/\"] = \"$o2\" | .attested.refs[\"lib/\"] = {from: \"$o1\", to: \"$o2\"})"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1" "$rc" "a ref added to refs: refused"
  _cc_assert_refused "$dir" "$out" "$head" "$CC_STAMP" "  - docs/e.md" "a ref added to refs"
  _cc_reset "$dir"

  _cc_jq "$refresh | .docs[\"docs/e.md\"].attested.refs = {}"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1" "$rc" "a ref removed from refs: refused"
  _cc_assert_refused "$dir" "$out" "$head" "$CC_STAMP" "  - docs/e.md" "a ref removed from refs"
  _cc_reset "$dir"

  _cc_jq "$refresh | .docs[\"docs/e.md\"].attested.refs[\"src/\"].from = \"3333333333333333333333333333333333333333\""
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1" "$rc" "a ref's from changed, its to the same: refused"
  _cc_assert_refused "$dir" "$out" "$head" "$CC_STAMP" "  - docs/e.md" "a ref's from changed, its to the same"
  _cc_reset "$dir"

  _cc_jq "$refresh | .docs[\"docs/e.md\"].attested.note = \"x\""
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1" "$rc" "a field added to the object (still in force): refused"
  _cc_assert_refused "$dir" "$out" "$head" "$CC_STAMP" "  - docs/e.md" "a field added to the object"
  _cc_reset "$dir"

  _cc_jq "$refresh | .docs[\"docs/e.md\"].content_hash = \"sha256:bb\""
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "1" "$rc" "the entry's content_hash changed, attested.content_hash the same (inert): refused"
  _cc_assert_refused "$dir" "$out" "$head" "$CC_STAMP" "  - docs/e.md" "the entry's content_hash changed, attested.content_hash the same (inert)"
  _cc_reset "$dir"

  # A plain update-index re-verify (nothing moved): last_verified and at move together.
  _cc_jq '.docs["docs/e.md"] |= (.last_verified = "2026-12-09T10:00:00Z" | .attested.at = "2026-12-09T10:00:00Z")'
  echo '# D2' > "$clone/docs/d.md"
  rc=0
  run_installed "$clone" "$out" EXPECTED_HEAD="$head" -- "$cc" "${args[@]}" || rc=$?
  assert_eq "0|true" "$rc|$(_out "$out" committed)" "an at-only refresh that keeps it in force: committed ($(grep '::error::' "$out.log" | head -n 1))"
  assert_eq "2026-12-09T10:00:00Z" \
    "$(git -C "$dir/origin.git" show feature:docs/.doc-index.json | jq -r '.docs["docs/e.md"].attested.at')" "…with the refreshed at pushed"
}

test_commit_changes_in_force_def_matches_doc_tools() {
  echo "Test: commit-changes.sh's attested_in_force is a verbatim copy of doc-tools.sh _JQ_ATTESTED's"
  local src copy
  src=$(awk '/^_JQ_ATTESTED=/{on=1; next} on && /^  def attested_in_force\(/{p=1} on && p && /^  def / && !/attested_in_force/{exit} p{print}' \
    "$REPO_ROOT/scripts/doc-tools.sh")
  copy=$(awk '/^# END attested_in_force$/{p=0} p{print} /^# BEGIN attested_in_force \(copy of doc-tools.sh _JQ_ATTESTED\)$/{p=1}' \
    "$STEPS_DIR/commit-changes.sh")
  assert_contains "$src" "def attested_in_force(\$e):" "the def is found in doc-tools.sh"
  assert_contains "$copy" "def attested_in_force(\$e):" "the copy is found between commit-changes.sh's markers"
  assert_eq "$src" "$copy" "commit-changes.sh's copy equals doc-tools.sh's def"
}

test_freshness_gate_lists_attested_stamps
test_freshness_strict_error_offers_both_ways
test_pr_comment_lists_attested_stamps
test_freshness_gate_lists_coverage
test_freshness_check_coverage_strict
test_pr_comment_lists_coverage
test_commit_changes_refuses_attestations
test_commit_changes_lets_an_attestation_at_refresh
test_commit_changes_in_force_def_matches_doc_tools

print_summary
