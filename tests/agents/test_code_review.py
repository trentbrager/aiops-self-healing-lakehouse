import subprocess

import pytest


@pytest.fixture
def cr(load_lambda_module):
    return load_lambda_module("agents", "code_review")


def _finding(severity):
    return {"severity": severity, "file": "a.tf", "line": 3, "issue": "wildcard action", "suggestion": "scope it"}


class StubSns:
    def __init__(self):
        self.messages = []

    def publish(self, **kwargs):
        self.messages.append(kwargs)


class StubS3:
    def __init__(self):
        self.objects = []

    def put_object(self, **kwargs):
        self.objects.append(kwargs)


class FailClient:
    def converse(self, **kwargs):
        raise AssertionError("model must not be called")


def test_should_block_high(cr):
    assert cr.should_block([_finding("high")], "add role") is True


def test_skip_tag_overrides(cr):
    assert cr.should_block([_finding("high")], "add role [skip-ai-review]") is False


def test_medium_does_not_block(cr):
    assert cr.should_block([_finding("medium"), _finding("low")], "x") is False


def test_empty_diff_skips_model(cr, monkeypatch):
    monkeypatch.setattr(cr, "collect_diff", lambda repo_dir, max_bytes=60_000, base=None: "")
    monkeypatch.setattr(cr, "commit_info", lambda repo_dir: ("abc1234def", "chore: bump lock"))
    sns, s3 = StubSns(), StubS3()
    code = cr.main(repo_dir=".", client=FailClient(), sns=sns, s3=s3, topic_arn="arn:topic", bucket="b")
    assert code == 0
    assert "no reviewable changes" in sns.messages[0]["Message"]


def _git(repo, *args):
    subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True)  # noqa: S603,S607


def test_collect_diff_excludes_lock_and_truncates(cr, tmp_path):
    _git(tmp_path, "init", "-q")
    _git(tmp_path, "config", "user.email", "t@t")
    _git(tmp_path, "config", "user.name", "t")
    (tmp_path / "a.tf").write_text("a = 1\n")
    (tmp_path / "uv.lock").write_text("x\n")
    _git(tmp_path, "add", "-A")
    _git(tmp_path, "commit", "-qm", "one")
    (tmp_path / "a.tf").write_text("a = 2\n" * 20)
    (tmp_path / "uv.lock").write_text("y\n")
    _git(tmp_path, "add", "-A")
    _git(tmp_path, "commit", "-qm", "two")

    diff = cr.collect_diff(str(tmp_path))
    assert "a.tf" in diff
    assert "uv.lock" not in diff
    assert cr.collect_diff(str(tmp_path), max_bytes=50).endswith("[diff truncated]")


def test_collect_diff_no_parent_is_empty(cr, tmp_path):
    _git(tmp_path, "init", "-q")
    _git(tmp_path, "config", "user.email", "t@t")
    _git(tmp_path, "config", "user.name", "t")
    (tmp_path / "a.tf").write_text("a = 1\n")
    _git(tmp_path, "add", "-A")
    _git(tmp_path, "commit", "-qm", "one")
    assert cr.collect_diff(str(tmp_path)) == ""


def test_blocked_run_returns_1_and_emails(cr, monkeypatch):
    monkeypatch.setattr(cr, "collect_diff", lambda repo_dir, max_bytes=60_000, base=None: "diff --git a/a.tf b/a.tf")
    monkeypatch.setattr(cr, "commit_info", lambda repo_dir: ("abc1234def", "demo: add helper policy"))
    monkeypatch.setattr(cr, "review", lambda diff, client=None: [_finding("high")])
    sns, s3 = StubSns(), StubS3()
    code = cr.main(repo_dir=".", client=FailClient(), sns=sns, s3=s3, topic_arn="arn:topic", bucket="b")
    assert code == 1
    assert sns.messages[0]["Subject"].startswith("AI code review: BLOCKED abc1234")
    assert s3.objects[0]["Key"] == "ai-review/abc1234def.md"


def test_report_has_no_em_dash(cr):
    assert "—" not in cr.format_report("abc1234", [_finding("high"), _finding("low")], blocked=True)
    assert "—" not in cr.format_report("abc1234", [], blocked=False)
