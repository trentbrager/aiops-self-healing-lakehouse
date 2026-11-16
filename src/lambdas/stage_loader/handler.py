"""Stage loader Lambda: append raw landings to Iceberg tables in the Stage database.

Event (from Step Functions): {"run_id": "...", "ingest": <ingest Lambda result>}

Uses awswrangler (AWS SDK for pandas layer). athena.to_iceberg with
schema_evolution=True adds columns that appear in the source, which is what
lets schema drift reach Stage instead of being silently dropped.
"""

from __future__ import annotations

import json
import logging
import os
from collections import defaultdict
from datetime import UTC, datetime
from typing import Any

import awswrangler as wr
import boto3
import pandas as pd

from flatten import flatten_air_quality, flatten_audit, flatten_nws

LOGGER = logging.getLogger()
LOGGER.setLevel(os.environ.get("LOG_LEVEL", "INFO"))

FLATTENERS = {
    "nws_hourly_forecast": flatten_nws,
    "air_quality_hourly": flatten_air_quality,
}
AUDIT_TABLE = "ingestion_audit"
PARTITION_COLUMN = "ingest_date"


def read_text(s3, bucket: str, key: str) -> str:
    return s3.get_object(Bucket=bucket, Key=key)["Body"].read().decode("utf-8")


def to_frame(rows: list[dict[str, Any]]) -> pd.DataFrame:
    """All Stage columns are strings. Columns missing from a row become null."""
    frame = pd.DataFrame(rows)
    return frame.astype("string")


def append_to_iceberg(frame: pd.DataFrame, table: str, run_id: str) -> int:
    stage_bucket = os.environ["STAGE_BUCKET"]
    database = os.environ["STAGE_DATABASE"]
    wr.athena.to_iceberg(
        df=frame,
        database=database,
        table=table,
        table_location=f"s3://{stage_bucket}/{database}/{table}/",
        temp_path=f"s3://{stage_bucket}/_tmp/{run_id}/{table}/",
        partition_cols=[PARTITION_COLUMN],
        workgroup=os.environ["ATHENA_WORKGROUP"],
        dtype={column: "string" for column in frame.columns},
        schema_evolution=True,
        fill_missing_columns_in_df=True,
        keep_files=False,
        mode="append",
    )
    return len(frame)


def lambda_handler(event: dict, context: Any) -> dict:
    run_id = event["run_id"]
    ingest = event["ingest"]
    raw_bucket = ingest.get("raw_bucket", os.environ["RAW_BUCKET"])
    s3 = boto3.client("s3")

    rows_by_table: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for item in ingest.get("landed", []):
        flatten = FLATTENERS.get(item["source"])
        if flatten is None:
            LOGGER.warning("No flattener for source %s; skipping %s", item["source"], item["key"])
            continue
        envelope = json.loads(read_text(s3, raw_bucket, item["key"]))
        rows_by_table[item["source"]].extend(flatten(envelope, item["key"]))

    if ingest.get("audit_key"):
        audit_rows = flatten_audit(read_text(s3, raw_bucket, ingest["audit_key"]))
        for row in audit_rows:
            row[PARTITION_COLUMN] = ingest["ingest_date"]
        rows_by_table[AUDIT_TABLE].extend(audit_rows)

    written: dict[str, int] = {}
    for table, rows in rows_by_table.items():
        if not rows:
            continue
        written[table] = append_to_iceberg(to_frame(rows), table, run_id)
        LOGGER.info("run_id=%s table=%s rows=%s", run_id, table, written[table])

    return {
        "run_id": run_id,
        "loaded_at": datetime.now(UTC).isoformat(timespec="seconds"),
        "rows_written": written,
    }
