import io
import json

import pytest

RUN_EVENT = {
    "detail-type": "Pipeline Run Completed",
    "detail": {
        "run_id": "manual-20261127T150000",
        "status": "completed",
        "step_error": None,
        "anomaly_count": 2,
        "anomalies_key": "dbt-runs/manual-20261127T150000/anomalies.json",
    },
}

ANOMALIES = {
    "run_id": "manual-20261127T150000",
    "anomalies": [
        {
            "anomaly_class": "schema_drift",
            "evidence": [{"test_short_name": "schema_changes", "table_name": "air_quality_hourly"}],
            "telemetry": {"fault_injection": {"mode": "schema_drift"}, "dbt_exit_code": 0},
        },
        {
            "anomaly_class": "null_spike",
            "evidence": [{"table_name": "city_hourly_air_quality", "column_name": "pm2_5_ugm3"}],
            "telemetry": {"fault_injection": {"mode": "schema_drift"}, "dbt_exit_code": 0},
        },
    ],
}

REPO = {
    "dbt/models/bronze/openmeteo_air_quality_hourly.sql": "select pm2_5 from x",
    "dbt/models/bronze/_bronze__models.yml": "models: []",
    "dbt/models/bronze/_stage__sources.yml": "sources: []",
    "dbt/models/silver/city_hourly_air_quality.sql": "select 1",
    "dbt/models/silver/city_hourly_forecast.sql": "select 2",
    "dbt/models/silver/_silver__models.yml": "models: []",
    "dbt/macros/utils/stage_columns.sql": "{% macro stage_column() %}{% endmacro %}",
    "infra/environments/demo/terraform.tfvars": 'aws_region = "us-east-1"',
    "infra/environments/demo/variables.tf": 'variable "ingest_retry_policy" {\n  default = {}\n}\n',
}


class NoSuchKeyError(Exception):
    pass


class StubS3:
    class exceptions:  # noqa: N801 - mirrors the boto3 client attribute
        NoSuchKey = NoSuchKeyError

    def __init__(self, objects):
        self.objects = objects

    def get_object(self, Bucket, Key):  # noqa: N803
        if Key not in self.objects:
            raise NoSuchKeyError(Key)
        return {"Body": io.BytesIO(json.dumps(self.objects[Key]).encode())}


class StubGlue:
    def get_table(self, DatabaseName, Name):  # noqa: N803
        cols = {"air_quality_hourly": ["location_id", "pm25", "pm10"], "ingestion_audit": ["run_id", "fault_mode"]}
        names = cols.get(Name, ["location_id"])
        return {"Table": {"StorageDescriptor": {"Columns": [{"Name": n} for n in names]}}}


class StubCodeCommit:
    def get_folder(self, repositoryName, commitSpecifier, folderPath):  # noqa: N803
        prefix = folderPath.rstrip("/") + "/"
        files = [{"absolutePath": p} for p in REPO if p.startswith(prefix) and "/" not in p[len(prefix) :]]
        return {"files": files}

    def get_file(self, repositoryName, commitSpecifier, filePath):  # noqa: N803
        return {"fileContent": REPO[filePath].encode()}


@pytest.fixture
def ctx(load_lambda_module, monkeypatch):
    module = load_lambda_module("agents", "context")
    for key, value in {
        "ARTIFACTS_BUCKET": "art",
        "ATHENA_WORKGROUP": "aiops",
        "ELEMENTARY_DATABASE": "aiops_elementary",
        "BRONZE_DATABASE": "aiops_bronze",
        "SILVER_DATABASE": "aiops_silver",
        "STAGE_DATABASE": "aiops_stage",
        "STAGE_TABLES": "nws_hourly_forecast,air_quality_hourly,ingestion_audit",
        "REPOSITORY_NAME": "repo",
        "REPO_BRANCH": "main",
    }.items():
        monkeypatch.setenv(key, value)
    return module


def _wire(ctx, monkeypatch, objects):
    queries = []

    def fake_athena(athena, sql, workgroup, timeout_s=120):
        queries.append(sql)
        return [{"status_cd": "failed", "fault_mode_cd": "api_timeout"}] if "fault_mode" in sql else []

    clients = {"s3": StubS3(objects), "glue": StubGlue(), "codecommit": StubCodeCommit(), "athena": object()}
    monkeypatch.setattr(ctx.boto3, "client", lambda name: clients[name])
    monkeypatch.setattr(ctx, "run_athena", fake_athena)
    return queries


def test_strip_fault_injection(ctx):
    anomaly = {"telemetry": {"fault_injection": {"mode": "x"}, "dbt_exit_code": 0}}
    stripped = ctx.strip_fault_injection(anomaly)
    assert stripped["telemetry"] == {"dbt_exit_code": 0}
    assert anomaly["telemetry"]["fault_injection"] == {"mode": "x"}


def test_context_never_contains_fault_injection(ctx, monkeypatch):
    queries = _wire(ctx, monkeypatch, {RUN_EVENT["detail"]["anomalies_key"]: ANOMALIES})
    result = ctx.lambda_handler(RUN_EVENT, None)
    text = json.dumps(result)
    assert "fault_injection" not in text
    assert "fault_mode" not in text
    assert not any("fault_mode" in q for q in queries)
    assert len(result["anomalies"]) == 2
    assert "pm25" in result["stage_columns"]["air_quality_hourly"]
    assert "dbt/models/bronze/openmeteo_air_quality_hourly.sql" in result["dbt_files"]
    assert "dbt/models/silver/city_hourly_air_quality.sql" in result["dbt_files"]
    assert "dbt/models/silver/city_hourly_forecast.sql" not in result["dbt_files"]
    assert "dbt/macros/utils/stage_columns.sql" in result["dbt_files"]


def test_missing_anomalies_json(ctx, monkeypatch):
    _wire(ctx, monkeypatch, {})
    event = json.loads(json.dumps(RUN_EVENT))
    event["detail"]["step_error"] = {"Error": "States.TaskFailed"}
    result = ctx.lambda_handler(event, None)
    assert result["anomalies"] == []
    assert result["step_error"] == {"Error": "States.TaskFailed"}


def test_elementary_query_selects_no_row_values(ctx, monkeypatch):
    queries = _wire(ctx, monkeypatch, {RUN_EVENT["detail"]["anomalies_key"]: ANOMALIES})
    ctx.lambda_handler(RUN_EVENT, None)
    elementary = [q for q in queries if "elementary_test_results" in q]
    assert elementary
    assert all("result_rows" not in q for q in elementary)


def test_run_id_is_validated(ctx, monkeypatch):
    _wire(ctx, monkeypatch, {})
    event = json.loads(json.dumps(RUN_EVENT))
    event["detail"]["run_id"] = "x'; drop table y; --"
    with pytest.raises(ValueError):
        ctx.lambda_handler(event, None)


def test_dbt_files_drop_fault_switch_lines(ctx, monkeypatch):
    _wire(ctx, monkeypatch, {RUN_EVENT["detail"]["anomalies_key"]: ANOMALIES})
    monkeypatch.setitem(
        REPO,
        "dbt/models/bronze/pipeline_ingestion_audit.sql",
        "select\n    status as status_cd,\n    fault_mode as fault_mode_cd\nfrom x",
    )
    result = ctx.lambda_handler(RUN_EVENT, None)
    audit = result["dbt_files"]["dbt/models/bronze/pipeline_ingestion_audit.sql"]
    assert "status_cd" in audit
    assert "fault" not in audit
