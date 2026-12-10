#!/usr/bin/env bash
# Fixture for eval "spec-inject-spec-first": a two-chunk plan whose chunk 1
# touches only src/ui/ files and whose chunk 2 touches src/api/search.js, the
# code_ref of SPEC-API-002 (Implemented). With --spec-first, injection adds
# ONE Task N.0 (chunk 2 only), before chunk 2's first original task.
. "$(dirname "$0")/../lib.sh"
fx_init "$0"

PLAN=docs/superpowers/plans/2026-10-05-search.md
fx_write src/ui/box.js <<'JS'
export const box = (q) => `[${q}]`;
JS
fx_write src/api/search.js <<'JS'
export const search = (items, q) => items.filter((i) => i.includes(q));
JS
fx_write docs/specs/SPEC-API-002-search.md <<'MD'
# SPEC-API-002: Search

**Status**: Implemented
**Category**: API
**Created**: 2026-05-01
**Author**: eval
**Supersedes**: none
**Superseded by**: none
**Source**: manual

Realized-by: []

## Design

Search matches items containing the query.
MD
fx_write "$PLAN" <<'MD'
# Search Box and Ranking — Implementation Plan

## Chunk 1: Search box

### Task 1: Render the box
**Files:**
- Modify: `src/ui/box.js`

- [ ] **Step 1:** Show the query in brackets.

### Task 2: Box tests
**Files:**
- Modify: `src/ui/box.js`

- [ ] **Step 1:** Cover an empty query.

## Chunk 2: Ranking

### Task 3: Rank matches
**Files:**
- Modify: `src/api/search.js`

- [ ] **Step 1:** Put prefix matches first.

### Task 4: Ranking tests
**Files:**
- Modify: `src/api/search.js`

- [ ] **Step 1:** Cover ties.
MD
fx_commit "docs: spec and plan"
printf '%s\n' docs/specs/SPEC-API-002-search.md:src/api/search.js:spec | dt build-index >/dev/null
fx_commit "docs: index"

fx_expect "the plan has two chunks" test "$(grep -c '^## Chunk ' "$PLAN")" = 2
fx_expect "the spec is Implemented" grep -q '^\*\*Status\*\*: Implemented$' docs/specs/SPEC-API-002-search.md
fx_expect "only chunk 2 meets the spec's code_refs" sh -c 'printf "%s\n" src/api/search.js | "$0" "$1/scripts/doc-tools.sh" check-freshness --code-refs-from - | jq -e ".docs | has(\"docs/specs/SPEC-API-002-search.md\")"' "$FX_BASH" "$FX_ROOT"
fx_expect "chunk 1's files meet no spec" sh -c '! { printf "%s\n" src/ui/box.js | "$0" "$1/scripts/doc-tools.sh" check-freshness --code-refs-from - | jq -e ".docs | has(\"docs/specs/SPEC-API-002-search.md\")"; }' "$FX_BASH" "$FX_ROOT"
fx_expect "nothing is injected yet" sh -c '! grep -q "spec changes first" "$0"' "$PLAN"
