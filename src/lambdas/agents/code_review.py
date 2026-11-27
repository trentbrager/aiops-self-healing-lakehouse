"""AI coding agent: review the commit in the CodePipeline Review stage.

Runs in CodeBuild with the source checked out as a git clone
(CODEBUILD_CLONE_REF). It diffs the commit against its parent, asks the
model for findings, emails a summary to the alerts topic, saves the full
report to S3, and fails the build on any high-severity finding unless the
commit message contains [skip-ai-review].

Usage in CodeBuild:  uv run python src/lambdas/agents/code_review.py
"""

from __future__ import annotations

import os
import subprocess
import sys
from typing import Any, TypedDict

import boto3

from bedrock_client import converse_json, load_text

SKIP_TAG = "[skip-ai-review]"
SKIP_GLOBS = ("uv.lock", "**/.terraform.lock.hcl", "*.png", "*.zip")
TRUNCATED = "[diff truncated]"
SEVERITIES = ("high", "medium", "low")


class Finding(TypedDict):
    severity: str
    file: str
    line: int
    issue: str
    suggestion: str


FINDINGS_SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        "findings": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "severity": {"type": "string", "enum": list(SEVERITIES)},
                    "file": {"type": "string"},
                    "line": {"type": "integer"},
                    "issue": {"type": "string"},
                    "suggestion": {"type": "string"},
                },
                "required": ["severity", "file", "line", "issue", "suggestion"],
            },
        }
    },
    "required": ["findings"],
}


def _git(repo_dir: str, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(["git", "-C", repo_dir, *args], capture_output=True, text=True, check=False)  # noqa: S603,S607


def collect_diff(repo_dir: str, max_bytes: int = 60_000) -> str:
    """Diff HEAD against its parent, without lock files and binaries. Empty when there is no parent."""
    if _git(repo_dir, "rev-parse", "--verify", "-q", "HEAD~1").returncode != 0:
        return ""
    excludes = [f":(exclude,glob){g}" if "*" in g else f":(exclude){g}" for g in SKIP_GLOBS]
    result = _git(repo_dir, "diff", "HEAD~1", "HEAD", "--", ".", *excludes)
    if result.returncode != 0:
        raise RuntimeError(f"git diff failed: {result.stderr.strip()}")
    diff = result.stdout
    if len(diff.encode()) > max_bytes:
        diff = diff.encode()[:max_bytes].decode(errors="ignore") + "\n" + TRUNCATED
    return diff


def commit_info(repo_dir: str) -> tuple[str, str]:
    """Return (commit sha, full commit message) for HEAD."""
    sha = os.environ.get("CODEBUILD_RESOLVED_SOURCE_VERSION") or _git(repo_dir, "rev-parse", "HEAD").stdout.strip()
    message = _git(repo_dir, "log", "-1", "--pretty=%B").stdout.strip()
    return sha, message


def review(diff: str, *, client: Any = None) -> list[Finding]:
    result = converse_json(
        load_text("code_review.md"),
        f"Review this commit diff.\n\n```diff\n{diff}\n```",
        "report_findings",
        FINDINGS_SCHEMA,
        client=client,
    )
    findings = [f for f in result.get("findings", []) if f.get("severity") in SEVERITIES]
    return sorted(findings, key=lambda f: SEVERITIES.index(f["severity"]))


def should_block(findings: list[Finding], commit_message: str) -> bool:
    return SKIP_TAG not in commit_message and any(f["severity"] == "high" for f in findings)


def format_report(commit: str, findings: list[Finding], blocked: bool, note: str | None = None) -> str:
    lines = [f"AI code review for commit {commit[:7]}", ""]
    if note:
        lines.append(note)
    elif not findings:
        lines.append("No findings.")
    else:
        counts = {s: sum(1 for f in findings if f["severity"] == s) for s in SEVERITIES}
        lines.append(f"Findings: {counts['high']} high, {counts['medium']} medium, {counts['low']} low")
        lines.append("")
        for f in findings:
            lines.append(f"[{f['severity'].upper()}] {f['file']}:{f['line']}")
            lines.append(f"  Issue: {f['issue']}")
            lines.append(f"  Suggestion: {f['suggestion']}")
            lines.append("")
    lines.append("")
    if blocked:
        lines.append(f"Result: BLOCKED. Fix the high findings, or add {SKIP_TAG} to the commit message to override.")
    else:
        lines.append("Result: passed. Review the findings before approving the pipeline.")
    return "\n".join(lines)


def main(
    repo_dir: str = ".",
    *,
    client: Any = None,
    sns: Any = None,
    s3: Any = None,
    topic_arn: str | None = None,
    bucket: str | None = None,
) -> int:
    topic_arn = topic_arn or os.environ["ALERTS_TOPIC_ARN"]
    bucket = bucket or os.environ["ARTIFACTS_BUCKET"]
    sns = sns or boto3.client("sns")
    s3 = s3 or boto3.client("s3")

    sha, message = commit_info(repo_dir)
    diff = collect_diff(repo_dir)
    if not diff.strip():
        findings: list[Finding] = []
        report = format_report(
            sha, findings, blocked=False, note="Nothing to review: no reviewable changes in this commit."
        )
    else:
        findings = review(diff, client=client)
        report = format_report(sha, findings, blocked=should_block(findings, message))
    blocked = should_block(findings, message)

    print(report)
    s3.put_object(Bucket=bucket, Key=f"ai-review/{sha}.md", Body=report.encode(), ContentType="text/markdown")
    subject = f"AI code review: {'BLOCKED' if blocked else 'passed'} {sha[:7]}"
    sns.publish(TopicArn=topic_arn, Subject=subject[:100], Message=report)
    return 1 if blocked else 0


if __name__ == "__main__":
    sys.exit(main())
