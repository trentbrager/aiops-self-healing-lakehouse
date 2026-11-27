"""Load each Lambda's modules in isolation.

The three Lambdas each have a module named ``handler`` and import siblings by
bare name (as the Lambda runtime does), so tests put one Lambda directory on
sys.path at a time and clear cached modules between Lambdas.
"""

from __future__ import annotations

import importlib
import json
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
LAMBDAS = REPO_ROOT / "src" / "lambdas"
FIXTURES = Path(__file__).resolve().parent / "fixtures"
SIBLING_MODULES = {
    "handler",
    "retry",
    "sources",
    "faults",
    "flatten",
    "bedrock_client",
    "agent_common",
    "context",
    "detection",
    "rca",
    "remediation",
    "notify",
    "code_review",
}


def _load(lambda_name: str, module: str):
    for name in SIBLING_MODULES:
        sys.modules.pop(name, None)
    path = str(LAMBDAS / lambda_name)
    sys.path.insert(0, path)
    try:
        return importlib.import_module(module)
    finally:
        sys.path.remove(path)


@pytest.fixture
def load_lambda_module():
    return _load


@pytest.fixture
def fixture_json():
    def _read(name: str):
        return json.loads((FIXTURES / name).read_text())

    return _read
