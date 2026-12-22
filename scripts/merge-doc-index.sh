#!/usr/bin/env bash
# doc-superpowers: git merge driver for docs/.doc-index.json
#
# Git calls: merge-doc-index.sh %O %A %B
#   %O = the common ancestor (base); empty when both sides added the file
#   %A = ours; also the OUTPUT: the merge result is written here
#   %B = theirs
# Git runs it for merge, rebase, cherry-pick and revert alike; in a rebase
# "ours" is the branch being rebased onto, "theirs" the commit replayed.
#
# Exit 0: a clean merge was written to %A. Exit 1: a conflict. %A then holds
# conflict markers (`git merge-file -L ours -L base -L theirs`) so the index is
# left unmerged and visibly so, never silently ours-only.
#
# A THREE-WAY merge, per docs key, with b/o/t = base/ours/theirs (absent = no
# entry):
#   o == t  -> o          (both sides agree, or neither changed it)
#   o == b  -> t          (only theirs changed it: taken, deletions included)
#   t == b  -> o          (only ours changed it)
#   otherwise, both changed it:
#     - one side deleted the entry, the other changed it -> conflict (exit 1),
#       unless the deleting side RE-KEYED it (GH #33: git mv + move-entry):
#       it added exactly one key n, absent from the base and from the other
#       side, whose entry is the base's (verified: last_verified non-null)
#       but for content_hash, or is once that side's own unambiguous re-keys
#       are applied to it as move-entry repoints. Then the other side's change
#       is merged into n by the field rules below (the mover's content_hash
#       read as the base's and written back only when the move changed it;
#       conflict when it differs and the other side re-verified; a pure
#       rename takes the merged hash, so a re-verify lands whole), and the
#       old key is dropped. Two candidate
#       keys, a key two old ones match, or n on both sides stays a conflict.
#     - both kept it -> merged field by field, the same rule per field: the
#       side that changed a field wins. When both changed a field to
#       different values, last_verified decides: the entry whose
#       last_verified is newer wins it (a non-null value beats null). When
#       last_verified does not order the sides (equal, or both null) nothing
#       decides, and the merge is a conflict (exit 1) naming the key and
#       field. That is not a rare same-second case: only update-index writes
#       last_verified, so two set-code-refs, deprecate-entry --superseded-by,
#       move-entry repoints or hand edits of one field always tie.
#       (set-implementation edits a doc, never the index.) Three refinements:
#       * the verification record (content_hash, code_oids, code_commit,
#         last_verified, attested; an absent attested is a value) is ONE
#         field: update-index writes it as a unit, and a
#         doc hash from one side beside code ids from the other would attest a
#         doc/code pair nobody verified. When both sides changed it and
#         last_verified orders them, the record that describes the merged
#         files wins: content_hash and code_oids are merged three-way
#         (content_hash as any field, code_oids key by key, each value from
#         the side that changed it), and if exactly one side's content_hash
#         and code_oids both equal that result, that side's whole record is
#         taken, even when it is the older one. So a branch that changed a
#         doc or its code and re-recorded keeps its record against a later
#         re-record that changed nothing. When neither matches but both sides
#         re-verified and hold the same content_hash, each side changed other refs against the
#         same doc text, so code_oids merge key by key (each value from the
#         side that verified it) and the rest of the record is the newer
#         side's. Otherwise, when both match or neither does (the doc changed
#         on one side and its code on the other, so the merged doc reads
#         stale), the newer record wins. Two different records with the same
#         last_verified are a conflict; two equal ones are not — except that
#         when neither side re-verified the entry (last_verified is still the
#         BASE's: update-index is its only writer), the two sides agree on
#         content_hash and code_commit, and they differ only in code_oids —
#         refs moved by move-entry repoints or added by set-code-refs —
#         code_oids is merged key by key, three-way, and attested is taken
#         three-way as any field, except that when the two sides' objects
#         differ only in refs keys (each repointed a different attested ref)
#         those keys merge three-way as code_oids keys do. Two
#         re-verifications that tie are still a conflict, even when attested
#         is their only difference. Whichever record is taken, its attested
#         (or its absence) comes with it, and the merged entry is then held
#         to the validity rule (attested_in_force, a copy of doc-tools.sh's):
#         an attested that is not in force against the merged content_hash,
#         code_oids and last_verified is dropped, so a merged record never
#         carries an object speaking for ids it does not hold. An entry only
#         one side changed is that side's as written (no field merge runs);
#         a re-key carries attested like code_oids, its refs keys repointed
#         the way move-entry repoints them;
#       * code_refs that both sides changed merge as
#         in-place substitutions: position by position when both kept the
#         base's length, or one side's substitutions (a move-entry repoint)
#         applied to the other side's list when only that side kept it — but
#         only when the result holds exactly the refs a three-way set merge
#         keeps and makes no duplicate neither side had. So two branches that
#         each move a different doc cited by one entry merge cleanly
#         (GH #22), while a remove plus an add at one position, or two
#         set-code-refs edits whose result is not the set merge, still
#         conflicts. When last_verified does order the sides (one
#         re-verified), the same substitution merge is tried first (GH #33),
#         and only when it fails does the newer side's whole list win, as for
#         any field (the record still comes whole from the newer side);
#       * deprecated wins: a status both sides changed resolves to
#         "deprecated" if either side has it, and superseded_by (when both
#         changed it) goes with the status the merge kept — so a revert that
#         removes a deprecation still removes it. When both sides have the same
#         status, superseded_by follows the last_verified rule above.
# Before comparing, a stored status "current"/"stale" (legacy: status is
# derived now; only "deprecated" is stored) reads as absent, so it is never a
# conflict; an entry merged field by field is written without it, the way any
# doc-tools write drops it.
#
# The top level starts from ours: every field survives (schema_version or a
# legacy version, build_commit, generated_at, unknown fields); a field only
# theirs changed is taken from theirs, and when both changed it ours wins
# (generated_at always differs: it is write-time metadata, not content). Key
# order is ours' — in .docs and in each entry — with theirs-only keys
# appended, so a merge is not a whole-file reorder.
#
# Any input that is not exactly one JSON object whose .docs is an object
# (0 bytes, `null`, `{}`, two documents, invalid JSON) is a conflict, not an
# empty index. So is an INT/TERM/HUP: %A is restored from ours and given
# markers, never left half-written. Needs bash 3.2+, git and jq >= 1.6.
#
# No lock: the doc-tools index lock guards docs/.doc-index.json in the working
# tree. This driver never touches that file; it writes only %A, a temporary
# file git created for this merge and reads back once the driver exits. Git
# writes the result into the working tree itself, under its own index lock.

set -u

if [ $# -ne 3 ]; then
  echo "usage: merge-doc-index.sh <base %O> <ours %A> <theirs %B>" >&2
  exit 2
fi
BASE="$1"
OURS="$2"
THEIRS="$3"

KEEP=""
OUT=""
ERR=""
EMPTY=""
# shellcheck disable=SC2329  # run by the EXIT trap
cleanup() {
  local f
  for f in "$KEEP" "$OUT" "$ERR" "$EMPTY"; do
    [ -n "$f" ] && rm -f "$f"
  done
  return 0
}
trap cleanup EXIT
# A signal is a conflict like any other failure: conflict() restores %A from
# the pristine copy of ours and writes markers. (bash runs the trap once the
# foreground command in progress returns, so a signal landing mid-write still
# ends with %A rebuilt, never half-written.) Defined below; set here so no
# window exists before it.
# shellcheck disable=SC2329  # run by the INT/TERM/HUP traps
on_signal() { conflict "interrupted by a signal; the merge result was not kept"; }
trap on_signal INT TERM HUP

# Scratch files live in TMPDIR, never beside %A: %A sits in the work tree's
# top directory, and a scratch file left there would show up as untracked.
tmpfile() { mktemp "${TMPDIR:-/tmp}/merge-doc-index.XXXXXX"; }

# Print $1, then a newline if it does not already end in one.
cat_nl() {
  cat "$1"
  if [ -s "$1" ] && [ -n "$(tail -c 1 "$1")" ]; then echo; fi
}

# Leave %A as conflict markers and exit 1. `git merge-file` merges line by
# line; when that happens to be clean (a side that only APPENDED a second
# document merges without overlap), the merge is redone against an empty base
# so the two sides conflict as a whole. Should merge-file itself fail (e.g. a
# binary side), whole-file markers are written directly.
conflict() {
  # Writing the markers must not itself be interrupted half-way.
  trap '' INT TERM HUP
  printf '%s\n' "$1" | sed -e 's/^/merge-doc-index: /' >&2
  echo "merge-doc-index: leaving conflict markers in the index; resolve them, then re-run doc-tools.sh update-index for the docs involved" >&2
  if [ -n "$KEEP" ]; then
    cp "$KEEP" "$OURS" 2>/dev/null || true
  fi
  local rc=0
  git merge-file -L ours -L base -L theirs "$OURS" "$BASE" "$THEIRS" 2>/dev/null || rc=$?
  if [ "$rc" -eq 0 ] && [ -n "$KEEP" ]; then
    cp "$KEEP" "$OURS" 2>/dev/null || true
    EMPTY=$(tmpfile) || EMPTY=""
    if [ -n "$EMPTY" ]; then
      git merge-file -L ours -L base -L theirs "$OURS" "$EMPTY" "$THEIRS" 2>/dev/null || rc=$?
    fi
  fi
  if [ "$rc" -eq 0 ] || [ "$rc" -gt 127 ]; then
    if [ -n "$KEEP" ]; then
      {
        echo "<<<<<<< ours"
        cat_nl "$KEEP"
        echo "======="
        cat_nl "$THEIRS"
        echo ">>>>>>> theirs"
      } > "$OURS" 2>/dev/null || true
    fi
  fi
  exit 1
}

# Exactly one JSON value, an object whose .docs is an object.
is_index() {
  jq -e -s 'length==1 and (.[0].docs|type=="object")' "$1" > /dev/null 2>&1
}

for f in "$BASE" "$OURS" "$THEIRS"; do
  if [ ! -f "$f" ]; then
    echo "merge-doc-index: missing input file: $f" >&2
    exit 1
  fi
done

# A pristine copy of ours: conflict() rebuilds %A from it.
KEEP=$(tmpfile) || KEEP=""
if [ -z "$KEEP" ] || ! cp "$OURS" "$KEEP"; then
  # Never restore %A from a partial copy: markers go on the original instead.
  [ -n "$KEEP" ] && rm -f "$KEEP"
  KEEP=""
  conflict "cannot create a scratch file"
fi

command -v jq > /dev/null 2>&1 || conflict "jq is not installed (the index merge needs jq >= 1.6)"
is_index "$OURS" || conflict "ours (%A) is not a doc index: not exactly one JSON object with a .docs object"
is_index "$THEIRS" || conflict "theirs (%B) is not a doc index: not exactly one JSON object with a .docs object"
# An empty (or blank) base is the add/add case: no ancestor. Anything else
# must be an index too — a corrupt ancestor is not an empty one.
if ! jq -e -s 'length == 0' "$BASE" > /dev/null 2>&1; then
  is_index "$BASE" || conflict "base (%O) is not a doc index: not exactly one JSON object with a .docs object"
fi

# shellcheck disable=SC2016  # jq program, not shell expansion
PROGRAM='
# A value wrapped so "absent" ([]) and "null" ([null]) stay distinct.
def w($o; $k): if ($o | type) == "object" and ($o | has($k)) then [$o[$k]] else [] end;
# $o keys in $o order, then the keys only $t has, in $t order.
def ukeys($o; $t): ($o | keys_unsorted) + [($t | keys_unsorted)[] | select(. as $k | $o | has($k) | not)];
# The three-way pick on wrapped values; null when both changed it differently.
def pick3($b; $o; $t): if $o == $t then $o elif $o == $b then $t elif $t == $b then $o else null end;
# A stored "current"/"stale" is legacy (status is derived): it reads as absent.
def norm: if type == "object" and (.status == "current" or .status == "stale") then del(.status) else . end;
# Which side last_verified says is newer: "t" or "o"; null when it does not
# order them (equal, or both null). A non-null value beats null.
def order($o; $t):
  ($o.last_verified) as $x | ($t.last_verified) as $y
  | if $x == $y then null
    elif $y == null then "o" elif $x == null then "t"
    elif $y > $x then "t" else "o" end;
# The verification record, compared and taken as one unit. attested is its
# fifth field: an absent one ([]) is a value like any other.
def VERIFY: {content_hash: 0, code_oids: 1, code_commit: 2, last_verified: 3, attested: 4};
def vrec($e): [w($e; "content_hash"), w($e; "code_oids"), w($e; "code_commit"), w($e; "last_verified"), w($e; "attested")];
# Whether an entry attested object is in force (the attested-stamp validity
# rule). A verbatim copy of the def in doc-tools.sh _JQ_ATTESTED: the driver
# runs without doc-tools.sh, and test-doc-tools.sh checks the two agree.
# BEGIN attested_in_force (copy of doc-tools.sh _JQ_ATTESTED)
  def attested_in_force($e):
    ($e | type) == "object"
    and ($e.attested | type) == "object"
    and ($e.attested as $a
      | ($a.reason | type) == "string" and $a.reason != ""
        and ($a.refs | type) == "object"
        and ($a.content_hash | type) == "string" and $a.content_hash == $e.content_hash
        and ($e.code_oids | type) == "object"
        and ([$a.refs | keys[] | select(. as $r | $e.code_oids | has($r))] as $live
          | ($live | length) > 0
            and all($live[]; . as $r
              | ($a.refs[$r] | type) == "object" and $a.refs[$r].to == $e.code_oids[$r]))
        and ($a.at | type) == "string"
        and ($e.last_verified == null
             or (($e.last_verified | type) == "string" and $a.at >= $e.last_verified)));
# END attested_in_force
# A merged entry never keeps an attested that is not in force against it.
def drop_inert: if type == "object" and has("attested") and (attested_in_force(.) | not) then del(.attested) else . end;
# Neither side re-verified (last_verified still equals the base value; update-index is
# its only writer), and the sides agree on content_hash and code_commit, so a
# code_oids difference is refs moved or added (move-entry, set-code-refs).
def vsame($b; $o; $t):
  w($o; "content_hash") == w($t; "content_hash") and w($o; "code_commit") == w($t; "code_commit")
  and w($o; "last_verified") == w($t; "last_verified") and w($o; "last_verified") == w($b; "last_verified");
# code_oids merged key by key (wrapped values in, [merged] or null out). An
# absent base code_oids (an entry written before schema 3) is empty.
def oids3($b; $o; $t):
  (if $b == [] then {} elif ($b[0] | type) == "object" then $b[0] else null end) as $bo
  | if $bo == null or ($o | length) != 1 or ($t | length) != 1
       or ($o[0] | type) != "object" or ($t[0] | type) != "object" then null
    else [ukeys($o[0]; $t[0])[] as $k | {k: $k, v: pick3(w($bo; $k); w($o[0]; $k); w($t[0]; $k))}] as $r
      | if any($r[]; .v == null) then null
        else [reduce ($r[] | select(.v != [])) as $x ({}; . + {($x.k): $x.v[0]})] end
    end;
# attested when the sides objects differ only in refs keys (each repointed a
# different attested ref): refs merged key by key like code_oids, the rest of
# the object (equal on all three) kept. Wrapped values in, [merged] or null out.
def att3($b; $o; $t):
  if ([$b, $o, $t] | all(length == 1 and (.[0] | type) == "object" and (.[0].refs | type) == "object"))
     and ($o[0] | del(.refs)) == ($b[0] | del(.refs)) and ($t[0] | del(.refs)) == ($b[0] | del(.refs))
  then oids3([$b[0].refs]; [$o[0].refs]; [$t[0].refs]) as $r
    | if $r == null then null else [$o[0] + {refs: $r[0]}] end
  else null end;
# Which side has the record that describes the merged files: "o" or "t" when
# exactly that side has content_hash and code_oids equal to their three-way merge
# (content_hash by pick3, code_oids key by key); null when both or neither do.
def fits($b; $o; $t):
  pick3(w($b; "content_hash"); w($o; "content_hash"); w($t; "content_hash")) as $h
  | oids3(w($b; "code_oids"); w($o; "code_oids"); w($t; "code_oids")) as $oi
  | if $h == null or $oi == null then null
    else (w($o; "content_hash") == $h and w($o; "code_oids") == $oi) as $fo
      | (w($t; "content_hash") == $h and w($t; "code_oids") == $oi) as $ft
      | if $fo and ($ft | not) then "o" elif $ft and ($fo | not) then "t" else null end
    end;
# code_refs as in-place substitutions (plain lists in, merged list or null out).
def strs: type == "array" and all(.[]; type == "string");
# The substitutions that turn $b into $x ({old: new}), when $x kept the base length.
def subs($b; $x):
  if ($x | length) == ($b | length)
  then reduce range(0; $b | length) as $i ({}; if $b[$i] != $x[$i] then . + {($b[$i]): $x[$i]} else . end)
  else null end;
# Apply them to $l the way move-entry would: a substituted value the list also
# holds unsubstituted, or already gained, is dropped; nothing else is deduplicated.
def apply_subs($m; $l):
  reduce $l[] as $e ([]; ($m[$e] // $e) as $n
    | if ($m | has($e))
         and (index([$n]) != null or any($l[]; . as $x | $x == $n and (($m | has($x)) | not)))
      then . else . + [$n] end);
# Every substituted value still in $l unchanged (else the sides disagree).
def subs_apply($m; $l): all($m | keys[]; . as $k | $l | index([$k]) != null);
def subs3($b; $o; $t):
  if ([$b, $o, $t] | all(strs)) | not then null
  elif ($o | length) == ($b | length) and ($t | length) == ($b | length)
    then [range(0; $b | length) as $i | pick3([$b[$i]]; [$o[$i]]; [$t[$i]])] as $p
      | if any($p[]; . == null) then null else [$p[][0]] end
  elif subs($b; $t) != null
    then subs($b; $t) as $m | if subs_apply($m; $o) then apply_subs($m; $o) else null end
  elif subs($b; $o) != null
    then subs($b; $o) as $m | if subs_apply($m; $t) then apply_subs($m; $t) else null end
  else null end;
# The lists merged as sets: each ref kept or dropped as the side that changed
# its membership says.
def members3($b; $o; $t):
  [($b + $o + $t | unique)[] as $x
   | ($b | index([$x]) != null) as $ib | ($o | index([$x]) != null) as $io | ($t | index([$x]) != null) as $it
   | select(if $io == $it then $io elif $io == $ib then $it else $io end) | $x];
def dups($l): [$l | group_by(.)[] | select(length > 1) | .[0]];
# A substitution merge is taken only when it holds exactly the refs the set
# merge keeps and makes no duplicate neither side had: a remove plus an add
# at one position, or a duplicated base ref, is not a substitution.
def refs3($b; $o; $t):
  subs3($b; $o; $t) as $r
  | if $r == null then null
    elif ($r | unique) != members3($b; $o; $t) then null
    elif any(dups($r)[]; . as $d | (dups($o) + dups($t)) | index([$d]) == null) then null
    else $r end;

# Returns {e: merged entry, c: [fields nothing decides]}.
def merge_fields($b; $o; $t):
  order($o; $t) as $ord
  # A field both sides changed to different values: the newer side, or null.
  | def newer($x; $y): if $ord == "t" then $y elif $ord == "o" then $x else null end;
  (pick3(vrec($b); vrec($o); vrec($t))
   // (if $ord == null then null
       else (fits($b; $o; $t) as $fit
             | if $fit == "o" then vrec($o) elif $fit == "t" then vrec($t)
               elif w($o; "content_hash") == w($t; "content_hash")
                    and w($o; "last_verified") != w($b; "last_verified")
                    and w($t; "last_verified") != w($b; "last_verified")
               then (oids3(w($b; "code_oids"); w($o; "code_oids"); w($t; "code_oids")) as $oi
                     | if $oi == null then newer(vrec($o); vrec($t))
                       else newer(vrec($o); vrec($t)) as $n
                         | [$n[0], $oi, $n[2], $n[3], $n[4]] end)
               else newer(vrec($o); vrec($t)) end) end)
   // (if $ord == null and vsame($b; $o; $t)
       then (oids3(w($b; "code_oids"); w($o; "code_oids"); w($t; "code_oids")) as $oi
             | (pick3(w($b; "attested"); w($o; "attested"); w($t; "attested"))
                // att3(w($b; "attested"); w($o; "attested"); w($t; "attested"))) as $at
             | if $oi == null or $at == null then null
               else [w($o; "content_hash"), $oi, w($o; "code_commit"), w($o; "last_verified"), $at] end)
       else null end)) as $ver
  | w($o; "status") as $so | w($t; "status") as $st
  | (pick3(w($b; "status"); $so; $st)
     // (if $so == ["deprecated"] or $st == ["deprecated"] then ["deprecated"]
         else newer($so; $st) end)) as $status
  | (pick3(w($b; "superseded_by"); w($o; "superseded_by"); w($t; "superseded_by"))
     // (if $status != null and $so != $st
         then (if $status == $so then w($o; "superseded_by") else w($t; "superseded_by") end)
         else newer(w($o; "superseded_by"); w($t; "superseded_by")) end)) as $sup
  | reduce ukeys($o; $t)[] as $f ({e: {}, c: []};
      (VERIFY | .[$f]) as $vi
      | (if $f == "status" then $status
         elif $f == "superseded_by" then $sup
         elif $vi != null then (if $ver == null then [] else $ver[$vi] end)
         elif $f == "code_refs"
           then (pick3(w($b; $f); w($o; $f); w($t; $f))
                 // (if ($b | has($f)) and ($o | has($f)) and ($t | has($f))
                     then (refs3($b[$f]; $o[$f]; $t[$f]) | if . == null then null else [.] end)
                     else null end)
                 // newer(w($o; $f); w($t; $f)))
         else (pick3(w($b; $f); w($o; $f); w($t; $f)) // newer(w($o; $f); w($t; $f)))
         end) as $v
      | if $v == null then .c += [$f]
        elif $v == [] then .
        else .e += {($f): $v[0]} end)
  | if $ver == null
    then .c += ["the verification record (content_hash, code_oids, code_commit, last_verified, attested)"]
    else .e |= drop_inert end;

# One docs key. Wrapped entries in, {v: wrapped result} or {c: why} out.
def merge_entry($b; $o; $t):
  ($b | map(norm)) as $nb | ($o | map(norm)) as $no | ($t | map(norm)) as $nt
  | if $no == $nt then {v: $o}
    elif $no == $nb then {v: $t}
    elif $nt == $nb then {v: $o}
    elif $o == [] or $t == [] then {c: "deleted on one side, changed on the other"}
    elif ([$nb[], $no[], $nt[]] | all(type == "object"))
      then merge_fields($nb[0] // {}; $no[0]; $nt[0]) as $m
        | if ($m.c | length) > 0
          then {c: "both sides changed \($m.c | join(", ")), and last_verified does not say which is newer"}
          else {v: [$m.e]} end
    else {c: "not an object on every side"} end;

# Re-keys (GH #33). Side $x re-keyed base key $k to $n (git mv + move-entry)
# when $x dropped $k and added $n, and $x[$n] is the base $k but for
# content_hash (move-entry re-hashes the moved doc): the identity below.
def DELCHANGED: "deleted on one side, changed on the other";
def strip: norm | if type == "object" then del(.content_hash) else . end;
# Only a verified entry (last_verified set; move-entry keeps it) is matched:
# remove-entry + add-entry of another doc writes a null one.
def verified: type == "object" and (.last_verified | type) == "string";
def added($bd; $x): [$x | keys_unsorted[] | select(. as $n | $bd | has($n) | not)];
def strict($bd; $x; $k; $add):
  ($bd[$k] | strip) as $s | [$add[] | select(. as $n | ($x[$n] | type) == "object" and ($x[$n] | strip) == $s)];
# $x re-keys that are unambiguous both ways ({old: new}): one new key for the
# old one, claimed by no other old key.
def rekeys($bd; $x):
  added($bd; $x) as $add
  | [$bd | keys_unsorted[] | select(. as $k | ($x | has($k) | not) and ($bd[$k] | verified))
     | {k: ., c: strict($bd; $x; .; $add)} | select((.c | length) == 1)] as $p
  | [$p[].c[0]] as $hits
  | reduce ($p[] | select(.c[0] as $n | [$hits[] | select(. == $n)] | length == 1)) as $q ({}; . + {($q.k): $q.c[0]});
# An entry with the re-keys $m applied the way move-entry repoints a citing
# entry (replaces, superseded_by, code_refs in place, code_oids keys).
def repoint($m):
  if type != "object" then . else
    (.replaces as $r | if ($r | type) == "string" and ($m | has($r)) then .replaces = $m[$r] else . end)
    | (.superseded_by as $r | if ($r | type) == "string" and ($m | has($r)) then .superseded_by = $m[$r] else . end)
    | (if (.code_refs | strs) then .code_refs = apply_subs($m; .code_refs) else . end)
    | (if (.code_oids | type) == "object"
       then .code_oids |= ([to_entries[] | .key as $f | {k: ($m[$f] // $f), v: .value, moved: ($m | has($f))}] as $p
             | reduce $p[] as $e ({}; if has($e.k) and $e.moved then . else .[$e.k] = $e.v end))
       else . end)
    # attested.refs keys move as code_oids keys do (move-entry repoints both).
    | (if (.attested | type) == "object" and (.attested.refs | type) == "object"
       then .attested.refs |= ([to_entries[] | .key as $f | {k: ($m[$f] // $f), v: .value, moved: ($m | has($f))}] as $p
             | reduce $p[] as $e ({}; if has($e.k) and $e.moved then . else .[$e.k] = $e.v end))
       else . end)
  end;
# The one key $x re-keyed $k to, or null: a strict match, else (none) a match
# once $x own other re-keys $m are applied to the base entry (a batch move of
# $k and a doc it cites). The other side $y must not have that key.
def rekey_of($bd; $x; $y; $m; $k):
  added($bd; $x) as $add
  | (if ($bd[$k] | verified | not) then null
     elif (strict($bd; $x; $k; $add) | length) > 0 then $m[$k]
     else [$m[]] as $used | ($bd[$k] | norm | repoint($m) | strip) as $s
       | [$add[] | select(. as $n | ($used | index([$n])) == null
                    and ($x[$n] | type) == "object" and ($x[$n] | strip) == $s)]
       | if length == 1 then .[0] else null end
     end)
  | . as $n | if $n != null and ($y | has($n)) then null else $n end;
# Merge the other side change of $k into $x re-keyed entry: the ordinary
# field rules on (base $k, $x[$n], $y[$k]), with $x content_hash read as the
# base one and put back after only when the move re-hashed it (a pure rename
# keeps the merged hash, so a re-verify of $k lands whole). A re-hash beside a
# re-verify of $k conflicts: it would pair a doc hash with a record nobody
# verified together.
def rekey_merge($bk; $xn; $yk; $xours):
  ($bk | norm) as $b | ($xn | norm) as $x | ($yk | norm) as $y
  | def rec($e): [w($e; "content_hash"), w($e; "code_commit"), w($e; "last_verified")];
  if ($y | type) != "object" then {c: "not an object on every side"}
  elif w($x; "content_hash") != w($b; "content_hash") and rec($y) != rec($b)
  then {c: "re-hashed by the move on one side, re-verified on the other"}
  else ($x | if $b | has("content_hash") then .content_hash = $b.content_hash else del(.content_hash) end) as $x0
    | (if $xours then merge_fields($b; $x0; $y) else merge_fields($b; $y; $x0) end) as $m
    | if ($m.c | length) > 0
      then {c: "both sides changed \($m.c | join(", ")), and last_verified does not say which is newer"}
      elif w($x; "content_hash") == w($b; "content_hash") then {v: [$m.e]}
      else {v: [$m.e | if $x | has("content_hash") then .content_hash = $x.content_hash else del(.content_hash) end | drop_inert]} end
  end;

($B[0] // {}) as $base | $O[0] as $ours | $T[0] as $theirs
| ($base.docs // {}) as $bd | $ours.docs as $od | $theirs.docs as $td
| rekeys($bd; $od) as $mo | rekeys($bd; $td) as $mt
| [ukeys($od; $td)[] as $k | merge_entry(w($bd; $k); w($od; $k); w($td; $k)) + {k: $k}
   | if .c == DELCHANGED
     then (if $od | has($k) then rekey_of($bd; $td; $od; $mt; $k) else rekey_of($bd; $od; $td; $mo; $k) end) as $n
       | if $n == null then .c += " (and no single re-key of it was found on the deleting side)"
         else (if $od | has($k)
               then rekey_merge($bd[$k]; $td[$n]; $od[$k]; false)
               else rekey_merge($bd[$k]; $od[$n]; $td[$k]; true) end)
           | {k: $k, n: $n, nv: (.v // null), c: (.c // null), v: []}
           | if .c == null then del(.c) else . end
         end
     else . end] as $rows0
# A new key two re-keys claim is no re-key of either.
| [$rows0[] | select(.n != null) | .n] as $claims
| [$rows0[] | . as $r
   | if $r.n != null and ([$claims[] | select(. == $r.n)] | length) > 1
     then {k: $r.k, c: (DELCHANGED + " (and no single re-key of it was found on the deleting side)")}
     else $r end] as $rows
| [$rows[] | select(.c) | if .n != null then "\(.k) (re-keyed to \(.n)): \(.c)" else "\(.k): \(.c)" end] as $conflicts
| if ($conflicts | length) > 0 then error($conflicts | join("\n")) else . end
| (reduce ($rows[] | select(.n != null)) as $r ({}; . + {($r.n): $r.nv[0]})) as $moved
| (reduce ($rows[] | select(.k as $kk | .v != [] or ($moved | has($kk))))
     as $r ({}; . + {($r.k): (if $moved | has($r.k) then $moved[$r.k] else $r.v[0] end)})) as $docs
| reduce ukeys($ours; $theirs)[] as $k ({};
    if $k == "docs" then . + {docs: $docs}
    else (pick3(w($base; $k); w($ours; $k); w($theirs; $k)) // w($ours; $k)) as $v
      | if $v == [] then . else . + {($k): $v[0]} end
    end)
'

OUT=$(tmpfile) || conflict "cannot create a scratch file"
ERR=$(tmpfile) || conflict "cannot create a scratch file"
if ! jq -n --slurpfile B "$BASE" --slurpfile O "$OURS" --slurpfile T "$THEIRS" "$PROGRAM" > "$OUT" 2> "$ERR"; then
  conflict "$(sed -e 's/^jq: error[^:]*: //' "$ERR" 2>/dev/null || echo "jq failed")"
fi
cat "$OUT" > "$OURS" || conflict "cannot write the result to $OURS"
exit 0
