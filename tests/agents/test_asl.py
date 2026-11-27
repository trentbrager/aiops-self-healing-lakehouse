import json
import re
from pathlib import Path

import pytest

TEMPLATE = Path(__file__).resolve().parents[2] / "infra/modules/aiops_agents/templates/agents.asl.json.tftpl"
AGENT_TASKS = ("Detection", "RCA", "Remediation")


@pytest.fixture
def asl():
    values = {"detection_threshold": "0.75", "rca_threshold": "0.65"}
    text = TEMPLATE.read_text()
    rendered = re.sub(r"\$\{(\w+)\}", lambda m: values.get(m.group(1), f"arn:aws:lambda:::function:{m.group(1)}"), text)
    return json.loads(rendered)


def test_gates_use_thresholds(asl):
    detection_choice = asl["States"]["DetectionGate"]["Choices"][0]
    assert detection_choice["Variable"] == "$.detection.confidence"
    assert detection_choice["NumericGreaterThanEquals"] == 0.75
    rca_and = asl["States"]["RCAGate"]["Choices"][0]["And"]
    assert {"Variable": "$.rca.top_confidence", "NumericGreaterThanEquals": 0.65} in rca_and
    assert {"Variable": "$.rca.top_fixable", "BooleanEquals": True} in rca_and


def test_every_agent_task_has_retry_and_catch(asl):
    for name in (*AGENT_TASKS, "LoadContext"):
        state = asl["States"][name]
        assert any("ThrottlingException" in r["ErrorEquals"] for r in state["Retry"]), name
        assert any("States.ALL" in c["ErrorEquals"] for c in state["Catch"]), name


def test_model_access_error_is_not_retried(asl):
    for name in AGENT_TASKS:
        for retry in asl["States"][name]["Retry"]:
            assert "ModelAccessError" not in retry["ErrorEquals"]
            assert "States.ALL" not in retry["ErrorEquals"]


def test_all_paths_end_in_notify(asl):
    states = asl["States"]
    terminals = [n for n, s in states.items() if s.get("End") or s["Type"] in ("Succeed", "Fail")]
    assert terminals
    for name in terminals:
        assert states[name]["Type"] == "Task" and "notify" in states[name]["Resource"], name


def test_every_next_exists(asl):
    states = asl["States"]
    targets = [asl["StartAt"]]
    for state in states.values():
        targets += [state[k] for k in ("Next", "Default") if k in state]
        targets += [c["Next"] for c in state.get("Choices", []) + state.get("Catch", [])]
    assert set(targets) <= set(states)
