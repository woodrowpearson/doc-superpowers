"""Read-only measurement of a consumer's doc-index history on origin/main (see 2026-12-08-doc-truth-handoff.md).

Usage: python3 -I 2026-12-08-doc-truth-measure.py <repo> <days> <out.json>
RECORD lists the doc types treated as point-in-time records; extend it for a consumer's own types.
"""
import json, re, subprocess, sys, collections

REPO, DAYS = sys.argv[1], int(sys.argv[2])
IDX = "docs/.doc-index.json"
RECORD = {"plan", "issue", "audit", "design-spec", "handoff", "report", "issue-report", "audit-report",
          "results", "research", "jumpoff-prompt", "implementation-plan", "delta", "record", "pitch"}
GROUP = lambda t: ("adr" if t == "adr" else "spec" if t in ("spec", "view-spec", "component-spec") else
                   "arch/workflow" if t in ("architecture", "workflows") else "record" if t in RECORD else "other-living")


def git(*a, inp=None):
    return subprocess.run(["git", "-C", REPO, *a], input=inp, capture_output=True, check=True).stdout


class Cat:
    def __init__(self):
        self.p = subprocess.Popen(["git", "-C", REPO, "cat-file", "--batch"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def get(self, spec):
        self.p.stdin.write(spec.encode() + b"\n"); self.p.stdin.flush()
        head = self.p.stdout.readline().split()
        if head[-1] == b"missing":
            return None, None
        data = self.p.stdout.read(int(head[2])); self.p.stdout.read(1)
        return head[0].decode(), data


cat = Cat()
check = subprocess.Popen(["git", "-C", REPO, "cat-file", "--batch-check"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)


def oid(commit, path):
    check.stdin.write(f"{commit}:{path}\n".encode()); check.stdin.flush()
    h = check.stdout.readline().split()
    return None if h[-1] == b"missing" else h[0].decode()


cache = {}


def index_at(commit):
    o, data = cat.get(f"{commit}:{IDX}")
    if o is None:
        return {}
    if o not in cache:
        try:
            cache[o] = json.loads(data).get("docs", {})
        except Exception:
            cache[o] = {}
        if len(cache) > 6:
            cache.pop(next(iter(cache)))
    return cache[o]


def covered(path, refs):
    return any(path == r.rstrip("/") or path.startswith(r.rstrip("/") + "/") or r in ("", ".", "./") for r in refs)


since = f"{DAYS}.days"
log = git("log", "--first-parent", f"--since={since}", "--format=%H %P", "origin/main", "--", IDX).decode().split("\n")
pairs = [l.split()[:2] for l in log if l.strip() and len(l.split()) >= 2]

cls = collections.Counter()           # (group, class)
batch_S = collections.Counter()       # S stamps by commit batch size bucket
per_commit = []
for c, p in pairs:
    old, new = index_at(p), index_at(c)
    if not new:
        continue
    changed = set(git("diff", "--name-only", "--no-renames", p, c).decode().split("\n")) - {""}
    stamps = []
    for k, e in new.items():
        o = old.get(k)
        if not o or e.get("last_verified") == o.get("last_verified") or not e.get("last_verified"):
            continue
        g = GROUP(e.get("doc_type") or "")
        if k in changed:
            kind = "E-doc-edited"
        else:
            refs = e.get("code_refs") or []
            oo = o.get("code_oids") or {}
            moved_before = any(oo.get(r) and oid(p, r) != oo.get(r) for r in refs)  # stale at parent
            moved_here = any(covered(f, [r]) for f in changed for r in refs)
            kind = ("S-stamp-on-stale" if moved_before else "S-stamp-same-commit-as-code" if moved_here
                    else "V-reverify-nothing-moved")
        stamps.append((g, kind))
    n = len(stamps)
    for g, kind in stamps:
        cls[(g, kind)] += 1
        if kind == "S-stamp-on-stale":
            batch_S["1" if n == 1 else "2-9" if n < 10 else "10-49" if n < 50 else "50+"] += 1
    per_commit.append((c[:10], n, sum(1 for _, k in stamps if k == "S-stamp-on-stale")))

# Coverage of code changed on main in the window, by current living entries.
head_idx = index_at("origin/main")
living_refs = [r for k, e in head_idx.items() if e.get("status") != "deprecated" and GROUP(e.get("doc_type") or "") != "record"
               for r in (e.get("code_refs") or [])]
ad_refs = [(k, e.get("code_refs") or []) for k, e in head_idx.items() if GROUP(e.get("doc_type") or "") in ("adr", "spec")
           and e.get("status") != "deprecated" and e.get("code_refs")]
raw = git("log", "--first-parent", f"--since={since}", "--name-only", "--format=@@%H %ct", "origin/main").decode()
commits = []
for block in raw.split("@@")[1:]:
    lines = [l for l in block.split("\n") if l.strip()]
    h, t = lines[0].split()
    commits.append((h, int(t), set(lines[1:])))
commits.reverse()
code_files = {f for _, _, fs in commits for f in fs
              if not f.startswith("docs/") and not f.endswith(".md") and not f.startswith(".work-items/") and f != IDX}
uncovered = {f for f in code_files if not covered(f, living_refs)}
top = collections.Counter(f.split("/")[0] for f in uncovered)

# Order: for each ADR/spec, commits touching its refs vs commits editing it.
order = collections.Counter()
W = 14 * 86400
for k, refs in ad_refs:
    edits = [t for _, t, fs in commits if k in fs]
    for h, t, fs in commits:
        if not any(covered(f, refs) for f in fs if f not in (IDX,) and not f.endswith(".md")):
            continue
        if k in fs:
            order["together"] += 1
        elif any(t - W <= e < t for e in edits):
            order["spec-led (edited <=14d before)"] += 1
        elif any(t < e <= t + W for e in edits):
            order["spec-trailed (edited <=14d after)"] += 1
        else:
            order["spec-not-edited (+/-14d)"] += 1

# Terminal docs: text status vs index status.
STATUS = re.compile(r"^\s*(?:[-*+>]\s+)*\*\*status(?::\*\*|\*\*\s*:)\s*[*_`\[(]*([a-z][\w-]*)", re.I | re.M)
FM = re.compile(r"\A---\n(.*?)\n---", re.S)
term_text = collections.Counter()
for k, e in head_idx.items():
    o, data = cat.get(f"origin/main:{k}")
    if data is None:
        continue
    text = data.decode("utf-8", "replace")
    s = None
    m = FM.match(text)
    if m:
        fm = re.search(r"^status:\s*[\"']?([A-Za-z][\w-]*)", m.group(1), re.M)
        s = fm.group(1).lower() if fm else None
    if not s:
        m2 = STATUS.search(text[:4000])
        s = m2.group(1).lower() if m2 else None
    hidden = e.get("status") == "deprecated" or e.get("superseded_by") or k.startswith("docs/archive/") or s in ("deprecated", "superseded", "archived")
    if s in ("superseded", "deprecated", "archived", "implemented", "closed", "fixed", "done", "resolved", "complete", "completed", "shipped", "rejected", "withdrawn", "obsolete", "retired"):
        term_text[(GROUP(e.get("doc_type") or ""), s, "hidden" if hidden else "SEARCHABLE")] += 1

OUT = sys.argv[3]
open(OUT, "w").write(json.dumps({
    "repo": REPO, "days": DAYS, "index_commits": len(pairs),
    "restamps_by_group_and_class": {f"{g} | {k}": v for (g, k), v in sorted(cls.items())},
    "stamp_on_stale_by_batch_size": dict(batch_S),
    "top_stamp_on_stale_commits": sorted(per_commit, key=lambda x: -x[2])[:8],
    "code_files_changed": len(code_files), "uncovered_by_any_living_doc": len(uncovered),
    "uncovered_top_dirs": top.most_common(10),
    "adr_spec_with_refs": len(ad_refs), "order_of_ops": dict(order),
    "index_entries": len(head_idx),
    "deprecated_in_index": sum(1 for e in head_idx.values() if e.get("status") == "deprecated"),
    "under_docs_archive": sum(1 for k in head_idx if k.startswith("docs/archive/")),
    "terminal_text_status": {f"{g} | {s} | {h}": v for (g, s, h), v in sorted(term_text.items())},
}, indent=1))
