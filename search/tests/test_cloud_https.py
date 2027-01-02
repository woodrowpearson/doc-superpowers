"""The cloud legs over HTTPS (`DOC_SEARCH_CLOUD_URL`): a stand-in for the function on the loopback, and no google
package at all. Nothing here leaves the machine.
"""

from __future__ import annotations

import json
import shutil
import ssl
import subprocess
import sys
import threading
import time
from collections.abc import Callable, Iterator
from dataclasses import dataclass, field, replace
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from types import SimpleNamespace

import pytest

import doc_search.cloud.read as cloud_read
import doc_search.repo as repo_module
from doc_search.cloud import CloudUnavailable
from doc_search.cloud.corpora import CodeCloudCorpus
from doc_search.cloud.https import MAX_ROWS, HttpsCorpus
from doc_search.cloud.read import CloudLeg, StampTrees, build_cloud_legs
from doc_search.config import Config, load_config
from doc_search.corpus import Corpus
from doc_search.docindex import DocIndex
from doc_search.engines import IndexPool, WorktreeIndexes
from doc_search.repo import RepoInfo
from doc_search.searcher import Searcher
from doc_search.tools import STATUS_CLOUD_BUDGET_S
from doc_search.types import SearchRequest, SearchResponse

SPEC_PATH, GUIDE_PATH = "docs/specs/SPEC-PAY-004.md", "docs/shipping.md"
REFUND_PATH, SHIP_PATH = "src/refund.py", "src/ship.py"
FILES = {
    SPEC_PATH: "# Refunds\n\nRefunds round half up to the nearest cent.\n",
    GUIDE_PATH: "# Shipping\n\nThe shipping fee is a flat rate per order.\n",
    REFUND_PATH: "def refund_total(lines):\n    return sum(lines)\n",
    SHIP_PATH: "def ship_fee(order):\n    return 5\n",
}
DOCS, CODE = {SPEC_PATH, GUIDE_PATH}, {REFUND_PATH, SHIP_PATH}
ROWS = {
    "docs": [
        {"path": SPEC_PATH, "text": "Refunds round half up to the nearest cent.", "startLine": 3, "endLine": 3},
        {"path": GUIDE_PATH, "text": "The shipping fee is a flat rate per order."},
    ],
    "code": [
        {"path": REFUND_PATH, "text": FILES[REFUND_PATH].rstrip(), "startLine": 1, "endLine": 2},
        {"path": SHIP_PATH, "text": FILES[SHIP_PATH].rstrip(), "startLine": 1, "endLine": 2},
    ],
}
EMBEDDER = "vertex:gemini-embedding-001/768"
PROXY_VARS = ("http_proxy", "https_proxy", "all_proxy", "no_proxy")


@pytest.fixture(autouse=True)
def no_google(monkeypatch: pytest.MonkeyPatch) -> None:
    """The whole file runs as on a machine without the cloud extra: no google module can be imported."""
    for name in list(sys.modules):
        if name == "google" or name.startswith("google."):
            monkeypatch.setitem(sys.modules, name, None)
    for name in ("google", "google.genai", "google.genai.errors", "google.cloud", "google.cloud.firestore"):
        monkeypatch.setitem(sys.modules, name, None)


@pytest.fixture(autouse=True)
def no_proxy(monkeypatch: pytest.MonkeyPatch) -> None:
    for name in PROXY_VARS:
        monkeypatch.delenv(name, raising=False)
        monkeypatch.delenv(name.upper(), raising=False)
    monkeypatch.setenv("no_proxy", "127.0.0.1,localhost")  # set, so macOS's own proxy settings are not read either


@dataclass
class Reply:
    status: int = 200
    body: bytes = b""
    headers: dict[str, str] = field(default_factory=dict)
    after_s: float = 0.0
    after: threading.Event | None = None  # answer once it is set
    drip_s: float | None = None  # one byte, then this long a pause, and so on


def error(status: int, word: str | None) -> Reply:
    return Reply(status, b"" if word is None else json.dumps({"error": word}).encode())


class Function:
    """The function's stand-in: right answers from `stamps` and `rows`, after whatever `script` holds for a kind."""

    def __init__(self) -> None:
        self.stamps: dict[str, dict | None] = {"docs": None, "code": None}
        self.rows = {corpus: list(rows) for corpus, rows in ROWS.items()}
        self.script: dict[str, list[Reply]] = {"stamp": [], "search": []}
        self.asked: list[dict] = []
        self.requests: list[tuple[str, str, dict[str, str]]] = []  # method, path, headers
        function = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self) -> None:
                function.requests.append((self.command, self.path, dict(self.headers)))
                asked = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                function.asked.append(asked)
                script = function.script[asked["kind"]]
                function.send(self, script.pop(0) if script else function.right(asked))

            def do_CONNECT(self) -> None:
                function.requests.append((self.command, self.path, dict(self.headers)))
                self.send_error(403)

            def log_message(self, *args: object) -> None:
                pass

        class Server(ThreadingHTTPServer):
            def handle_error(self, request: object, client_address: object) -> None:
                pass  # the client left first: a test of a timeout

        self.server = Server(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_port}/"
        self.thread = threading.Thread(target=self.server.serve_forever, args=(0.02,), daemon=True)
        self.thread.start()

    def right(self, asked: dict) -> Reply:
        corpus = asked["corpus"]
        found = {"stamp": self.stamps[corpus]} if asked["kind"] == "stamp" else {"rows": self.rows[corpus]}
        return Reply(body=json.dumps({"kind": asked["kind"], "corpus": corpus, **found}).encode())

    def send(self, handler: BaseHTTPRequestHandler, reply: Reply) -> None:
        if reply.after is not None:
            reply.after.wait(30)
        time.sleep(reply.after_s)
        handler.send_response(reply.status)
        for name, value in reply.headers.items():
            handler.send_header(name, value)
        handler.send_header("Content-Length", str(len(reply.body)))
        handler.end_headers()
        if reply.drip_s is None:
            handler.wfile.write(reply.body)
            return
        for i in range(len(reply.body)):
            handler.wfile.write(reply.body[i : i + 1])
            handler.wfile.flush()
            time.sleep(reply.drip_s)

    def count(self, kind: str) -> int:
        return sum(asked["kind"] == kind for asked in self.asked)

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()


@pytest.fixture
def function() -> Iterator[Function]:
    made = Function()
    yield made
    made.close()


@pytest.fixture
def held() -> Iterator[threading.Event]:
    """An event the function waits for; set at the end, so no handler thread outlives its test for long."""
    event = threading.Event()
    yield event
    event.set()


class Clock:
    def __init__(self) -> None:
        self.now = 1000.0

    def __call__(self) -> float:
        return self.now


def stamp_of(commit: str) -> dict:
    return {
        "built_from_commit": commit,
        "built_at": "2026-12-31T00:00:00Z",
        "mode": "full",
        "embedder_id": EMBEDDER,
        "repo_id": "root",
        "chunker_version": 2,
        "chunker_id": "semble-0.7",
    }


def https_cfg(tmp_path: Path, url: str, timeout_s: float) -> Config:
    """A config with both halves on and no project, read from its own directory (never the repository under test)."""
    where = tmp_path / "cfg"
    (where / "docs/search").mkdir(parents=True, exist_ok=True)
    (where / "docs/search/config.json").write_text(json.dumps({"cloud": {"code": {}}}), encoding="utf-8")
    cfg = load_config(where, env={"DOC_SEARCH_CLOUD_URL": url})
    assert cfg is not None and cfg.cloud is not None and cfg.cloud.code is not None
    code = replace(cfg.cloud.code, timeout_s=timeout_s)
    return replace(cfg, cloud=replace(cfg.cloud, timeout_s=timeout_s, code=code))


@dataclass
class Scene:
    repo: object
    cfg: Config
    function: Function
    clock: Clock

    @property
    def root(self) -> Path:
        return self.repo.root

    def leg(self, name: str = "docs", **kw) -> CloudLeg:
        cloud = self.cfg.cloud
        corpus = CodeCloudCorpus(self.cfg, self.root) if name == "code" else None
        remote = HttpsCorpus(cloud.url, name, cloud.timeout_s)
        return CloudLeg(cloud, None, remote=remote, corpus=corpus, clock=self.clock, **kw)

    def ask(self, leg: CloudLeg, allowed: set[str] = DOCS, **kw) -> tuple[list[str], str | None, str | None]:
        hits, note, reason = leg.hits_with_reason("refund rounding", allowed, self.root, 30, **kw)
        return [hit.path for hit in hits], note, reason


@pytest.fixture
def scene(git_repo, tmp_path: Path, function: Function) -> Callable[..., Scene]:
    def make(timeout_s: float = 10.0) -> Scene:
        repo = git_repo()
        for path, text in FILES.items():
            repo.write(path, text)
        head = repo.commit("seed")
        function.stamps = {"docs": stamp_of(head), "code": stamp_of(head)}
        return Scene(repo, https_cfg(tmp_path, function.url, timeout_s), function, Clock())

    return make


def wait_at_most(leg: CloudLeg, seconds: float) -> None:
    """Give `leg` another time limit, for what it asks from now on."""
    leg._deadline_s = leg._remote._timeout_s = seconds


def settled(leg: CloudLeg) -> CloudLeg:
    """`leg`, once its background work is done."""
    run = leg._preparing
    assert run is None or run.done.wait(10)
    return leg


# --- the client on its own ------------------------------------------------------------------------------


def test_what_is_sent(function: Function) -> None:
    docs, code = HttpsCorpus(function.url, "docs", 10), HttpsCorpus(function.url, "code", 10)

    assert docs.stamp() is None and docs.nearest("  rounding \u00e9\n", 30, "spec") == ROWS["docs"]
    assert code.nearest("rounding", 7, "spec") == ROWS["code"]

    assert function.asked == [
        {"kind": "stamp", "corpus": "docs"},
        {"kind": "search", "corpus": "docs", "text": "rounding \u00e9", "limit": 30, "docType": "spec"},
        {"kind": "search", "corpus": "code", "text": "rounding", "limit": 7},
    ]
    for method, path, headers in function.requests:
        assert (method, path, headers["Content-Type"]) == ("POST", "/", "application/json")
        assert not [name for name in headers if "key" in name.lower() or name.lower() in ("authorization", "cookie")]


@pytest.mark.parametrize("doc_type", [None, "Not_A_Type", ""])
def test_no_doc_type_is_a_field_left_out(function: Function, doc_type: str | None) -> None:
    # the function refuses `"docType": null`, and a type it does not know the form of
    HttpsCorpus(function.url, "docs", 10).nearest("rounding", 30, doc_type)
    assert function.asked == [{"kind": "search", "corpus": "docs", "text": "rounding", "limit": 30}]


def test_a_question_is_cut_to_what_the_function_takes(function: Function) -> None:
    # the function counts UTF-16 units: an emoji is two, and a cut never leaves half of one
    docs = HttpsCorpus(function.url, "docs", 10)

    docs.nearest("x" * 1999 + "\U0001f600" + "y", 5000, None)
    docs.nearest("x" * 1998 + "\U0001f600" + "y", 150, None)
    docs.nearest(" " + "\U0001f600" * 1500, 0, None)

    sent = [(asked["text"], asked["limit"]) for asked in function.asked]
    assert sent == [
        ("x" * 1999, MAX_ROWS),
        ("x" * 1998 + "\U0001f600", 150),
        ("\U0001f600" * 1000, 1),
    ]
    sizes = [int(headers["Content-Length"]) for _, _, headers in function.requests]
    assert max(sizes) <= 8 * 1024


@pytest.mark.parametrize(
    "body",
    [
        b"<html>sign in</html>",
        b"",
        b"[]",
        b"\xff",
        b"[" * 100_000,
        b'{"kind": "search", "corpus": "code", "rows": []}',
        b'{"kind": "search", "corpus": "docs"}',
        b'{"kind": "search", "corpus": "docs", "rows": ["a.md"]}',
        b" " * (3 << 20),
    ],
    ids=["html", "empty", "list", "not-utf8", "nested", "other-corpus", "no-rows", "bad-rows", "3-mb"],
)
def test_an_answer_that_is_not_ours_is_a_failure(scene, body: bytes) -> None:
    w = scene()
    w.function.script["search"] = [Reply(body=body)]

    paths, note, reason = w.ask(w.leg())

    assert paths == [] and reason == "failed"
    assert note is not None and note.startswith("cloud failed: the answer ")


def test_a_stamp_that_is_not_one_is_a_failure(function: Function) -> None:
    function.script["stamp"] = [Reply(body=b'{"kind": "stamp", "corpus": "docs"}')]
    with pytest.raises(CloudUnavailable, match="not a stamp"):
        HttpsCorpus(function.url, "docs", 10).stamp()


def test_the_timeout_is_for_the_whole_answer(function: Function) -> None:
    # every byte comes in time, the answer does not
    function.script["stamp"] = [Reply(body=b'{"kind": "stamp"}' + b" " * 100, drip_s=0.05)]
    started = time.monotonic()

    with pytest.raises(TimeoutError, match=r"no answer within 0\.3 s"):
        HttpsCorpus(function.url, "docs", 0.3).stamp()

    assert time.monotonic() - started < 3


@pytest.mark.parametrize("status", [301, 302, 307, 308])
def test_a_redirect_is_not_followed(scene, status: int) -> None:
    w = scene()
    leg = settled(w.leg())
    w.function.script["search"] = [Reply(status, headers={"Location": f"{w.function.url}elsewhere"})]

    assert w.ask(leg) == ([], f"cloud failed: {status}", "failed")

    assert w.function.count("search") == 1
    assert {(method, path) for method, path, _ in w.function.requests} == {("POST", "/")}


def test_requests_go_through_https_proxy(function: Function, monkeypatch: pytest.MonkeyPatch) -> None:
    # claude.ai's proxy adds the function's key, so a request that went around it would be refused
    monkeypatch.delenv("no_proxy")
    monkeypatch.setenv("HTTPS_PROXY", function.url)

    with pytest.raises(CloudUnavailable, match="no connection .*403"):
        HttpsCorpus("https://docs-search.invalid/", "docs", 10).stamp()

    assert [(method, path) for method, path, _ in function.requests] == [("CONNECT", "docs-search.invalid:443")]


@pytest.mark.skipif(shutil.which("openssl") is None, reason="needs openssl to make a certificate")
def test_certificates_come_from_ssl_cert_file(
    function: Function, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    cert, key = tmp_path / "cert.pem", tmp_path / "key.pem"
    subprocess.run(
        ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=localhost"]
        + ["-addext", "subjectAltName=DNS:localhost", "-keyout", str(key), "-out", str(cert)],
        check=True,
        capture_output=True,
    )
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(cert, key)
    function.server.socket = tls.wrap_socket(function.server.socket, server_side=True)
    url = f"https://localhost:{function.server.server_port}/"

    with pytest.raises(CloudUnavailable, match="CERTIFICATE_VERIFY_FAILED"):
        HttpsCorpus(url, "docs", 10).stamp()

    monkeypatch.setenv("SSL_CERT_FILE", str(cert))
    assert HttpsCorpus(url, "docs", 10).stamp() is None


# --- the two legs ----------------------------------------------------------------------------------------


def test_both_halves_answer(scene) -> None:
    w = scene()
    docs, code = w.leg(), w.leg("code")

    found = docs.hits_with_reason("refund rounding", DOCS, w.root, 30, doc_types=("SPEC",))
    code_found = code.hits_with_reason("refund rounding", CODE, w.root, 30, doc_types=("SPEC",))

    assert found[1:] == code_found[1:] == (None, None)
    assert [(h.kind, h.path, h.start_line, h.end_line, h.legs) for h in found[0]] == [
        ("doc", SPEC_PATH, 3, 3, ("cloud",)),
        ("doc", GUIDE_PATH, 3, 3, ("cloud",)),  # without line numbers: found in the file
    ]
    assert [(h.kind, h.path, h.legs) for h in code_found[0]] == [
        ("code", REFUND_PATH, ("cloud-code",)),
        ("code", SHIP_PATH, ("cloud-code",)),
    ]
    search = {"kind": "search", "text": "refund rounding", "limit": 30}
    asked = {(asked["kind"], asked["corpus"]): asked for asked in w.function.asked}
    assert len(w.function.asked) == 4 and asked == {
        ("stamp", "docs"): {"kind": "stamp", "corpus": "docs"},
        ("stamp", "code"): {"kind": "stamp", "corpus": "code"},
        ("search", "docs"): {**search, "corpus": "docs", "docType": "spec"},
        ("search", "code"): {**search, "corpus": "code"},
    }


def test_the_deadline_has_no_grace(scene) -> None:
    w = scene(timeout_s=28.0)
    assert w.leg().deadline_s == w.leg("code").deadline_s == w.cfg.cloud.deadline_s == 28.0


def test_a_changed_file_is_dropped(scene) -> None:
    w = scene()
    w.repo.write(GUIDE_PATH, FILES[GUIDE_PATH] + "\nFree over a threshold.\n")  # edited, not committed
    w.repo.write("docs/draft.md", "# Draft\n")  # untracked
    w.function.rows["docs"].append({"path": "docs/draft.md", "text": "Draft", "startLine": 1, "endLine": 1})

    assert w.ask(w.leg(), DOCS | {"docs/draft.md"}) == ([SPEC_PATH], None, None)


def test_a_path_outside_the_allowed_set_never_comes_back(scene) -> None:
    w = scene()
    w.function.rows["docs"] += [{"path": "../secret", "text": "x"}, {"path": 5}, {}]
    assert w.ask(w.leg(), {SPEC_PATH}) == ([SPEC_PATH], None, None)


def test_a_slow_answer_is_waited_for(scene) -> None:
    w = scene()
    w.function.script["search"] = [replace(w.function.right({"kind": "search", "corpus": "docs"}), after_s=0.4)]
    assert w.ask(w.leg()) == ([SPEC_PATH, GUIDE_PATH], None, None)


def test_asking_again_after_one_timeout_asks(
    scene, held: threading.Event, monkeypatch: pytest.MonkeyPatch
) -> None:
    w = scene()
    leg = settled(w.leg())
    w.function.script["search"] = [Reply(after=held)]
    with monkeypatch.context() as patch:
        patch.setattr(cloud_read, "MIN_SEARCH_S", 0.0)
        wait_at_most(leg, 1.0)
        assert w.ask(leg) == ([], "cloud failed: TimeoutError: no answer within 1 s", "timeout")
    wait_for(lambda: w.function.count("search") == 1)

    wait_at_most(leg, 10.0)
    assert w.ask(leg) == ([SPEC_PATH, GUIDE_PATH], None, None)
    assert w.function.count("search") == 2


def test_asking_again_after_one_late_stamp_asks(scene, held: threading.Event) -> None:
    w = scene(timeout_s=1.0)
    w.function.script["stamp"] = [Reply(after=held)]
    leg = settled(w.leg())
    wait_for(lambda: w.function.count("stamp") == 1)

    wait_at_most(leg, 10.0)
    assert w.ask(leg) == ([SPEC_PATH, GUIDE_PATH], None, None)
    assert w.function.count("stamp") == 2


def test_a_search_with_no_time_left_is_not_sent(scene) -> None:
    w = scene()
    leg = settled(w.leg())
    wait_at_most(leg, cloud_read.MIN_SEARCH_S)  # the stamp is there, but something of this has always passed

    for _ in range(2):
        assert w.ask(leg) == ([], "cloud failed: still getting ready after 1 s, ask again", "timeout")
    assert w.function.count("search") == 0

    wait_at_most(leg, 10.0)
    assert w.ask(leg)[0] == [SPEC_PATH, GUIDE_PATH], "nothing was remembered"


def test_the_functions_own_late_is_a_timeout(scene) -> None:
    w = scene()
    leg = w.leg()
    w.function.script["search"] = [error(503, "late")]

    assert w.ask(leg) == ([], "cloud failed: TimeoutError: 503 late", "timeout")
    assert w.ask(leg)[0] == [SPEC_PATH, GUIDE_PATH]
    assert w.function.count("search") == 2


def test_two_timeouts_in_a_row_are_remembered(scene) -> None:
    w = scene()
    leg = w.leg()
    w.function.script["search"] = [error(503, "late")] * 2

    first, second = w.ask(leg), w.ask(leg)
    w.clock.now += 59
    third = w.ask(leg)

    assert first == second == third == ([], "cloud failed: TimeoutError: 503 late", "timeout")
    assert w.function.count("search") == 2, "the third was held back"
    w.clock.now += 2
    assert w.ask(leg)[0] == [SPEC_PATH, GUIDE_PATH]


def test_an_answer_starts_the_count_of_timeouts_again(scene) -> None:
    w = scene()
    leg = w.leg()
    right = w.function.right({"kind": "search", "corpus": "docs"})
    w.function.script["search"] = [error(503, "late"), right, error(503, "late"), right]

    assert [w.ask(leg)[2] for _ in range(4)] == ["timeout", None, "timeout", None]


def test_two_late_stamps_in_a_row_are_remembered(scene) -> None:
    w = scene()
    w.function.script["stamp"] = [error(503, "late")] * 2
    leg = settled(w.leg())
    late = ([], "cloud failed: TimeoutError: 503 late", "timeout")

    assert w.ask(leg) == late
    assert w.ask(leg) == late and w.function.count("stamp") == 2, "the third was held back"
    w.clock.now += 61
    assert w.ask(leg)[0] == [SPEC_PATH, GUIDE_PATH]


@pytest.mark.parametrize("kind", ["stamp", "search"])
@pytest.mark.parametrize(
    ("reply", "said"),
    [
        (error(401, None), "401"),
        (error(405, None), "405"),
        (error(429, "day_limit"), "429 day_limit"),
        (error(503, "unavailable"), "503 unavailable"),
        (error(500, "<b>Secret</b> words"), "500"),
    ],
    ids=["401", "405", "429", "503", "500"],
)
def test_a_refusal_is_remembered(scene, kind: str, reply: Reply, said: str) -> None:
    w = scene()
    w.function.script[kind] = [reply]
    leg = settled(w.leg())

    assert w.ask(leg) == w.ask(leg) == ([], f"cloud failed: {said}", "failed")

    assert w.function.count(kind) == 1, "not asked again within a minute"
    w.clock.now += 61
    assert w.ask(leg)[0] == [SPEC_PATH, GUIDE_PATH]


@pytest.mark.parametrize("kind", ["stamp", "search"])
def test_a_400_is_not_remembered(scene, kind: str) -> None:
    w = scene()
    w.function.script[kind] = [error(400, "bad_request")] * (2 if kind == "stamp" else 1)
    leg = settled(w.leg())

    assert w.ask(leg) == ([], "cloud failed: 400 bad_request", "failed")
    assert w.ask(leg)[0] == [SPEC_PATH, GUIDE_PATH]


def test_no_connection_is_a_failure(scene) -> None:
    w = scene()
    leg = settled(w.leg())
    w.function.close()

    paths, note, reason = w.ask(leg)

    assert paths == [] and reason == "failed"
    assert note is not None and note.startswith("cloud failed: no connection (ConnectionRefusedError")


def test_no_stamp(scene) -> None:
    w = scene()
    w.function.stamps["docs"] = None
    assert w.ask(w.leg()) == ([], "cloud skipped: no corpus stamp (corpus_meta/index)", "no-stamp")
    assert w.function.count("search") == 0


def test_status_says_getting_ready_then_shows_both_stamps(
    scene, held: threading.Event, monkeypatch: pytest.MonkeyPatch
) -> None:
    assert 2 * cloud_read.STATUS_WAIT_S < STATUS_CLOUD_BUDGET_S, "both legs answer inside the tool's own limit"
    w = scene()
    short = w.repo.git("rev-parse", "HEAD").strip()[:7]
    stamps = [replace(w.function.right({"kind": "stamp", "corpus": name}), after=held) for name in ("docs", "code")]
    legs = []
    for name, reply in zip(("docs", "code"), stamps):
        w.function.script["stamp"] = [reply]
        legs.append(w.leg(name))
        wait_for(lambda: not w.function.script["stamp"])
    monkeypatch.setattr(cloud_read, "STATUS_WAIT_S", 0.0)

    for leg, p in zip(legs, ("cloud", "cloud code")):
        assert leg.status_lines(w.root) == [
            f"{p}: over HTTPS (DOC_SEARCH_CLOUD_URL), embedder {EMBEDDER}",
            f"{p}: getting ready (the corpus stamp is still being read)",
        ]
    held.set()
    monkeypatch.setattr(cloud_read, "STATUS_WAIT_S", 10.0)
    for leg, p in zip(legs, ("cloud", "cloud code")):
        lines = settled(leg).status_lines(w.root)
        assert lines[0] == f"{p}: over HTTPS (DOC_SEARCH_CLOUD_URL), embedder {EMBEDDER}"
        assert lines[1] == f"{p}: corpus stamp {short} (built 2026-12-31T00:00:00Z, mode full, chunker semble-0.7)"
    assert w.function.count("stamp") == 2 and w.function.count("search") == 0


def wait_for(done: Callable[[], bool]) -> None:
    by = time.monotonic() + 10
    while not done():
        assert time.monotonic() < by
        time.sleep(0.005)


def test_status_says_why_a_stamp_cannot_be_read(scene) -> None:
    w = scene()
    w.function.script["stamp"] = [error(401, None)]
    assert settled(w.leg()).status_lines(w.root)[-1] == "cloud: corpus stamp unreadable (401)"


def test_build_cloud_legs_asks_the_url(scene) -> None:
    w = scene()
    docs, code = build_cloud_legs(w.cfg, w.root)
    assert isinstance(docs, CloudLeg) and isinstance(code, CloudLeg)
    settled(docs)
    settled(code)
    assert sorted(asked["corpus"] for asked in w.function.asked) == ["code", "docs"], "the stamps, before any search"


# --- a shallow checkout: the stamp's commit is fetched ------------------------------------------------------


@dataclass
class Shallow(Scene):
    """`root` is a `--depth=1` clone. Since `stamp` the guide changed, and since `middle` one code file: it has
    neither commit."""

    stamp: str
    middle: str
    fetches: list[str]
    before_fetch: list[Callable[[], object]]

    def trees(self) -> StampTrees:
        return StampTrees(self.root, clock=self.clock)


@pytest.fixture
def shallow(
    git_repo, shallow_clone, tmp_path: Path, function: Function, monkeypatch: pytest.MonkeyPatch
) -> Callable[..., Shallow]:
    def make(timeout_s: float = 10.0) -> Shallow:
        source = git_repo("source")
        for path, text in FILES.items():
            source.write(path, text)
        stamp = source.commit("stamp")
        source.write(GUIDE_PATH, FILES[GUIDE_PATH] + "\nFree over a threshold.\n")
        middle = source.commit("middle")
        source.write(SHIP_PATH, FILES[SHIP_PATH] + "\n\nFREE = 0\n")
        source.commit("newest")
        _, clone = shallow_clone(source)
        function.stamps = {"docs": stamp_of(stamp), "code": stamp_of(stamp)}
        fetches, before = [], []
        real = repo_module._fetch

        def fetch(top, sha, *rest):
            fetches.append(sha)
            for step in before:
                step()
            real(top, sha, *rest)

        monkeypatch.setattr(repo_module, "_fetch", fetch)
        cfg = https_cfg(tmp_path, function.url, timeout_s)
        return Shallow(clone, cfg, function, Clock(), stamp, middle, fetches, before)

    return make


def test_both_halves_fetch_the_commit_once(shallow) -> None:
    w = shallow()
    docs, code = build_cloud_legs(w.cfg, w.root)

    assert w.ask(docs) == ([SPEC_PATH], None, None), "the guide changed since the stamp"
    assert w.ask(code, CODE) == ([REFUND_PATH], None, None)
    assert w.ask(docs)[0] == [SPEC_PATH]

    assert w.fetches == [w.stamp]
    assert w.function.count("stamp") == 2


def test_every_kind_of_change_is_seen(shallow) -> None:
    w = shallow()
    w.repo.write(SPEC_PATH, "# Refunds\n")  # edited, not committed
    w.repo.write("docs/draft.md", "# Draft\n")  # untracked
    (w.root / REFUND_PATH).unlink()
    leg = settled(w.leg(trees=w.trees()))

    assert leg.changed_paths(w.root, leg.stamp()) == {GUIDE_PATH, SHIP_PATH, SPEC_PATH, "docs/draft.md", REFUND_PATH}


def test_a_commit_that_cannot_be_fetched(shallow, tiny_model: str) -> None:
    w = shallow()
    w.repo.git("remote", "set-url", "origin", str(w.root / "nowhere.git"))
    cfg = replace(w.cfg, docs=replace(w.cfg.docs, model=tiny_model), code=replace(w.cfg.code, model=tiny_model))
    pool = IndexPool(cfg)
    assert isinstance(pool.get(w.root, wait_s=30), WorktreeIndexes)
    corpus = Corpus(w.root, cfg, DocIndex(w.root))
    leg = w.leg(trees=w.trees())
    info = RepoInfo(top=w.root, common_dir=w.root / ".git")
    searcher = Searcher(cfg, info, pool, lambda top: corpus, cloud=leg)

    for _ in range(2):
        found = searcher.search(SearchRequest(query="refunds round", scope="docs"), w.root)
        assert isinstance(found, SearchResponse)
        assert SPEC_PATH in [hit.path for hit in found.hits], "the local legs answer"
        assert found.header.notes == (f"cloud skipped: stamp {w.stamp[:7]} not fetched",)
        assert found.header.local_only == (("docs", "no-stamp"),)
    w.clock.now += 599
    w.ask(leg)
    assert len(w.fetches) == 1, "not tried again within ten minutes"
    w.clock.now += 2
    w.ask(leg)
    assert len(w.fetches) == 2 and w.function.count("search") == 0


def test_the_first_search_may_come_too_early(shallow) -> None:
    # each step fits in the time limit, the three together do not
    w = shallow()
    w.before_fetch.append(lambda: time.sleep(0.9))
    for kind in ("stamp", "search"):
        w.function.script[kind] = [replace(w.function.right({"kind": kind, "corpus": "docs"}), after_s=0.9)]
    leg = w.leg(trees=w.trees(), deadline_s=1.5)

    assert w.ask(leg) == ([], "cloud failed: still getting ready after 1.5 s, ask again", "timeout")
    settled(leg)
    wait_at_most(leg, 10.0)
    assert w.ask(leg) == ([SPEC_PATH], None, None)
    assert w.fetches == [w.stamp] and w.function.count("stamp") == w.function.count("search") == 1


def test_not_ready_is_no_timeout_to_count(shallow, held: threading.Event) -> None:
    w = shallow()
    w.before_fetch.append(lambda: held.wait(30))
    leg = w.leg(trees=w.trees(), deadline_s=0.05)

    asked = [w.ask(leg) for _ in range(3)]

    assert asked == [([], "cloud failed: still getting ready after 0.05 s, ask again", "timeout")] * 3
    held.set()
    settled(leg)
    wait_at_most(leg, 10.0)
    assert w.ask(leg) == ([SPEC_PATH], None, None), "nothing was remembered"
    assert w.fetches == [w.stamp]


def test_a_new_stamp_is_fetched_before_its_rows_are_compared(shallow) -> None:
    w = shallow()
    leg = w.leg(trees=w.trees())
    assert w.ask(leg)[0] == [SPEC_PATH]

    w.function.stamps["docs"] = stamp_of(w.middle)
    w.clock.now += 61

    assert w.ask(leg)[0] == [SPEC_PATH, GUIDE_PATH], "no doc differs from the new stamp's commit"
    assert w.fetches == [w.stamp, w.middle]


def test_a_commit_the_checkout_has_is_not_fetched(scene, monkeypatch: pytest.MonkeyPatch) -> None:
    w = scene()  # a whole repository, and without an origin
    w.repo.write(GUIDE_PATH, "# Shipping\n")
    w.repo.commit("after the stamp")
    fetched: list[object] = []
    monkeypatch.setattr(cloud_read, "fetch_tree", lambda *args: fetched.append(args))
    trees = StampTrees(w.root, clock=w.clock)

    assert w.ask(w.leg(trees=trees)) == ([SPEC_PATH], None, None)
    assert fetched == [] and not trees.store.exists()


def test_a_held_store_is_not_remembered(shallow, monkeypatch: pytest.MonkeyPatch) -> None:
    fcntl = pytest.importorskip("fcntl")
    w = shallow()
    trees = w.trees()
    trees.store.mkdir(parents=True)
    monkeypatch.setattr(cloud_read, "FETCH_TIMEOUT_S", 0.1)
    with (trees.store / "doc-search.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        leg = w.leg(trees=trees)
        note = "cloud failed: another process is fetching the stamp's commit, ask again"
        assert w.ask(leg) == ([], note, "timeout")
        assert w.fetches == []
    monkeypatch.setattr(cloud_read, "FETCH_TIMEOUT_S", 15.0)
    assert w.ask(leg) == ([SPEC_PATH], None, None)


def test_status_does_not_wait_for_the_commit(shallow, held: threading.Event) -> None:
    w = shallow()
    w.before_fetch.append(lambda: held.wait(30))
    leg = w.leg(trees=w.trees())
    wait_for(lambda: bool(w.fetches))

    assert leg.status_lines(w.root)[1:] == [
        f"cloud: corpus stamp {w.stamp[:7]} (built 2026-12-31T00:00:00Z, mode full, chunker semble-0.7)",
        f"cloud: the index has commit {w.stamp}",
    ]
    threads = [thread for thread in threading.enumerate() if thread.name.startswith("doc-search-")]
    assert threads and all(thread.daemon for thread in threads), "none keeps the process from ending"
    held.set()
    settled(leg)


def test_without_the_url_a_search_fetches_nothing_and_starts_no_background_work(
    scene, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    w = scene()
    snapshot = SimpleNamespace(exists=True, to_dict=lambda: w.function.stamps["docs"])
    document = SimpleNamespace(get=lambda **kwargs: snapshot)
    client = SimpleNamespace(collection=lambda name: SimpleNamespace(document=lambda name: document))
    embedder = SimpleNamespace(id="vertex:test/1", embed_query=lambda text, task="": [1.0])

    def boom(*args: object, **kwargs: object) -> None:
        raise AssertionError("background work without DOC_SEARCH_CLOUD_URL")

    monkeypatch.setattr(cloud_read, "threading", SimpleNamespace(Lock=threading.Lock, Thread=boom))
    monkeypatch.setattr(cloud_read, "StampTrees", boom)
    monkeypatch.setattr(cloud_read, "HttpsCorpus", boom)
    monkeypatch.setattr(cloud_read, "fetch_tree", boom)
    cfg = load_config(tmp_path / "cfg", env={"GOOGLE_CLOUD_PROJECT": "p"})

    direct = {
        "docs": CloudLeg(cfg.cloud, embedder, client=client),
        "code": CloudLeg(cfg.cloud, embedder, client=client, corpus=CodeCloudCorpus(cfg, w.root)),
    }
    docs, code = build_cloud_legs(cfg, w.root)

    for name, leg in direct.items():
        monkeypatch.setattr(leg, "_nearest", lambda *args, rows=ROWS[name]: rows)  # the query needs google's classes
        assert w.ask(leg, DOCS | CODE) == ([row["path"] for row in ROWS[name]], None, None)
    assert (direct["docs"].deadline_s, direct["code"].deadline_s) == (25.0, 15.0)
    for degraded in (docs, code):
        assert "cloud extra not installed" in degraded.reason, "the google half, as ever"
    assert w.function.asked == []
