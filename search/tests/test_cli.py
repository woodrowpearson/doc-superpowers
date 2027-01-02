"""The `doc-search` command line: exit codes, init, index, query, status and the known-answer eval.

The CLI is driven in-process through `main(argv)` with the working directory moved into a throwaway
repository. Local builds run on the tiny test model. The cloud write path is reached through the
`make_indexer` seam: stubs for the exit-code mapping, the real indexer over the fakes for one end-to-end run.
"""

from __future__ import annotations

import json
import os
import re
import threading
import time
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path

import pytest
from semble import SembleIndex

from doc_search import cli
from doc_search.cloud import CloudUnavailable
from doc_search.cloud.read import DegradedLeg
from doc_search.cloud.write import BaseRefError, CorpusRefused, IndexReport, LeaseHeld, LeaseLost
from doc_search.config import CONFIG_REL, DEFAULTS, INERT_LINE, load_config
from doc_search.encode_cache import encode_cache_path
from doc_search.engines import IndexPool, WorktreeIndexes
from doc_search.evaluate import EvalFileError, run_eval, score_ranking
from doc_search.progress import read_progress
from doc_search.transformer import TransformerSpec
from doc_search.types import Hit, SearchRequest
from conftest import CODE_PATH, SHIPPING_PATH, SPEC_PATH, seed
from fakes_transformer import fake_encoder, release_builds, wait_until

CLOUD = {"vertex": {"project": "p"}, "firestore": {"project": "p", "base_ref": "main"}}


@pytest.fixture
def warm_pool(repo, monkeypatch: pytest.MonkeyPatch) -> IndexPool:
    """The repository's indexes already built, and the one pool every verb of the test gets."""
    pool = IndexPool(load_config(repo.root, {}))
    assert isinstance(pool.get(repo.root, wait_s=60), WorktreeIndexes)
    monkeypatch.setattr("doc_search.server.IndexPool", lambda cfg, **kwargs: pool)  # kwargs: fallback=False
    return pool


def build_held_elsewhere(made, spec: TransformerSpec) -> tuple[IndexPool, WorktreeIndexes]:
    """A server's pool, standing in for another process: the static index built and saved, the transformer build held
    mid-encode with its progress published (the command line's fresh process reads it from the file)."""
    fake_encoder(spec).gate.clear()
    pool = IndexPool(load_config(made.root, {}))
    served = pool.get(made.root, wait_s=60)
    assert isinstance(served, WorktreeIndexes) and served.docs_fallback

    def published():
        view = read_progress(made.root)
        return view if view is not None and view.phase == "encoding" else None

    wait_until(published, "the held build to publish that it encodes")
    return pool, served


def cases_file(tmp_path: Path, *lines: object, name: str = "known.jsonl") -> Path:
    path = tmp_path / name
    path.write_text("\n".join(line if isinstance(line, str) else json.dumps(line) for line in lines) + "\n")
    return path


KNOWN = [
    {"query": "refund rounding half up", "expect": [SPEC_PATH], "kind": "paraphrase"},
    {"query": "SPEC-PAY-004", "expect": [SPEC_PATH], "kind": "identifier"},
    {"query": "shipping fee flat rate per order", "expect": [SHIPPING_PATH], "kind": "legacy"},
    {"query": "refund total rounded amounts", "expect": [CODE_PATH], "kind": "code"},
]


# --- exit codes and the inert contract -------------------------------------------------------------------


def test_exit_codes(git_repo, tiny_model: str, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, run) -> None:
    # usage: 3 (an unknown verb, no verb, an unknown option, a bad choice)
    assert run("bogus").code == 3
    assert run().code == 3
    assert run("status", "--nope").code == 3
    assert run("query", "x", "--scope", "everything").code == 3
    refused = run("bogus")
    assert refused.out == "" and refused.err.startswith("usage: doc-search") and "doc-search: " in refused.err

    # could not run: outside a git work tree
    plain = tmp_path / "plain"
    plain.mkdir()
    monkeypatch.chdir(plain)
    outside = run("status")
    assert outside.code == 2 and outside.out == ""
    assert outside.err.startswith("doc-search: not inside a git work tree") and outside.err.count("\n") == 1
    probe = run("status", "--format", "json")  # a JSON probe still gets JSON
    assert probe.code == 2 and probe.err == outside.err
    assert json.loads(probe.out) == {"enabled": False, "error": outside.err.strip()}

    # inert: every verb but init prints the one line and exits 0
    inert = git_repo()
    inert.write("docs/a.md", "# A\n")
    inert.commit("seed")
    monkeypatch.chdir(inert.root)
    for argv in (("status",), ("query", "a doc"), ("index",), ("index", "--cloud"), ("eval", "none.jsonl")):
        done = run(*argv)
        assert (done.code, done.out, done.err) == (0, INERT_LINE + "\n", ""), argv
    as_json = run("status", "--format", "json")
    assert as_json.code == 0 and json.loads(as_json.out)["enabled"] is False
    assert INERT_LINE == "doc-search: not enabled (no docs/search/config.json)"

    # invalid config: 2, one stderr line, nothing on stdout
    broken = git_repo()
    broken.write(CONFIG_REL, "{ not json")
    broken.commit("seed")
    monkeypatch.chdir(broken.root)
    for argv in (("status",), ("query", "a doc"), ("index",), ("eval", "none.jsonl")):
        done = run(*argv)
        assert done.code == 2 and done.out == "", argv
        assert done.err.startswith("doc-search: invalid config: ") and "malformed JSON" in done.err
        assert done.err.count("\n") == 1
    probe = run("status", "--format", "json")
    assert probe.code == 2 and probe.err.startswith("doc-search: invalid config: ")
    assert json.loads(probe.out) == {"enabled": False, "error": probe.err.strip()}

    bad_glob = git_repo()
    bad_glob.write(CONFIG_REL, json.dumps({"docs": {"model": tiny_model, "include": ["!"]}}))
    bad_glob.commit("seed")
    monkeypatch.chdir(bad_glob.root)
    done = run("status")
    assert done.code == 2 and done.err.startswith("doc-search: invalid config: docs.")


def test_serve_hands_the_launch_directory_to_the_server(repo, run, monkeypatch: pytest.MonkeyPatch) -> None:
    served: list[Path] = []
    monkeypatch.setattr("doc_search.server.serve", served.append)

    assert run("serve").code == 0
    assert served == [Path.cwd()]
    assert run("serve", "extra").code == 3


# --- init ------------------------------------------------------------------------------------------------


def test_init_writes_once(git_repo, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, run) -> None:
    fresh = git_repo()
    fresh.write("README.md", "# Hello\n")
    fresh.write("docs/guide.md", "# Guide\n")
    fresh.write("services/pay/NOTES.md", "# Notes\n")
    fresh.write("src/app.py", "x = 1\n")
    fresh.commit("seed")
    monkeypatch.chdir(fresh.root)

    done = run("init")

    assert done.code == 0 and done.err == ""
    written = (fresh.root / CONFIG_REL).read_text()
    # the defaults, nothing widened, without the three gate keys and search.terminal_statuses_by_type
    # (test_init_leaves_the_gate_keys_out)
    omitted = ("required", "requires", "security_floor")
    expected = {key: value for key, value in DEFAULTS.items() if key not in omitted}
    expected["search"] = {k: v for k, v in expected["search"].items() if k != "terminal_statuses_by_type"}
    assert written == json.dumps(expected, indent=2) + "\n"
    assert json.loads(written)["docs"]["include"] == ["docs/**/*.md", "*.md"]
    assert done.lines[-1] == "corpus: 3 files would be indexed"
    assert any(line.startswith("docs.include") and "docs/**/*.md" in line for line in done.lines)
    assert any(line.startswith("cloud") and "off" in line for line in done.lines)
    assert "docs.threads: auto" in done.lines
    assert len(done.lines) >= 6  # one line per choice

    (fresh.root / CONFIG_REL).write_text('{"search": {"default_limit": 3}}\n')  # an edit init must not touch
    again = run("init")

    assert again.code == 0 and again.err == ""
    assert again.out == "doc-search: docs/search/config.json exists; not changed\n"
    assert (fresh.root / CONFIG_REL).read_text() == '{"search": {"default_limit": 3}}\n'

    # from a subdirectory the file goes to the repository top
    sub = git_repo()
    sub.write("src/app.py", "x = 1\n")
    sub.commit("seed")
    monkeypatch.chdir(sub.root / "src")
    assert run("init").code == 0
    assert (sub.root / CONFIG_REL).is_file() and not (sub.root / "src" / "docs").exists()

    # the file it wrote enables doc-search with no further edit
    assert load_config(sub.root, {}) is not None

    outside = tmp_path / "plain"
    outside.mkdir()
    monkeypatch.chdir(outside)
    nowhere = run("init")
    assert nowhere.code == 2 and nowhere.err.startswith("doc-search: not inside a git work tree")


def test_init_leaves_the_gate_keys_out(git_repo, monkeypatch: pytest.MonkeyPatch, run) -> None:
    """A 3.9 plugin rejects `required` and `requires` as unknown keys, and a 3.18 one `security_floor`: a
    repository that never opted into the gate must not carry them just because a newer `init` wrote its config."""
    fresh = git_repo()
    fresh.write("README.md", "# Hello\n")
    fresh.commit("seed")
    monkeypatch.chdir(fresh.root)

    assert run("init").code == 0

    written = json.loads((fresh.root / CONFIG_REL).read_text())
    assert "required" not in written and "requires" not in written and "security_floor" not in written
    # an older plugin rejects it too, and absent the repository follows the default per-type lists
    assert "terminal_statuses_by_type" not in written["search"]
    cfg = load_config(fresh.root, {})
    assert cfg is not None
    assert cfg.required is False and cfg.requires is None and cfg.security_floor is False
    default_issue = DEFAULTS["search"]["terminal_statuses_by_type"]["issue"]
    assert cfg.search.terminal_statuses_by_type["issue"] == tuple(default_issue)


# --- query -----------------------------------------------------------------------------------------------


def test_query_text(repo, run) -> None:
    done = run("query", "refund rounding half up")

    assert done.code == 0 and done.err == ""
    assert done.out.startswith("doc-search · docs: semble ")
    assert f"[doc] {SPEC_PATH}:" in done.out
    assert f"[code] {CODE_PATH}:" in done.out
    assert len(done.out) <= 8000

    docs = run("query", "refund rounding", "--scope", "docs", "--limit", "3")
    assert f"[doc] {SPEC_PATH}" in docs.out and "[code]" not in docs.out

    code = run("query", "refund total", "--scope", "code")
    assert f"[code] {CODE_PATH}" in code.out and "[doc]" not in code.out

    filtered = run("query", "refund", "--doc-type", "spec", "--path-prefix", "docs/", "--scope", "docs")
    assert SPEC_PATH in filtered.out and SHIPPING_PATH not in filtered.out


def test_query_json_shape(repo, run) -> None:
    done = run("query", "refund rounding half up", "--format", "json", "--limit", "5")

    assert done.code == 0 and done.err == ""
    payload = json.loads(done.out)
    assert set(payload) == {"header", "hits"}
    assert set(payload["header"]) == {"docs_model", "code", "cloud", "notes", "truncated", "local_only", "code_cloud"}
    assert payload["header"]["notes"] == [] and payload["header"]["truncated"] is False
    assert payload["header"]["local_only"] == [] and payload["header"]["code_cloud"] is None
    assert payload["hits"], "the seeded docs answer this query"
    assert len(payload["hits"]) <= 5
    first = payload["hits"][0]
    assert set(first) == {
        "kind", "path", "start_line", "end_line", "snippet", "heading_path", "doc_type", "status", "links",
        "more_in_file", "legs",
    }  # fmt: skip
    assert {hit["path"] for hit in payload["hits"]} >= {SPEC_PATH, CODE_PATH}
    spec = next(hit for hit in payload["hits"] if hit["path"] == SPEC_PATH)
    assert spec["kind"] == "doc" and spec["status"] == "accepted" and isinstance(spec["heading_path"], list)


def test_query_refusals(repo, run, tmp_path: Path) -> None:
    empty = run("query", "   ")
    assert empty.code == 3 and empty.out == ""
    assert empty.err == "doc-search: invalid request: query is empty\n"

    foreign = tmp_path / "elsewhere"
    foreign.mkdir()
    elsewhere = run("query", "refund", "--worktree", str(foreign))
    assert elsewhere.code == 2 and "not a worktree of this repository" in elsewhere.err and elsewhere.out == ""

    other = repo.add_worktree("b", "branch-b")
    (other / "docs" / "discount.md").write_text("# Discount\n\nThe discount rate applies before the tax.\n")
    repo.git("add", "-A", cwd=other)
    repo.git("commit", "-q", "-m", "discount", cwd=other)
    there = run("query", "discount rate tax", "--scope", "docs", "--worktree", str(other))
    assert there.code == 0 and "docs/discount.md" in there.out


# --- index (local) ---------------------------------------------------------------------------------------


def test_index_local_builds(repo, run, semble_cache: Path) -> None:
    done = run("index")

    assert done.code == 0 and done.err == ""
    by_kind = {line.split(":")[0]: line for line in done.lines}
    assert set(by_kind) == {"docs", "code"}
    for kind, line in by_kind.items():
        match = re.fullmatch(rf"{kind}: (\d+) chunks, (\d+) files, (\d+\.\d+) s", line)
        assert match, line
        assert int(match[1]) >= 1 and int(match[2]) >= 1
    assert any(semble_cache.iterdir()), "the indexes were saved in semble's cache"

    again = run("index")  # a second run finds them in the cache
    assert again.code == 0 and {line.split(":")[0] for line in again.lines} == {"docs", "code"}


def test_index_with_code_off(git_repo, tiny_model: str, monkeypatch: pytest.MonkeyPatch, run) -> None:
    made = git_repo()
    seed(made, tiny_model, code={"enabled": False})
    monkeypatch.chdir(made.root)

    done = run("index")

    assert done.code == 0
    assert done.lines[0].startswith("docs: ") and done.lines[1].startswith("code: off")


def test_index_build_error_is_exit_2(repo, run, monkeypatch: pytest.MonkeyPatch) -> None:
    def boom(cls, *args, **kwargs):
        raise RuntimeError("no model for you")

    monkeypatch.setattr(SembleIndex, "from_path", classmethod(boom))

    done = run("index")

    assert done.code == 2
    assert "docs index failed" in done.err and "no model for you" in done.err
    assert "code index failed" in done.err


@pytest.mark.parametrize("verb", ["index", "query", "eval"])
def test_foreground_verbs_print_the_transformer_build_progress(
    tx_repo, spec: TransformerSpec, run, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, verb: str
) -> None:
    argv = {
        "index": ("index",),
        "query": ("query", "refund rounding"),
        "eval": ("eval", str(cases_file(tmp_path, KNOWN[0]))),
    }[verb]
    assert cli.PROGRESS_EVERY_S == 30.0
    monkeypatch.setattr(cli, "PROGRESS_EVERY_S", 0.05)
    encoder = fake_encoder(spec)
    encoder.gate.clear()  # the build holds mid-encode until a progress line has been printed
    encoding = threading.Event()
    printed = cli._print_progress

    def spy(line: str) -> None:
        printed(line)
        if "chunks encoded" in line:
            encoding.set()

    monkeypatch.setattr(cli, "_print_progress", spy)
    opener = threading.Thread(target=lambda: (encoding.wait(30), encoder.gate.set()), name="test-opener", daemon=True)
    opener.start()

    done = run(*argv)
    opener.join(5)

    assert done.code == 0, done
    # no static docs index saved (the command line builds none): the line says why it has no total
    assert (
        "doc-search: docs: transformer index building, 0 chunks encoded "
        "(total unknown until a static docs index is saved)"
    ) in done.err.splitlines()
    assert all(line.startswith("doc-search: docs: transformer index") for line in done.err.splitlines()), done.err
    assert [t.name for t in threading.enumerate() if t.name == "doc-search-progress"] == [], "stopped with the verb"


def test_foreground_progress_stops_when_the_verb_returns(
    tx_repo, spec: TransformerSpec, run, capsys, monkeypatch: pytest.MonkeyPatch
) -> None:
    """A build done before the first interval: the printer never printed, and it is gone when the verb returns."""
    monkeypatch.setattr(cli, "PROGRESS_EVERY_S", 0.02)
    started: list[str] = []
    real_start = threading.Thread.start

    def start(self: threading.Thread) -> None:
        started.append(self.name)
        real_start(self)

    monkeypatch.setattr(threading.Thread, "start", start)
    assert run("index").code == 0  # nothing held: the build is done in moments
    capsys.readouterr()

    assert "doc-search-progress" in started, "the printer ran for a transformer docs model"
    assert [t.name for t in threading.enumerate() if t.name == "doc-search-progress"] == [], "joined by the verb"
    time.sleep(0.2)  # many intervals pass: nothing prints
    assert capsys.readouterr().err == ""


# --- status ----------------------------------------------------------------------------------------------


class BuildSpy:
    """Counts every call that would build or load an index: `status` must make none."""

    def __init__(self, monkeypatch: pytest.MonkeyPatch) -> None:
        self.calls: list[str] = []
        for name in ("from_path", "load_from_disk"):
            real = getattr(SembleIndex, name)  # a bound classmethod

            def spy(cls, *args, _real=real, _name=name, **kwargs):
                self.calls.append(_name)
                return _real(*args, **kwargs)

            monkeypatch.setattr(SembleIndex, name, classmethod(spy))


def build_threads() -> list[str]:
    return [t.name for t in threading.enumerate() if t.name.startswith("doc-search-")]


def touch(path: Path) -> None:
    """Change a file the way an edit does: new content and an mtime that cannot equal the old one."""
    stat = path.stat()
    path.write_text(path.read_text() + "\nAn edit.\n")
    os.utime(path, ns=(stat.st_atime_ns, stat.st_mtime_ns + 2_000_000_000))


def test_status_text_and_json(repo, run, warm_pool: IndexPool) -> None:
    text = run("status")
    assert text.code == 0 and text.err == ""
    assert text.lines[0] == "doc-search status"
    assert "docs index: ready" in text.out and "code index: ready" in text.out
    assert text.lines[-2:] == ["docs cache: valid", "code cache: valid"]

    done = run("status", "--format", "json")
    payload = json.loads(done.out)

    assert done.code == 0
    assert payload["enabled"] is True and payload["ready"] is True
    assert payload["worktree"] == str(repo.root) and payload["config"] == str(repo.root / CONFIG_REL)
    assert payload["docs"]["state"] == "ready" and payload["docs"]["chunks"] >= 1
    assert payload["code"]["state"] == "ready" and payload["code"]["files"] >= 1
    assert payload["docs"]["error"] is None
    assert payload["cache"] == {"docs": "valid", "code": "valid", "docs_fallback": None}
    assert payload["docs"]["transformer"] is None and payload["encode_cache"] is None
    assert payload["corpus_files"] == 2
    assert payload["cloud"] is None
    assert isinstance(payload["semble"], str)


def test_status_in_memory_ready_counts_even_when_the_disk_is_stale(repo, run, warm_pool: IndexPool) -> None:
    touch(repo.root / SHIPPING_PATH)  # the pool holds the indexes it built; the saved ones no longer validate

    payload = json.loads(run("status", "--format", "json").out)

    assert payload["cache"]["docs"] == "stale"
    assert payload["docs"]["state"] == "ready" and payload["ready"] is True


def test_status_of_a_fresh_process_without_a_cache(repo, run, monkeypatch: pytest.MonkeyPatch) -> None:
    """Nothing saved: `absent`, not ready, and nothing built, loaded or started, so it answers at once."""
    spy = BuildSpy(monkeypatch)

    start = time.monotonic()
    text = run("status")
    as_json = run("status", "--format", "json")
    took = time.monotonic() - start

    assert took < 2.0, f"status took {took:.1f} s"
    assert text.code == 0 and "docs cache: absent" in text.lines and "code cache: absent" in text.lines
    assert "docs index: not loaded" in text.out and "building" not in text.out
    payload = json.loads(as_json.out)
    assert as_json.code == 0 and payload["enabled"] is True and payload["ready"] is False
    assert payload["cache"] == {"docs": "absent", "code": "absent", "docs_fallback": None}
    assert payload["docs"]["state"] == "unloaded" and payload["docs"]["chunks"] is None
    assert payload["corpus_files"] == 2
    assert spy.calls == [] and build_threads() == []


def test_status_after_index_is_valid_and_ready(repo, run, monkeypatch: pytest.MonkeyPatch) -> None:
    assert run("index").code == 0  # another process saved the indexes
    spy = BuildSpy(monkeypatch)

    text = run("status")
    payload = json.loads(run("status", "--format", "json").out)

    assert text.lines[-2:] == ["docs cache: valid", "code cache: valid"]
    assert payload["cache"] == {"docs": "valid", "code": "valid", "docs_fallback": None}
    assert payload["ready"] is True
    assert payload["docs"]["state"] == "unloaded", "ready from the disk: this process loaded nothing"
    assert spy.calls == [] and build_threads() == [], "valid is read from the cache, not by loading the index"


def test_status_after_a_change_is_stale(repo, run) -> None:
    assert run("index").code == 0

    touch(repo.root / SHIPPING_PATH)  # a doc edited since the indexes were saved
    payload = json.loads(run("status", "--format", "json").out)
    assert payload["cache"] == {"docs": "stale", "code": "valid", "docs_fallback": None}
    assert payload["ready"] is False
    assert run("status").lines[-2:] == ["docs cache: stale", "code cache: valid"]

    assert run("index").code == 0  # refreshing makes them valid again
    assert json.loads(run("status", "--format", "json").out)["ready"] is True

    repo.write("src/other.py", "def other():\n    return 1\n")  # a new code file
    payload = json.loads(run("status", "--format", "json").out)
    assert payload["cache"] == {"docs": "valid", "code": "stale", "docs_fallback": None} and payload["ready"] is False


def test_status_with_code_off(git_repo, tiny_model: str, monkeypatch: pytest.MonkeyPatch, run) -> None:
    made = git_repo()
    seed(made, tiny_model, code={"enabled": False})
    monkeypatch.chdir(made.root)
    before = json.loads(run("status", "--format", "json").out)
    assert before["cache"] == {"docs": "absent", "code": "off", "docs_fallback": None} and before["ready"] is False

    assert run("index").code == 0
    payload = json.loads(run("status", "--format", "json").out)

    assert payload["cache"] == {"docs": "valid", "code": "off", "docs_fallback": None}
    assert payload["code"]["state"] == "off"
    assert payload["ready"] is True
    assert run("status").lines[-2:] == ["docs cache: valid", "code cache: off"]


def test_status_static_config_has_no_transformer_members(repo, run, warm_pool: IndexPool) -> None:
    payload = json.loads(run("status", "--format", "json").out)

    assert payload["docs"]["transformer"] is None and payload["encode_cache"] is None
    assert payload["cache"]["docs_fallback"] is None
    text = run("status")
    assert "encode cache" not in text.out and "docs fallback cache" not in text.out


def test_status_transformer_before_anything_is_built(tx_repo, spec: TransformerSpec, run) -> None:
    text = run("status")
    payload = json.loads(run("status", "--format", "json").out)

    assert text.code == 0 and text.err == ""
    assert text.lines[-3:] == ["docs cache: absent", "docs fallback cache: absent", "code cache: absent"]
    assert "docs model: transformer:test-tiny (" in text.out
    assert f"encode cache: {encode_cache_path(spec)} (empty)" in text.lines
    assert payload["docs"]["transformer"] == {"model": spec.model_path, "progress": None}
    assert payload["docs"]["model"] == "transformer:test-tiny" and payload["docs"]["state"] == "unloaded"
    assert payload["encode_cache"] == {"path": str(encode_cache_path(spec)), "bytes": None}
    assert payload["cache"] == {"docs": "absent", "code": "absent", "docs_fallback": "absent"}
    assert payload["ready"] is False


def test_status_with_a_transformer_builds_and_loads_nothing(
    tx_repo, spec: TransformerSpec, run, monkeypatch: pytest.MonkeyPatch
) -> None:
    """The probe makes no encoder (no model load), no build and no thread, before a build and after one saved."""
    from doc_search import transformer

    for when in ("nothing saved", "a transformer index saved"):
        if when == "a transformer index saved":
            assert run("index").code == 0  # another process built and saved it
            release_builds()  # its threads are done
            transformer._reset_encoders()  # a new process
        spy = BuildSpy(monkeypatch)  # a fresh count (a second spy wraps the first: harmless)
        text = run("status")
        as_json = run("status", "--format", "json")
        assert text.code == 0 and as_json.code == 0, when
        assert spy.calls == [], f"{when}: status built or loaded an index"
        assert build_threads() == [], f"{when}: status started a build"
        assert transformer._encoders == {}, f"{when}: status made an encoder"
        payload = json.loads(as_json.out)
        assert payload["docs"]["state"] == "unloaded"
        if when == "a transformer index saved":
            assert payload["cache"]["docs"] == "valid" and "docs cache: valid" in text.lines


def test_status_reads_the_build_another_process_publishes(tx_repo, spec: TransformerSpec, run) -> None:
    pool, served = build_held_elsewhere(tx_repo, spec)
    chunks = len(served.docs.chunks)

    text = run("status")
    payload = json.loads(run("status", "--format", "json").out)

    # the text: the tool's, then the caches (the transformer's and the static fallback's), then the other process's line
    progress = f"docs: transformer index building, 0 / {chunks} chunks encoded"
    assert text.code == 0 and text.err == ""
    assert text.lines[-4:] == ["docs cache: absent", "docs fallback cache: valid", "code cache: valid", progress]
    assert "docs index: not loaded (status does not load it; a search of this worktree does)" in text.lines

    # the JSON: the same facts as members
    assert payload["docs"]["transformer"]["model"] == spec.model_path
    shown = payload["docs"]["transformer"]["progress"]
    assert shown["phase"] == "encoding" and shown["total"] == chunks and shown["done"] == 0
    assert shown["pid"] == os.getpid() and set(shown) == set(pool.progress(tx_repo.root).as_dict())
    assert payload["encode_cache"]["path"] == str(encode_cache_path(spec))
    assert isinstance(payload["encode_cache"]["bytes"], int)
    assert payload["cache"] == {"docs": "absent", "code": "valid", "docs_fallback": "valid"}
    assert payload["ready"] is True, "the static index is valid on disk, so a search answers"
    assert payload["docs"]["state"] == "unloaded" and payload["docs"]["error"] is None


def test_status_in_a_process_that_builds_names_the_build_once(tx_repo, spec: TransformerSpec, run, monkeypatch) -> None:
    """The pool holds the build itself: the tool's text has its line, and the file it publishes is not read twice."""
    pool, served = build_held_elsewhere(tx_repo, spec)
    monkeypatch.setattr("doc_search.server.IndexPool", lambda cfg, **kwargs: pool)

    text = run("status")
    payload = json.loads(run("status", "--format", "json").out)

    line = f"docs: transformer index building, 0 / {len(served.docs.chunks)} chunks encoded"
    assert text.lines.count(line) == 1
    assert "docs index: ready (semble's static index, while the transformer index builds)" in text.lines
    assert payload["docs"]["transformer"]["progress"]["phase"] == "encoding"
    assert payload["docs"]["state"] == "ready"


class SlowCloudLeg:
    """A cloud leg whose `status_lines` hangs for up to 10 s (until `gate` is set), as a stamp read can."""

    def __init__(self) -> None:
        self.gate = threading.Event()

    def hits(self, *args, **kwargs):  # pragma: no cover - status never searches
        raise AssertionError("status must not search the cloud")

    def status_lines(self, worktree: Path) -> list[str]:
        self.gate.wait(10)
        return ["cloud: late"]


@pytest.mark.parametrize("fmt", ["text", "json"])
def test_status_bounds_the_cloud_lines(git_repo, tiny_model: str, monkeypatch: pytest.MonkeyPatch, run, fmt) -> None:
    made = git_repo()
    seed(made, tiny_model, cloud=CLOUD)
    monkeypatch.chdir(made.root)
    leg = SlowCloudLeg()
    monkeypatch.setattr("doc_search.server.build_cloud_legs", lambda cfg, top, corpus_for=None: (leg, None))
    try:
        start = time.monotonic()
        done = run("status", "--format", fmt)
        took = time.monotonic() - start
    finally:
        leg.gate.set()

    assert took < 4.0, f"status took {took:.1f} s"
    assert done.code == 0
    line = "cloud: status unavailable (timed out after 3 s)"
    if fmt == "text":
        assert line in done.lines and "cloud: late" not in done.out
    else:
        payload = json.loads(done.out)
        assert payload["cloud"] == {"configured": True, "lines": [line]}
        assert payload["ready"] is False
        assert payload["cache"] == {"docs": "absent", "code": "absent", "docs_fallback": None}


class LinesLeg:
    def __init__(self, *lines: str) -> None:
        self.lines = list(lines)

    def hits(self, *args, **kwargs):  # pragma: no cover - status never searches
        raise AssertionError("status must not search the cloud")

    def status_lines(self, worktree: Path) -> list[str]:
        return list(self.lines)


def test_status_json_lists_the_code_cloud_lines_after_the_docs_ones(
    git_repo, tiny_model: str, monkeypatch: pytest.MonkeyPatch, run
) -> None:
    made = git_repo()
    seed(made, tiny_model, cloud={**CLOUD, "code": {}})
    monkeypatch.chdir(made.root)
    docs, code = LinesLeg("cloud: docs"), LinesLeg("cloud code: code")
    monkeypatch.setattr("doc_search.server.build_cloud_legs", lambda cfg, top, corpus_for=None: (docs, code))
    payload = json.loads(run("status", "--format", "json").out)
    assert payload["cloud"] == {"configured": True, "lines": ["cloud: docs", "cloud code: code"]}

    monkeypatch.setattr("doc_search.server.build_cloud_legs", lambda cfg, top, corpus_for=None: (None, code))
    payload = json.loads(run("status", "--format", "json").out)
    assert payload["cloud"] == {"configured": True, "lines": ["cloud code: code"]}


# --- index --cloud: the exit-code mapping ----------------------------------------------------------------


@dataclass
class StubIndexer:
    report: IndexReport | None = None
    raises: BaseException | None = None
    calls: list[tuple] = field(default_factory=list)

    def run(self, mode, allow_off_base=False, force=False):
        self.calls.append((mode, allow_off_base, force))
        if self.raises is not None:
            raise self.raises
        return self.report or IndexReport(mode)


@pytest.fixture
def stub(monkeypatch: pytest.MonkeyPatch):
    holder = StubIndexer()
    monkeypatch.setattr(cli, "make_indexer", lambda cfg, top: holder)
    return holder


def test_cloud_index_passes_the_flags_through(repo, run, stub: StubIndexer) -> None:
    assert run("index", "--cloud").code == 0
    assert run("index", "--cloud", "--catch-up").code == 0
    assert run("index", "--cloud", "--full", "--allow-off-base").code == 0
    assert run("index", "--cloud", "--prune-orphans", "--force").code == 0
    assert run("index", "--cloud", "--full", "--allow-off-base", "--force").code == 0

    assert stub.calls == [
        ("catch-up", False, False),
        ("catch-up", False, False),
        ("full", True, False),
        ("prune-orphans", False, True),
        ("full", True, True),
    ]


def test_index_does_not_see_the_cloud_url(git_repo, tiny_model: str, monkeypatch: pytest.MonkeyPatch, run) -> None:
    # the address is for searching: the writer goes to Google, in the config's own time limits
    made = git_repo()
    seed(made, tiny_model, cloud={**CLOUD, "timeout_s": 7, "code": {"timeout_s": 3}})
    monkeypatch.chdir(made.root)
    monkeypatch.setenv("DOC_SEARCH_CLOUD_URL", "http://127.0.0.1:9/")
    monkeypatch.setattr("doc_search.cloud.read.HttpsCorpus", lambda *args: pytest.fail("a leg for the address"))
    written = []

    def indexer(cfg, top, corpus=None):
        written.append(cfg.cloud)
        return StubIndexer()

    monkeypatch.setattr(cli, "make_indexer", indexer)

    assert run("index", "--cloud").code == 0

    assert len(written) == 2, "docs and code"
    for cloud in written:
        assert (cloud.url, cloud.timeout_s, cloud.code.timeout_s) == (None, 7, 3)


def test_cloud_index_flags_need_cloud_and_exclude_each_other(repo, run, stub: StubIndexer) -> None:
    for argv in (
        ("index", "--full"),
        ("index", "--catch-up"),
        ("index", "--prune-orphans"),
        ("index", "--allow-off-base"),
        ("index", "--force"),
        ("index", "--cloud", "--full", "--catch-up"),
        ("index", "--cloud", "--full", "--prune-orphans"),
    ):
        assert run(*argv).code == 3, argv
    assert stub.calls == []


BOTH = {"cloud": {**CLOUD, "code": {}}}


@dataclass
class CorpusStub:
    """One indexer per corpus name, made by the `make_indexer` seam; `made` records who was asked for."""

    by_name: dict[str, StubIndexer] = field(default_factory=dict)
    made: list[str] = field(default_factory=list)

    def __call__(self, cfg, top, corpus=None):
        name = corpus.name if corpus is not None else "docs"
        self.made.append(name)
        return self.by_name.setdefault(name, StubIndexer())


@pytest.fixture
def both(repo, tiny_model: str, monkeypatch: pytest.MonkeyPatch):
    repo.write(CONFIG_REL, json.dumps({"docs": {"model": tiny_model}, "code": {"model": tiny_model}, **BOTH}))
    repo.commit("both corpora")
    stubs = CorpusStub()
    monkeypatch.setattr(cli, "make_indexer", stubs)
    return stubs


def _held() -> LeaseHeld:
    return LeaseHeld("host-a:1", datetime(2026, 1, 1, tzinfo=timezone.utc))


def test_cloud_index_runs_docs_then_code(both: CorpusStub, run) -> None:
    both.by_name["docs"] = StubIndexer(IndexReport("full", files_written=2, stamped=True, stamp="a" * 40))
    both.by_name["code"] = StubIndexer(IndexReport("full", files_written=5, stamped=True, stamp="b" * 40))

    done = run("index", "--cloud", "--full")

    assert done.code == 0 and done.err == ""
    lines = done.out.splitlines()
    assert all(line.startswith(("docs: ", "code: ")) for line in lines)
    assert lines.index("docs: mode: full") < lines.index("code: mode: full")
    assert "docs: files: 2 written, 0 skipped, 0 deleted" in lines and "code: stamped: yes (" + "b" * 40 + ")" in lines
    assert both.made == ["docs", "code"]


def test_cloud_index_corpus_code_only(both: CorpusStub, run) -> None:
    done = run("index", "--cloud", "--corpus", "code")

    assert done.code == 0 and done.err == ""
    assert done.out.startswith("mode: catch-up\n")  # no prefix: one corpus run
    assert both.made == ["code"]


def test_cloud_index_corpus_docs_only(both: CorpusStub, run) -> None:
    done = run("index", "--cloud", "--corpus", "docs")

    assert done.code == 0 and done.out.startswith("mode: catch-up\n")
    assert both.made == ["docs"]


def test_cloud_index_code_alone_when_docs_is_off(repo, tiny_model: str, monkeypatch, run) -> None:
    cloud = {**CLOUD, "docs": False, "code": {}}
    repo.write(CONFIG_REL, json.dumps({"docs": {"model": tiny_model}, "code": {"model": tiny_model}, "cloud": cloud}))
    repo.commit("code only")
    stubs = CorpusStub()
    monkeypatch.setattr(cli, "make_indexer", stubs)

    done = run("index", "--cloud")

    assert done.code == 0 and done.out.startswith("mode: catch-up\n")
    assert stubs.made == ["code"]


def test_cloud_index_exit_is_the_worst(both: CorpusStub, run) -> None:
    both.by_name["code"] = StubIndexer(IndexReport("full", files_failed={"a.py": "boom"}))

    done = run("index", "--cloud")

    assert done.code == 1
    assert "code: failed: a.py: boom" in done.out.splitlines()


def test_cloud_index_error_lines_end_with_the_corpus(both: CorpusStub, run) -> None:
    both.by_name["docs"] = StubIndexer(raises=BaseRefError("HEAD is not on main"))
    both.by_name["code"] = StubIndexer(raises=RuntimeError("quota"))

    done = run("index", "--cloud")

    assert done.code == 2
    err = done.err.splitlines()
    assert err[0] == "doc-search: HEAD is not on main (docs)"
    assert err[1].startswith("doc-search: index failed: ") and err[1].endswith(" (code)")


def test_cloud_index_lease_refusal_never_outranks_a_failure(both: CorpusStub, run) -> None:
    both.by_name["docs"] = StubIndexer(IndexReport("full", files_failed={"a.md": "boom"}))
    both.by_name["code"] = StubIndexer(raises=_held())

    done = run("index", "--cloud")

    assert done.code == 1
    assert re.search(r"^doc-search: the corpus lease is held by .* \(code\)$", done.err, re.M)


def test_cloud_index_only_lease_refusals_exit_2(both: CorpusStub, run) -> None:
    both.by_name["code"] = StubIndexer(raises=_held())

    done = run("index", "--cloud")

    assert done.code == 2 and done.out.startswith("docs: mode: catch-up")
    assert re.search(r"^doc-search: the corpus lease is held by .* \(code\)$", done.err, re.M)


def test_cloud_index_a_docs_failure_beside_a_code_lease_refusal(both: CorpusStub, run) -> None:
    """Both exit 2, so the exit alone cannot tell them apart: a driver reads every `doc-search:` line, and only a
    run whose every such line is a lease line is "another host is writing"."""
    both.by_name["docs"] = StubIndexer(raises=BaseRefError("HEAD is not on main"))
    both.by_name["code"] = StubIndexer(raises=_held())

    done = run("index", "--cloud")

    assert done.code == 2 and done.out == ""
    err = done.err.splitlines()
    assert len(err) == 2 and all(line.startswith("doc-search: ") for line in err)
    assert err[0] == "doc-search: HEAD is not on main (docs)"
    assert re.fullmatch(r"doc-search: the corpus lease is held by .* \(code\)", err[1])


def test_cloud_index_corpus_needs_cloud(repo, stub: StubIndexer, run) -> None:
    assert run("index", "--corpus", "code").code == 3
    assert stub.calls == []


def test_cloud_index_corpus_code_unconfigured(repo, tiny_model: str, monkeypatch, run, stub: StubIndexer) -> None:
    repo.write(CONFIG_REL, json.dumps({"docs": {"model": tiny_model}, "code": {"model": tiny_model}, "cloud": CLOUD}))
    repo.commit("docs only")

    done = run("index", "--cloud", "--corpus", "code")

    assert (done.code, done.out) == (2, "")
    assert done.err == "doc-search: cloud code is not configured (set cloud.code)\n"
    assert stub.calls == []


def test_cloud_index_corpus_code_with_the_cloud_turned_off(
    repo, tiny_model: str, monkeypatch, run, stub: StubIndexer
) -> None:
    config = {"docs": {"model": tiny_model}, "code": {"model": tiny_model}, **BOTH}
    repo.write(CONFIG_REL, json.dumps(config))
    repo.commit("both corpora")
    monkeypatch.setenv("DOC_SEARCH_CLOUD", "0")

    done = run("index", "--cloud", "--corpus", "code")

    assert (done.code, done.out) == (2, "")
    assert done.err == "doc-search: cloud code is not configured (set cloud.code; DOC_SEARCH_CLOUD=0 disables it)\n"
    assert stub.calls == []


def test_cloud_index_pre_320_config_is_todays_output(repo, tiny_model: str, run, stub: StubIndexer) -> None:
    """Recorded from the code before the code corpus existed: a driver greps `^stamped: yes` and the lease line."""
    repo.write(CONFIG_REL, json.dumps({"docs": {"model": tiny_model}, "code": {"model": tiny_model}, "cloud": CLOUD}))
    repo.commit("pre-3.21 cloud config")
    stub.report = IndexReport(
        "full",
        files_written=4,
        files_skipped=7,
        files_deleted=1,
        chunks_written=19,
        orphans_removed=2,
        stamped=True,
        stamp="0123456789abcdef0123456789abcdef01234567",
        notes=["corpus was empty"],
    )
    written = run("index", "--cloud", "--full")
    stub.report = IndexReport("catch-up", stamped=False, notes=["corpus is at HEAD"])
    noop = run("index", "--cloud")
    stub.raises = _held()
    refused = run("index", "--cloud")

    assert (written.out, written.err, written.code) == (
        "mode: full\nfiles: 4 written, 7 skipped, 1 deleted\nchunks written: 19\n"
        "orphans: 2 removed, 0 pending\nstamped: yes (0123456789abcdef0123456789abcdef01234567)\n"
        "note: corpus was empty\n",
        "",
        0,
    )
    assert (noop.out, noop.err, noop.code) == (
        "mode: catch-up\nfiles: 0 written, 0 skipped, 0 deleted\nchunks written: 0\n"
        "orphans: 0 removed, 0 pending\nstamped: no\nnote: corpus is at HEAD\n",
        "",
        0,
    )
    assert (refused.out, refused.err, refused.code) == (
        "",
        "doc-search: the corpus lease is held by host-a:1 until 2026-01-01T00:00:00+00:00\n",
        2,
    )


def test_cloud_index_report(repo, run, stub: StubIndexer) -> None:
    stub.report = IndexReport(
        "full",
        files_written=4,
        files_skipped=7,
        files_deleted=1,
        chunks_written=19,
        orphans_removed=2,
        stamped=True,
        stamp="0123456789abcdef0123456789abcdef01234567",
        notes=["corpus was empty"],
    )

    done = run("index", "--cloud", "--full")

    assert done.code == 0 and done.err == ""
    assert "mode: full" in done.out
    assert "files: 4 written, 7 skipped, 1 deleted" in done.out
    assert "chunks written: 19" in done.out
    assert "orphans: 2 removed, 0 pending" in done.out
    assert "stamped: yes (0123456789abcdef0123456789abcdef01234567)" in done.out
    assert "note: corpus was empty" in done.out

    stub.report = IndexReport("catch-up", notes=["corpus is at HEAD"])
    noop = run("index", "--cloud")
    assert noop.code == 0 and "stamped: no" in noop.out and "note: corpus is at HEAD" in noop.out


def test_cloud_index_findings_are_exit_1(repo, run, stub: StubIndexer) -> None:
    stub.report = IndexReport("full", files_written=1, files_failed={"docs/a.md": "ValueError: boom"})
    failed = run("index", "--cloud", "--full")
    assert failed.code == 1 and "failed: docs/a.md: ValueError: boom" in failed.out and "stamped: no" in failed.out

    stub.report = IndexReport("full", orphans_pending=31, orphans_sample=["x/a.md", "x/b.md"])
    pending = run("index", "--cloud", "--full")
    assert pending.code == 1
    assert "orphans: 0 removed, 31 pending" in pending.out and "x/a.md, x/b.md" in pending.out


def test_cloud_index_could_not_run_is_exit_2(repo, run, stub: StubIndexer) -> None:
    held = LeaseHeld("other:9", None)
    for error, needle in (
        (BaseRefError("HEAD (abc1234) is not main"), "is not main"),
        (held, "other:9"),
        (CorpusRefused("corpus belongs to another repository"), "another repository"),
        (CloudUnavailable("no credentials"), "no credentials"),
        (RuntimeError("PermissionDenied: 403"), "PermissionDenied"),
    ):
        stub.raises = error
        done = run("index", "--cloud")
        assert done.code == 2, error
        assert done.err.startswith("doc-search: ") and needle in done.err and done.err.count("\n") == 1
        assert "Traceback" not in done.err

    stub.raises = LeaseLost("b:2", IndexReport("full", files_written=3))
    lost = run("index", "--cloud", "--full")
    assert lost.code == 2
    assert "files: 3 written" in lost.out, "what the run had done is still reported"
    assert "b:2" in lost.err and lost.err.count("\n") == 1


def test_cloud_index_without_a_cloud_object_is_exit_2(repo, run) -> None:
    done = run("index", "--cloud")

    assert done.code == 2 and done.out == ""
    assert done.err.startswith("doc-search: ") and "cloud is not configured" in done.err


def test_cloud_index_end_to_end_over_the_fakes(git_repo, tiny_model: str, monkeypatch, run) -> None:
    pytest.importorskip("google.genai")
    pytest.importorskip("google.cloud.firestore")
    from fakes import FakeFirestore, FakeGenai

    from doc_search.cloud.vertex import VertexEmbedder
    from doc_search.cloud.write import CloudIndexer

    made = git_repo()
    seed(made, tiny_model, cloud=CLOUD)
    monkeypatch.chdir(made.root)
    fs, genai = FakeFirestore(), FakeGenai()

    def fake_indexer(cfg, top):
        embedder = VertexEmbedder(cfg.cloud, client=genai, sleep=lambda _: None)
        return CloudIndexer(cfg, top, embedder, client=fs, holder="a:1")

    monkeypatch.setattr(cli, "make_indexer", fake_indexer)

    done = run("index", "--cloud", "--full")

    assert done.code == 0, done
    head = made.git("rev-parse", "HEAD").strip()
    assert "mode: full" in done.out and f"stamped: yes ({head})" in done.out
    assert {d["path"] for d in fs.collection("doc_chunks").docs.values()} >= {SPEC_PATH, SHIPPING_PATH}
    assert fs.collection("corpus_meta").docs["index"]["built_from_commit"] == head

    again = run("index", "--cloud")
    assert again.code == 0 and "corpus is at HEAD" in again.out


# --- eval ------------------------------------------------------------------------------------------------


def test_score_ranking() -> None:
    assert score_ranking(["a", "b", "c"], ["a"], 3) == (1.0, 1.0)
    assert score_ranking(["a", "b", "c"], ["c"], 3) == (1.0, pytest.approx(1 / 3))
    assert score_ranking(["a", "b", "c"], ["c"], 2) == (0.0, 0.0)  # beyond k does not count
    assert score_ranking(["x", "a", "b"], ["a", "b", "z"], 3) == (pytest.approx(2 / 3), 0.5)
    assert score_ranking(["a", "a", "b"], ["b"], 3) == (1.0, pytest.approx(1 / 3))  # no dedupe here: callers do it
    assert score_ranking([], ["a"], 10) == (0.0, 0.0)
    assert score_ranking(["a"], ["a", "a"], 10) == (1.0, 1.0)  # a repeated expectation counts once


LEG_ROW = re.compile(
    r"^(?P<leg>docs|code|cloud|all|semble-single)\s+recall@(?P<k>\d+) (?P<recall>\d\.\d+)\s+MRR (?P<mrr>\d\.\d+)"
)
DECISION = re.compile(r"^semble-single within 0\.02 of joined \(recall@k and MRR\): (yes|no)$")


def rows(out: str) -> dict[str, tuple[float, float]]:
    found = {}
    for line in out.splitlines():
        if match := LEG_ROW.match(line):
            found[match["leg"]] = (float(match["recall"]), float(match["mrr"]))
    return found


def test_eval_legs_and_decision_line(repo, run, tmp_path: Path) -> None:
    path = cases_file(tmp_path, *KNOWN)

    done = run("eval", str(path), "--k", "10")

    assert done.code == 0 and done.err == ""
    scored = rows(done.out)
    assert list(scored) == ["docs", "code", "all", "semble-single"], "no cloud leg when cloud is off"
    for recall, mrr in scored.values():
        assert 0.0 <= mrr <= recall <= 1.0
    # two docs and one code file: everything is within the top 10 of its own scope, and only there
    assert scored["docs"][0] == pytest.approx(0.75)  # all but the code case
    assert scored["code"][0] == pytest.approx(0.25)  # the code case alone
    assert scored["all"][0] == pytest.approx(1.0)
    assert scored["semble-single"][0] == pytest.approx(1.0)
    assert done.lines[0].startswith("doc-search eval") and "4 queries" in done.lines[0] and "k=10" in done.lines[0]
    assert DECISION.match(done.lines[-1]), done.lines[-1]
    assert done.lines[-1].endswith("yes"), "both joined and single answer every case here"

    # per-kind breakdown under each leg
    for kind in ("paraphrase", "identifier", "legacy", "code"):
        assert sum(1 for line in done.lines if re.match(rf"\s+{kind}\s+\(1\)\s+recall@10 ", line)) == 4, kind


OLD_PATH = "docs/old-gateway.md"
OLD = "---\nstatus: deprecated\n---\n# Legacy gateway\n\nThe legacy gateway was retired after the migration.\n"
SUPERSEDED_PATH = "docs/older-gateway.md"
SUPERSEDED = "---\nstatus: superseded\n---\n# Older gateway\n\nThe older gateway notes of 2025.\n"


def test_eval_scores_terminal_docs_on_the_docs_and_joined_legs(repo, run, tmp_path: Path) -> None:
    """semble-single cannot filter on status, so the docs and all legs do not either: the comparison is fair."""
    repo.write(OLD_PATH, OLD)
    repo.write(SUPERSEDED_PATH, SUPERSEDED)
    repo.commit("a deprecated doc and a superseded one")
    path = cases_file(
        tmp_path,
        {"query": "legacy gateway retired migration", "expect": [OLD_PATH]},
        {"query": "older gateway notes", "expect": [SUPERSEDED_PATH]},
    )

    done = run("eval", str(path), "--k", "10")

    assert done.code == 0
    assert "(terminal docs included)" in done.lines[0], done.lines[0]
    scored = rows(done.out)
    assert scored["docs"][0] == 1.0, "a deprecated and a superseded doc are found by the docs leg"
    assert scored["all"][0] == 1.0
    assert scored["semble-single"][0] == 1.0
    # an ordinary search still hides them: only the eval widens the allowed set
    hidden = run("query", "legacy gateway retired migration", "--scope", "docs")
    assert OLD_PATH not in hidden.out and SUPERSEDED_PATH not in hidden.out


def test_run_eval_asks_for_terminal_docs_and_the_cloud_alone_is_allowed_them(repo, tmp_path: Path) -> None:
    repo.write(OLD_PATH, OLD)
    repo.commit("a deprecated doc")
    _, info, pool, corpus_for, searcher = eval_parts(repo)
    cloud = StubCloud([OLD_PATH, SPEC_PATH])
    asked: list[SearchRequest] = []
    real = searcher.search
    searcher.search = lambda req, worktree: asked.append(req) or real(req, worktree)  # type: ignore[method-assign]
    path = cases_file(tmp_path, {"query": "legacy gateway", "expect": [OLD_PATH]})

    report = run_eval(searcher, pool, path, 10, info.top, cloud=cloud, corpus_for=corpus_for)

    by_scope = {req.scope: req.include_terminal for req in asked}
    assert by_scope == {"docs": True, "code": False, "all": True}
    assert report.recall("docs") == 1.0 and report.recall("all") == 1.0
    assert report.recall("cloud") == 1.0, "the cloud leg alone is allowed the deprecated doc"
    assert cloud.asked == [("legacy gateway", 3, 30)], "its allowed set holds all three docs, the deprecated one too"
    assert "(terminal docs included)" in report.render().splitlines()[0]


def test_eval_identifier_ranks_first(repo, run, tmp_path: Path) -> None:
    path = cases_file(tmp_path, {"query": "SPEC-PAY-004", "expect": [SPEC_PATH]})

    done = run("eval", str(path))

    assert rows(done.out)["docs"] == (1.0, 1.0), "the ident leg puts the named spec first"
    assert not any(re.match(r"\s+\w+\s+\(\d+\)", line) for line in done.lines), "no kinds, no breakdown"


def test_eval_reports_only_the_legs_that_ran(repo, run, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    # code off: the code leg and the single index (nothing to join) are skipped, with the reason; the rest run
    made = repo
    made.write(CONFIG_REL, json.dumps({**json.loads((made.root / CONFIG_REL).read_text()), "code": {"enabled": False}}))
    made.commit("code off")
    done = run("eval", str(cases_file(tmp_path, KNOWN[0])))

    assert done.code == 0
    assert re.search(r"^code\s+skipped: ", done.out, re.M) and re.search(r"^semble-single\s+skipped: ", done.out, re.M)
    assert list(rows(done.out)) == ["docs", "all"]
    assert done.lines[-1] == "semble-single within 0.02 of joined (recall@k and MRR): no"


def test_eval_skips_the_legs_that_cannot_answer(repo, run, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """Every index fails to build: no leg is scored 0, each says why, and the decision is no."""

    def boom(cls, *args, **kwargs):
        raise RuntimeError("no model for you")

    monkeypatch.setattr(SembleIndex, "from_path", classmethod(boom))
    path = cases_file(tmp_path, KNOWN[0])

    done = run("eval", str(path))

    assert done.code == 0
    assert rows(done.out) == {}
    for leg in ("docs", "code", "all", "semble-single"):
        assert re.search(rf"^{leg}\s+skipped: .*(no model for you|index failed)", done.out, re.M), (leg, done.out)
    assert done.lines[-1] == "semble-single within 0.02 of joined (recall@k and MRR): no"

    unchecked = run("eval", str(path), "--min-recall", "0.5")
    assert unchecked.code == 2 and "`all` leg did not run" in unchecked.err


def test_eval_skips_the_single_index_for_a_transformer_model(
    tx_repo, spec: TransformerSpec, run, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """One index over docs and code would encode the code with the transformer: the leg says so, and builds nothing."""
    built: list[tuple[str, ...]] = []
    real = SembleIndex.from_path.__func__

    def from_path(cls, path, *args, **kwargs):
        built.append(tuple(c.name for c in kwargs.get("content", ())))
        return real(cls, path, *args, **kwargs)

    monkeypatch.setattr(SembleIndex, "from_path", classmethod(from_path))

    done = run("eval", str(cases_file(tmp_path, KNOWN[0])))

    assert done.code == 0, done
    reason = "docs.model is a transformer model: the single index would encode the code with it"
    assert re.search(rf"^semble-single\s+skipped: {re.escape(reason)}$", done.out, re.M), done.out
    assert ("DOCS", "CODE") not in built and ("DOCS",) in built
    assert set(rows(done.out)) == {"docs", "code", "all"}
    assert done.lines[-1] == "semble-single within 0.02 of joined (recall@k and MRR): no"


def test_eval_decision_rule(repo, tmp_path: Path) -> None:
    """`yes` unless the single index is worse than the joined one by more than 0.02 on recall or MRR."""
    from doc_search.evaluate import EvalReport, LegResult, Score

    def report(all_: tuple[float, float], single: tuple[float, float]) -> EvalReport:
        legs = [
            LegResult("all", Score(10, *all_), {}, []),
            LegResult("semble-single", Score(10, *single), {}, []),
        ]
        return EvalReport("q.jsonl", 10, 10, legs)

    assert report((0.9, 0.8), (0.9, 0.8)).decision() is True
    assert report((0.9, 0.8), (0.885, 0.785)).decision() is True
    assert report((0.9, 0.8), (0.87, 0.8)).decision() is False  # recall 0.03 short
    assert report((0.9, 0.8), (0.9, 0.77)).decision() is False  # MRR 0.03 short
    assert report((0.9, 0.8), (0.99, 0.95)).decision() is True  # better is within
    skipped = EvalReport(
        "q.jsonl",
        10,
        10,
        [LegResult("all", Score(10, 0.9, 0.8), {}, []), LegResult("semble-single", None, {}, [], skipped="off")],
    )
    assert skipped.decision() is False
    assert report((0.9, 0.8), (0.9, 0.8)).decision_line() == (
        "semble-single within 0.02 of joined (recall@k and MRR): yes"
    )


def test_eval_malformed_line_exit_3(repo, run, tmp_path: Path) -> None:
    for bad, why in (
        ("{ not json", "not valid JSON"),
        ('["a list"]', "object"),
        (json.dumps({"query": "q"}), "expect"),
        (json.dumps({"query": "q", "expect": []}), "expect"),
        (json.dumps({"query": "q", "expect": "docs/a.md"}), "expect"),
        (json.dumps({"query": "q", "expect": [3]}), "expect"),
        (json.dumps({"query": "  ", "expect": ["a.md"]}), "query"),
        (json.dumps({"expect": ["a.md"]}), "query"),
        (json.dumps({"query": "q", "expect": ["a.md"], "kind": 3}), "kind"),
    ):
        path = cases_file(tmp_path, KNOWN[0], "", bad, KNOWN[1], name="bad.jsonl")  # the bad one is on line 3

        done = run("eval", str(path))

        assert done.code == 3, bad
        assert done.out == ""
        assert done.err.startswith("doc-search: eval: ") and "line 3" in done.err and why in done.err, done.err
        assert "bad.jsonl" in done.err and done.err.count("\n") == 1

    nothing = cases_file(tmp_path, "", "", name="empty.jsonl")
    assert run("eval", str(nothing)).code == 3

    binary = tmp_path / "binary.jsonl"
    binary.write_bytes(b'{"query": "q", "expect": ["a.md"]}\n\xff\xfe\n')
    garbage = run("eval", str(binary))
    assert garbage.code == 3 and "binary.jsonl" in garbage.err and "UTF-8" in garbage.err

    missing = run("eval", str(tmp_path / "missing.jsonl"))
    assert missing.code == 2 and missing.err.startswith("doc-search: eval: cannot read ")

    assert run("eval", str(cases_file(tmp_path, KNOWN[0])), "--k", "0").code == 3
    assert run("eval", str(cases_file(tmp_path, KNOWN[0])), "--k", "51").code == 3
    assert run("eval", str(cases_file(tmp_path, KNOWN[0])), "--min-recall", "1.5").code == 3


def test_eval_file_error_names_the_line(tmp_path: Path) -> None:
    path = cases_file(tmp_path, KNOWN[0], "{", name="q.jsonl")

    with pytest.raises(EvalFileError) as caught:
        run_eval(None, None, path, 10, tmp_path)  # type: ignore[arg-type]  # parsed before anything is touched

    assert caught.value.line == 2 and "line 2" in str(caught.value)


def test_eval_min_recall_exit_1(repo, run, tmp_path: Path) -> None:
    hard = cases_file(tmp_path, {"query": "refund rounding", "expect": ["docs/not-there.md"]}, name="hard.jsonl")

    below = run("eval", str(hard), "--min-recall", "0.5")

    assert below.code == 1
    assert DECISION.match(below.lines[-1]), "the report is printed in full, decision line last"
    assert "below --min-recall" in below.err and below.err.count("\n") == 1

    easy = cases_file(tmp_path, KNOWN[0], KNOWN[2], name="easy.jsonl")
    assert run("eval", str(easy), "--min-recall", "1.0").code == 0
    assert run("eval", str(easy)).code == 0, "without --min-recall a low score is still exit 0"


# --- eval: the cloud leg -----------------------------------------------------------------------------------


class StubCloud:
    """A cloud leg that answers from a fixed list of paths (one chunk each, repeats allowed)."""

    def __init__(self, paths: list[str], note: str | None = None, *, leak: bool = False) -> None:
        self.paths, self.note, self.leak = paths, note, leak
        self.asked: list[tuple[str, int, int]] = []

    def hits(self, query, allowed, worktree, limit, doc_types=()):
        self.asked.append((query, len(allowed), limit))
        found = [Hit("doc", p, 1, 3, "text", legs=("cloud",)) for p in self.paths if self.leak or p in allowed]
        return found[:limit], self.note

    def status_lines(self, worktree):
        return ["cloud: stub"]


def eval_parts(repo, cloud=None, wait_s=60):
    """What `run_eval` takes, built the way the CLI builds it."""
    from doc_search.config import load_config
    from doc_search.corpus import Corpus
    from doc_search.docindex import DocIndex
    from doc_search.repo import RepoInfo
    from doc_search.searcher import Searcher

    cfg = load_config(repo.root, {})
    info = RepoInfo.from_cwd(repo.root)
    pool = IndexPool(cfg)
    corpora: dict[Path, Corpus] = {}

    def corpus_for(worktree: Path) -> Corpus:
        return corpora.setdefault(worktree, Corpus(worktree, cfg, DocIndex(worktree)))

    return cfg, info, pool, corpus_for, Searcher(cfg, info, pool, corpus_for, cloud=cloud, wait_s=wait_s)


def test_run_eval_scores_the_cloud_leg_alone(repo, tmp_path: Path) -> None:
    # six chunks in the cloud's answer: four of one file, one outside the corpus, then the spec
    cloud = StubCloud([SHIPPING_PATH] * 4 + ["docs/other.md", SPEC_PATH], leak=True)
    _, info, pool, corpus_for, searcher = eval_parts(repo, cloud)
    path = cases_file(tmp_path, {"query": "anything", "expect": [SPEC_PATH], "kind": "k"})

    report = run_eval(searcher, pool, path, 2, info.top, cloud=cloud, corpus_for=corpus_for)

    assert [leg.name for leg in report.legs] == ["docs", "code", "cloud", "all", "semble-single"]
    leg = next(leg for leg in report.legs if leg.name == "cloud")
    # asked for k x 3 = 6 chunks, collapsed per file, outside-the-corpus dropped: [shipping, spec]
    assert leg.overall.recall == 1.0 and leg.overall.mrr == 0.5
    assert leg.by_kind["k"].queries == 1
    assert ("anything", 2, 6) in cloud.asked, "asked directly with the allowed set and limit k x 3"


def test_run_eval_waits_for_the_builds_whatever_the_searcher_waits(repo, tmp_path: Path) -> None:
    """A cold pool and a searcher that would answer `index building` at once: the legs are still scored."""
    _, info, pool, _, searcher = eval_parts(repo, wait_s=0)
    path = cases_file(tmp_path, KNOWN[0])

    report = run_eval(searcher, pool, path, 10, info.top)

    assert all(leg.skipped is None for leg in report.legs), [(leg.name, leg.skipped) for leg in report.legs]
    assert report.recall("docs") == 1.0 and report.recall("all") == 1.0


def test_run_eval_single_leg_is_one_index_asked_for_three_times_k(repo, tmp_path: Path, monkeypatch) -> None:
    from types import SimpleNamespace

    asked: list[dict] = []
    built: list[dict] = []

    class OneIndex:
        def search(self, query, top_k=10, **kw):
            asked.append({"query": query, "top_k": top_k, **kw})
            chunks = ["a.md", "a.md", "a.md", "b.py", "a.md", "c.md", "c.md", "d.md"]  # chunk-level, repeats
            return [SimpleNamespace(chunk=SimpleNamespace(file_path=p)) for p in chunks[:top_k]]

    real = SembleIndex.from_path.__func__

    def from_path(cls, path, **kwargs):
        if [c.name for c in kwargs["content"]] != ["DOCS", "CODE"]:
            return real(cls, path, **kwargs)  # the pool's own indexes are real
        built.append({"path": path, **kwargs})
        return OneIndex()

    monkeypatch.setattr(SembleIndex, "from_path", classmethod(from_path))
    monkeypatch.setattr("doc_search.evaluate.save_index_to_cache", lambda index, path: None)
    cfg, info, pool, _, searcher = eval_parts(repo)
    path = cases_file(tmp_path, {"query": "q", "expect": ["c.md"]}, {"query": "q2", "expect": ["d.md"]})

    report = run_eval(searcher, pool, path, 2, info.top)

    single = next(leg for leg in report.legs if leg.name == "semble-single")
    assert [(b["path"], [c.name for c in b["content"]], b["model_path"]) for b in built] == [
        (str(info.top), ["DOCS", "CODE"], cfg.docs.model)
    ]
    assert [a["top_k"] for a in asked] == [6, 6]
    # collapsed per file in rank order: a.md, b.py, c.md: c.md is third, beyond k = 2
    assert single.overall.recall == 0.0 and single.overall.mrr == 0.0
    report = run_eval(searcher, pool, path, 3, info.top)
    single = next(leg for leg in report.legs if leg.name == "semble-single")
    assert [a["top_k"] for a in asked][-2:] == [9, 9]
    assert single.overall.recall == 0.5 and single.overall.mrr == pytest.approx(1 / 6), (  # c.md third; d.md is fourth
        "c.md is the third file of the first query, d.md the fourth of the second"
    )


class ScriptedCloud:
    """A cloud leg that answers each call from a script: an exception to raise, or (paths, note)."""

    def __init__(self, *script) -> None:
        self.script = list(script)

    def hits(self, query, allowed, worktree, limit, doc_types=()):
        step = self.script.pop(0)
        if isinstance(step, BaseException):
            raise step
        paths, note = step
        return [Hit("doc", p, 1, 3, "text", legs=("cloud",)) for p in paths], note

    def status_lines(self, worktree):
        return []


def test_cloud_leg_that_answers_no_query_is_skipped_not_scored_zero(repo, tmp_path: Path) -> None:
    _, info, pool, corpus_for, searcher = eval_parts(repo)  # the searcher has no cloud: only the leg alone asks it
    path = cases_file(tmp_path, KNOWN[0], KNOWN[2])
    no_stamp = "cloud skipped: no corpus stamp (corpus_meta/index)"
    for cloud, reason in (
        (ScriptedCloud(RuntimeError("boom"), RuntimeError("later")), "cloud leg failed (RuntimeError: boom)"),
        (DegradedLeg("no credentials"), "cloud failed: no credentials"),
        (ScriptedCloud(([], no_stamp), ([], no_stamp)), no_stamp),
    ):
        report = run_eval(searcher, pool, path, 10, info.top, cloud=cloud, corpus_for=corpus_for)

        leg = report.leg("cloud")
        assert leg.overall is None and leg.skipped == reason, reason
        assert re.search(rf"^cloud\s+skipped: {re.escape(reason)}$", report.render(), re.M)
        assert report.leg("all").overall is not None, "the other legs are scored as usual"


def test_cloud_leg_that_fails_some_queries_is_scored_with_a_note(repo, tmp_path: Path) -> None:
    _, info, pool, corpus_for, searcher = eval_parts(repo)
    path = cases_file(tmp_path, KNOWN[0], KNOWN[2])
    cloud = ScriptedCloud(RuntimeError("boom"), ([SHIPPING_PATH], None))

    report = run_eval(searcher, pool, path, 10, info.top, cloud=cloud, corpus_for=corpus_for)

    leg = report.leg("cloud")
    assert leg.skipped is None and (leg.overall.recall, leg.overall.mrr) == (0.5, 0.5)
    assert leg.notes == ["cloud leg failed (RuntimeError: boom)"]

    nothing = ScriptedCloud(([], None), ([], None))  # an empty answer with no note is an answer
    empty = run_eval(searcher, pool, path, 10, info.top, cloud=nothing, corpus_for=corpus_for).leg("cloud")
    assert empty.skipped is None and (empty.overall.recall, empty.overall.mrr) == (0.0, 0.0)


def test_eval_cloud_leg_that_cannot_answer_through_the_cli(git_repo, tiny_model: str, tmp_path, monkeypatch, run):
    made = git_repo()
    seed(made, tiny_model, cloud=CLOUD)
    monkeypatch.chdir(made.root)
    monkeypatch.setattr(
        "doc_search.server.build_cloud_legs", lambda cfg, top, corpus_for=None: (DegradedLeg("no creds"), None)
    )

    done = run("eval", str(cases_file(tmp_path, KNOWN[0], KNOWN[2])))

    assert done.code == 0
    assert re.search(r"^cloud\s+skipped: cloud failed: no creds$", done.out, re.M)
    assert list(rows(done.out)) == ["docs", "code", "all", "semble-single"]


def test_eval_cloud_leg_through_the_cli(git_repo, tiny_model: str, tmp_path: Path, monkeypatch, run) -> None:
    made = git_repo()
    seed(made, tiny_model, cloud=CLOUD)
    monkeypatch.chdir(made.root)
    cloud = StubCloud([SHIPPING_PATH], note="cloud failed: no credentials")
    monkeypatch.setattr("doc_search.server.build_cloud_legs", lambda cfg, top, corpus_for=None: (cloud, None))

    done = run("eval", str(cases_file(tmp_path, KNOWN[0], KNOWN[2])))

    assert done.code == 0
    scored = rows(done.out)
    assert list(scored) == ["docs", "code", "cloud", "all", "semble-single"]
    assert scored["cloud"][0] == pytest.approx(0.5)  # only the shipping case
    assert "note: cloud failed: no credentials (docs, cloud, all)" in done.lines, "one note, naming the legs"

    query = run("query", "shipping fee flat rate", "--scope", "docs", "--format", "json")
    assert json.loads(query.out)["header"]["cloud"] == "gemini-embedding-001"

    off = run("status", "--format", "json")
    assert json.loads(off.out)["cloud"] == {"configured": True, "lines": ["cloud: stub"]}
    assert build_threads() == [], "status starts no build"


def test_nothing_is_left_building(repo, run, tmp_path: Path) -> None:
    """The verbs that build return with their build threads finished (`status` builds nothing)."""
    for argv in (("index",), ("query", "refund"), ("eval", str(cases_file(tmp_path, KNOWN[0])))):
        assert run(*argv).code == 0
    assert build_threads() == []


class StubCodeCloud:
    """A code cloud leg that answers from a fixed list of paths and records what it was asked."""

    def __init__(self, paths: list[str]) -> None:
        self.paths = paths
        self.asked: list[tuple[str, set[str], int]] = []

    def hits(self, query, allowed, worktree, limit, doc_types=()):
        self.asked.append((query, set(allowed), limit))
        return [Hit("code", p, 1, 3, "text", legs=("cloud",)) for p in self.paths][:limit], None

    def status_lines(self, worktree):
        return ["cloud code: stub"]


def test_eval_reports_cloud_code_leg(repo, tmp_path: Path) -> None:
    code_cloud = StubCodeCloud([CODE_PATH])
    _, info, pool, corpus_for, searcher = eval_parts(repo)
    path = cases_file(tmp_path, {"query": "anything", "expect": [CODE_PATH], "kind": "k"})

    report = run_eval(searcher, pool, path, 2, info.top, code_cloud=code_cloud, corpus_for=corpus_for)

    assert [leg.name for leg in report.legs] == ["docs", "code", "cloud-code", "all", "semble-single"]
    leg = report.leg("cloud-code")
    assert (leg.overall.recall, leg.overall.mrr) == (1.0, 1.0)
    query, allowed, limit = code_cloud.asked[0]
    assert limit == 2 * 3, "k x SINGLE_FETCH chunks"
    assert CODE_PATH in allowed and SHIPPING_PATH not in allowed, "the code index's files minus the docs corpus's"


def test_eval_without_code_cloud_has_no_leg(repo, tmp_path: Path) -> None:
    _, info, pool, corpus_for, searcher = eval_parts(repo)
    path = cases_file(tmp_path, {"query": "anything", "expect": [CODE_PATH]})

    report = run_eval(searcher, pool, path, 2, info.top, corpus_for=corpus_for)

    assert "cloud-code" not in [leg.name for leg in report.legs]


def test_eval_code_leg_is_fused_when_on(repo, tmp_path: Path) -> None:
    from doc_search.config import load_config
    from doc_search.corpus import Corpus
    from doc_search.docindex import DocIndex
    from doc_search.repo import RepoInfo
    from doc_search.searcher import Searcher

    cfg = load_config(repo.root, {})
    info = RepoInfo.from_cwd(repo.root)
    pool = IndexPool(cfg)
    corpus = Corpus(info.top, cfg, DocIndex(info.top))
    code_cloud = StubCodeCloud([CODE_PATH])
    searcher = Searcher(cfg, info, pool, lambda _w: corpus, code_cloud=code_cloud, wait_s=60)
    path = cases_file(tmp_path, {"query": "anything", "expect": [CODE_PATH]})

    report = run_eval(searcher, pool, path, 3, info.top, code_cloud=code_cloud, corpus_for=lambda _w: corpus)

    assert len(code_cloud.asked) >= 2, "the searcher's code leg asked it too, beside the cloud-code leg"
    assert report.leg("code").overall is not None
