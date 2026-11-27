"""Notify: tell the human what the agent chain did.

Three modes, each a state in the agents state machine:
  pr        the Remediation agent opened (or commented on) a pull request
  escalate  a gate stopped the chain, or the fix was rejected by the guard rails
  error     an agent failed (model error, access denied, throttling after retries)
"""

from __future__ import annotations

import json
import os
from typing import Any

import boto3

from agent_common import publish_decision

GATE_REASONS = {
    "detection_gate": "Detection confidence was below the threshold, so the chain stopped before root cause analysis.",
    "rca_gate": "No root cause was both confident enough and fixable with an allowed lever, so no PR was opened.",
    "rejected": "The Remediation agent proposed a change that the guard rails rejected.",
}


def _class(event: dict[str, Any]) -> str:
    detection = event.get("detection") or {}
    classes = detection.get("anomaly_classes") or [
        a.get("anomaly_class") for a in event["context"].get("anomalies", [])
    ]
    return next((c for c in classes if c), "anomaly")


def _detection_lines(detection: dict[str, Any] | None) -> list[str]:
    if not detection:
        return []
    return [
        f"Detection confidence: {float(detection.get('confidence', 0)):.2f}",
        f"Anomaly classes: {', '.join(detection.get('anomaly_classes') or []) or 'none'}",
        f"Detection notes: {detection.get('reasoning', '')}",
        "",
    ]


def _cause_lines(rca: dict[str, Any] | None) -> list[str]:
    if not rca:
        return []
    lines = ["Ranked root causes:"]
    for i, cause in enumerate(rca.get("causes") or [], start=1):
        lines.append(
            f"  {i}. {cause['cause']} (confidence {float(cause['confidence']):.2f}, lever {cause['fixable_by']})"
        )
        lines.extend(f"     - {e}" for e in cause.get("evidence") or [])
    if len(lines) == 1:
        lines.append("  (none)")
    return [*lines, ""]


def _error_text(error: dict[str, Any] | None) -> str:
    if not error:
        return "unknown error"
    cause = error.get("Cause") or ""
    try:
        parsed = json.loads(cause)
        cause = parsed.get("errorMessage") or cause
    except (json.JSONDecodeError, AttributeError, TypeError):
        pass
    return f"{error.get('Error', 'Error')}: {cause}"


def build_message(event: dict[str, Any]) -> tuple[str, str]:
    mode, context = event["mode"], event["context"]
    run_id, anomaly_class = context.get("run_id", "?"), _class(event)
    if mode == "pr":
        remediation = event.get("remediation") or {}
        verb = "PR opened" if remediation.get("outcome") == "pr_opened" else "PR updated"
        subject = f"AIOps: {verb} for {anomaly_class} (run {run_id})"
        body = [
            f"The AIOps agents proposed a fix for pipeline run {run_id}.",
            f"Pull request: {remediation.get('pr_url')}",
            "Review and merge it in CodeCommit to start the delivery pipeline, or close it to reject the fix.",
            "",
            *_detection_lines(event.get("detection")),
            *_cause_lines(event.get("rca")),
        ]
    elif mode == "escalate":
        reason = event.get("reason", "rca_gate")
        subject = f"AIOps: needs a human for {anomaly_class} (run {run_id})"
        body = [f"The AIOps agents need a human for pipeline run {run_id}.", GATE_REASONS.get(reason, reason)]
        remediation = event.get("remediation") or {}
        if remediation.get("reason"):
            body.append(f"Guard rail result: {remediation['reason']}")
        body += ["", *_detection_lines(event.get("detection")), *_cause_lines(event.get("rca"))]
    else:
        agent = event.get("failed_agent", "unknown")
        subject = f"AIOps: agent error in {agent} (run {run_id})"
        body = [
            f"The {agent} agent failed for pipeline run {run_id}, so no fix was proposed.",
            f"Error: {_error_text(event.get('error'))}",
            "Check the agent's CloudWatch log group and the aiops-agents execution in Step Functions.",
        ]
    return subject[:100], "\n".join(body)


def lambda_handler(event: dict, ctx: Any) -> dict:
    subject, message = build_message(event)
    boto3.client("sns").publish(TopicArn=os.environ["ALERTS_TOPIC_ARN"], Subject=subject, Message=message)
    publish_decision("notify", event["context"].get("run_id", ""), {"mode": event["mode"], "subject": subject})
    return {"sent": True, "subject": subject}
