"""Repository helpers: finding the repository, its worktrees, confined paths, and argv-only git.

Every git call here is an argv list run without a shell, with the discovery overrides
(`GIT_DIR`, `GIT_WORK_TREE`, ...) removed so the call acts on the directory it was given,
and without optional index locks so a read never contends with the user's own git.
"""

from __future__ import annotations

import os
import re
import shlex
import signal
import subprocess
import time
from collections.abc import Iterator, Mapping
from contextlib import contextmanager, suppress
from dataclasses import dataclass
from pathlib import Path
from typing import NamedTuple
from urllib.parse import unquote, urlsplit

from .buildlock import _try_until, fcntl

GIT_TIMEOUT_SECONDS = 120

# Variables that make git look somewhere other than the directory it runs in.
_DISCOVERY_VARS = frozenset({"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR"})


class GitError(RuntimeError):
    """A git command failed, timed out or could not be started."""


class StoreBusy(GitError):
    """Another process holds the store's lock: the commit is not here yet, which is no failure to remember."""


class NotARepo(Exception):
    """The directory is not inside a git work tree."""


class _Done(NamedTuple):
    rc: int
    out: str
    err: str


def _env(extra: Mapping[str, str] | None) -> dict[str, str]:
    env = {key: value for key, value in os.environ.items() if key not in _DISCOVERY_VARS}
    env.update(extra or {})
    env["GIT_OPTIONAL_LOCKS"] = "0"
    env["GIT_TERMINAL_PROMPT"] = "0"
    return env


def _exec(
    top: Path, args: tuple[str, ...], extra: Mapping[str, str] | None = None
) -> subprocess.CompletedProcess[bytes]:
    try:
        return subprocess.run(
            ["git", *args],
            cwd=top,
            env=_env(extra),
            stdin=subprocess.DEVNULL,
            capture_output=True,
            timeout=GIT_TIMEOUT_SECONDS,
            check=False,
        )
    except subprocess.TimeoutExpired as err:
        raise GitError(f"git {' '.join(args)} timed out after {GIT_TIMEOUT_SECONDS}s") from err
    except OSError as err:  # no git binary, or no such directory
        raise GitError(f"cannot run git in {top}: {err}") from err


def _run(top: Path, args: tuple[str, ...]) -> _Done:
    done = _exec(top, args)
    return _Done(done.returncode, done.stdout.decode("utf-8", "replace"), done.stderr.decode("utf-8", "replace"))


def git(top: Path, *args: str) -> str:
    """Run `git <args>` in `top` and return stdout. Raises GitError on a non-zero exit."""
    done = _run(Path(top), args)
    if done.rc != 0:
        raise GitError(f"git {' '.join(args)} failed ({done.rc}): {done.err.strip()}")
    return done.out


def git_bytes(top: Path, *args: str) -> bytes:
    """Run `git <args>` in `top` and return stdout undecoded (a blob's bytes). Raises GitError on a non-zero exit."""
    done = _exec(Path(top), args)
    if done.returncode != 0:
        raise GitError(
            f"git {' '.join(args)} failed ({done.returncode}): {done.stderr.decode('utf-8', 'replace').strip()}"
        )
    return done.stdout


def norm_rel(path: str) -> str:
    """A repo-relative path without leading `./` segments."""
    while path.startswith("./"):
        path = path[2:]
    return path


@dataclass(frozen=True)
class RepoInfo:
    """Where a repository is: the launch worktree's top and the git dir every worktree shares."""

    top: Path
    common_dir: Path

    @classmethod
    def from_cwd(cls, cwd: Path) -> RepoInfo:
        cwd = Path(cwd)
        try:
            out = git(cwd, "rev-parse", "--show-toplevel", "--git-common-dir")
        except GitError as err:
            raise NotARepo(f"not inside a git work tree: {cwd}") from err
        lines = out.splitlines()
        if len(lines) != 2:
            raise NotARepo(f"not inside a git work tree: {cwd}")
        common = Path(lines[1])
        if not common.is_absolute():  # relative to the directory git ran in
            common = cwd / common
        return cls(top=Path(lines[0]).resolve(), common_dir=common.resolve())


def worktrees(repo: RepoInfo) -> list[Path]:
    """The real paths of the repository's worktrees, the main one first.

    Bare entries and worktrees whose directory has been deleted (prunable) are left out:
    there is nothing to search in them.
    """
    found: list[Path] = []
    for block in git(repo.top, "worktree", "list", "--porcelain").split("\n\n"):
        lines = block.strip().splitlines()
        if not lines or not lines[0].startswith("worktree "):
            continue
        if any(line == "bare" or line.startswith("prunable") for line in lines[1:]):
            continue
        path = Path(lines[0][len("worktree ") :]).resolve()
        if path not in found:
            found.append(path)
    return found


def resolve_worktree(repo: RepoInfo, requested: str | None, default: Path | None = None) -> Path:
    """The worktree a request names. `None` (or an empty string) is `default`, else the launch top.

    A relative path is read against `default` (else the launch top), so `.` means the default. A
    path that is not exactly one of the repository's worktrees is refused, so a tool argument
    cannot point at another directory. A `default` other than the launch top is checked the same
    way on every use: a worktree removed after the server started is refused, not searched.
    """
    base = default if default is not None else repo.top
    if requested is None or not requested.strip():
        if base != repo.top and base not in worktrees(repo):
            raise ValueError(f"the default worktree {base} is no longer a worktree of this repository; pass worktree")
        return base
    path = Path(requested)
    if not path.is_absolute():
        path = base / path
    try:
        real = path.resolve()
    except (OSError, RuntimeError) as err:
        raise ValueError(f"not a worktree of this repository: {requested}") from err
    if real not in worktrees(repo):
        raise ValueError(f"not a worktree of this repository: {requested}")
    return real


def client_worktree(repo: RepoInfo, path: str | None) -> Path | None:
    """The worktree of this repository that holds `path` (an MCP client's working directory), or None.

    None for an empty path, a directory git cannot read, another repository, or a worktree that
    `git worktree list` does not list: the caller then keeps the launch top.
    """
    if path is None or not path.strip():
        return None
    try:
        found = RepoInfo.from_cwd(Path(path))
    except (NotARepo, OSError):
        return None
    if found.common_dir != repo.common_dir:
        return None
    try:
        return found.top if found.top in worktrees(repo) else None
    except GitError:
        return None


def _has_dot_git(parts: tuple[str, ...] | list[str]) -> bool:
    # case-insensitive: on the default macOS filesystem `.GIT` is `.git`
    return any(part.lower() == ".git" for part in parts)


def confine(top: Path, rel: str) -> Path:
    """The real path of `rel` under `top`, or ValueError when it is not safely inside.

    Refused: an empty or NUL-bearing path, an absolute path, any `..` component, any
    `.git` component (also after symlinks are resolved), and a path whose resolution
    leaves `top`. A path that does not exist yet is fine: that is the caller's "not found".
    """
    if not rel or "\0" in rel:
        raise ValueError(f"invalid path: {rel!r}")
    if os.path.isabs(rel):
        raise ValueError(f"absolute paths are not allowed: {rel}")
    parts = rel.split("/")
    if ".." in parts:
        raise ValueError(f"path escapes the worktree: {rel}")
    if _has_dot_git(parts):
        raise ValueError(f"path is inside .git: {rel}")
    try:
        real_top = Path(top).resolve()
        real = (real_top / rel).resolve()
    except (OSError, RuntimeError) as err:  # e.g. a symlink loop
        raise ValueError(f"cannot resolve path: {rel}") from err
    try:
        inner = real.relative_to(real_top)
    except ValueError:
        raise ValueError(f"path leaves the worktree: {rel}") from None
    if _has_dot_git(inner.parts):
        raise ValueError(f"path resolves into .git: {rel}")
    return real


def rev_parse(top: Path, ref: str) -> str | None:
    """The full sha of the commit `ref` names, or None when there is no such commit locally."""
    if not ref or ref.startswith("-") or "\0" in ref:
        return None
    done = _run(Path(top), ("rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}"))
    sha = done.out.strip()
    return sha if done.rc == 0 and sha else None


def is_ancestor(top: Path, a: str, b: str) -> bool:
    """True when commit `a` is an ancestor of (or equal to) `b`. A missing commit is False."""
    if a.startswith("-") or b.startswith("-"):
        return False
    return _run(Path(top), ("merge-base", "--is-ancestor", a, b)).rc == 0


def is_ignored(top: Path, rel: str) -> bool:
    """True when git ignores the repo-relative path `rel` in `top`: untracked and matched by an ignore rule.

    A tracked file is never ignored (whatever the rules say), nor is an untracked one no rule matches.
    The path is literal. Tracked means ls-files prints exactly `rel` for a `:(literal)` pathspec: plain
    check-ignore matches the path against the index as a glob, so `?.secret` would pass as a tracked
    `x.secret`. The rules are then asked with `--no-index`, where the `./` keeps a leading `:` from
    being read as pathspec magic (check-ignore refuses `--literal-pathspecs`). Raises GitError when git
    cannot answer.
    """
    tracked = _run(Path(top), ("ls-files", "--cached", "-z", "--", f":(literal){rel}"))
    if tracked.rc != 0:
        raise GitError(f"git ls-files {rel} failed ({tracked.rc}): {tracked.err.strip()}")
    if rel in tracked.out.split("\0"):
        return False
    done = _run(Path(top), ("check-ignore", "--no-index", "-q", "--", f"./{rel}"))
    if done.rc in (0, 1):  # 0: ignored, 1: not ignored
        return done.rc == 0
    raise GitError(f"git check-ignore {rel} failed ({done.rc}): {done.err.strip()}")


def ls_files(top: Path) -> set[str]:
    """Tracked and untracked-but-not-ignored paths, relative to `top`."""
    out = git(top, "ls-files", "--cached", "--others", "--exclude-standard", "-z")
    return {path for path in out.split("\0") if path}


def diff_names(top: Path, commit: str) -> set[str] | None:
    """Paths that differ between the working tree and `commit` (a rename lists both names).

    Needs no ancestry: `commit` may sit on a sibling branch. None when the commit is not
    present locally.
    """
    sha = rev_parse(top, commit)
    if sha is None:
        return None
    out = git(top, "diff", "--name-only", "--no-renames", "-z", sha, "--")
    return {path for path in out.split("\0") if path}


# -- a commit this checkout does not have ------------------------------------------------------------------------
#
# A shallow clone lacks the commit a cloud corpus was built from, and fetching it there would write
# `.git/shallow`, after which the clone cannot merge its own base branch. So its file list (no file contents) goes
# into a *store*: a bare repository of doc-search's own.

_FULL_SHA = re.compile(r"[0-9a-fA-F]{40}")
_STORE_LOCK = "doc-search.lock"
_STORE_REMOTE = "stamp"  # a name only: its address is in the environment of one git call, never in the store
_IN_STORE = ("--git-dir=.",)  # explicit, so `safe.bareRepository=explicit` takes it too
_STALL_S = 15  # an HTTP fetch that gets less than a byte a second for this long ends itself
_NO_LAZY_FETCH = {"GIT_NO_LAZY_FETCH": "1"}  # else a partial clone fetches what it is only asked about

# What git asks for origin's user and password. They come from the environment, so no command line shows them.
_ORIGIN_LOGIN = (
    """!f() { test "$1" = get && printf 'username=%s\\npassword=%s\\n' """
    """"$DOC_SEARCH_ORIGIN_USER" "$DOC_SEARCH_ORIGIN_PASSWORD"; }; f"""
)


def has_commit(top: Path, sha: str) -> bool:
    """Whether the checkout `top` itself has the commit `sha` (40 hexadecimal characters), without fetching it."""
    if not _FULL_SHA.fullmatch(sha):
        return False
    return _exec(Path(top), ("cat-file", "-e", f"{sha}^{{commit}}"), _NO_LAZY_FETCH).returncode == 0


def has_tree(store: Path, sha: str) -> bool:
    """Whether `store` holds the whole file list of the commit `sha`."""
    return bool(_FULL_SHA.fullmatch(sha)) and _stored_tree(Path(store), sha) is not None


def fetch_tree(top: Path, sha: str, store: Path, timeout_s: float = 15.0) -> bool:
    """Fetch the commit `sha` of `top`'s `origin` into `store`, without file contents; True when it is there.

    `top`'s own `.git` is never written. False on any failure, and for a `sha` that is not 40 hexadecimal
    characters. One process at a time uses a store: StoreBusy when another still holds it after `timeout_s`.
    The address of `origin` may hold a password, so it is on no command line, in no file and in no error.
    """
    store = Path(store)
    if not _FULL_SHA.fullmatch(sha):
        return False
    try:
        with _store_lock(store, timeout_s) as fds:
            if _stored_tree(store, sha) is None:
                _fetch(Path(top), sha, store, timeout_s, fds)
            return _stored_tree(store, sha) is not None
    except StoreBusy:
        raise
    except (GitError, OSError, ValueError, LookupError):
        return False


def tree_diff_names(top: Path, sha: str, store: Path) -> set[str] | None:
    """`diff_names` for a commit that only `store` has: paths that differ between the working tree and `sha`.

    None when the store does not have it.
    """
    there = _stored_tree(Path(store), sha) if _FULL_SHA.fullmatch(sha) else None
    if there is None:
        return None
    here = _tree_entries(git(top, "ls-tree", "-r", "-z", "--full-tree", "HEAD"))
    edited = git(top, "diff", "--name-only", "--no-renames", "-z", "HEAD", "--")
    return {entry.partition("\t")[2] for entry in there ^ here} | {path for path in edited.split("\0") if path}


def _tree_entries(listing: str) -> set[str]:
    return {entry for entry in listing.split("\0") if entry}  # "<mode> <type> <sha>\t<path>"


def _stored_tree(store: Path, sha: str) -> set[str] | None:
    if not (store / "HEAD").is_file():
        return None
    done = _exec(store, (*_IN_STORE, "ls-tree", "-r", "-z", "--full-tree", sha), _NO_LAZY_FETCH)
    return _tree_entries(done.stdout.decode("utf-8", "replace")) if done.returncode == 0 else None


@contextmanager
def _store_lock(store: Path, wait_s: float) -> Iterator[tuple[int, ...]]:
    """Hold `store` alone. Yields the lock's descriptor for the git child to inherit: when this process ends first
    (a one-shot command), the lock stays until that git is done."""
    store.mkdir(mode=0o700, parents=True, exist_ok=True)
    store.chmod(0o700)
    if fcntl is None:
        yield ()
        return
    fd = os.open(store / _STORE_LOCK, os.O_RDWR | os.O_CREAT, 0o600)
    try:
        if not _try_until(fd, time.monotonic() + wait_s):
            raise StoreBusy("another process is fetching into the store")
        try:
            yield (fd,)
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
    finally:
        os.close(fd)


def _fetch(top: Path, sha: str, store: Path, timeout_s: float, fds: tuple[int, ...]) -> None:
    extra = {**_origin(top), **_no_prompts(top)}
    if not (store / "HEAD").is_file():
        git(store, "init", "--quiet", "--bare", "--template=", ".")
    # what a fetch killed at its time limit left: the first two stop every later one, the packs would only pile up
    for left in (store / "shallow.lock", store / "config.lock", *store.glob("objects/pack/tmp_*")):
        left.unlink(missing_ok=True)
    settings = ("maintenance.auto=false", "gc.auto=0")  # nothing refers to the commit: gc would drop it
    settings += ("http.lowSpeedLimit=1", f"http.lowSpeedTime={_STALL_S}")
    args = ("fetch", "--quiet", "--depth=1", "--no-tags", "--no-write-fetch-head", "--filter=blob:none")
    given = [part for setting in settings for part in ("-c", setting)]
    command = ["git", *_IN_STORE, *given, *args, _STORE_REMOTE, sha]
    # A session of its own, so that what git starts can be ended with it, and no terminal to ask on. What git says
    # is dropped: it may hold the address.
    nowhere = subprocess.DEVNULL
    child = subprocess.Popen(
        command,
        cwd=store,
        env=_env(extra),
        stdin=nowhere,
        stdout=nowhere,
        stderr=nowhere,
        pass_fds=fds,
        start_new_session=True,
    )
    try:
        child.wait(timeout_s)
    except subprocess.TimeoutExpired:
        pass
    finally:
        if child.poll() is None:
            _end_group(child)


def _end_group(child: subprocess.Popen[bytes]) -> None:
    """End `child`, which leads a process group, and everything it started."""
    with suppress(OSError):  # gone by itself meanwhile
        if hasattr(os, "killpg"):
            os.killpg(child.pid, signal.SIGKILL)
        else:  # Windows
            child.kill()
    child.wait()


def _no_prompts(top: Path) -> dict[str, str]:
    """The environment in which neither git nor ssh asks a person. ssh stays the user's own command."""
    ssh = os.environ.get("GIT_SSH_COMMAND") or _run(top, ("config", "--get", "core.sshCommand")).out.strip()
    ssh = ssh or shlex.quote(os.environ.get("GIT_SSH") or "ssh")
    return {
        "GIT_ASKPASS": "",
        "SSH_ASKPASS_REQUIRE": "never",
        "GCM_INTERACTIVE": "never",
        "GIT_SSH_COMMAND": f"{ssh} -o BatchMode=yes",
    }


def _origin(top: Path) -> dict[str, str]:
    """The environment that tells a git running in the store where `top`'s `origin` is and how to reach it: its
    address, and the checkout's own `http.*` and `credential.*` settings."""
    url = git(top, "remote", "get-url", "origin").removesuffix("\n")
    settings = _checkout_settings(top)
    # the caller's own come after the checkout's, as git ranks them
    for i in range(int(os.environ.get("GIT_CONFIG_COUNT") or 0)):
        settings.append((os.environ[f"GIT_CONFIG_KEY_{i}"], os.environ[f"GIT_CONFIG_VALUE_{i}"]))
    env: dict[str, str] = {}
    parts = urlsplit(url)
    login, _, host = parts.netloc.rpartition("@")
    if parts.scheme in ("http", "https") and ":" in login:
        # git puts the address on its helper's command line, so the password travels apart
        url = url.replace(f"{login}@", "", 1)
        user, _, password = login.partition(":")
        env["DOC_SEARCH_ORIGIN_USER"], env["DOC_SEARCH_ORIGIN_PASSWORD"] = unquote(user), unquote(password)
        settings.append(("credential.helper", ""))  # drops the user's: one of them might save the password
        settings.append((f"credential.{parts.scheme}://{host}.helper", _ORIGIN_LOGIN))  # no proxy, no other host
    settings.append((f"remote.{_STORE_REMOTE}.url", url))
    for i, (key, value) in enumerate(settings):
        env[f"GIT_CONFIG_KEY_{i}"], env[f"GIT_CONFIG_VALUE_{i}"] = key, value
    return {**env, "GIT_CONFIG_COUNT": str(len(settings))}


def _checkout_settings(top: Path) -> list[tuple[str, str]]:
    """`top`'s own `http.*` and `credential.*` settings. The user's and the system's reach every git anyway."""
    done = _run(top, ("config", "--show-scope", "-z", "--get-regexp", r"^(http|credential)\."))
    fields = done.out.split("\0")
    found: list[tuple[str, str]] = []
    for scope, setting in zip(fields[::2], fields[1::2]):
        if scope in ("local", "worktree"):
            key, newline, value = setting.partition("\n")
            found.append((key, value if newline else "true"))  # a key with no value is a true
    return found
