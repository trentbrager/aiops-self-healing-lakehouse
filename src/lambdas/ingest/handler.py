"""Ingest Lambda: land NWS and Open-Meteo Air Quality responses in the raw bucket.

Event (from Step Functions):
    {
      "run_id": "<execution name>",
      "options": {                      # all optional
        "sources": ["nws_hourly_forecast", "air_quality_hourly"],
        "air_quality_past_days": 92     # backfill
      }
    }

Writes:
    raw/<source>/ingest_date=YYYY-MM-DD/run_id=<run_id>/<location_id>.json
    raw/ingestion_audit/ingest_date=YYYY-MM-DD/run_id=<run_id>/audit.jsonl

API failures never raise. They are recorded in the audit file so the
failure becomes data that dbt and Elementary can detect.
"""

from __future__ import annotations

import json
import logging
import os
import random
from concurrent.futures import ThreadPoolExecutor
from dataclasses import replace
from datetime import UTC, datetime
from typing import Any

import boto3

from faults import FORCED_TIMEOUT_SECONDS, FaultConfig, apply_payload_fault, parse_fault_config
from retry import RetryPolicy
from sources import (
    AIR_QUALITY_SOURCE,
    ALL_SOURCES,
    NWS_SOURCE,
    Location,
    SourceResult,
    fetch_air_quality,
    fetch_nws,
)

LOGGER = logging.getLogger()
LOGGER.setLevel(os.environ.get("LOG_LEVEL", "INFO"))

AUDIT_TABLE = "ingestion_audit"

_s3 = None
_ssm = None


def _s3_client():
    global _s3
    if _s3 is None:
        _s3 = boto3.client("s3")
    return _s3


def _ssm_client():
    global _ssm
    if _ssm is None:
        _ssm = boto3.client("ssm")
    return _ssm


def load_policy() -> RetryPolicy:
    return RetryPolicy(
        max_attempts=int(os.environ.get("RETRY_MAX_ATTEMPTS", "4")),
        base_delay_seconds=float(os.environ.get("RETRY_BASE_DELAY_SECONDS", "1")),
        max_delay_seconds=float(os.environ.get("RETRY_MAX_DELAY_SECONDS", "20")),
        jitter_seconds=float(os.environ.get("RETRY_JITTER_SECONDS", "1")),
        request_timeout_seconds=float(os.environ.get("HTTP_TIMEOUT_SECONDS", "15")),
    )


def load_locations() -> list[Location]:
    return [Location(**item) for item in json.loads(os.environ["LOCATIONS_JSON"])]


def load_fault_config() -> FaultConfig:
    name = os.environ.get("FAULT_PARAMETER_NAME")
    if not name:
        return FaultConfig()
    try:
        value = _ssm_client().get_parameter(Name=name)["Parameter"]["Value"]
    except Exception:  # noqa: BLE001 - a broken switch must never stop ingestion
        LOGGER.exception("Could not read fault parameter %s; continuing with no fault", name)
        return FaultConfig()
    return parse_fault_config(value)


def raw_key(source: str, ingest_date: str, run_id: str, filename: str) -> str:
    return f"{source}/ingest_date={ingest_date}/run_id={run_id}/{filename}"


def audit_record(result: SourceResult, run_id: str, ingested_at: str, fault: FaultConfig, record_count: int) -> dict:
    fetch = result.fetch
    return {
        "run_id": run_id,
        "source": result.source,
        "location_id": result.location.id,
        "request_url": result.request_url,
        "status": "success" if fetch.ok else "failed",
        "http_status": fetch.http_status,
        "error_type": fetch.error_type,
        "error_message": fetch.error_message,
        "attempt_count": fetch.attempts,
        "latency_ms": fetch.latency_ms,
        "record_count": record_count,
        "fault_mode": fault.mode if fault.applies_to(result.source) else "none",
        "attempt_log": json.dumps(fetch.attempt_log),
        "ingested_at": ingested_at,
    }


def count_records(source: str, payload: dict[str, Any] | None) -> int:
    if not payload:
        return 0
    if source == NWS_SOURCE:
        return len(payload.get("properties", {}).get("periods", []))
    times = payload.get("hourly", {}).get("time", [])
    return len(times)


def lambda_handler(event: dict, context: Any) -> dict:
    run_id = event["run_id"]
    options = event.get("options") or {}
    sources = [s for s in options.get("sources", ALL_SOURCES) if s in ALL_SOURCES]
    aq_past_days = int(options.get("air_quality_past_days", os.environ.get("AIR_QUALITY_PAST_DAYS", "1")))
    aq_forecast_days = int(os.environ.get("AIR_QUALITY_FORECAST_DAYS", "1"))

    bucket = os.environ["RAW_BUCKET"]
    user_agent = os.environ["NWS_USER_AGENT"]
    locations = load_locations()
    fault = load_fault_config()
    base_policy = load_policy()

    now = datetime.now(UTC)
    ingested_at = now.isoformat(timespec="seconds")
    ingest_date = now.date().isoformat()
    LOGGER.info("run_id=%s sources=%s fault=%s", run_id, sources, fault.as_dict())

    def policy_for(source: str) -> RetryPolicy:
        if fault.mode == "api_timeout" and fault.applies_to(source):
            return replace(base_policy, request_timeout_seconds=FORCED_TIMEOUT_SECONDS)
        return base_policy

    def work(source: str, location: Location) -> SourceResult:
        rng = random.Random(f"{run_id}:{source}:{location.id}")
        if source == NWS_SOURCE:
            return fetch_nws(location, user_agent, policy_for(source), rng)
        return fetch_air_quality(location, policy_for(source), rng, aq_past_days, aq_forecast_days)

    jobs = [(s, loc) for s in sources for loc in locations]
    with ThreadPoolExecutor(max_workers=min(8, len(jobs) or 1)) as pool:
        results = list(pool.map(lambda job: work(*job), jobs))

    s3 = _s3_client()
    landed: list[dict[str, Any]] = []
    audit_rows: list[dict[str, Any]] = []

    for result in results:
        payload = result.payload
        if payload is not None:
            payload = apply_payload_fault(result.source, payload, fault, seed=run_id)
            key = raw_key(result.source, ingest_date, run_id, f"{result.location.id}.json")
            envelope = {
                "_meta": {
                    "run_id": run_id,
                    "source": result.source,
                    "location_id": result.location.id,
                    "location_name": result.location.name,
                    "latitude": result.location.latitude,
                    "longitude": result.location.longitude,
                    "request_url": result.request_url,
                    "ingested_at": ingested_at,
                    "ingest_date": ingest_date,
                },
                "payload": payload,
            }
            s3.put_object(
                Bucket=bucket,
                Key=key,
                Body=json.dumps(envelope).encode("utf-8"),
                ContentType="application/json",
            )
            landed.append({"source": result.source, "location_id": result.location.id, "key": key})
        audit_rows.append(audit_record(result, run_id, ingested_at, fault, count_records(result.source, payload)))

    audit_key = raw_key(AUDIT_TABLE, ingest_date, run_id, "audit.jsonl")
    s3.put_object(
        Bucket=bucket,
        Key=audit_key,
        Body="\n".join(json.dumps(r) for r in audit_rows).encode("utf-8"),
        ContentType="application/x-ndjson",
    )

    by_source: dict[str, dict[str, int]] = {}
    for row in audit_rows:
        stats = by_source.setdefault(row["source"], {"calls": 0, "failed": 0, "records": 0, "retries": 0})
        stats["calls"] += 1
        stats["failed"] += row["status"] == "failed"
        stats["records"] += row["record_count"]
        stats["retries"] += max(row["attempt_count"] - 1, 0)

    summary = {
        "total_calls": len(audit_rows),
        "failed_calls": sum(r["status"] == "failed" for r in audit_rows),
        "by_source": by_source,
    }
    LOGGER.info("run_id=%s summary=%s", run_id, json.dumps(summary))

    return {
        "run_id": run_id,
        "ingest_date": ingest_date,
        "ingested_at": ingested_at,
        "raw_bucket": bucket,
        "landed": landed,
        "audit_key": audit_key,
        "summary": summary,
        "fault": fault.as_dict(),
    }


__all__ = ["lambda_handler", "AIR_QUALITY_SOURCE", "NWS_SOURCE"]
