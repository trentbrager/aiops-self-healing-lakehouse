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
