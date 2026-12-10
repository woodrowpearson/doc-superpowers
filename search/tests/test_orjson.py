"""The stand-in for orjson (`doc_search._orjson`): semble and vicinity never reach the real package.

Every orjson release up to 3.13.0 has unpatched memory corruption and key-confusion advisories
(PYSEC-2026-4403 to PYSEC-2026-4406), so the lock leaves it out and the standard library's json answers.
"""

from __future__ import annotations

import ast
import importlib.util
import json
import subprocess
import sys
import tomllib
from dataclasses import dataclass
from pathlib import Path

import pytest
import semble.cache
import semble.index.index
import vicinity.vicinity
from semble.types import Chunk

from doc_search import _orjson

SEARCH = Path(__file__).resolve().parents[1]


def test_the_lock_has_no_orjson() -> None:
    lock = tomllib.loads((SEARCH / "uv.lock").read_text(encoding="utf-8"))
    assert "orjson" not in {package["name"] for package in lock["package"]}
    project = tomllib.loads((SEARCH / "pyproject.toml").read_text(encoding="utf-8"))
    assert "orjson" in project["tool"]["uv"]["exclude-dependencies"]


@pytest.mark.parametrize("module", [semble.cache, semble.index.index, vicinity.vicinity])
def test_semble_and_vicinity_use_the_stand_in(module: object) -> None:
    assert module.orjson is _orjson  # type: ignore[attr-defined]


def test_importing_any_doc_search_module_registers_it_first() -> None:
    code = "import doc_search.engines, sys; print(sys.modules['orjson'].__name__)"
    out = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, check=True)
    assert out.stdout.strip() == "doc_search._orjson"


def test_only_the_calls_the_stand_in_covers_are_made() -> None:
    """A semble or vicinity upgrade that passes an option, or uses another name, fails here."""
    used: set[str] = set()
    for package in ("semble", "vicinity"):
        root = Path(importlib.util.find_spec(package).origin).parent  # type: ignore[union-attr, arg-type]
        for path in root.rglob("*.py"):
            for node in ast.walk(ast.parse(path.read_text(encoding="utf-8"))):
                if isinstance(node, ast.ImportFrom) and node.module == "orjson":
                    used |= {alias.name for alias in node.names}
                if isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name) and node.value.id == "orjson":
                    used.add(node.attr)
                if (
                    isinstance(node, ast.Call)
                    and isinstance(node.func, ast.Attribute)
                    and isinstance(node.func.value, ast.Name)
                    and node.func.value.id == "orjson"
                ):
                    assert len(node.args) == 1 and not node.keywords, f"{path}:{node.lineno} passes an option"
    assert used == {"dumps", "loads", "JSONDecodeError", "JSONEncodeError"}


def test_round_trip_and_bytes() -> None:
    chunk = Chunk(content='é "q"\n\t\x01  </x>', file_path="src/a.py", start_line=1, end_line=2, language=None)
    data = _orjson.dumps([chunk])
    assert data == (
        '[{"content":"é \\"q\\"\\n\\t\\u0001  </x>","file_path":"src/a.py",'
        '"start_line":1,"end_line":2,"language":null}]'
    ).encode()
    assert [Chunk.from_dict(item) for item in _orjson.loads(data)] == [chunk]


def test_strings_then_numbers_and_deep_arrays_survive() -> None:
    """The shapes of PYSEC-2026-4404 and PYSEC-2026-4406."""
    mixed = [["x" * n, *range(n % 40)] for n in range(0, 3000, 7)]
    deep: list[object] = []
    for _ in range(200):
        deep = ["y" * 50, deep]
    for value in (mixed, deep):
        assert json.loads(_orjson.dumps(value)) == value


def test_keys_are_compared_not_only_hashed() -> None:
    """The collision published for PYSEC-2026-4403: the second key must not be read as the first."""
    assert _orjson.loads(b'{"admin":false}') == {"admin": False}
    assert _orjson.loads(b'{"group:tkim2bobgfja6gmln7n":true}') == {"group:tkim2bobgfja6gmln7n": True}


@dataclass
class Odd:
    value: object


@pytest.mark.parametrize("value", [object(), {1, 2}, Odd(object()), Odd, float("nan"), "\ud800"])
def test_what_json_cannot_hold_is_a_json_encode_error(value: object) -> None:
    with pytest.raises(_orjson.JSONEncodeError) as caught:
        _orjson.dumps(value)
    assert isinstance(caught.value, TypeError)


@pytest.mark.parametrize("data", [b"", b"{", b"\xff", b'{"a":"\xff"}', "nope"])
def test_bad_input_is_a_json_decode_error(data: bytes | str) -> None:
    with pytest.raises(json.JSONDecodeError):
        _orjson.loads(data)
