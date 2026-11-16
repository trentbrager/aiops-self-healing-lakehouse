"""HTTP GET with exponential backoff and jitter.

Implements the retry policy from AutonomETL (Sayyaparaju, 2026), Eq. 3:

    D_n = min(D_max, D_base * 2^(n-1)) + U(0, delta)

where D_n is the wait before retry n, D_base is the base delay, D_max caps
the delay, and U(0, delta) is uniform jitter that desynchronizes parallel
callers. Every attempt is recorded so the audit trail shows exactly how an
API failure unfolded.
"""

from __future__ import annotations

import json
import random
import socket
import time
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from typing import Any

RETRYABLE_HTTP_STATUS = {408, 429, 500, 502, 503, 504}


@dataclass(frozen=True)
class RetryPolicy:
    max_attempts: int = 4
    base_delay_seconds: float = 1.0
    max_delay_seconds: float = 20.0
    jitter_seconds: float = 1.0
    request_timeout_seconds: float = 15.0

    def delay_before_retry(self, retry_number: int, rng: random.Random) -> float:
        """Delay before retry n (n starts at 1), per Eq. 3."""
        backoff = min(self.max_delay_seconds, self.base_delay_seconds * (2 ** (retry_number - 1)))
        return backoff + rng.uniform(0, self.jitter_seconds)


@dataclass
class FetchResult:
    url: str
    ok: bool
    attempts: int
    http_status: int | None
    error_type: str | None
    error_message: str | None
    latency_ms: int
    body: Any = None
    attempt_log: list[dict[str, Any]] = field(default_factory=list)


def get_json(
    url: str,
    headers: dict[str, str],
    policy: RetryPolicy,
    rng: random.Random | None = None,
    sleep=time.sleep,
    opener=urllib.request.urlopen,
) -> FetchResult:
    """GET a JSON document, retrying transient failures with backoff and jitter."""
    rng = rng or random.Random()
    started = time.monotonic()
    attempt_log: list[dict[str, Any]] = []
    http_status: int | None = None
    error_type: str | None = None
    error_message: str | None = None

    for attempt in range(1, policy.max_attempts + 1):
        attempt_started = time.monotonic()
        try:
            request = urllib.request.Request(url, headers=headers, method="GET")
            with opener(request, timeout=policy.request_timeout_seconds) as response:
                http_status = response.status
                body = json.loads(response.read().decode("utf-8"))
            attempt_log.append(
                {
                    "attempt": attempt,
                    "outcome": "success",
                    "http_status": http_status,
                    "elapsed_ms": int((time.monotonic() - attempt_started) * 1000),
                }
            )
            return FetchResult(
                url=url,
                ok=True,
                attempts=attempt,
                http_status=http_status,
                error_type=None,
                error_message=None,
                latency_ms=int((time.monotonic() - started) * 1000),
                body=body,
                attempt_log=attempt_log,
            )
        except urllib.error.HTTPError as exc:
            http_status = exc.code
            error_type = "http_error"
            error_message = f"HTTP {exc.code}: {exc.reason}"
            retryable = exc.code in RETRYABLE_HTTP_STATUS
        except TimeoutError as exc:
            http_status = None
            error_type = "timeout"
            error_message = str(exc) or "request timed out"
            retryable = True
        except urllib.error.URLError as exc:
            http_status = None
            reason = getattr(exc, "reason", exc)
            is_timeout = isinstance(reason, (TimeoutError, socket.timeout)) or "timed out" in str(reason)
            error_type = "timeout" if is_timeout else "connection_error"
            error_message = str(reason)
            retryable = True
        except json.JSONDecodeError as exc:
            error_type = "invalid_json"
            error_message = str(exc)
            retryable = False

        attempt_log.append(
            {
                "attempt": attempt,
                "outcome": error_type,
                "http_status": http_status,
                "error": error_message,
                "elapsed_ms": int((time.monotonic() - attempt_started) * 1000),
            }
        )

        if not retryable or attempt == policy.max_attempts:
            break

        delay = policy.delay_before_retry(attempt, rng)
        attempt_log[-1]["sleep_before_next_s"] = round(delay, 3)
        sleep(delay)

    return FetchResult(
        url=url,
        ok=False,
        attempts=len(attempt_log),
        http_status=http_status,
        error_type=error_type,
        error_message=error_message,
        latency_ms=int((time.monotonic() - started) * 1000),
        attempt_log=attempt_log,
    )
