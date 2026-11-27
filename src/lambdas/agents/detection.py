"""Detection agent: confirm the run's anomalies are real and group related signals.

Output feeds the DetectionGate in the agents state machine (paper threshold
0.75). Below the gate, the run goes to a human instead of to RCA.
"""

from __future__ import annotations

import json
from typing import Any

from agent_common import publish_decision
from bedrock_client import converse_json, load_text

SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        "confidence": {"type": "number", "description": "0 to 1: how sure you are this is a real incident"},
        "anomaly_classes": {"type": "array", "items": {"type": "string"}},
        "grouped_signals": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "group": {"type": "string"},
                    "anomaly_classes": {"type": "array", "items": {"type": "string"}},
                    "tables": {"type": "array", "items": {"type": "string"}},
                    "note": {"type": "string"},
                },
                "required": ["group", "anomaly_classes"],
            },
        },
        "reasoning": {"type": "string"},
    },
    "required": ["confidence", "anomaly_classes", "grouped_signals", "reasoning"],
}

EVIDENCE_KEYS = (
    "run_id",
    "pipeline_status",
    "step_error",
    "anomalies",
    "stage_columns",
    "elementary_history",
    "ingestion_runs",
    "api_calls_this_run",
)


def _scrub(value: Any) -> Any:
    """Defense in depth: drop any fault_injection key that reached this far."""
    if isinstance(value, dict):
        return {k: _scrub(v) for k, v in value.items() if k != "fault_injection"}
    if isinstance(value, list):
        return [_scrub(v) for v in value]
    return value


def evidence(context: dict[str, Any], keys: tuple[str, ...] = EVIDENCE_KEYS) -> str:
    return json.dumps(_scrub({k: context.get(k) for k in keys}), indent=1, default=str)


def clamp(value: Any) -> float:
    try:
        return max(0.0, min(1.0, float(value)))
    except (TypeError, ValueError):
        return 0.0


def lambda_handler(event: dict, ctx: Any) -> dict:
    context = event["context"]
    result = converse_json(
        load_text("detection.md"),
        f"Evidence for pipeline run {context.get('run_id')}:\n\n{evidence(context)}",
        "report_detection",
        SCHEMA,
    )
    output = {
        "confidence": clamp(result.get("confidence")),
        "anomaly_classes": list(result.get("anomaly_classes") or []),
        "grouped_signals": list(result.get("grouped_signals") or []),
        "reasoning": str(result.get("reasoning") or ""),
    }
    publish_decision("detection", context.get("run_id", ""), output)
    return output
