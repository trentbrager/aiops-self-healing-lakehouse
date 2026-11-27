"""Helpers shared by the agent Lambdas: Athena queries and the decision log."""

from __future__ import annotations

import json
import os
import re
import time
from typing import Any

import boto3

IDENTIFIER_RE = re.compile(r"^[A-Za-z0-9_]+$")
RUN_ID_RE = re.compile(r"^[A-Za-z0-9_.:\-]+$")


def safe_identifier(value: str) -> str:
    if not IDENTIFIER_RE.match(value or ""):
        raise ValueError(f"Unsafe identifier: {value!r}")
    return value


def safe_run_id(value: str) -> str:
    if not RUN_ID_RE.match(value or ""):
        raise ValueError(f"Unexpected run_id format: {value!r}")
    return value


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


def publish_decision(agent: str, run_id: str, decision: dict[str, Any]) -> None:
    """Record an agent's output on the Observation Bus (audit trail and archive)."""
    detail = {"agent": agent, "run_id": run_id, "anomaly_class": "n/a", "decision": decision}
    boto3.client("events").put_events(
        Entries=[
            {
                "Source": os.environ["EVENT_SOURCE"],
                "DetailType": "Agent Decision",
                "Detail": json.dumps(detail, default=str),
                "EventBusName": os.environ["EVENT_BUS_NAME"],
            }
        ]
    )
