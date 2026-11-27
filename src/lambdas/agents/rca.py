"""Root Cause Analysis agent: rank hypotheses for the run's anomalies.

Context goes straight into the prompt (no vector store): the playbook, the
dbt code a fix would touch, Stage columns, Elementary history, and API call
outcomes. Output feeds the RCAGate (paper threshold 0.65, plus a fixable
lever).
"""

from __future__ import annotations

import json
from typing import Any

from agent_common import publish_decision
from bedrock_client import converse_json, load_text
from detection import EVIDENCE_KEYS, clamp, evidence

LEVERS = ("bronze_column_mapping", "retry_policy", "elementary_test_config", "none")

SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        "causes": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "cause": {"type": "string"},
                    "confidence": {"type": "number"},
                    "evidence": {"type": "array", "items": {"type": "string"}},
                    "fixable_by": {"type": "string", "enum": list(LEVERS)},
                },
                "required": ["cause", "confidence", "evidence", "fixable_by"],
            },
        },
        "reasoning": {"type": "string"},
    },
    "required": ["causes", "reasoning"],
}


def normalize(causes: list[dict[str, Any]]) -> list[dict[str, Any]]:
    cleaned = [
        {
            "cause": str(c.get("cause") or ""),
            "confidence": clamp(c.get("confidence")),
            "evidence": [str(e) for e in (c.get("evidence") or [])],
            "fixable_by": c.get("fixable_by") if c.get("fixable_by") in LEVERS else "none",
        }
        for c in causes
    ]
    return sorted(cleaned, key=lambda c: c["confidence"], reverse=True)


def lambda_handler(event: dict, ctx: Any) -> dict:
    context, detection = event["context"], event["detection"]
    system = load_text("rca.md") + "\n\n" + (context.get("playbook") or "")
    code = json.dumps(
        {
            "dbt_files": context.get("dbt_files"),
            "retry_policy_tfvars": context.get("retry_policy_tfvars"),
            "retry_policy_default": context.get("retry_policy_default"),
        },
        indent=1,
    )
    user = (
        f"Detection result:\n{json.dumps(detection, indent=1)}\n\n"
        f"Evidence:\n{evidence(context, EVIDENCE_KEYS)}\n\n"
        f"Code and configuration a fix could touch:\n{code}"
    )
    result = converse_json(system, user, "report_root_causes", SCHEMA)
    causes = normalize(result.get("causes") or [])
    top = causes[0] if causes else None
    output = {
        "causes": causes,
        "top_confidence": top["confidence"] if top else 0.0,
        "top_fixable": bool(top and top["fixable_by"] != "none"),
        "reasoning": str(result.get("reasoning") or ""),
    }
    publish_decision("rca", context.get("run_id", ""), output)
    return output
