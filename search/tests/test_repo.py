"""Repository helpers: discovery, worktrees, path confinement and the argv-only git wrappers."""

from __future__ import annotations

import base64
import os
import shutil
import socket
import subprocess
import threading
import time
from collections.abc import Iterator
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

import doc_search.repo as repo_module
from doc_search.buildlock import fcntl
from doc_search.repo import (
    GitError,
    NotARepo,
    RepoInfo,
    StoreBusy,
    client_worktree,
    confine,
    diff_names,
    fetch_tree,
    git,
    git_bytes,
    has_commit,
    has_tree,
    is_ancestor,
    is_ignored,
    ls_files,
    norm_rel,
    resolve_worktree,
    rev_parse,
    tree_diff_names,
    worktrees,
)


def test_from_cwd_in_worktree(git_repo) -> None:
    repo = git_repo()
    repo.write("a.txt", "a\n")
    repo.commit("base")
    linked = repo.add_worktree("one", "feat")

    main = RepoInfo.from_cwd(repo.root)
    other = RepoInfo.from_cwd(linked)

    assert main.top == repo.root
    assert other.top == linked
    assert main.common_dir == other.common_dir == (repo.root / ".git").resolve()


def test_from_cwd_in_subdirectory(git_repo) -> None:
    repo = git_repo()
    repo.write("docs/deep/a.md", "# A\n")
    repo.commit("base")
    info = RepoInfo.from_cwd(repo.root / "docs" / "deep")
    assert info.top == repo.root
    assert info.common_dir == (repo.root / ".git").resolve()


def test_from_cwd_outside_a_repository(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("GIT_CEILING_DIRECTORIES", str(tmp_path.parent))
    plain = tmp_path / "plain"
    plain.mkdir()
    with pytest.raises(NotARepo):
        RepoInfo.from_cwd(plain)
    with pytest.raises(NotARepo):
        RepoInfo.from_cwd(tmp_path / "does-not-exist")


def test_worktrees_lists_real_paths(git_repo, tmp_path: Path) -> None:
    repo = git_repo()
    repo.write("a.txt", "a\n")
    repo.commit("base")
    linked = repo.add_worktree("one", "feat")
    info = RepoInfo.from_cwd(repo.root)
    assert worktrees(info) == [repo.root, linked]
    # the same answer from inside the linked worktree
    assert worktrees(RepoInfo.from_cwd(linked)) == [repo.root, linked]


def test_worktrees_skips_a_deleted_worktree(git_repo) -> None:
    repo = git_repo()
    repo.write("a.txt", "a\n")
    repo.commit("base")
    kept = repo.add_worktree("kept", "kept")
    deleted = repo.add_worktree("deleted", "deleted")
    shutil.rmtree(deleted)  # git still lists it, as prunable
    info = RepoInfo.from_cwd(repo.root)
    assert worktrees(info) == [repo.root, kept]
    with pytest.raises(ValueError, match="not a worktree of this repository"):
        resolve_worktree(info, str(deleted))


def test_git_helpers_ignore_discovery_overrides(git_repo, monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    """A server started from inside a git hook inherits GIT_DIR and friends; they must not redirect git."""
    repo = git_repo()
    repo.write("docs/a.md", "# A\n")
    repo.commit("base")
    monkeypatch.setenv("GIT_DIR", str(tmp_path / "elsewhere"))
    monkeypatch.setenv("GIT_WORK_TREE", str(tmp_path / "elsewhere"))
    monkeypatch.setenv("GIT_INDEX_FILE", str(tmp_path / "elsewhere-index"))
    info = RepoInfo.from_cwd(repo.root)
    assert info.top == repo.root
    assert ls_files(repo.root) == {"docs/a.md"}


def test_resolve_worktree(git_repo, tmp_path: Path) -> None:
    repo = git_repo()
    repo.write("a.txt", "a\n")
    repo.commit("base")
    linked = repo.add_worktree("one", "feat")
    info = RepoInfo.from_cwd(repo.root)

    assert resolve_worktree(info, None) == repo.root
    # an empty string is how some clients spell "not given"
    assert resolve_worktree(info, "") == repo.root
    assert resolve_worktree(info, str(linked)) == linked
    # a symlinked spelling of a worktree is still that worktree
    alias = tmp_path / "alias"
    alias.symlink_to(linked)
    assert resolve_worktree(info, str(alias)) == linked
    # a relative path is read against the launch top
    assert resolve_worktree(info, "../" + linked.name) == linked


def test_resolve_worktree_default(git_repo) -> None:
    """A call that names no worktree gets `default` when one is given; a named one still wins."""
    repo = git_repo()
    repo.write("a.txt", "a\n")
    repo.commit("base")
    linked = repo.add_worktree("one", "feat")
    info = RepoInfo.from_cwd(repo.root)

    assert resolve_worktree(info, None, linked) == linked
    assert resolve_worktree(info, "  ", linked) == linked
    assert resolve_worktree(info, str(repo.root), linked) == repo.root
    assert resolve_worktree(info, None, None) == repo.root
    # a relative path is read against the default, so `.` is the default
    assert resolve_worktree(info, ".", linked) == linked
    assert resolve_worktree(info, "../" + repo.root.name, linked) == repo.root
    # a default removed after it was chosen is refused, never swapped for the launch top
    repo.git("worktree", "remove", "--force", str(linked))
    with pytest.raises(ValueError, match="no longer a worktree of this repository"):
        resolve_worktree(info, None, linked)


def test_client_worktree(git_repo, tmp_path: Path) -> None:
    """The worktree holding a client's working directory, or None for anything that is not one of ours."""
    repo = git_repo()
    repo.write("src/a.txt", "a\n")
    repo.commit("base")
    linked = repo.add_worktree("one", "feat")
    stranger = git_repo("stranger")
    stranger.write("b.txt", "b\n")
    stranger.commit("other repository")
    info = RepoInfo.from_cwd(repo.root)

    assert client_worktree(info, str(linked)) == linked
    assert client_worktree(info, str(linked / "src")) == linked  # a subdirectory: its worktree
    assert client_worktree(info, str(repo.root)) == repo.root
    alias = tmp_path / "alias"
    alias.symlink_to(linked)
    assert client_worktree(info, str(alias)) == linked  # a symlinked spelling of the worktree
    nested = linked / "vendor" / "nested"
    nested.mkdir(parents=True)
    repo.git("init", "-q", str(nested))
    assert client_worktree(info, str(nested)) is None  # a repository inside the worktree is another repository
    for path in (None, "", "  ", str(stranger.root), str(tmp_path), str(tmp_path / "missing")):
        assert client_worktree(info, path) is None, path


def test_resolve_worktree_rejects_foreign_path(git_repo, tmp_path: Path) -> None:
    repo = git_repo()
    repo.write("a.txt", "a\n")
    repo.commit("base")
    repo.add_worktree("one", "feat")
    stranger = git_repo("stranger")
    stranger.write("b.txt", "b\n")
    stranger.commit("other repository")
    info = RepoInfo.from_cwd(repo.root)

    for requested in (str(stranger.root), str(tmp_path), "/etc", str(repo.root / "sub"), "sub"):
        with pytest.raises(ValueError, match="not a worktree of this repository"):
            resolve_worktree(info, requested)


@pytest.mark.parametrize(
    "rel",
    [
        "/etc/passwd",
        "../x",
        "docs/../../x",
        "docs/../a.md",
        ".git/config",
        "docs/.git/config",
        ".GIT/config",
        "link/secret.txt",
        "link",
        "gitlink/config",
        "",
        "a\0b",
    ],
)
def test_confine_rejects(git_repo, tmp_path: Path, rel: str) -> None:
    repo = git_repo()
    repo.write("docs/a.md", "# A\n")
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "secret.txt").write_text("secret\n")
    (repo.root / "link").symlink_to(outside)
    # a symlink that stays inside the worktree but lands in .git is refused too
    (repo.root / "gitlink").symlink_to(repo.root / ".git")
    with pytest.raises(ValueError):
        confine(repo.root, rel)


def test_confine_accepts_paths_inside(git_repo) -> None:
    repo = git_repo()
    repo.write("docs/a.md", "# A\n")
    (repo.root / "docs" / "alias.md").symlink_to("a.md")
    assert confine(repo.root, "docs/a.md") == repo.root / "docs" / "a.md"
    assert confine(repo.root, "./docs/a.md") == repo.root / "docs" / "a.md"
    # an in-tree symlink resolves to its target, still inside
    assert confine(repo.root, "docs/alias.md") == repo.root / "docs" / "a.md"
    # a path that does not exist yet is the caller's "not found", not an escape
    assert confine(repo.root, "docs/missing.md") == repo.root / "docs" / "missing.md"
    # .github is not .git
    assert confine(repo.root, ".github/x.yml") == repo.root / ".github" / "x.yml"


def test_norm_rel() -> None:
    assert norm_rel("./docs/a.md") == "docs/a.md"
    assert norm_rel("././docs/a.md") == "docs/a.md"
    assert norm_rel("docs/a.md") == "docs/a.md"
    assert norm_rel(".github/x") == ".github/x"


def test_git_never_uses_a_shell(git_repo) -> None:
    repo = git_repo()
    repo.write("a.txt", "a\n")
    repo.commit("base")
    with pytest.raises(GitError):
        git(repo.root, "rev-parse", "--verify", "main; touch pwned")
    assert not (repo.root / "pwned").exists()
    assert git(repo.root, "rev-parse", "--abbrev-ref", "HEAD").strip() == "main"


def test_git_error_names_the_command(git_repo) -> None:
    repo = git_repo()
    with pytest.raises(GitError, match="rev-parse"):
        git(repo.root, "rev-parse", "--verify", "nope")


def test_ls_files_is_cached_plus_untracked_minus_ignored(git_repo) -> None:
    repo = git_repo()
    repo.write(".gitignore", "docs/tmp.md\n")
    repo.write("docs/a.md", "# A\n")
    repo.commit("base")
    repo.write("docs/new.md", "# New\n")
    repo.write("docs/tmp.md", "# Ignored\n")
    repo.write("docs/odd name é.md", "# Odd\n")
    assert ls_files(repo.root) == {".gitignore", "docs/a.md", "docs/new.md", "docs/odd name é.md"}


def test_rev_parse(git_repo) -> None:
    repo = git_repo()
    repo.write("a.txt", "a\n")
    head = repo.commit("base")
    assert rev_parse(repo.root, "main") == head
    assert rev_parse(repo.root, head) == head
    assert rev_parse(repo.root, head[:10]) == head
    assert rev_parse(repo.root, "nope") is None
    assert rev_parse(repo.root, "0" * 40) is None
    assert rev_parse(repo.root, "--all") is None
    assert rev_parse(repo.root, "") is None


def test_is_ancestor(git_repo) -> None:
    repo = git_repo()
    repo.write("a.txt", "a\n")
    first = repo.commit("first")
    repo.write("a.txt", "b\n")
    second = repo.commit("second")
    assert is_ancestor(repo.root, first, second)
    assert not is_ancestor(repo.root, second, first)
    assert not is_ancestor(repo.root, "0" * 40, second)
    assert not is_ancestor(repo.root, "--help", second)


def test_diff_names_non_ancestor(git_repo) -> None:
    """The stamp sits on a sibling branch: the diff is still the working tree against it."""
    repo = git_repo()
    repo.write("a.md", "a\n")
    repo.write("b.md", "b\n")
    repo.write("c.md", "c\n")
    repo.commit("base")
    repo.git("checkout", "-q", "-b", "sibling")
    repo.write("a.md", "a on sibling\n")
    stamp = repo.commit("sibling work")
    repo.git("checkout", "-q", "main")
    repo.write("b.md", "b on main\n")
    repo.commit("main work")
    repo.write("c.md", "c edited, not committed\n")

    assert not is_ancestor(repo.root, stamp, "HEAD")
    assert diff_names(repo.root, stamp) == {"a.md", "b.md", "c.md"}


def test_diff_names_lists_both_sides_of_a_rename(git_repo) -> None:
    repo = git_repo()
    repo.write("docs/old.md", "# Same content, long enough to be detected as a rename\n" * 5)
    stamp = repo.commit("base")
    repo.git("mv", "docs/old.md", "docs/new.md")
    assert diff_names(repo.root, stamp) == {"docs/old.md", "docs/new.md"}


def test_diff_names_missing_commit_is_none(git_repo) -> None:
    repo = git_repo()
    repo.write("a.md", "a\n")
    repo.commit("base")
    assert diff_names(repo.root, "0123456789abcdef0123456789abcdef01234567") is None
    assert diff_names(repo.root, "no-such-ref") is None
    assert diff_names(repo.root, "--output=pwned") is None
    assert not (repo.root / "pwned").exists()


def test_git_bytes_is_stdout_undecoded(git_repo) -> None:
    repo = git_repo()
    raw = b"caf\xc3\xa9\r\n\xff\xfe not utf-8\n"
    (repo.root / "a.bin").write_bytes(raw)
    repo.commit("raw")

    assert git_bytes(repo.root, "cat-file", "blob", "HEAD:a.bin") == raw
    assert git(repo.root, "cat-file", "blob", "HEAD:a.bin") != raw.decode("latin-1"), (
        "git() decodes, git_bytes() does not"
    )
    with pytest.raises(GitError, match="missing"):
        git_bytes(repo.root, "cat-file", "blob", "HEAD:missing")


def test_is_ignored(git_repo, tmp_path: Path) -> None:
    repo = git_repo()
    repo.write(".gitignore", ".env\nbuild/\n:odd\n")
    repo.write("kept.txt", "k\n")
    repo.commit("base")
    repo.write(".env", "x\n")
    repo.write("build/out.txt", "x\n")
    repo.write(":odd", "x\n")
    repo.write("draft.txt", "x\n")

    assert is_ignored(repo.root, ".env")
    assert is_ignored(repo.root, "build/out.txt")
    assert is_ignored(repo.root, "build")
    assert is_ignored(repo.root, ":odd"), "a leading colon is a name, not pathspec magic"
    assert not is_ignored(repo.root, "kept.txt"), "tracked"
    assert not is_ignored(repo.root, "draft.txt"), "untracked, no rule matches"
    assert not is_ignored(repo.root, "b*.txt"), "glob characters are literal"

    repo.write(".gitignore", ".env\nbuild/\n:odd\nkept.txt\n")
    assert not is_ignored(repo.root, "kept.txt"), "a tracked file is never ignored, whatever the rules say"

    plain = tmp_path / "plain"
    plain.mkdir()
    with pytest.raises(GitError):
        is_ignored(plain, "a.txt")


def test_is_ignored_reads_glob_characters_literally_against_the_index(git_repo) -> None:
    """An ignored name that glob-matches a tracked path is still ignored: only the exact tracked path is exempt."""
    repo = git_repo()
    repo.write(".gitignore", "*.secret\n.env*\n:odd*\n")
    repo.write("x.secret", "tracked\n")
    repo.write(".envrc", "tracked\n")
    repo.write(":odd1", "tracked\n")
    repo.git("add", "-f", "x.secret", ".envrc", "./:odd1")
    repo.commit("base")
    for name in ("?.secret", "[x].secret", "*.secret", ".env*", ".env??", ":odd?"):
        repo.write(name, "untracked\n")

    for name in ("?.secret", "[x].secret", "*.secret", ".env*", ".env??", ":odd?"):
        assert is_ignored(repo.root, name), f"{name} glob-matches a tracked path, but is not it"
    for name in ("x.secret", ".envrc", ":odd1"):
        assert not is_ignored(repo.root, name), f"{name} is tracked, although its name is ignored"


# --- the commit a shallow checkout does not have -----------------------------------------------------------


@pytest.fixture
def stamped(git_repo, shallow_clone):
    """(the source repository, its origin, a shallow clone of it, a commit the clone does not have)"""
    repo = git_repo("source")
    for name in ("same", "changed", "deleted", "edited"):
        repo.write(f"docs/{name}.md", f"{name}\n")
    stamp = repo.commit("stamp")
    repo.write("docs/changed.md", "changed since\n")
    repo.write("docs/\u00e4dded.md", "added\n")
    (repo.root / "docs/deleted.md").unlink()
    repo.commit("newest")
    origin, clone = shallow_clone(repo)
    assert rev_parse(clone.root, stamp) is None
    return repo, origin, clone, stamp


def test_fetch_tree_gets_the_changed_files(stamped, tmp_path: Path) -> None:
    _, _, clone, stamp = stamped
    store = tmp_path / "cache" / "store.git"
    clone.write("docs/edited.md", "edited, not committed\n")
    assert not has_tree(store, stamp) and tree_diff_names(clone.root, stamp, store) is None

    assert fetch_tree(clone.root, stamp, store)

    assert has_tree(store, stamp)
    assert tree_diff_names(clone.root, stamp, store) == {
        "docs/changed.md",
        "docs/\u00e4dded.md",
        "docs/deleted.md",
        "docs/edited.md",
    }
    assert not has_commit(clone.root, stamp) and has_commit(clone.root, clone.git("rev-parse", "HEAD").strip())
    assert store.stat().st_mode & 0o777 == 0o700
    held = git(store, "--git-dir=.", "cat-file", "--batch-all-objects", "--batch-check=%(objecttype)").split()
    assert set(held) == {"commit", "tree"}, "no file contents"


def test_fetch_tree_leaves_the_checkouts_git_working(stamped, tmp_path: Path) -> None:
    repo, _, clone, stamp = stamped
    shallow = (clone.root / ".git/shallow").read_bytes()

    assert fetch_tree(clone.root, stamp, tmp_path / "store.git")

    assert (clone.root / ".git/shallow").read_bytes() == shallow
    repo.write("docs/later.md", "later\n")
    repo.commit("main moves on")
    repo.git("push", "-q", "origin", "main")
    clone.write("docs/mine.md", "mine\n")
    clone.commit("the session's own")
    clone.git("fetch", "-q", "origin", "main")
    clone.git("merge-base", "HEAD", "origin/main")
    clone.git("merge", "-q", "--no-edit", "origin/main")
    assert (clone.root / "docs/later.md").is_file() and (clone.root / "docs/mine.md").is_file()
    assert (clone.root / ".git/shallow").read_bytes() == shallow


def test_fetch_tree_fetches_once_and_a_second_commit_beside_it(
    stamped, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    repo, _, clone, stamp = stamped
    newest, store = repo.git("rev-parse", "HEAD").strip(), tmp_path / "store.git"
    assert fetch_tree(clone.root, stamp, store)
    packs = store / "objects/pack"
    kept = {path.name for path in packs.iterdir()}
    left = [store / "shallow.lock", packs / "tmp_pack_Ab1", packs / "tmp_idx_Ab1"]  # a git killed at its time limit
    for path in left:
        path.touch()
    assert fetch_tree(clone.root, newest, store)
    assert not [path for path in left if path.exists()]
    assert kept < {path.name for path in packs.iterdir()}, "the packs of the first fetch are still there"
    assert tree_diff_names(clone.root, newest, store) == set()

    monkeypatch.setattr(repo_module, "_fetch", lambda *args: pytest.fail("fetched again"))
    assert fetch_tree(clone.root, stamp, store) and fetch_tree(clone.root, newest, store)


@pytest.mark.parametrize("sha", ["--upload-pack=x", "HEAD", "", "a" * 39, "g" * 40, "a" * 40 + "\n"])
def test_fetch_tree_refuses_what_is_not_a_sha(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, sha: str) -> None:
    monkeypatch.setattr(repo_module, "_exec", lambda *args, **kw: pytest.fail("git was called"))
    store = tmp_path / "store.git"
    assert fetch_tree(tmp_path, sha, store) is False
    assert has_commit(tmp_path, sha) is False and has_tree(store, sha) is False
    assert tree_diff_names(tmp_path, sha, store) is None


def test_fetch_tree_fails_without_raising(stamped, tmp_path: Path) -> None:
    _, _, clone, stamp = stamped
    store = tmp_path / "store.git"
    assert fetch_tree(clone.root, "0123456789" * 4, store) is False, "origin does not have it"
    clone.git("remote", "set-url", "origin", str(tmp_path / "nowhere.git"))
    assert fetch_tree(clone.root, stamp, store) is False
    clone.git("remote", "remove", "origin")
    assert fetch_tree(clone.root, stamp, store) is False
    (tmp_path / "file").write_text("x")
    assert fetch_tree(clone.root, stamp, tmp_path / "file" / "store.git") is False


@pytest.mark.parametrize(("limit_s", "stall_s"), [(1.0, 60), (60.0, 1)], ids=["our-limit", "gits-own-limit"])
def test_a_server_that_goes_silent_leaves_no_git_behind(
    stamped, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, limit_s: float, stall_s: int
) -> None:
    # git's own limit is the one that counts when a one-shot command ended before its fetch
    for name in ("http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY"):
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setattr(repo_module, "_STALL_S", stall_s)
    _, _, clone, stamp = stamped
    store = tmp_path / "store.git"
    with socket.create_server(("127.0.0.1", 0)) as silent:  # takes the connection and never answers
        address = f"127.0.0.1:{silent.getsockname()[1]}/x.git"
        clone.git("remote", "set-url", "origin", f"http://{address}")
        started = time.monotonic()
        assert fetch_tree(clone.root, stamp, store, timeout_s=limit_s) is False
        assert time.monotonic() - started < 30
        silent.settimeout(5)
        silent.accept()[0].close()  # git had got as far as the server

        def running() -> bool:
            return address in subprocess.run(["ps", "-axww", "-o", "command="], capture_output=True, text=True).stdout

        by = time.monotonic() + 10
        while running():
            assert time.monotonic() < by, "a git process is still there"
            time.sleep(0.05)
    if fcntl is not None:
        with (store / "doc-search.lock").open("r+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)  # raises when somebody holds it


@pytest.mark.skipif(fcntl is None, reason="needs flock")
def test_a_held_store_is_busy_not_failed(stamped, tmp_path: Path) -> None:
    _, _, clone, stamp = stamped
    store = tmp_path / "store.git"
    store.mkdir()
    with (store / "doc-search.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        with pytest.raises(StoreBusy):
            fetch_tree(clone.root, stamp, store, timeout_s=0.05)

    assert fetch_tree(clone.root, stamp, store)


class GitOverHttp:
    """A git server over HTTP (git's own CGI) that wants a user and a password; keeps the headers it was sent."""

    def __init__(self, root: Path, login: str) -> None:
        self.headers: list[dict[str, str]] = []
        self.moved_to: str | None = None  # another server's address: every request is sent there
        self.login = "Basic " + base64.b64encode(login.encode()).decode()
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                outer.headers.append(dict(self.headers))
                body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                if outer.moved_to is not None:
                    self.send_response(302)
                    self.send_header("Location", f"http://{outer.moved_to}{self.path}")
                    self.end_headers()
                    return
                if self.headers.get("Authorization") != outer.login:
                    self.send_response(401)
                    self.send_header("WWW-Authenticate", 'Basic realm="git"')
                    self.end_headers()
                    return
                path, _, query = self.path.partition("?")
                env = {
                    "GIT_PROJECT_ROOT": str(root),
                    "GIT_HTTP_EXPORT_ALL": "1",
                    "PATH_INFO": path,
                    "QUERY_STRING": query,
                    "REQUEST_METHOD": self.command,
                    "CONTENT_TYPE": self.headers.get("Content-Type", ""),
                    "CONTENT_LENGTH": str(len(body)),
                    "HTTP_CONTENT_ENCODING": self.headers.get("Content-Encoding", ""),
                    "HTTP_GIT_PROTOCOL": self.headers.get("Git-Protocol", ""),
                    "PATH": os.environ["PATH"],
                    "GIT_CONFIG_NOSYSTEM": "1",
                    "GIT_CONFIG_GLOBAL": "/dev/null",
                }
                done = subprocess.run(["git", "http-backend"], env=env, input=body, capture_output=True)
                head, _, answer = done.stdout.partition(b"\r\n\r\n")
                fields = dict(line.split(": ", 1) for line in head.decode().split("\r\n"))
                self.send_response(int(fields.pop("Status", "200").split()[0]))
                for name, value in fields.items():
                    self.send_header(name, value)
                self.end_headers()
                self.wfile.write(answer)

            do_POST = do_GET

            def log_message(self, *args: object) -> None:
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.address = f"127.0.0.1:{self.server.server_port}/origin.git"
        threading.Thread(target=self.server.serve_forever, args=(0.02,), daemon=True).start()


PASSWORD, IN_URL = "s3cret/%", "s3cret%2F%25"


@pytest.fixture
def over_http(stamped, monkeypatch: pytest.MonkeyPatch) -> Iterator[GitOverHttp]:
    for name in ("http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY"):
        monkeypatch.delenv(name, raising=False)
    _, origin, clone, _ = stamped
    made = GitOverHttp(origin.root.parent, f"me:{PASSWORD}")
    clone.git("remote", "set-url", "origin", f"http://me:{IN_URL}@{made.address}")
    yield made
    made.server.shutdown()
    made.server.server_close()


def test_a_password_in_the_address_is_nowhere_to_be_read(
    stamped, over_http: GitOverHttp, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture
) -> None:
    _, _, clone, stamp = stamped
    store, trace, kept = tmp_path / "store.git", tmp_path / "trace", tmp_path / "kept"
    clone.git("config", "credential.helper", f"!cat >> '{kept}'; :")  # as a keychain that would save the password
    monkeypatch.setenv("GIT_TRACE", str(trace))  # every command line, the ones git starts itself included
    caplog.set_level("DEBUG")

    assert fetch_tree(clone.root, stamp, store)

    assert over_http.login in [headers.get("Authorization") for headers in over_http.headers]
    lines = trace.read_text()
    assert "remote-http" in lines and "s3cret" not in lines
    files = [path.read_bytes() for path in store.rglob("*") if path.is_file()]
    assert files and not [data for data in files if b"s3cret" in data or b"127.0.0.1" in data]
    assert not kept.exists(), "no other helper was told the password"

    clone.git("remote", "set-url", "origin", f"http://me:wrong-{IN_URL}@{over_http.address}")
    assert fetch_tree(clone.root, "0123456789" * 4, store) is False
    assert "s3cret" not in trace.read_text() and "s3cret" not in caplog.text


def test_the_password_is_for_origins_host_alone(stamped, over_http: GitOverHttp, tmp_path: Path) -> None:
    _, origin, clone, stamp = stamped
    env = repo_module._env({**repo_module._origin(clone.root), **repo_module._no_prompts(clone.root)})

    def asked(protocol: str, host: str) -> str:
        question = f"protocol={protocol}\nhost={host}\n\n"
        command = ["git", "credential", "fill"]
        return subprocess.run(command, cwd=tmp_path, env=env, input=question, capture_output=True, text=True).stdout

    host = over_http.address.partition("/")[0]
    assert f"password={PASSWORD}\n" in asked("http", host)
    for protocol, other in (("https", host), ("http", "127.0.0.1"), ("http", "other.example"), ("http", "proxy:3128")):
        assert "password" not in asked(protocol, other), other

    # origin sends git on to another server that asks for a login
    second = GitOverHttp(origin.root.parent, f"me:{PASSWORD}")
    over_http.moved_to = second.address.partition("/")[0]
    try:
        assert fetch_tree(clone.root, stamp, tmp_path / "store.git") is False
    finally:
        second.server.shutdown()
        second.server.server_close()
    assert second.headers and not [headers for headers in second.headers if "Authorization" in headers]


def test_nobody_is_asked(stamped, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    _, _, clone, _ = stamped
    for name in ("GIT_SSH_COMMAND", "GIT_SSH"):
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setenv("GIT_ASKPASS", "/bin/ask")

    def ssh() -> str:
        return repo_module._no_prompts(clone.root)["GIT_SSH_COMMAND"]

    quiet = repo_module._env(repo_module._no_prompts(clone.root))
    assert (quiet["GIT_ASKPASS"], quiet["SSH_ASKPASS_REQUIRE"], quiet["GIT_TERMINAL_PROMPT"]) == ("", "never", "0")
    # the user's own ssh, in git's order: GIT_SSH_COMMAND, core.sshCommand, GIT_SSH
    assert ssh() == "ssh -o BatchMode=yes"
    monkeypatch.setenv("GIT_SSH", "/opt/my ssh")
    assert ssh() == "'/opt/my ssh' -o BatchMode=yes"
    clone.git("config", "core.sshCommand", "ssh -i key")
    assert ssh() == "ssh -i key -o BatchMode=yes"
    monkeypatch.setenv("GIT_SSH_COMMAND", "ssh -F mine")
    assert ssh() == "ssh -F mine -o BatchMode=yes"

    # and the fetch really uses it
    log = tmp_path / "ssh-args"
    monkeypatch.setenv("GIT_SSH_COMMAND", f"echo >> '{log}'")
    clone.git("remote", "set-url", "origin", "git@nowhere.invalid:x.git")
    assert fetch_tree(clone.root, "0123456789" * 4, tmp_path / "store.git") is False
    assert "-o BatchMode=yes" in log.read_text() and "git@nowhere.invalid" in log.read_text()


def test_the_checkouts_and_the_callers_git_settings_count(
    stamped, over_http: GitOverHttp, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _, _, clone, stamp = stamped
    clone.git("config", "http.extraHeader", "X-Checkout: 1")
    monkeypatch.setenv("GIT_CONFIG_COUNT", "2")
    monkeypatch.setenv("GIT_CONFIG_KEY_0", "http.extraHeader")
    monkeypatch.setenv("GIT_CONFIG_VALUE_0", "X-Caller: 1")
    monkeypatch.setenv("GIT_CONFIG_KEY_1", "http.userAgent")
    monkeypatch.setenv("GIT_CONFIG_VALUE_1", "caller/1")

    assert fetch_tree(clone.root, stamp, tmp_path / "store.git")

    for headers in over_http.headers:
        assert (headers.get("X-Checkout"), headers.get("X-Caller"), headers.get("User-Agent")) == ("1", "1", "caller/1")
    assert over_http.headers and os.environ["GIT_CONFIG_COUNT"] == "2"
