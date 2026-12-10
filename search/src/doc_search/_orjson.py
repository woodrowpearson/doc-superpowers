"""A stand-in for `orjson` on the standard library's json.

semble and vicinity import orjson to save and load an index. No orjson release fixes PYSEC-2026-4403 to
PYSEC-2026-4406 (memory corruption in `dumps`, swapped keys in `loads`), and an index holds the text and the file
names of whatever repository is indexed, so pyproject.toml excludes the package and `doc_search/__init__.py`
registers this module under its name before anything imports semble.

It covers the two calls they make, `dumps(obj)` and `loads(data)` without options, and the two exceptions they
name. An index written by either implementation is read by the other.
"""

from __future__ import annotations

import json
import sys
from dataclasses import fields, is_dataclass
from typing import Any

JSONDecodeError = json.JSONDecodeError


class JSONEncodeError(TypeError):
    """A value JSON cannot hold (orjson's is a TypeError too)."""


def _dataclass(obj: Any) -> dict[str, Any]:
    if is_dataclass(obj) and not isinstance(obj, type):
        return {field.name: getattr(obj, field.name) for field in fields(obj)}
    raise TypeError(f"Type is not JSON serializable: {type(obj).__name__}")


def dumps(obj: Any) -> bytes:
    """Compact UTF-8 JSON, as orjson writes it; dataclasses are written as objects."""
    try:
        text = json.dumps(obj, default=_dataclass, ensure_ascii=False, allow_nan=False, separators=(",", ":"))
        return text.encode("utf-8")
    except (TypeError, ValueError, RecursionError) as err:  # ValueError: NaN, a cycle, a lone surrogate
        raise JSONEncodeError(str(err)) from err


def loads(data: bytes | bytearray | memoryview | str) -> Any:
    if not isinstance(data, str):
        try:
            data = bytes(data).decode("utf-8")
        except UnicodeDecodeError as err:
            raise JSONDecodeError(f"not valid UTF-8: {err.reason}", "", 0) from err
    return json.loads(data)


def install() -> None:
    """Answer `import orjson` with this module, even where an older environment still has the package."""
    sys.modules["orjson"] = sys.modules[__name__]
