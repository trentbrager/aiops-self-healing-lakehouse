import re
import subprocess
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]


# Finding 1: every CodeBuild role must be able to clone the source (CODEBUILD_CLONE_REF).
def test_codebuild_base_allows_git_pull():
    text = (REPO / "infra/modules/cicd/main.tf").read_text()
    base = re.search(r'data "aws_iam_policy_document" "codebuild_base" \{(.*?)\n\}', text, re.DOTALL).group(1)
    assert "codecommit:GitPull" in base


@pytest.fixture
def bc(load_lambda_module):
    return load_lambda_module("agents", "bedrock_client")


class Stub:
    def __init__(self, response):
        self.response = response

    def converse(self, **kwargs):
        return self.response


def _tool(inp, stop="tool_use"):
    return {"stopReason": stop, "output": {"message": {"content": [{"toolUse": {"name": "emit", "input": inp}}]}}}


SCHEMA = {"type": "object", "properties": {"a": {"type": "integer"}}, "required": ["a"]}


# Finding 2: empty, truncated, or incomplete tool output must not fail open.
def test_max_tokens_raises(bc):
    with pytest.raises(bc.ModelOutputError):
        bc.converse_json("s", "u", "emit", SCHEMA, client=Stub(_tool({"a": 1}, stop="max_tokens")), model_id="m")


def test_missing_required_key_raises(bc):
    with pytest.raises(bc.ModelOutputError):
        bc.converse_json("s", "u", "emit", SCHEMA, client=Stub(_tool({})), model_id="m")


# Finding 3: long Converse calls need a long read timeout and few botocore retries.
def test_default_client_has_long_read_timeout(bc, monkeypatch):
    seen = {}

    def fake_client(name, config=None):
        seen["name"], seen["config"] = name, config
        return Stub(_tool({"a": 1}))

    monkeypatch.setattr(bc.boto3, "client", fake_client)
    bc.converse_json("s", "u", "emit", SCHEMA, model_id="m")
    assert seen["name"] == "bedrock-runtime"
    assert seen["config"].read_timeout >= 240
    assert seen["config"].retries["max_attempts"] <= 2


@pytest.fixture
def rem(load_lambda_module):
    return load_lambda_module("agents", "remediation")


# Finding 4: the PR class comes from the run's anomalies in a fixed priority, not model ordering.
def test_primary_class_is_deterministic(rem):
    context = {"anomalies": [{"anomaly_class": "null_spike"}, {"anomaly_class": "schema_drift"}]}
    assert rem.primary_class(context, {"anomaly_classes": ["null_spike", "schema drift"]}) == "schema_drift"
    assert rem.primary_class(context, {"anomaly_classes": ["schema_drift", "null_spike"]}) == "schema_drift"


class DupStub:
    def list_pull_requests(self, repositoryName, pullRequestStatus):  # noqa: N803
        return {"pullRequestIds": ["7"]}

    def get_pull_request(self, pullRequestId):  # noqa: N803
        return {
            "pullRequest": {
                "title": "[null_spike] something else",
                "pullRequestTargets": [
                    {"sourceReference": "refs/heads/agent/run-0", "sourceCommit": "s", "destinationCommit": "d"}
                ],
            }
        }

    def get_differences(self, **kwargs):
        return {"differences": [{"afterBlob": {"path": "dbt/models/bronze/openmeteo_air_quality_hourly.sql"}}]}


def test_open_agent_pr_touching_same_file_is_duplicate(rem):
    found = rem.find_open_agent_pr(
        DupStub(), "repo", "schema_drift", ["dbt/models/bronze/openmeteo_air_quality_hourly.sql"]
    )
    assert found == "7"


# Finding 5: each lever may only touch its own files.
def test_lever_restricts_paths(rem):
    files = {"dbt/models/bronze/_stage__sources.yml": "data_tests:\n  - elementary.schema_changes\n"}
    edits = [
        {"path": "dbt/models/bronze/_stage__sources.yml", "old_text": "  - elementary.schema_changes\n", "new_text": ""}
    ]
    errors = rem.validate_edits(edits, files, lever="bronze_column_mapping")
    assert errors and "bronze_column_mapping" in errors[0]


@pytest.fixture
def cr(load_lambda_module):
    return load_lambda_module("agents", "code_review")


def _git(repo, *args):
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True)  # noqa: S603,S607


# Finding 6: a push of several commits is reviewed as a whole, from the last reviewed commit.
def test_collect_diff_from_last_reviewed_commit(cr, tmp_path):
    _git(tmp_path, "init", "-q")
    _git(tmp_path, "config", "user.email", "t@t")
    _git(tmp_path, "config", "user.name", "t")
    for i, name in enumerate(["base.tf", "iam.tf", "docs.md"]):
        (tmp_path / name).write_text(f"x = {i}\n")
        _git(tmp_path, "add", "-A")
        _git(tmp_path, "commit", "-qm", name)
    base = _git(tmp_path, "rev-parse", "HEAD~2").stdout.strip()
    diff = cr.collect_diff(str(tmp_path), base=base)
    assert "iam.tf" in diff and "docs.md" in diff
    assert "iam.tf" not in cr.collect_diff(str(tmp_path), base="0" * 40)  # unknown base falls back to HEAD~1


# Finding 9: a model error still sends the email, then fails the stage.
def test_review_error_still_emails(cr, monkeypatch):
    sent = []

    class Sns:
        def publish(self, **kw):
            sent.append(kw)

    class S3:
        def put_object(self, **kw):
            pass

        def get_object(self, **kw):
            raise KeyError("none")

    monkeypatch.setattr(cr, "collect_diff", lambda repo_dir, max_bytes=60_000, base=None: "diff --git a/x b/x")
    monkeypatch.setattr(cr, "commit_info", lambda repo_dir: ("abc1234def", "msg"))

    def boom(diff, client=None):
        raise RuntimeError("Bedrock denied access to model m")

    monkeypatch.setattr(cr, "review", boom)
    code = cr.main(repo_dir=".", sns=Sns(), s3=S3(), topic_arn="t", bucket="b")
    assert code == 1
    assert "FAILED" in sent[0]["Subject"] and "Bedrock denied access" in sent[0]["Message"]
