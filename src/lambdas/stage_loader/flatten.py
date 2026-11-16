"""Flatten raw landings into Stage rows.

Stage keeps source values as strings and derives column names from the
source payload. A field the producer renames or adds therefore shows up as a
new Stage column (schema drift that Elementary can see), and a field the
producer drops becomes null. Typing happens later, in the dbt Bronze layer.
"""

from __future__ import annotations

import json
import re
from typing import Any

_CAMEL_1 = re.compile(r"(.)([A-Z][a-z]+)")
_CAMEL_2 = re.compile(r"([a-z0-9])([A-Z])")
_NON_IDENT = re.compile(r"[^a-z0-9_]")


def to_snake(name: str) -> str:
    """windDirection -> wind_direction; pm2_5 -> pm2_5; drops leading underscores."""
    name = _CAMEL_1.sub(r"\1_\2", name)
    name = _CAMEL_2.sub(r"\1_\2", name).lower()
    return _NON_IDENT.sub("_", name).strip("_")


def to_text(value: Any) -> str | None:
    """Render a scalar or nested value as a Stage string."""
    if value is None:
        return None
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (dict, list)):
        return json.dumps(value, sort_keys=True)
    return str(value)


def lineage_columns(meta: dict[str, Any], source_key: str) -> dict[str, str | None]:
    return {
        "location_id": meta["location_id"],
        "location_name": meta["location_name"],
        "ingest_run_id": meta["run_id"],
        "ingested_at": meta["ingested_at"],
        "ingest_date": meta["ingest_date"],
        "source_object_key": source_key,
    }


def flatten_nws(envelope: dict[str, Any], source_key: str) -> list[dict[str, str | None]]:
    """One row per hourly forecast period."""
    meta = envelope["_meta"]
    payload = envelope["payload"]
    properties = payload.get("properties", {})
    point = payload.get("_point", {})

    forecast_cols = {
        "grid_id": to_text(point.get("gridId")),
        "grid_x": to_text(point.get("gridX")),
        "grid_y": to_text(point.get("gridY")),
        "forecast_office_time_zone": to_text(point.get("timeZone")),
        "relative_city": to_text(point.get("relativeCity")),
        "relative_state": to_text(point.get("relativeState")),
        "forecast_generated_at": to_text(properties.get("generatedAt")),
        "forecast_updated_at": to_text(properties.get("updateTime")),
        "forecast_units": to_text(properties.get("units")),
        "forecast_elevation_m": to_text((properties.get("elevation") or {}).get("value")),
    }

    rows = []
    for period in properties.get("periods", []):
        row: dict[str, str | None] = {}
        for key, value in period.items():
            column = to_snake(key)
            # NWS quantitative values look like {"unitCode": "wmoUnit:percent", "value": 20}.
            if isinstance(value, dict) and "value" in value:
                row[column] = to_text(value.get("value"))
                row[f"{column}_unit"] = to_text(value.get("unitCode"))
            else:
                row[column] = to_text(value)
        rows.append({**lineage_columns(meta, source_key), **forecast_cols, **row})
    return rows


def flatten_air_quality(envelope: dict[str, Any], source_key: str) -> list[dict[str, str | None]]:
    """One row per hour; every hourly variable becomes a column."""
    meta = envelope["_meta"]
    payload = envelope["payload"]
    hourly = payload.get("hourly", {})
    times = hourly.get("time", [])

    header = {
        "latitude": to_text(payload.get("latitude")),
        "longitude": to_text(payload.get("longitude")),
        "elevation_m": to_text(payload.get("elevation")),
        "timezone": to_text(payload.get("timezone")),
        "hourly_units": to_text(payload.get("hourly_units")),
    }
    variables = [k for k in hourly if k != "time"]

    rows = []
    for i, observed_at in enumerate(times):
        row = {"observed_at": to_text(observed_at)}
        for variable in variables:
            values = hourly.get(variable) or []
            row[to_snake(variable)] = to_text(values[i] if i < len(values) else None)
        rows.append({**lineage_columns(meta, source_key), **header, **row})
    return rows


def flatten_audit(lines: str) -> list[dict[str, str | None]]:
    """Audit JSONL rows, already flat."""
    rows = []
    for line in lines.splitlines():
        if line.strip():
            record = json.loads(line)
            rows.append({to_snake(k): to_text(v) for k, v in record.items()})
    return rows
