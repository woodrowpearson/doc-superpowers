"""The cloud legs over HTTPS: what a leg asks when `DOC_SEARCH_CLOUD_URL` names a function that answers for Google.

`POST <url>` with one JSON object, for one corpus (`docs` or `code`):

    {"kind": "stamp", "corpus": "docs"}                                     -> {..., "stamp": {...} or null}
    {"kind": "search", "corpus": "docs", "text", "limit", "docType"?}       -> {..., "rows": [{"path", "text", ...}]}

Standard library only: a machine without the `cloud` extra and without Google credentials can ask. Nothing here
holds a key. Where the function wants one, the machine's own proxy adds it: `HTTPS_PROXY` and `SSL_CERT_FILE` are
honoured, as urllib and OpenSSL do. A redirect is not followed (it could carry the question elsewhere), nothing
is tried twice, and an answer has one time limit, name lookup to last byte, and one size limit.
"""

from __future__ import annotations

import json
import re
import time
from http.client import HTTPException, HTTPResponse
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.request import HTTPRedirectHandler, Request, build_opener

from .. import __version__
from . import CloudUnavailable, answer_within, describe

MAX_TEXT = 2000  # characters of a question, as JavaScript counts them
MAX_ROWS = 150
MAX_ANSWER_BYTES = 2 << 20
MAX_REFUSAL_BYTES = 1024
READ_BYTES = 1 << 16

_DOC_TYPE = re.compile(r"[a-z][a-z-]{0,39}")
_REFUSAL = re.compile(r"[a-z_]{1,40}")


class Rejected(CloudUnavailable):
    """A 400: this one request was wrong, the function itself is well."""


class _NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args: Any, **kwargs: Any) -> None:
        return None  # urllib then raises the 3xx as an HTTPError


class HttpsCorpus:
    """The two questions a cloud half asks, over HTTPS. Standard library only: no Google package, no credentials.

    Every failure is a CloudUnavailable whose text is safe to show, `Rejected` for a 400, or a TimeoutError: no
    answer within `timeout_s`, or the function's own `late`.
    """

    def __init__(self, url: str, corpus: str, timeout_s: float) -> None:
        self._url = url
        self._corpus = corpus
        self._timeout_s = timeout_s
        self._opener = build_opener(_NoRedirect())  # reads the proxies from the environment

    def stamp(self) -> dict[str, Any] | None:
        """What the corpus was built from, or None when it has no stamp."""
        answer = self._ask({"kind": "stamp", "corpus": self._corpus})
        stamp = answer.get("stamp", False)
        if stamp is not None and not isinstance(stamp, dict):
            raise CloudUnavailable("the answer is not a stamp")
        return stamp

    def nearest(self, text: str, limit: int, doc_type: str | None) -> list[dict[str, Any]]:
        """The chunks nearest to `text`, best first. `text` and `limit` are cut to what the function takes."""
        asked: dict[str, Any] = {
            "kind": "search",
            "corpus": self._corpus,
            "text": _cut(text),
            "limit": min(max(1, limit), MAX_ROWS),
        }
        # a type the function would refuse is left out: the caller filters by type itself
        if doc_type is not None and self._corpus == "docs" and _DOC_TYPE.fullmatch(doc_type):
            asked["docType"] = doc_type
        rows = self._ask(asked).get("rows")
        if not isinstance(rows, list) or not all(isinstance(row, dict) for row in rows):
            raise CloudUnavailable("the answer holds no rows")
        return rows

    def _ask(self, asked: dict[str, Any]) -> dict[str, Any]:
        # no \u escapes: 2,000 characters must fit the function's 8 KB
        body = json.dumps(asked, ensure_ascii=False).encode("utf-8")
        data = answer_within(lambda: self._post(body), self._timeout_s, f"doc-search-https-{self._corpus}")
        try:
            answer = json.loads(data)
        except (ValueError, RecursionError):
            answer = None
        if not isinstance(answer, dict) or any(answer.get(key) != asked[key] for key in ("kind", "corpus")):
            raise CloudUnavailable("the answer is not doc-search's")
        return answer

    def _post(self, body: bytes) -> bytes:
        headers = {
            "Content-Type": "application/json",
            "Accept": "application/json",
            "User-Agent": f"doc-search/{__version__}",
        }
        request = Request(self._url, data=body, headers=headers, method="POST")
        try:
            with self._opener.open(request, timeout=self._timeout_s) as response:
                return self._read(response)
        except HTTPError as err:
            raise _refusal(err) from None
        except URLError as err:
            if isinstance(err.reason, TimeoutError):
                raise self._late() from None
            raise CloudUnavailable(f"no connection ({_reason(err.reason)})") from None
        except TimeoutError:
            raise self._late() from None
        except (OSError, HTTPException) as err:
            raise CloudUnavailable(f"no answer ({describe(err)})") from None

    def _read(self, response: HTTPResponse) -> bytes:
        """The whole answer. The socket's own timeout starts again at every byte, so the time is checked here."""
        by = time.monotonic() + self._timeout_s
        data = bytearray()
        while chunk := response.read1(READ_BYTES):
            data += chunk
            if len(data) > MAX_ANSWER_BYTES:
                raise CloudUnavailable(f"the answer is larger than {MAX_ANSWER_BYTES >> 20} MB")
            if time.monotonic() > by:
                raise self._late()
        return bytes(data)

    def _late(self) -> TimeoutError:
        return TimeoutError(f"no answer within {self._timeout_s:g} s")


def _reason(reason: Any) -> str:
    return describe(reason) if isinstance(reason, BaseException) else str(reason)


def _refusal(err: HTTPError) -> Exception:
    """`<code> <error>`, for example `429 day_limit`. Of the body only a plain word under `error` is repeated."""
    try:
        said = json.loads(err.read(MAX_REFUSAL_BYTES))
        word = said.get("error") if isinstance(said, dict) else None
    except (OSError, HTTPException, ValueError, RecursionError):
        word = None
    finally:
        err.close()
    word = word if isinstance(word, str) and _REFUSAL.fullmatch(word) else ""
    text = f"{err.code} {word}".strip()
    if err.code == 400:
        return Rejected(text)
    return TimeoutError(text) if (err.code, word) == (503, "late") else CloudUnavailable(text)


def _cut(text: str) -> str:
    """`text` without the blanks around it, at most MAX_TEXT characters (a character outside the BMP is two)."""
    return text.strip().encode("utf-16-le", "ignore")[: MAX_TEXT * 2].decode("utf-16-le", "ignore")
