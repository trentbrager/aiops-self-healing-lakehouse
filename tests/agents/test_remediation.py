from pathlib import Path

import pytest

BRONZE = "dbt/models/bronze/openmeteo_air_quality_hourly.sql"
TFVARS = "infra/environments/demo/terraform.tfvars"
PM_OLD = "{{ stage_column(cols, 'pm2_5', 'double') }}"
PM_NEW = "{{ stage_column_any(cols, ['pm2_5', 'pm25'], 'double') }}"
FIXTURE_SQL = (Path(__file__).resolve().parents[1] / "fixtures" / "openmeteo_air_quality_hourly.sql").read_text()
TFVARS_TEXT = 'aws_region  = "us-east-1"\nmonthly_budget_usd  = 25\n'

CONTEXT = {"run_id": "run-1", "anomalies": [{"anomaly_class": "schema_drift"}], "dbt_files": {BRONZE: FIXTURE_SQL}}
DETECTION = {"confidence": 0.9, "anomaly_classes": ["schema_drift", "null_spike"]}
RCA = {
    "causes": [
        {"cause": "pm2_5 renamed to pm25", "confidence": 0.85, "evidence": [], "fixable_by": "bronze_column_mapping"}
    ],
    "top_confidence": 0.85,
    "top_fixable": True,
}


class StubCodeCommit:
    def __init__(self, open_prs=None):
        self.files = {BRONZE: FIXTURE_SQL, TFVARS: TFVARS_TEXT, "infra/modules/cicd/main.tf": "x"}
        self.open_prs = open_prs or {}
        self.calls = []

    def get_branch(self, repositoryName, branchName):  # noqa: N803
        return {"branch": {"branchName": branchName, "commitId": "main-head"}}

    def get_file(self, repositoryName, commitSpecifier, filePath):  # noqa: N803
        return {"fileContent": self.files[filePath].encode()}

    def list_pull_requests(self, repositoryName, pullRequestStatus):  # noqa: N803
        return {"pullRequestIds": list(self.open_prs)}

    def get_pull_request(self, pullRequestId):  # noqa: N803
        title, branch = self.open_prs[pullRequestId]
        return {
            "pullRequest": {
                "pullRequestId": pullRequestId,
                "title": title,
                "pullRequestTargets": [
                    {"sourceReference": branch, "sourceCommit": "src-c", "destinationCommit": "dst-c"}
                ],
            }
        }

    def __getattr__(self, name):
        def record(**kwargs):
            self.calls.append((name, kwargs))
            if name == "create_commit":
                return {"commitId": "new-commit"}
            if name == "create_pull_request":
                return {"pullRequest": {"pullRequestId": "12"}}
            return {}

        return record

    def called(self, name):
        return [kw for n, kw in self.calls if n == name]


@pytest.fixture
def rem(load_lambda_module, monkeypatch):
    module = load_lambda_module("agents", "remediation")
    monkeypatch.setenv("REPOSITORY_NAME", "aiops-self-healing-lakehouse")
    monkeypatch.setenv("REPO_BRANCH", "main")
    monkeypatch.setenv("AWS_REGION", "us-east-1")
    monkeypatch.setattr(module, "publish_decision", lambda agent, run_id, decision: None)
    return module


def _run(rem, monkeypatch, edits, cc):
    monkeypatch.setattr(rem.boto3, "client", lambda name: cc)
    monkeypatch.setattr(
        rem,
        "converse_json",
        lambda system, user, tool, schema, **kw: {
            "edits": edits,
            "pr_title": "Map pm25 to pm2_5_ugm3",
            "pr_description": "desc",
            "verify_steps": ["rerun"],
        },
    )
    return rem.lambda_handler({"context": CONTEXT, "detection": DETECTION, "rca": RCA}, None)


def test_rejects_path_outside_allowlist(rem, monkeypatch):
    cc = StubCodeCommit()
    result = _run(rem, monkeypatch, [{"path": "infra/modules/cicd/main.tf", "old_text": "x", "new_text": "y"}], cc)
    assert result["outcome"] == "rejected"
    assert not cc.called("create_branch")


def test_rejects_missing_old_text(rem, monkeypatch):
    cc = StubCodeCommit()
    result = _run(rem, monkeypatch, [{"path": BRONZE, "old_text": "not there", "new_text": "y"}], cc)
    assert result["outcome"] == "rejected"
    assert BRONZE in result["reason"]


def test_tfvars_outside_retry_block_rejected(rem):
    files = {TFVARS: TFVARS_TEXT}
    edits = [{"path": TFVARS, "old_text": "monthly_budget_usd  = 25", "new_text": "monthly_budget_usd  = 500"}]
    assert rem.validate_edits(edits, files)


def test_tfvars_retry_block_allowed(rem):
    files = {TFVARS: TFVARS_TEXT}
    block = "\ningest_retry_policy = {\n  max_attempts = 6\n  request_timeout_seconds = 30\n}\n"
    edits = [
        {"path": TFVARS, "old_text": "monthly_budget_usd  = 25\n", "new_text": "monthly_budget_usd  = 25\n" + block}
    ]
    assert rem.validate_edits(edits, files) == []


def test_opens_pr(rem, monkeypatch):
    cc = StubCodeCommit()
    result = _run(rem, monkeypatch, [{"path": BRONZE, "old_text": PM_OLD, "new_text": PM_NEW}], cc)
    assert result["outcome"] == "pr_opened"
    assert cc.called("create_branch")[0] == {
        "repositoryName": "aiops-self-healing-lakehouse",
        "branchName": "agent/run-1",
        "commitId": "main-head",
    }
    put = cc.called("create_commit")[0]["putFiles"][0]
    assert put["filePath"] == BRONZE
    assert (PM_NEW + "  as pm2_5_ugm3,").encode() in put["fileContent"]  # alias column kept for sqlfluff
    pr = cc.called("create_pull_request")[0]
    assert pr["title"].startswith("[schema_drift]")
    assert "codesuite/codecommit/repositories/aiops-self-healing-lakehouse/pull-requests/12" in result["pr_url"]


def test_duplicate_pr_comments(rem, monkeypatch):
    cc = StubCodeCommit(open_prs={"7": ("[schema_drift] Map pm25", "refs/heads/agent/run-0")})
    result = _run(rem, monkeypatch, [{"path": BRONZE, "old_text": PM_OLD, "new_text": PM_NEW}], cc)
    assert result["outcome"] == "commented"
    assert cc.called("post_comment_for_pull_request")[0]["pullRequestId"] == "7"
    assert not cc.called("create_branch")


def test_pm25_scenario_edit_applies(rem):
    assert rem.validate_edits([{"path": BRONZE, "old_text": PM_OLD, "new_text": PM_NEW}], {BRONZE: FIXTURE_SQL}) == []


def test_no_edits_is_rejected(rem, monkeypatch):
    cc = StubCodeCommit()
    result = _run(rem, monkeypatch, [], cc)
    assert result["outcome"] == "rejected"
