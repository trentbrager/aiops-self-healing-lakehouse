"""Publish-results Lambda: turn one pipeline run into typed Observation Bus events.

Inputs, for the run identified by run_id:
  * the Step Functions state (ingest summary, stage result, any caught error)
  * s3://<artifacts>/dbt-runs/<run_id>/status.json and run_results.json,
    written by the dbt runner container
  * <elementary db>.elementary_test_results rows for the dbt invocation

Events (source = EVENT_SOURCE):
  * "Pipeline Run Completed" or "Pipeline Run Failed": one per run
  * "Anomaly Detected": one per anomaly class found in the run

It also writes every anomaly event of the run to
s3://<artifacts>/dbt-runs/<run_id>/anomalies.json (anomalies_key on the run
event), so the AIOps agent chain can reason about one run as a whole.

The "Anomaly Detected" detail follows the AutonomETL inter-agent envelope
(Section IV.D): pipeline id, failure timestamp, anomaly class, confidence,
ranked root causes, and selected remediation. Phase 1 fills the detection
fields from Elementary; the agents fill the rest in Phase 2.
"""

from __future__ import annotations

import json
import logging
import os
import re
import time
from collections import defaultdict
from datetime import UTC, datetime
from typing import Any

import boto3

LOGGER = logging.getLogger()
LOGGER.setLevel(os.environ.get("LOG_LEVEL", "INFO"))

ENVELOPE_VERSION = "1.0"
UUID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
MAX_EVIDENCE_ITEMS = 20
MAX_TEXT = 1000

# Map Elementary/dbt test results onto the paper's failure classes.
VOLUME_OR_FRESHNESS = {"row_count", "freshness", "event_freshness"}
NULL_METRICS = {"null_count", "null_percent"}


def classify(test: dict[str, Any]) -> str:
    """Return the anomaly class for one non-passing test result."""
    test_type = (test.get("test_type") or "").lower()
    sub_type = (test.get("test_sub_type") or "").lower()
    name = (test.get("test_short_name") or test.get("test_unique_id") or "").lower()

    if test_type == "schema_change" or "schema_changes" in name:
        return "schema_drift"
    if sub_type in NULL_METRICS:
        return "null_spike"
    if "ingestion" in name or "audit" in (test.get("table_name") or "").lower():
        return "api_timeout"
    if sub_type in VOLUME_OR_FRESHNESS:
        return "api_timeout"
    if test_type == "anomaly_detection":
        return "data_anomaly"
    return "data_quality"


# ---------------------------------------------------------------------------
# Readers
# ---------------------------------------------------------------------------
def read_json(s3, bucket: str, key: str) -> dict[str, Any] | None:
    try:
        return json.loads(s3.get_object(Bucket=bucket, Key=key)["Body"].read())
    except s3.exceptions.NoSuchKey:
        return None


def run_athena(athena, sql: str, workgroup: str, timeout_s: int = 120) -> list[dict[str, str | None]]:
    qid = athena.start_query_execution(QueryString=sql, WorkGroup=workgroup)["QueryExecutionId"]
    deadline = time.monotonic() + timeout_s
    while True:
        state = athena.get_query_execution(QueryExecutionId=qid)["QueryExecution"]["Status"]
        if state["State"] in ("SUCCEEDED", "FAILED", "CANCELLED"):
            break
        if time.monotonic() > deadline:
            raise TimeoutError(f"Athena query {qid} did not finish in {timeout_s}s")
        time.sleep(1)
    if state["State"] != "SUCCEEDED":
        raise RuntimeError(f"Athena query {qid} {state['State']}: {state.get('StateChangeReason')}")

    rows: list[dict[str, str | None]] = []
    header: list[str] | None = None
    for page in athena.get_paginator("get_query_results").paginate(QueryExecutionId=qid):
        for row in page["ResultSet"]["Rows"]:
            values = [cell.get("VarCharValue") for cell in row["Data"]]
            if header is None:
                header = values
                continue
            rows.append(dict(zip(header, values, strict=True)))
    return rows


def elementary_failures(athena, invocation_id: str) -> list[dict[str, Any]]:
    if not UUID_RE.match(invocation_id or ""):
        raise ValueError(f"Unexpected invocation_id format: {invocation_id!r}")
    database = os.environ["ELEMENTARY_DATABASE"]
    sql = f"""
        select test_unique_id, test_short_name, test_type, test_sub_type,
               database_name, schema_name, table_name, column_name,
               status, severity, failures, test_results_description,
               cast(detected_at as varchar) as detected_at
        from "{database}"."elementary_test_results"
        where invocation_id = '{invocation_id}'
          and lower(status) <> 'pass'
    """
    return run_athena(athena, sql, os.environ["ATHENA_WORKGROUP"])


def dbt_failures_from_run_results(run_results: dict[str, Any]) -> list[dict[str, Any]]:
    """Fallback when Elementary tables are unavailable: use run_results.json."""
    failures = []
    for result in run_results.get("results", []):
        if result.get("status") in ("fail", "warn", "error"):
            failures.append(
                {
                    "test_unique_id": result.get("unique_id"),
                    "status": result.get("status"),
                    "failures": result.get("failures"),
                    "test_results_description": (result.get("message") or "")[:MAX_TEXT],
                    "test_type": "model" if result.get("unique_id", "").startswith("model.") else "dbt_test",
                }
            )
    return failures


# ---------------------------------------------------------------------------
# Event building
# ---------------------------------------------------------------------------
def trim(item: dict[str, Any]) -> dict[str, Any]:
    return {k: (v[:MAX_TEXT] if isinstance(v, str) else v) for k, v in item.items()}


def build_anomaly_events(
    run_id: str, pipeline_id: str, detected_at: str, failures: list[dict[str, Any]], telemetry: dict[str, Any]
) -> list[dict[str, Any]]:
    grouped: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for failure in failures:
        grouped[classify(failure)].append(failure)

    events = []
    for anomaly_class, items in sorted(grouped.items()):
        tables = sorted({i.get("table_name") or "?" for i in items})
        events.append(
            {
                "envelope_version": ENVELOPE_VERSION,
                "pipeline_id": pipeline_id,
                "run_id": run_id,
                "failure_timestamp": detected_at,
                "anomaly_class": anomaly_class,
                "detection": {
                    "detector": "elementary",
                    "signal_count": len(items),
                    # Filled by the Detection Agent in Phase 2 (paper threshold: 0.75).
                    "confidence": None,
                },
                "evidence": [trim(i) for i in items[:MAX_EVIDENCE_ITEMS]],
                "telemetry": telemetry,
                # Filled by the RCA Agent (ranked hypotheses, paper threshold: 0.65).
                "root_causes": [],
                # Filled by the Remediation Agent after human approval.
                "remediation": None,
                "summary": f"{len(items)} {anomaly_class} signal(s) on {', '.join(tables)}",
            }
        )
    return events


def write_anomalies(s3, bucket: str, run_id: str, events: list[dict[str, Any]]) -> str:
    """Persist the run's anomaly events so the agent chain can read them all at once."""
    key = f"dbt-runs/{run_id}/anomalies.json"
    body = json.dumps({"run_id": run_id, "anomalies": events}, default=str).encode()
    s3.put_object(Bucket=bucket, Key=key, Body=body, ContentType="application/json")
    return key


def put_events(events: list[tuple[str, dict[str, Any]]]) -> None:
    client = boto3.client("events")
    entries = [
        {
            "Source": os.environ["EVENT_SOURCE"],
            "DetailType": detail_type,
            "Detail": json.dumps(detail, default=str),
            "EventBusName": os.environ["EVENT_BUS_NAME"],
        }
        for detail_type, detail in events
    ]
    for start in range(0, len(entries), 10):
        response = client.put_events(Entries=entries[start : start + 10])
        if response.get("FailedEntryCount"):
            raise RuntimeError(f"PutEvents failed: {response['Entries']}")


# ---------------------------------------------------------------------------
# Handler
# ---------------------------------------------------------------------------
def lambda_handler(event: dict, context: Any) -> dict:
    run_id = event["run_id"]
    state = event.get("state") or {}
    pipeline_id = os.environ["PIPELINE_ID"]
    bucket = os.environ["ARTIFACTS_BUCKET"]
    now = datetime.now(UTC).isoformat(timespec="seconds")

    s3 = boto3.client("s3")
    athena = boto3.client("athena")

    step_error = state.get("error")
    ingest_summary = ((state.get("ingest") or {}).get("result") or {}).get("summary")
    fault = ((state.get("ingest") or {}).get("result") or {}).get("fault")
    stage_rows = ((state.get("stage") or {}).get("result") or {}).get("rows_written")
    trigger = (state.get("config") or {}).get("trigger", "unknown")

    status = read_json(s3, bucket, f"dbt-runs/{run_id}/status.json")
    run_results = read_json(s3, bucket, f"dbt-runs/{run_id}/run_results.json") or {}

    failures: list[dict[str, Any]] = []
    elementary_error = None
    if status and status.get("invocation_id"):
        try:
            failures = elementary_failures(athena, status["invocation_id"])
        except Exception as exc:  # noqa: BLE001 - fall back to run_results.json
            elementary_error = str(exc)[:MAX_TEXT]
            LOGGER.exception("Elementary query failed; falling back to run_results.json")
            failures = dbt_failures_from_run_results(run_results)

    dbt_exit_code = status.get("dbt_exit_code") if status else None
    model_errors = [
        r.get("unique_id")
        for r in run_results.get("results", [])
        if r.get("status") == "error" and str(r.get("unique_id", "")).startswith("model.")
    ]

    if step_error or status is None or dbt_exit_code == 2:
        pipeline_status = "failed"
    elif model_errors:
        pipeline_status = "completed_with_errors"
    else:
        pipeline_status = "completed"

    telemetry = {
        "trigger": trigger,
        "ingest_summary": ingest_summary,
        "fault_injection": fault,
        "stage_rows_written": stage_rows,
        "dbt_exit_code": dbt_exit_code,
        "dbt_invocation_id": status.get("invocation_id") if status else None,
        "model_errors": model_errors,
    }

    anomaly_events = build_anomaly_events(run_id, pipeline_id, now, failures, telemetry)
    if model_errors:
        anomaly_events.append(
            {
                "envelope_version": ENVELOPE_VERSION,
                "pipeline_id": pipeline_id,
                "run_id": run_id,
                "failure_timestamp": now,
                "anomaly_class": "pipeline_error",
                "detection": {"detector": "dbt", "signal_count": len(model_errors), "confidence": None},
                "evidence": [{"model": m} for m in model_errors[:MAX_EVIDENCE_ITEMS]],
                "telemetry": telemetry,
                "root_causes": [],
                "remediation": None,
                "summary": f"{len(model_errors)} dbt model(s) failed: {', '.join(model_errors[:5])}",
            }
        )

    anomalies_key = write_anomalies(s3, bucket, run_id, anomaly_events)

    run_detail = {
        "envelope_version": ENVELOPE_VERSION,
        "pipeline_id": pipeline_id,
        "run_id": run_id,
        "execution_arn": event.get("execution_arn"),
        "status": pipeline_status,
        "finished_at": now,
        "anomaly_count": len(anomaly_events),
        "anomaly_classes": sorted({e["anomaly_class"] for e in anomaly_events}),
        "anomalies_key": anomalies_key,
        "step_error": step_error,
        "elementary_query_error": elementary_error,
        "telemetry": telemetry,
        "summary": f"run {pipeline_status}; {len(anomaly_events)} anomaly class(es)",
        "anomaly_class": "n/a",
    }

    detail_type = "Pipeline Run Failed" if pipeline_status == "failed" else "Pipeline Run Completed"
    put_events([(detail_type, run_detail)] + [("Anomaly Detected", e) for e in anomaly_events])
    LOGGER.info("run_id=%s status=%s anomalies=%s", run_id, pipeline_status, run_detail["anomaly_classes"])

    return {
        "run_id": run_id,
        "pipeline_status": pipeline_status,
        "anomaly_classes": run_detail["anomaly_classes"],
        "anomaly_count": len(anomaly_events),
    }
