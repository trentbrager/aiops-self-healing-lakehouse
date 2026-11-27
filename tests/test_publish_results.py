import io
import json

import pytest


@pytest.fixture
def publish(load_lambda_module):
    return load_lambda_module("publish_results", "handler")


@pytest.mark.parametrize(
    ("test", "expected"),
    [
        ({"test_type": "schema_change", "test_sub_type": "column_added"}, "schema_drift"),
        ({"test_type": "anomaly_detection", "test_sub_type": "null_percent"}, "null_spike"),
        (
            {"test_type": "anomaly_detection", "test_sub_type": "row_count", "table_name": "brz_air_quality"},
            "api_timeout",
        ),
        ({"test_type": "dbt_test", "test_short_name": "assert_ingestion_healthy"}, "api_timeout"),
        ({"test_type": "anomaly_detection", "test_sub_type": "average"}, "data_anomaly"),
        ({"test_type": "dbt_test", "test_short_name": "not_null"}, "data_quality"),
    ],
)
def test_classify(publish, test, expected):
    assert publish.classify(test) == expected


def test_events_grouped_by_class(publish):
    failures = [
        {"test_type": "schema_change", "table_name": "nws_hourly_forecast", "test_results_description": "x" * 5000},
        {"test_type": "anomaly_detection", "test_sub_type": "null_percent", "table_name": "brz_air_quality_hourly"},
        {"test_type": "anomaly_detection", "test_sub_type": "null_percent", "table_name": "brz_air_quality_hourly"},
    ]
    events = publish.build_anomaly_events("run-1", "aiops-pipeline", "2026-11-16T12:00:00+00:00", failures, {})
    by_class = {e["anomaly_class"]: e for e in events}
    assert set(by_class) == {"schema_drift", "null_spike"}
    assert by_class["null_spike"]["detection"]["signal_count"] == 2
    assert len(by_class["schema_drift"]["evidence"][0]["test_results_description"]) == publish.MAX_TEXT
    assert by_class["null_spike"]["root_causes"] == [] and by_class["null_spike"]["remediation"] is None


def test_invocation_id_is_validated_before_sql(publish, monkeypatch):
    monkeypatch.setenv("ELEMENTARY_DATABASE", "aiops_elementary")
    monkeypatch.setenv("ATHENA_WORKGROUP", "aiops")
    with pytest.raises(ValueError):
        publish.elementary_failures(object(), "x'; drop table y; --")


def test_run_results_fallback(publish):
    run_results = {
        "results": [
            {"unique_id": "model.lake.brz_x", "status": "error", "message": "boom"},
            {"unique_id": "test.lake.not_null_x", "status": "fail", "failures": 3},
            {"unique_id": "test.lake.ok", "status": "pass"},
        ]
    }
    failures = publish.dbt_failures_from_run_results(run_results)
    assert [f["test_type"] for f in failures] == ["model", "dbt_test"]


class _NoSuchKey(Exception):  # noqa: N818 - mirrors the boto3 exception name
    pass


class _StubS3:
    class exceptions:  # noqa: N801 - mirrors the boto3 client attribute
        NoSuchKey = _NoSuchKey

    def __init__(self, objects):
        self.objects = objects
        self.puts = []

    def get_object(self, Bucket, Key):  # noqa: N803
        if Key not in self.objects:
            raise _NoSuchKey(Key)
        body = json.dumps(self.objects[Key]).encode()
        return {"Body": io.BytesIO(body)}

    def put_object(self, **kwargs):
        self.puts.append(kwargs)


class _StubEvents:
    def __init__(self):
        self.entries = []

    def put_events(self, Entries):  # noqa: N803
        self.entries.extend(Entries)
        return {"FailedEntryCount": 0}


def test_handler_writes_anomalies_json(publish, monkeypatch):
    for key, value in {
        "PIPELINE_ID": "aiops-pipeline",
        "ARTIFACTS_BUCKET": "art",
        "EVENT_SOURCE": "aiops.pipeline",
        "EVENT_BUS_NAME": "bus",
        "ELEMENTARY_DATABASE": "aiops_elementary",
        "ATHENA_WORKGROUP": "aiops",
    }.items():
        monkeypatch.setenv(key, value)
    s3 = _StubS3(
        {
            "dbt-runs/run-1/status.json": {
                "invocation_id": "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0",
                "dbt_exit_code": 0,
            }
        }
    )
    events = _StubEvents()
    clients = {"s3": s3, "athena": object(), "events": events}
    monkeypatch.setattr(publish.boto3, "client", lambda name: clients[name])
    monkeypatch.setattr(
        publish,
        "elementary_failures",
        lambda athena, invocation_id: [{"test_type": "schema_change", "table_name": "air_quality_hourly"}],
    )

    publish.lambda_handler({"run_id": "run-1", "state": {}}, None)

    key = "dbt-runs/run-1/anomalies.json"
    written = [p for p in s3.puts if p["Key"] == key]
    assert len(written) == 1
    assert len(json.loads(written[0]["Body"])["anomalies"]) == 1
    run_event = next(e for e in events.entries if e["DetailType"] == "Pipeline Run Completed")
    assert json.loads(run_event["Detail"])["anomalies_key"] == key
