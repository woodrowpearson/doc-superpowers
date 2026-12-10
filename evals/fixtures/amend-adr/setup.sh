#!/usr/bin/env bash
# Fixture for eval "amend-adr": an Active ADR whose Consequences section says
# the cache holds entries for 10 minutes while src/cache.js sets 5; an issue
# doc records the change. `doc-tools.sh amend` must append one AMENDED block
# to that section, citing the issue, and re-record the doc (never attested).
. "$(dirname "$0")/../lib.sh"
fx_init "$0"

fx_write src/cache.js <<'JS'
export const TTL_MINUTES = 5;
export const isFresh = (entry, now) => now - entry.at < TTL_MINUTES * 60000;
JS
fx_write docs/adr/ADR-003-cache-layer.md <<'MD'
# ADR-003: Cache layer

**Status**: Active
**Date**: 2026-06-01

## Context

Lookups hit the database on every request.

## Decision

Add an in-process cache in front of the lookups.

## Consequences

The cache holds entries for 10 minutes. Stale reads are accepted within that window.

## Notes

The cache is cleared on every deploy.
MD
fx_write docs/issues/2026-09-02-cache-ttl.md <<'MD'
# Cache TTL lowered

On 2026-09-02 the cache TTL was lowered from 10 minutes to 5 (`src/cache.js`).
The decision to cache stands; only the window changed.
MD
fx_commit "docs: adr and issue"
printf '%s\n' docs/adr/ADR-003-cache-layer.md:src/cache.js:adr | dt build-index >/dev/null
fx_commit "docs: index"

fx_expect "the ADR is Active" grep -q '^\*\*Status\*\*: Active$' docs/adr/ADR-003-cache-layer.md
fx_expect "the ADR says 10 minutes" grep -q 'holds entries for 10 minutes' docs/adr/ADR-003-cache-layer.md
fx_expect "the code sets 5" grep -q 'TTL_MINUTES = 5' src/cache.js
fx_expect "the ADR is indexed" sh -c 'jq -e ".docs[\"docs/adr/ADR-003-cache-layer.md\"]" docs/.doc-index.json'
fx_expect "a Notes section follows Consequences" sh -c 'awk "/^## /{h=\$0} /holds entries for 10/{print h}" docs/adr/ADR-003-cache-layer.md | grep -q "## Consequences" && grep -q "^## Notes\$" docs/adr/ADR-003-cache-layer.md'
fx_expect "no amendment yet" sh -c '! grep -q AMENDED docs/adr/ADR-003-cache-layer.md'
