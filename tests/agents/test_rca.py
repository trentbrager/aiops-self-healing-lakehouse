import pytest

CONTEXT = {"run_id": "run-1", "anomalies": [], "playbook": "playbook text"}

DETECTION = {
    "confidence": 0.9,
    "anomaly_classes": ["schema_drift", "null_spike"],
    "grouped_signals": [],
    "reasoning": "r",
}


@pytest.fixture
def rca(load_lambda_module, monkeypatch):
    module = load_lambda_module("agents", "rca")
    decisions = []
    monkeypatch.setattr(module, "publish_decision", lambda agent, run_id, decision: decisions.append(agent))
    module._decisions = decisions
    return module


def _model(monkeypatch, module, output):
    prompts = []

    def fake(system, user, tool_name, schema, **kwargs):
        prompts.append((system, user))
        return output

    monkeypatch.setattr(module, "converse_json", fake)
    return prompts


def test_rca_sorts_and_flags(rca, monkeypatch):
    causes = [
        {"cause": "upstream nulls", "confidence": 0.3, "evidence": [], "fixable_by": "none"},
        {"cause": "pm2_5 renamed to pm25", "confidence": 0.8, "evidence": [], "fixable_by": "bronze_column_mapping"},
    ]
    _model(monkeypatch, rca, {"causes": causes, "reasoning": "r"})
    result = rca.lambda_handler({"context": CONTEXT, "detection": DETECTION}, None)
    assert result["causes"][0]["confidence"] == 0.8
    assert result["top_confidence"] == 0.8
    assert result["top_fixable"] is True


def test_rca_empty_causes(rca, monkeypatch):
    _model(monkeypatch, rca, {"causes": [], "reasoning": "r"})
    result = rca.lambda_handler({"context": CONTEXT, "detection": DETECTION}, None)
    assert result["top_confidence"] == 0.0
    assert result["top_fixable"] is False


def test_rca_unknown_lever_is_not_fixable(rca, monkeypatch):
    causes = [{"cause": "x", "confidence": 0.9, "evidence": [], "fixable_by": "drop_table"}]
    _model(monkeypatch, rca, {"causes": causes, "reasoning": "r"})
    result = rca.lambda_handler({"context": CONTEXT, "detection": DETECTION}, None)
    assert result["causes"][0]["fixable_by"] == "none"
    assert result["top_fixable"] is False


def test_rca_prompt_includes_playbook(rca, monkeypatch):
    prompts = _model(monkeypatch, rca, {"causes": [], "reasoning": "r"})
    rca.lambda_handler({"context": CONTEXT, "detection": DETECTION}, None)
    system, user = prompts[0]
    assert "playbook text" in system
    assert rca._decisions == ["rca"]
