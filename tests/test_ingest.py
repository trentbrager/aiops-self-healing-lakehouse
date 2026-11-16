import json
import random
import urllib.error

import pytest


class FakeResponse:
    def __init__(self, body, status=200):
        self._body = json.dumps(body).encode()
        self.status = status

    def read(self):
        return self._body

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


def test_backoff_follows_eq3_and_caps(load_lambda_module):
    retry = load_lambda_module("ingest", "retry")
    policy = retry.RetryPolicy(base_delay_seconds=1, max_delay_seconds=5, jitter_seconds=0)
    rng = random.Random(0)
    assert [policy.delay_before_retry(n, rng) for n in range(1, 6)] == [1, 2, 4, 5, 5]


def test_retries_transient_errors_then_succeeds(load_lambda_module):
    retry = load_lambda_module("ingest", "retry")
    calls = {"n": 0}

    def opener(request, timeout):
        calls["n"] += 1
        if calls["n"] < 3:
            raise urllib.error.HTTPError(request.full_url, 503, "Service Unavailable", {}, None)
        return FakeResponse({"ok": True})

    sleeps = []
    result = retry.get_json("https://x", {}, retry.RetryPolicy(), random.Random(1), sleeps.append, opener)
    assert result.ok and result.attempts == 3 and result.body == {"ok": True}
    assert len(sleeps) == 2


def test_does_not_retry_client_errors(load_lambda_module):
    retry = load_lambda_module("ingest", "retry")

    def opener(request, timeout):
        raise urllib.error.HTTPError(request.full_url, 404, "Not Found", {}, None)

    result = retry.get_json("https://x", {}, retry.RetryPolicy(), random.Random(1), lambda s: None, opener)
    assert not result.ok and result.attempts == 1 and result.http_status == 404


def test_timeouts_exhaust_attempts(load_lambda_module):
    retry = load_lambda_module("ingest", "retry")

    def opener(request, timeout):
        raise urllib.error.URLError(TimeoutError("timed out"))

    policy = retry.RetryPolicy(max_attempts=3)
    result = retry.get_json("https://x", {}, policy, random.Random(1), lambda s: None, opener)
    assert not result.ok and result.attempts == 3 and result.error_type == "timeout"


def test_fault_config_parsing_is_fail_safe(load_lambda_module):
    faults = load_lambda_module("ingest", "faults")
    assert faults.parse_fault_config("not json").mode == "none"
    assert faults.parse_fault_config('{"mode": "explode"}').mode == "none"
    cfg = faults.parse_fault_config('{"mode": "null_spike", "source": "air_quality_hourly", "null_fraction": 2}')
    assert cfg.mode == "null_spike" and cfg.null_fraction == 1.0
    assert cfg.applies_to("air_quality_hourly") and not cfg.applies_to("nws_hourly_forecast")


def test_schema_drift_renames_fields(load_lambda_module, fixture_json):
    faults = load_lambda_module("ingest", "faults")
    cfg = faults.FaultConfig(mode="schema_drift")
    nws = faults.apply_payload_fault("nws_hourly_forecast", fixture_json("nws_forecast_hourly.json"), cfg, "r1")
    period = nws["properties"]["periods"][0]
    assert "shortForecast" not in period and period["forecastSummary"] == "Mostly Cloudy"
    aq = faults.apply_payload_fault("air_quality_hourly", fixture_json("air_quality.json"), cfg, "r1")
    assert "pm2_5" not in aq["hourly"] and "pm25" in aq["hourly"]


def test_null_spike_nulls_requested_share(load_lambda_module, fixture_json):
    faults = load_lambda_module("ingest", "faults")
    payload = fixture_json("air_quality.json")
    payload["hourly"]["pm2_5"] = [1.0] * 1000
    payload["hourly"]["us_aqi"] = [1] * 1000
    out = faults.apply_payload_fault(
        "air_quality_hourly", payload, faults.FaultConfig(mode="null_spike", null_fraction=0.7), "r1"
    )
    share = sum(v is None for v in out["hourly"]["pm2_5"]) / 1000
    assert 0.6 < share < 0.8


@pytest.fixture
def ingest_env(monkeypatch):
    monkeypatch.setenv("RAW_BUCKET", "raw-bucket")
    monkeypatch.setenv("NWS_USER_AGENT", "(test, test@example.com)")
    monkeypatch.setenv(
        "LOCATIONS_JSON",
        json.dumps([{"id": "st_paul", "name": "St. Paul, MN", "latitude": 44.95, "longitude": -93.09}]),
    )
    monkeypatch.delenv("FAULT_PARAMETER_NAME", raising=False)


class FakeS3:
    def __init__(self):
        self.objects = {}

    def put_object(self, Bucket, Key, Body, ContentType):  # noqa: N803 - boto3 casing
        self.objects[Key] = Body


def test_handler_records_api_failure_without_raising(load_lambda_module, ingest_env, monkeypatch):
    handler = load_lambda_module("ingest", "handler")
    retry = __import__("retry")
    sources = __import__("sources")
    fake_s3 = FakeS3()
    monkeypatch.setattr(handler, "_s3_client", lambda: fake_s3)

    def failing_fetch(location, *args, **kwargs):
        fetch = retry.FetchResult("https://x", False, 4, None, "timeout", "timed out", 12)
        return sources.SourceResult("air_quality_hourly", location, fetch, "https://x", None, [fetch])

    def ok_nws(location, *args, **kwargs):
        body = json.loads(
            (__import__("pathlib").Path(__file__).parent / "fixtures/nws_forecast_hourly.json").read_text()
        )
        fetch = retry.FetchResult("https://y", True, 1, 200, None, None, 5, body)
        return sources.SourceResult("nws_hourly_forecast", location, fetch, "https://y", body, [fetch])

    monkeypatch.setattr(handler, "fetch_air_quality", failing_fetch)
    monkeypatch.setattr(handler, "fetch_nws", ok_nws)

    result = handler.lambda_handler({"run_id": "run-1"}, None)

    assert result["summary"]["failed_calls"] == 1
    assert result["summary"]["by_source"]["air_quality_hourly"]["retries"] == 3
    assert [item["source"] for item in result["landed"]] == ["nws_hourly_forecast"]
    audit_lines = fake_s3.objects[result["audit_key"]].decode().splitlines()
    statuses = sorted(json.loads(line)["status"] for line in audit_lines)
    assert statuses == ["failed", "success"]
