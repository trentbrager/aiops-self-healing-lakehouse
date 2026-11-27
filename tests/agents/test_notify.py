import json

import pytest

CONTEXT = {"run_id": "run-9", "anomalies": [{"anomaly_class": "api_timeout"}]}
DETECTION = {"confidence": 0.92, "anomaly_classes": ["api_timeout"], "reasoning": "all calls failed"}
RCA = {
    "causes": [
        {
            "cause": "Open-Meteo API outage",
            "confidence": 0.42,
            "evidence": ["4 of 4 calls timed out"],
            "fixable_by": "none",
        },
        {"cause": "timeout too tight", "confidence": 0.2, "evidence": [], "fixable_by": "retry_policy"},
    ],
    "top_confidence": 0.42,
    "top_fixable": False,
}


@pytest.fixture
def notify(load_lambda_module, monkeypatch):
    module = load_lambda_module("agents", "notify")
    monkeypatch.setenv("ALERTS_TOPIC_ARN", "arn:topic")
    sent = []

    class StubSns:
        def publish(self, **kwargs):
            sent.append(kwargs)

    monkeypatch.setattr(module.boto3, "client", lambda name: StubSns())
    monkeypatch.setattr(module, "publish_decision", lambda agent, run_id, decision: None)
    module._sent = sent
    return module


def test_escalate_lists_causes(notify):
    notify.lambda_handler(
        {"mode": "escalate", "reason": "rca_gate", "context": CONTEXT, "detection": DETECTION, "rca": RCA}, None
    )
    message = notify._sent[0]["Message"]
    assert "Open-Meteo API outage" in message and "0.42" in message
    assert "timeout too tight" in message and "0.20" in message
    assert notify._sent[0]["Subject"] == "AIOps: needs a human for api_timeout (run run-9)"


def test_error_mode_names_agent_and_error(notify):
    error = {
        "Error": "ModelOutputError",
        "Cause": json.dumps({"errorMessage": "no tool call", "errorType": "ModelOutputError"}),
    }
    notify.lambda_handler({"mode": "error", "failed_agent": "rca", "error": error, "context": CONTEXT}, None)
    sent = notify._sent[0]
    assert "rca" in sent["Subject"]
    assert "ModelOutputError" in sent["Message"] and "no tool call" in sent["Message"]


def test_pr_mode_includes_url(notify):
    remediation = {"outcome": "pr_opened", "pr_id": "12", "pr_url": "https://example/pr/12", "reason": None}
    notify.lambda_handler(
        {"mode": "pr", "context": CONTEXT, "detection": DETECTION, "rca": RCA, "remediation": remediation}, None
    )
    assert "https://example/pr/12" in notify._sent[0]["Message"]
    assert notify._sent[0]["Subject"].startswith("AIOps: PR opened for api_timeout")


def test_no_em_dash(notify):
    remediation = {"outcome": "rejected", "pr_id": None, "pr_url": None, "reason": "x: not on the allow-list"}
    for event in (
        {"mode": "escalate", "reason": "detection_gate", "context": CONTEXT, "detection": DETECTION},
        {
            "mode": "escalate",
            "reason": "rejected",
            "context": CONTEXT,
            "detection": DETECTION,
            "rca": RCA,
            "remediation": remediation,
        },
        {"mode": "error", "failed_agent": "detection", "error": {"Error": "X", "Cause": "boom"}, "context": CONTEXT},
    ):
        notify.lambda_handler(event, None)
    for sent in notify._sent:
        assert "—" not in sent["Subject"] + sent["Message"]
    assert "not on the allow-list" in notify._sent[1]["Message"]


def test_subject_truncated(notify):
    context = dict(CONTEXT, run_id="r" * 200)
    notify.lambda_handler(
        {"mode": "escalate", "reason": "rca_gate", "context": context, "detection": DETECTION, "rca": RCA}, None
    )
    assert len(notify._sent[0]["Subject"]) <= 100
