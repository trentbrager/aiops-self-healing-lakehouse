"""Remediation agent: turn the top root cause into a pull request for a human to approve.

The model proposes exact text edits. This Lambda then enforces the guard
rails in code, not in the prompt:

* only files on the allow-list can change
* each old_text must appear exactly once in the current file on main
* terraform.tfvars may change only inside an ingest_retry_policy block
* if an agent PR for the same anomaly class is already open, comment on it
  instead of opening a second one

It never merges, never pushes to main, and never runs Terraform.
"""

from __future__ import annotations

import fnmatch
import json
import os
import re
from typing import Any

import boto3

from agent_common import publish_decision
from bedrock_client import converse_json, load_text

ALLOWED_PATTERNS = ("dbt/models/bronze/*.sql", "dbt/models/**/_*.yml", "infra/environments/demo/terraform.tfvars")
TFVARS_PATH = "infra/environments/demo/terraform.tfvars"
# Each RCA lever may only touch its own files.
LEVER_PATTERNS = {
    "bronze_column_mapping": ("dbt/models/bronze/*.sql",),
    "retry_policy": (TFVARS_PATH,),
    "elementary_test_config": ("dbt/models/**/_*.yml",),
}
# Fixed priority, so the PR's class (and duplicate detection) never depends on model ordering.
CLASS_PRIORITY = ("schema_drift", "api_timeout", "null_spike", "pipeline_error", "data_anomaly", "data_quality")
RETRY_BLOCK_RE = re.compile(r"^ingest_retry_policy\s*=\s*\{.*?^\}\s*$\n?", re.DOTALL | re.MULTILINE)
AGENT_BRANCH_PREFIX = "agent/"
# A select line that ends in an alias: "<expression><spaces>as <name>,"
ALIAS_LINE_RE = re.compile(r"^(?P<expr>\s*\S.*?)(?P<ws>[ \t]+)(?P<alias>as\s+(?P<name>\w+),?)[ \t]*$")
# Bronze column mappings may only change through the Stage column macros.
MAPPING_LINE_RE = re.compile(r"^\s*\{\{ stage_column(_any)?\(.*\) \}\}[ \t]+as \w+,?[ \t]*$")
MAX_DESCRIPTION = 10_000

SCHEMA: dict[str, Any] = {
    "type": "object",
    "properties": {
        "edits": {
            "type": "array",
            "items": {
                "type": "object",
                "properties": {
                    "path": {"type": "string"},
                    "old_text": {"type": "string"},
                    "new_text": {"type": "string"},
                },
                "required": ["path", "old_text", "new_text"],
            },
        },
        "pr_title": {"type": "string"},
        "pr_description": {"type": "string"},
        "verify_steps": {"type": "array", "items": {"type": "string"}},
    },
    "required": ["edits", "pr_title", "pr_description", "verify_steps"],
}


def is_allowed(path: str) -> bool:
    return any(fnmatch.fnmatch(path, pattern) for pattern in ALLOWED_PATTERNS) and ".." not in path


def _alias_columns(text: str) -> dict[str, int]:
    """Column where 'as' starts, per alias, for the select lines in text."""
    columns = {}
    for line in text.splitlines():
        match = ALIAS_LINE_RE.match(line)
        if match:
            columns[match.group("name")] = len(match.group("expr")) + len(match.group("ws"))
    return columns


def preserve_alias_column(old_text: str, new_text: str) -> str:
    """Keep each rewritten line's 'as' in the column it had before.

    The repo's sqlfluff config requires aliases in a select to line up, and the
    model is unreliable at counting spaces. A line keeps its alias column when
    the new expression fits in front of it; otherwise the line is left as is and
    validate_edits rejects it.
    """
    columns = _alias_columns(old_text)
    out = []
    for line in new_text.splitlines(keepends=True):
        body = line.rstrip("\r\n")
        ending = line[len(body) :]
        match = ALIAS_LINE_RE.match(body)
        if match and match.group("name") in columns:
            expr, column = match.group("expr"), columns[match.group("name")]
            if len(expr) + 1 <= column:
                body = expr + " " * (column - len(expr)) + match.group("alias")
        out.append(body + ending)
    return "".join(out)


def edited_file(text: str, edit: dict[str, str], path: str) -> str:
    """The file after the edit, with SQL alias columns kept where they were."""
    after = apply_edit(text, edit)
    return preserve_alias_column(text, after) if path.endswith(".sql") else after


def _mapping_errors(path: str, before: str, after: str) -> list[str]:
    old_lines = set(before.splitlines())
    old_columns = _alias_columns(before)
    errors = []
    for line in after.splitlines():
        if line in old_lines or not line.strip():
            continue
        if not MAPPING_LINE_RE.match(line):
            errors.append(
                f"{path}: bronze_column_mapping must change a mapping line through stage_column or "
                f"stage_column_any, one column per line (got: {line.strip()[:80]})"
            )
            continue
        match = ALIAS_LINE_RE.match(line)
        name = match.group("name") if match else None
        if name in old_columns and len(match.group("expr")) + len(match.group("ws")) != old_columns[name]:
            errors.append(f"{path}: the expression for {name} is too long to keep the select's alias column")
    return errors


def apply_edit(text: str, edit: dict[str, str]) -> str:
    return text.replace(edit["old_text"], edit["new_text"], 1)


def validate_edits(edits: list[dict[str, str]], files: dict[str, str], lever: str | None = None) -> list[str]:
    errors: list[str] = []
    if not edits:
        return ["the model proposed no edits"]
    for edit in edits:
        path = edit.get("path", "")
        if not is_allowed(path):
            errors.append(f"{path}: not on the remediation allow-list")
            continue
        if lever is not None and not any(fnmatch.fnmatch(path, p) for p in LEVER_PATTERNS.get(lever, ())):
            errors.append(f"{path}: the {lever} lever may not change this file")
            continue
        if path not in files:
            errors.append(f"{path}: file not found on the main branch")
            continue
        count = files[path].count(edit.get("old_text") or "\0")
        if count != 1:
            errors.append(f"{path}: old_text found {count} times (must be exactly once)")
            continue
        if lever == "bronze_column_mapping" and path.endswith(".sql"):
            mapping_errors = _mapping_errors(path, files[path], edited_file(files[path], edit, path))
            if mapping_errors:
                errors.extend(mapping_errors)
                continue
        if path == TFVARS_PATH:
            before = RETRY_BLOCK_RE.sub("", files[path]).strip()
            after = RETRY_BLOCK_RE.sub("", apply_edit(files[path], edit)).strip()
            if before != after:
                errors.append(f"{path}: changes outside the ingest_retry_policy block are not allowed")
    return errors


def primary_class(context: dict[str, Any], detection: dict[str, Any]) -> str:
    """Highest-priority class among the run's anomalies (Detection's list only as a fallback)."""
    classes = {a.get("anomaly_class") for a in context.get("anomalies", [])} - {None}
    classes = classes or set(detection.get("anomaly_classes") or [])
    for anomaly_class in CLASS_PRIORITY:
        if anomaly_class in classes:
            return anomaly_class
    return sorted(classes)[0] if classes else "anomaly"


def _pr_paths(cc, repo: str, target: dict[str, Any]) -> set[str]:
    response = cc.get_differences(
        repositoryName=repo,
        beforeCommitSpecifier=target.get("destinationCommit", ""),
        afterCommitSpecifier=target.get("sourceCommit", ""),
    )
    paths = set()
    for diff in response.get("differences", []):
        for side in ("afterBlob", "beforeBlob"):
            if diff.get(side, {}).get("path"):
                paths.add(diff[side]["path"])
    return paths


def find_open_agent_pr(cc, repo: str, anomaly_class: str, paths: list[str] | tuple[str, ...] = ()) -> str | None:
    """An open agent PR for the same class, or one that already changes any of the same files."""
    for pr_id in cc.list_pull_requests(repositoryName=repo, pullRequestStatus="OPEN").get("pullRequestIds", []):
        pr = cc.get_pull_request(pullRequestId=pr_id)["pullRequest"]
        target = (pr.get("pullRequestTargets") or [{}])[0]
        if not target.get("sourceReference", "").startswith(f"refs/heads/{AGENT_BRANCH_PREFIX}"):
            continue
        if f"[{anomaly_class}]" in pr.get("title", "") or set(paths) & _pr_paths(cc, repo, target):
            return pr_id
    return None


def pr_url(repo: str, pr_id: str) -> str:
    region = os.environ.get("AWS_REGION", "us-east-1")
    return (
        f"https://{region}.console.aws.amazon.com/codesuite/codecommit/repositories/{repo}"
        f"/pull-requests/{pr_id}/details?region={region}"
    )


def pr_description(proposal: dict[str, Any], detection: dict[str, Any], rca: dict[str, Any], run_id: str) -> str:
    causes = "\n".join(
        f"- {c['cause']} (confidence {c['confidence']:.2f}, lever {c['fixable_by']})" for c in rca["causes"]
    )
    steps = "\n".join(f"- {s}" for s in proposal.get("verify_steps") or [])
    text = (
        f"Opened by the AIOps Remediation agent for pipeline run {run_id}. Review before merging.\n\n"
        f"Anomaly classes: {', '.join(detection.get('anomaly_classes') or [])} "
        f"(detection confidence {detection.get('confidence', 0):.2f})\n\n"
        f"Ranked root causes:\n{causes}\n\n"
        f"Fix:\n{proposal.get('pr_description', '')}\n\n"
        f"How to verify:\n{steps}\n"
    )
    return text[:MAX_DESCRIPTION]


def _result(outcome: str, pr_id: str | None = None, url: str | None = None, reason: str | None = None) -> dict:
    return {"outcome": outcome, "pr_id": pr_id, "pr_url": url, "reason": reason}


def lambda_handler(event: dict, ctx: Any) -> dict:
    context, detection, rca = event["context"], event["detection"], event["rca"]
    run_id = context["run_id"]
    repo, branch = os.environ["REPOSITORY_NAME"], os.environ.get("REPO_BRANCH", "main")
    cc = boto3.client("codecommit")
    top = rca["causes"][0]

    candidates = {p: t for p, t in (context.get("dbt_files") or {}).items() if is_allowed(p)}
    candidates[TFVARS_PATH] = context.get("retry_policy_tfvars") or ""
    user = (
        f"Root cause to fix (lever {top['fixable_by']}):\n{json.dumps(top, indent=1)}\n\n"
        f"Anomaly classes: {detection.get('anomaly_classes')}\n\n"
        f"Files you may edit (current content on {branch}):\n{json.dumps(candidates, indent=1)}\n\n"
        f"Current retry policy default:\n{context.get('retry_policy_default', '')}"
    )
    proposal = converse_json(load_text("remediation.md"), user, "propose_fix", SCHEMA)
    edits = proposal.get("edits") or []

    head = cc.get_branch(repositoryName=repo, branchName=branch)["branch"]["commitId"]
    paths = sorted({e.get("path", "") for e in edits if is_allowed(e.get("path", ""))})
    files = {
        p: cc.get_file(repositoryName=repo, commitSpecifier=head, filePath=p)["fileContent"].decode() for p in paths
    }

    errors = validate_edits(edits, files, lever=top["fixable_by"])
    if errors:
        output = _result("rejected", reason="; ".join(errors))
        publish_decision("remediation", run_id, output)
        return output

    anomaly_class = primary_class(context, detection)
    description = pr_description(proposal, detection, rca, run_id)
    existing = find_open_agent_pr(cc, repo, anomaly_class, paths)
    if existing:
        targets = cc.get_pull_request(pullRequestId=existing)["pullRequest"]["pullRequestTargets"][0]
        cc.post_comment_for_pull_request(
            pullRequestId=existing,
            repositoryName=repo,
            beforeCommitId=targets["destinationCommit"],
            afterCommitId=targets["sourceCommit"],
            content=f"The same anomaly came back in run {run_id}.\n\n{description}",
        )
        output = _result("commented", existing, pr_url(repo, existing))
        publish_decision("remediation", run_id, output)
        return output

    for edit in edits:
        files[edit["path"]] = edited_file(files[edit["path"]], edit, edit["path"])
    agent_branch = f"{AGENT_BRANCH_PREFIX}{run_id}"
    cc.create_branch(repositoryName=repo, branchName=agent_branch, commitId=head)
    cc.create_commit(
        repositoryName=repo,
        branchName=agent_branch,
        parentCommitId=head,
        authorName="AIOps Remediation agent",
        email="aiops-agent@example.invalid",
        commitMessage=f"fix({anomaly_class}): {proposal.get('pr_title', 'agent fix')}"[:200],
        putFiles=[{"filePath": p, "fileContent": files[p].encode()} for p in paths],
    )
    pr = cc.create_pull_request(
        title=f"[{anomaly_class}] {proposal.get('pr_title', 'Agent fix')}"[:150],
        description=description,
        targets=[{"repositoryName": repo, "sourceReference": agent_branch, "destinationReference": branch}],
    )["pullRequest"]
    output = _result("pr_opened", pr["pullRequestId"], pr_url(repo, pr["pullRequestId"]))
    publish_decision("remediation", run_id, output)
    return output
