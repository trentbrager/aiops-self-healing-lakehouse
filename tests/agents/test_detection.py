import pytest

CONTEXT = {
    "run_id": "run-1",
    "anomalies": [{"anomaly_class": "null_spike", "telemetry": {"dbt_exit_code": 0}}],
    "stage_columns": {},
    "elementary_history": [],
    "ingestion_runs": [],
    "api_calls_this_run": [],
    "dbt_files": {},
    "playbook": "playbook text",
}


@pytest.fixture
def det(load_lambda_module, monkeypatch):
    module = load_lambda_module("agents", "detection")
    decisions = []
    monkeypatch.setattr(module, "publish_decision", lambda agent, run_id, decision: decisions.append(agent))
    module._decisions = decisions
    return module


def _model(monkeypatch, module, output):
    calls = []

    def fake(system, user, tool_name, schema, **kwargs):
        calls.append(user)
        return output

    monkeypatch.setattr(module, "converse_json", fake)
    return calls


def test_detection_clamps_confidence(det, monkeypatch):
    _model(
        monkeypatch,
        det,
        {"confidence": 1.7, "anomaly_classes": ["null_spike"], "grouped_signals": [], "reasoning": "r"},
    )
    assert det.lambda_handler({"context": CONTEXT}, None)["confidence"] == 1.0


def test_detection_prompt_excludes_fault(det, monkeypatch):
    calls = _model(
        monkeypatch, det, {"confidence": 0.9, "anomaly_classes": [], "grouped_signals": [], "reasoning": "r"}
    )
    context = dict(CONTEXT, anomalies=[{"anomaly_class": "x", "telemetry": {"fault_injection": {"mode": "x"}}}])
    det.lambda_handler({"context": context}, None)
    assert "fault_injection" not in calls[0]


def test_detection_publishes_decision(det, monkeypatch):
    _model(monkeypatch, det, {"confidence": 0.9, "anomaly_classes": [], "grouped_signals": [], "reasoning": "r"})
    det.lambda_handler({"context": CONTEXT}, None)
    assert det._decisions == ["detection"]
