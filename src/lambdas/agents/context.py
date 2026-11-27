"""LoadContext: gather everything the agents may look at for one pipeline run.

No model call happens here. The output is metadata only: anomaly events,
Stage column names, Elementary test results, API call outcomes, the dbt
code a fix would touch, and the playbook. Two things are removed on
purpose so the agents diagnose from evidence:

* telemetry.fault_injection on every anomaly event
* any column or field about the demo fault switch (fault_mode)
"""

from __future__ import annotations

import copy
import json
import os
import re
from typing import Any

import boto3

from agent_common import run_athena, safe_identifier, safe_run_id
from bedrock_client import load_text

BRONZE_DIR = "dbt/models/bronze"
SILVER_DIR = "dbt/models/silver"
ALWAYS_FILES = ("dbt/macros/utils/stage_columns.sql",)
TFVARS_PATH = "infra/environments/demo/terraform.tfvars"
VARIABLES_PATH = "infra/environments/demo/variables.tf"
HIDDEN = "fault"
MAX_FILE_CHARS = 20_000


def strip_fault_injection(anomaly: dict[str, Any]) -> dict[str, Any]:
    cleaned = copy.deepcopy(anomaly)
    telemetry = cleaned.get("telemetry")
    if isinstance(telemetry, dict):
        telemetry.pop("fault_injection", None)
    return cleaned


def _drop_hidden(rows: list[dict[str, Any]]) -> list[dict[str, Any]]:
    return [{k: v for k, v in row.items() if HIDDEN not in k.lower()} for row in rows]


def read_anomalies(s3, bucket: str, key: str | None) -> list[dict[str, Any]]:
    if not key:
        return []
    try:
        body = s3.get_object(Bucket=bucket, Key=key)["Body"].read()
    except s3.exceptions.NoSuchKey:
        return []
    return [strip_fault_injection(a) for a in json.loads(body).get("anomalies", [])]


def affected_tables(anomalies: list[dict[str, Any]]) -> list[str]:
    tables = {
        (item.get("table_name") or "").lower()
        for anomaly in anomalies
        for item in anomaly.get("evidence", [])
        if item.get("table_name")
    }
    return sorted(t for t in tables if re.match(r"^[a-z0-9_]+$", t))


def stage_columns(glue, database: str, tables: list[str]) -> dict[str, list[str]]:
    result = {}
    for table in tables:
        columns = glue.get_table(DatabaseName=database, Name=table)["Table"]["StorageDescriptor"]["Columns"]
        result[table] = [c["Name"] for c in columns if HIDDEN not in c["Name"].lower()]
    return result


def _get_file(cc, repo: str, branch: str, path: str) -> str:
    """Read a file from the branch, dropping any line about the demo fault switch."""
    text = cc.get_file(repositoryName=repo, commitSpecifier=branch, filePath=path)["fileContent"].decode()
    kept = [line for line in text.splitlines() if HIDDEN not in line.lower()]
    return "\n".join(kept)[:MAX_FILE_CHARS]


def _folder_files(cc, repo: str, branch: str, folder: str) -> list[str]:
    listing = cc.get_folder(repositoryName=repo, commitSpecifier=branch, folderPath=folder)
    return [f["absolutePath"] for f in listing["files"]]


def dbt_files(cc, repo: str, branch: str, tables: list[str]) -> dict[str, str]:
    """All Bronze SQL and YAML, Silver YAML, Silver SQL for affected tables, and the Stage column macros."""
    wanted: list[str] = []
    for path in _folder_files(cc, repo, branch, BRONZE_DIR):
        if path.endswith((".sql", ".yml")):
            wanted.append(path)
    for path in _folder_files(cc, repo, branch, SILVER_DIR):
        stem = path.rsplit("/", 1)[-1].removesuffix(".sql")
        if path.endswith(".yml") or (path.endswith(".sql") and stem in tables):
            wanted.append(path)
    wanted.extend(ALWAYS_FILES)
    return {path: _get_file(cc, repo, branch, path) for path in sorted(set(wanted))}


def retry_policy_default(variables_tf: str) -> str:
    match = re.search(r'variable "ingest_retry_policy" \{.*?\n\}', variables_tf, flags=re.DOTALL)
    return match.group(0) if match else ""


def lambda_handler(event: dict, context: Any) -> dict:
    detail = event.get("detail") or {}
    run_id = safe_run_id(detail.get("run_id", ""))
    env = os.environ
    workgroup = env["ATHENA_WORKGROUP"]

    s3 = boto3.client("s3")
    glue = boto3.client("glue")
    athena = boto3.client("athena")
    cc = boto3.client("codecommit")
    repo, branch = env["REPOSITORY_NAME"], env.get("REPO_BRANCH", "main")

    anomalies = read_anomalies(s3, env["ARTIFACTS_BUCKET"], detail.get("anomalies_key"))
    tables = affected_tables(anomalies)
    stage_tables = [t.strip() for t in env["STAGE_TABLES"].split(",") if t.strip()]

    elementary_db = safe_identifier(env["ELEMENTARY_DATABASE"])
    history: list[dict[str, Any]] = []
    if tables:
        in_list = ", ".join(f"'{t}'" for t in tables)
        history = run_athena(
            athena,
            f"""
            select cast(detected_at as varchar) as detected_at, test_short_name, test_sub_type,
                   table_name, column_name, status, test_results_description
            from "{elementary_db}"."elementary_test_results"
            where lower(table_name) in ({in_list})
            order by detected_at desc
            limit 50
            """,
            workgroup,
        )

    silver_db = safe_identifier(env["SILVER_DATABASE"])
    bronze_db = safe_identifier(env["BRONZE_DATABASE"])
    ingestion_runs = run_athena(
        athena,
        f"""
        select ingest_run_id, source_cd, call_count, failed_call_count, retry_count, record_count,
               avg_latency_ms, max_latency_ms, is_backfill
        from "{silver_db}"."ingestion_runs"
        order by ingested_ts desc
        limit 20
        """,
        workgroup,
    )
    api_calls = run_athena(
        athena,
        f"""
        select source_cd, location_nk, status_cd, http_status, error_type_cd, error_message,
               attempt_count, latency_ms, record_count
        from "{bronze_db}"."pipeline_ingestion_audit"
        where ingest_run_id = '{run_id}'
        """,
        workgroup,
    )

    return {
        "run_id": run_id,
        "pipeline_status": detail.get("status"),
        "step_error": detail.get("step_error"),
        "anomalies": anomalies,
        "stage_columns": stage_columns(glue, env["STAGE_DATABASE"], stage_tables),
        "elementary_history": _drop_hidden(history),
        "ingestion_runs": _drop_hidden(ingestion_runs),
        "api_calls_this_run": _drop_hidden(api_calls),
        "dbt_files": dbt_files(cc, repo, branch, tables),
        "retry_policy_tfvars": _get_file(cc, repo, branch, TFVARS_PATH),
        "retry_policy_default": retry_policy_default(_get_file(cc, repo, branch, VARIABLES_PATH)),
        "playbook": load_text("playbook.md"),
    }
