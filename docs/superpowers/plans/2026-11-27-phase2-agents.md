# Phase 2 Agents Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add the AI coding agent (Review stage, blocks on high findings, emails findings) and the AIOps agent chain (Detection, RCA, Remediation via CodeCommit PR, or escalation email) to the Phase 1 lakehouse.

**Architecture:** One new Lambda source directory, `src/lambdas/agents/`, holds the shared Bedrock wrapper and one module per agent. It's packaged once and deployed as several functions with different handlers. A new Terraform module, `aiops_agents`, adds the functions, per-agent IAM roles, an `aiops-agents` Step Functions state machine with the confidence gates as Choice states, and an Observation Bus rule that starts it once per run with anomalies. The code review script lives in the same directory and runs in CodeBuild.

**Tech Stack:** Python 3.12, boto3 (Bedrock Converse, CodeCommit, Glue, Athena, SNS, EventBridge), pytest, Terraform 1.16.5 with AWS provider ~> 6.0, Step Functions ASL, CodeBuild.

**Spec:** `docs/superpowers/specs/2026-11-27-phase2-agents-design.md`

## Global Constraints

- Model: Bedrock Converse with `BEDROCK_MODEL_ID`, default `us.anthropic.claude-sonnet-4-6`.
- Detection gate `0.75`, RCA gate `0.65`. Both are Terraform variables (`agent_detection_threshold`, `agent_rca_threshold`).
- `telemetry.fault_injection` never reaches a model.
- Only metadata goes to the model: test results, column names, counts, SQL, YAML, config. No row values.
- Remediation may only edit `dbt/models/bronze/*.sql`, `infra/environments/demo/terraform.tfvars` (only the `ingest_retry_policy` block), and `dbt/models/**/_*.yml`.
- Agents never merge, push to `main`, run Terraform, or write data.
- The AI review fails the stage on any `high` finding unless the commit message contains `[skip-ai-review]`. It emails the findings on every run.
- Repo conventions: ruff (line length 120), bare sibling imports inside a Lambda dir, per-Lambda tests that load modules through `conftest.load_lambda_module`, `terraform fmt`, one resource concern per module, log groups with `var.log_retention_days`.
- Writing rules for prompts, emails, and PR text: no em dashes.

## Review Focus

1. **The model returns no tool call or invalid JSON.** Expected: `converse_json` raises `ModelOutputError`, the state machine catches it, and Trent gets an escalation email that names the agent and the error. Test in Task 1 and Task 8.
2. **The diff is empty** (the commit only changes lock files, or there's no parent commit). Expected: no Bedrock call, the stage passes, and the email says "no reviewable changes." Test in Task 2.
3. **Remediation returns a path outside the allow-list, or `old_text` isn't found in the file.** Expected: no branch or PR is created, and the result is an escalation with the reason. Test in Task 6.
4. **Bedrock denies access or throttles.** Expected: Step Functions retries throttling 3 times, then escalates. AccessDenied escalates right away with the model ID in the message. Test in Task 8 (ASL assertions) and Task 1 (error mapping).
5. **The run failed before dbt, so `anomalies.json` is missing or empty.** Expected: LoadContext returns a context with `anomalies: []` and the step error, Detection gets the run summary, and the chain escalates instead of crashing. Test in Task 4.

---

### Task 1: Bedrock wrapper

**Files:**
- Create: `src/lambdas/agents/bedrock_client.py`
- Modify: `tests/conftest.py` (add the agent module names to `SIBLING_MODULES`: `bedrock_client`, `context`, `detection`, `rca`, `remediation`, `notify`, `code_review`, `agent_common`)
- Modify: `pyproject.toml` (`[tool.ruff] src` and isort `known-local-folder`: add `src/lambdas/agents` and the module names above)
- Test: `tests/agents/test_bedrock_client.py`

**Interfaces:**
- Produces:
  - `class ModelOutputError(RuntimeError)`
  - `class ModelAccessError(RuntimeError)`
  - `converse_json(system: str, user: str, tool_name: str, input_schema: dict, *, client=None, model_id: str | None = None, max_tokens: int = 4000) -> dict`. It forces a single tool through `toolConfig.toolChoice = {"tool": {"name": tool_name}}` and returns that tool's `input`. `model_id` defaults to `os.environ["BEDROCK_MODEL_ID"]`.
  - `load_text(name: str) -> str`, which reads `prompts/<name>` or `playbook.md` next to the module.

- [ ] **Step 1: Write failing tests**
  - `test_returns_tool_input`: stub client `converse` returns `{"output": {"message": {"content": [{"toolUse": {"name": "emit", "input": {"a": 1}}}]}}}`. Assert `== {"a": 1}`, and assert the call kwargs include `modelId == "m"` and `toolConfig["toolChoice"] == {"tool": {"name": "emit"}}`.
  - `test_no_tool_use_raises`: content is `[{"text": "hi"}]`. Assert it raises `ModelOutputError`.
  - `test_access_denied_maps`: stub raises `botocore.exceptions.ClientError` with code `AccessDeniedException`. Assert it raises `ModelAccessError` with `"m"` in the message.
  - `test_throttling_propagates`: code `ThrottlingException`. Assert the `ClientError` re-raises unchanged, so Step Functions can retry it.
- [ ] **Step 2:** Run `uv run pytest tests/agents/test_bedrock_client.py -v`. Expected: FAIL (module missing).
- [ ] **Step 3:** Implement `bedrock_client.py` with the interfaces above. Create `src/lambdas/agents/prompts/` (empty `.gitkeep`).
- [ ] **Step 4:** Run the same command. Expected: 4 passed. Then run `uv run pytest -q`. Expected: all Phase 1 tests still pass.
- [ ] **Step 5:** Commit: `git commit -m "feat(agents): add Bedrock Converse JSON wrapper"`

### Task 2: AI code review script, buildspec, and CI/CD changes

**Files:**
- Create: `src/lambdas/agents/code_review.py`, `src/lambdas/agents/prompts/code_review.md`
- Modify: `buildspecs/ai_code_review.yml`, `infra/modules/cicd/main.tf`, `infra/modules/cicd/variables.tf`, `infra/environments/demo/main.tf`, `infra/environments/demo/variables.tf`
- Test: `tests/agents/test_code_review.py`

**Interfaces:**
- Consumes: `converse_json`, `load_text` (Task 1)
- Produces:
  - `Finding = TypedDict("Finding", {"severity": str, "file": str, "line": int, "issue": str, "suggestion": str})`
  - `SKIP_GLOBS = ("uv.lock", "**/.terraform.lock.hcl", "*.png", "*.zip")`
  - `collect_diff(repo_dir: str, max_bytes: int = 60_000) -> str`: runs `git diff HEAD~1 HEAD -- . ':(exclude)uv.lock' ...` and returns `""` when there's no parent. It truncates to `max_bytes` with a `[diff truncated]` marker.
  - `review(diff: str, *, client=None) -> list[Finding]`, using tool name `report_findings`.
  - `should_block(findings: list[Finding], commit_message: str) -> bool`: True if any severity is `high` and `[skip-ai-review]` isn't in the message.
  - `format_report(commit: str, findings: list[Finding], blocked: bool) -> str`
  - `main() -> int`: prints the report, publishes it to `ALERTS_TOPIC_ARN` (subject `AI code review: <BLOCKED|passed> <short sha>`, max 100 chars), writes `ai-review/<commit>.md` to `ARTIFACTS_BUCKET`, and returns 1 if blocked, else 0.

- [ ] **Step 1: Write failing tests**
  - `test_should_block_high`: `[{"severity": "high", ...}]` with message `"add role"` gives True.
  - `test_skip_tag_overrides`: same findings, message `"add role [skip-ai-review]"` gives False.
  - `test_medium_does_not_block`: only `medium` and `low` give False.
  - `test_empty_diff_skips_model` (Review Focus 2): `main()` with `collect_diff` monkeypatched to `""` and a stub client that fails if called. Returns 0, and the published message contains `"no reviewable changes"`.
  - `test_collect_diff_excludes_lock_and_truncates`: in a `tmp_path` git repo with two commits changing `a.tf` and `uv.lock`, the result contains `a.tf`, not `uv.lock`. With `max_bytes=50` it ends with `[diff truncated]`.
  - `test_report_has_no_em_dash`: `"U+2014" not in format_report(...)`.
- [ ] **Step 2:** Run `uv run pytest tests/agents/test_code_review.py -v`. Expected: FAIL.
- [ ] **Step 3:** Implement `code_review.py`. Write `prompts/code_review.md` with the checklist from the spec (IAM least privilege with wildcard actions or resources as `high`, secrets in code as `high`, public S3 as `high`, Terraform and dbt conventions as `medium` or `low`) and the severity definitions.
- [ ] **Step 4:** Run the same command. Expected: 6 passed.
- [ ] **Step 5: CI/CD wiring**
  - In `cicd/main.tf`: Source action `OutputArtifactFormat = "CODEBUILD_CLONE_REF"`, and add `codecommit:GitPull` to the CodePipeline role policy.
  - Create a new role, `codebuild_ai_review` (`role = "ai_review"` in `build_projects.ai_code_review`), built from `codebuild_base` plus `codecommit:GitPull` on the repo, `bedrock:InvokeModel` on the inference profile ARN and `arn:aws:bedrock:*::foundation-model/*` (scoped by the `bedrock:InferenceProfileArn` condition), `sns:Publish` on `alerts_topic_arn`, and `s3:PutObject` on `${artifacts_bucket_arn}/ai-review/*`.
  - Project env: `BEDROCK_MODEL_ID`, `ALERTS_TOPIC_ARN`, `ARTIFACTS_BUCKET`.
  - New cicd variable `bedrock_inference_profile_id` (string), passed from a root variable of the same name, default `"us.anthropic.claude-sonnet-4-6"`.
  - Update the approval `CustomData` to mention the review email.
- [ ] **Step 6:** Replace the `ai_code_review.yml` build commands: install uv like `validate.yml`, `uv sync --locked`, then `uv run python src/lambdas/agents/code_review.py`. Quote any echo line that contains `": "`.
- [ ] **Step 7:** Run `terraform fmt -check -recursive infra && make validate`. Expected: no diff, and every directory reports "Success!".
- [ ] **Step 8:** Commit: `git commit -m "feat(ci): AI code review blocks on high findings and emails results"`

### Task 3: publish_results writes anomalies.json

**Files:**
- Modify: `src/lambdas/publish_results/handler.py`, `infra/modules/orchestration/main.tf` (`s3:PutObject` on `${artifacts_bucket_arn}/dbt-runs/*`)
- Test: `tests/test_publish_results.py`

**Interfaces:**
- Produces: the object `s3://<ARTIFACTS_BUCKET>/dbt-runs/<run_id>/anomalies.json` = `{"run_id": str, "anomalies": [<Anomaly Detected detail>...]}`. The run event detail gains `"anomalies_key": "dbt-runs/<run_id>/anomalies.json"` (always written, even with zero anomalies).

- [ ] **Step 1: Write the failing test** `test_handler_writes_anomalies_json`: stub `boto3.client` for s3, athena, and events (monkeypatch `publish.boto3.client`), and run the handler with a state whose Elementary rows give one schema_drift failure. Assert one `put_object` with `Key == "dbt-runs/run-1/anomalies.json"` whose body has `len(anomalies) == 1`, and the run event detail has `anomalies_key` equal to that key.
- [ ] **Step 2:** Run `uv run pytest tests/test_publish_results.py -v`. Expected: the new test FAILS.
- [ ] **Step 3:** Add `write_anomalies(s3, bucket: str, run_id: str, events: list[dict]) -> str` and call it before `put_events`.
- [ ] **Step 4:** Run the tests. Expected: all pass. Then run `make validate`. Expected: Success.
- [ ] **Step 5:** Commit: `git commit -m "feat(publish): persist run anomalies for the agent chain"`

### Task 4: LoadContext

**Files:**
- Create: `src/lambdas/agents/context.py`, `src/lambdas/agents/agent_common.py`
- Test: `tests/agents/test_context.py`

**Interfaces:**
- Produces:
  - `agent_common.run_athena(athena, sql: str, workgroup: str, timeout_s: int = 120) -> list[dict]` (same behavior as the publish_results version)
  - `agent_common.publish_decision(agent: str, run_id: str, decision: dict) -> None`: PutEvents to `EVENT_BUS_NAME` with detail-type `Agent Decision`, source `EVENT_SOURCE`
  - `context.strip_fault_injection(anomaly: dict) -> dict` (returns a copy with `telemetry.fault_injection` removed)
  - `context.lambda_handler(event: dict, ctx) -> dict`. Input is the EventBridge run event. Output (the state machine's `$.context`):
    `{"run_id", "pipeline_status", "step_error", "anomalies": [...], "stage_columns": {table: [cols]}, "elementary_history": [...], "ingestion_runs": [...], "dbt_files": {path: text}, "retry_policy_tfvars": str, "playbook": str}`
  - `dbt_files` come from CodeCommit `get_file` on `REPO_BRANCH`. For each affected table: the Bronze or Silver model SQL whose name matches, its `_*__models.yml`, and `dbt/models/bronze/_stage__sources.yml`. Always include `dbt/macros/utils/stage_columns.sql`.
  - Elementary history query: last 50 rows for the affected tables, selecting `detected_at, test_short_name, test_sub_type, table_name, column_name, status, test_results_description` only (no `result_rows`).

- [ ] **Step 1: Write failing tests**
  - `test_strip_fault_injection`: input `telemetry = {"fault_injection": {"mode": "x"}, "dbt_exit_code": 0}`. Output `telemetry == {"dbt_exit_code": 0}`, and the input is unchanged.
  - `test_context_never_contains_fault_injection`: run the handler with stubbed clients over an anomalies.json that has fault_injection. Assert `"fault_injection" not in json.dumps(result)`.
  - `test_missing_anomalies_json` (Review Focus 5): s3 raises `NoSuchKey`. Result `anomalies == []`, `step_error` is copied from the run event, and no exception.
  - `test_elementary_query_selects_no_row_values`: the captured SQL doesn't contain `result_rows`.
- [ ] **Step 2:** Run `uv run pytest tests/agents/test_context.py -v`. Expected: FAIL.
- [ ] **Step 3:** Implement. Get Stage column lists from Glue `get_table(DatabaseName=STAGE_DATABASE, Name=table)["Table"]["StorageDescriptor"]["Columns"]` names. Write `src/lambdas/agents/playbook.md` with the four rules from the spec, plus the null-spike-without-schema-change rule.
- [ ] **Step 4:** Run the tests. Expected: 4 passed.
- [ ] **Step 5:** Commit: `git commit -m "feat(agents): LoadContext gathers metadata and strips fault injection"`

### Task 5: Detection and RCA agents

**Files:**
- Create: `src/lambdas/agents/detection.py`, `src/lambdas/agents/rca.py`, `src/lambdas/agents/prompts/detection.md`, `src/lambdas/agents/prompts/rca.md`
- Test: `tests/agents/test_detection.py`, `tests/agents/test_rca.py`

**Interfaces:**
- Consumes: `converse_json`, `load_text`, `publish_decision`, LoadContext output
- Produces:
  - `detection.lambda_handler(event: {"context": ...}, ctx) -> {"confidence": float, "anomaly_classes": list[str], "grouped_signals": list[dict], "reasoning": str}`. `confidence` is clamped to [0, 1].
  - `rca.lambda_handler(event: {"context": ..., "detection": ...}, ctx) -> {"causes": [{"cause": str, "confidence": float, "evidence": list[str], "fixable_by": "bronze_column_mapping" | "retry_policy" | "elementary_test_config" | "none"}], "top_confidence": float, "top_fixable": bool, "reasoning": str}`. Causes are sorted by confidence, descending. `top_confidence` is 0.0 when the list is empty.
  - The tool schemas enforce the `fixable_by` enum.

- [ ] **Step 1: Write failing tests**
  - `test_detection_clamps_confidence`: the stub returns 1.7. Assert 1.0.
  - `test_detection_prompt_excludes_fault`: capture the `user` arg. Assert `"fault_injection" not in` it.
  - `test_rca_sorts_and_flags`: the stub returns causes with confidences 0.3 (`none`) and 0.8 (`bronze_column_mapping`). Assert the first cause has 0.8, `top_confidence == 0.8`, and `top_fixable is True`.
  - `test_rca_empty_causes`: `top_confidence == 0.0`, `top_fixable is False`.
  - `test_publishes_decision`: each handler calls `publish_decision` once with its agent name (`"detection"`, `"rca"`).
- [ ] **Step 2:** Run `uv run pytest tests/agents/test_detection.py tests/agents/test_rca.py -v`. Expected: FAIL.
- [ ] **Step 3:** Implement both handlers. The prompts describe the role, the evidence format, and the output rules. The RCA prompt includes the playbook text and says one root cause can produce several anomaly classes.
- [ ] **Step 4:** Run the tests. Expected: 5 passed.
- [ ] **Step 5:** Commit: `git commit -m "feat(agents): Detection and RCA agents"`

### Task 6: Remediation agent

**Files:**
- Create: `src/lambdas/agents/remediation.py`, `src/lambdas/agents/prompts/remediation.md`
- Test: `tests/agents/test_remediation.py`

**Interfaces:**
- Consumes: `converse_json`, `publish_decision`, context, detection, rca
- Produces:
  - `ALLOWED_PATTERNS = ("dbt/models/bronze/*.sql", "dbt/models/**/_*.yml", "infra/environments/demo/terraform.tfvars")`
  - The model returns `{"edits": [{"path": str, "old_text": str, "new_text": str}], "pr_title": str, "pr_description": str, "verify_steps": list[str]}`.
  - `validate_edits(edits: list[dict], files: dict[str, str]) -> list[str]`: returns error strings. It errors on a path outside the patterns, on `old_text` not found exactly once, and, for `terraform.tfvars`, on a change outside an `ingest_retry_policy = { ... }` block.
  - `find_open_agent_pr(cc, repo: str, anomaly_class: str) -> str | None`: matches an open PR whose source branch starts with `refs/heads/agent/` and whose title contains `[<anomaly_class>]`.
  - `lambda_handler(...) -> {"outcome": "pr_opened" | "commented" | "rejected", "pr_id": str | None, "pr_url": str | None, "reason": str | None}`. Branch name `agent/<run_id>`. The PR title is prefixed `[<primary anomaly class>]`. Files are read fresh from `main` with `get_file`, and the branch parent is the current `main` commit ID.

- [ ] **Step 1: Write failing tests**
  - `test_rejects_path_outside_allowlist` (Review Focus 3): an edit to `infra/modules/cicd/main.tf` makes the handler return `outcome == "rejected"`, and the stub CodeCommit `create_branch` isn't called.
  - `test_rejects_missing_old_text`: `old_text` isn't in the file, so the outcome is `rejected` and the reason mentions the path.
  - `test_tfvars_outside_retry_block_rejected`: an edit that changes `monthly_budget_usd` is rejected.
  - `test_opens_pr`: a valid Bronze edit calls `create_branch(branchName="agent/run-1", commitId=<main head>)`, then `create_commit` with the new file content, then `create_pull_request`. Outcome `pr_opened`, and the `pr_url` contains the console path `codesuite/codecommit/repositories/<repo>/pull-requests/<id>`.
  - `test_duplicate_pr_comments`: `find_open_agent_pr` returns `"7"`, so `post_comment_for_pull_request` is called on 7 and no branch is created. Outcome `commented`.
  - `test_pm25_scenario_edit_applies`: a fixture holding the real `openmeteo_air_quality_hourly.sql`, plus an edit that replaces `{{ stage_column(cols, 'pm2_5', 'double') }}` with `coalesce({{ stage_column(cols, 'pm2_5', 'double') }}, {{ stage_column(cols, 'pm25', 'double') }})`, validates with no errors.
- [ ] **Step 2:** Run `uv run pytest tests/agents/test_remediation.py -v`. Expected: FAIL.
- [ ] **Step 3:** Implement. Use `fnmatch` for the patterns. The prompt names the levers, requires minimal edits with exact `old_text`, and requires a PR description with the anomaly, ranked causes, the fix, and verify steps.
- [ ] **Step 4:** Run the tests. Expected: 6 passed.
- [ ] **Step 5:** Commit: `git commit -m "feat(agents): Remediation agent opens guarded CodeCommit PRs"`

### Task 7: Notify

**Files:**
- Create: `src/lambdas/agents/notify.py`
- Test: `tests/agents/test_notify.py`

**Interfaces:**
- Produces: `lambda_handler(event: {"mode": "pr" | "escalate" | "error", "context", "detection"?, "rca"?, "remediation"?, "error"?: {"Error": str, "Cause": str}, "failed_agent"?: str}, ctx) -> {"sent": True, "subject": str}`. It publishes to `ALERTS_TOPIC_ARN` and calls `publish_decision("notify", ...)`.
  - Subjects: `AIOps: PR opened for <class> (run <run_id>)`, `AIOps: needs a human for <class> (run <run_id>)`, `AIOps: agent error in <agent> (run <run_id>)`. Truncated to 100 chars.
  - The escalation body lists the detection confidence, ranked causes with confidence, and why there's no PR: below the detection gate, below the RCA gate, not fixable, or remediation rejected with its reason.

- [ ] **Step 1: Write failing tests**
  - `test_escalate_lists_causes`: the body contains each cause and its confidence formatted `0.42`.
  - `test_error_mode_names_agent_and_error` (Review Focus 1 and 4): `failed_agent = "rca"`, `error.Error = "ModelOutputError"`. The subject contains `rca` and the body contains `ModelOutputError`.
  - `test_pr_mode_includes_url`.
  - `test_no_em_dash`: no `U+2014` in any subject or body.
- [ ] **Step 2:** Run `uv run pytest tests/agents/test_notify.py -v`. Expected: FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run the tests. Expected: 4 passed. Then run `uv run ruff check src tests && uv run ruff format --check src tests`. Expected: clean.
- [ ] **Step 5:** Commit: `git commit -m "feat(agents): notification step for PRs, escalations, and errors"`

### Task 8: Terraform module `aiops_agents`

**Files:**
- Create: `infra/modules/aiops_agents/{main.tf,variables.tf,outputs.tf,versions.tf}`, `infra/modules/aiops_agents/templates/agents.asl.json.tftpl`
- Modify: `infra/environments/demo/main.tf`, `infra/environments/demo/variables.tf`, `infra/environments/demo/outputs.tf`
- Test: `tests/agents/test_asl.py` (renders the template with simple string replacement of the `${...}` placeholders and parses it as JSON)

**Interfaces:**
- Consumes: Lambda handlers `context.lambda_handler`, `detection.lambda_handler`, `rca.lambda_handler`, `remediation.lambda_handler`, `notify.lambda_handler`, and the outputs of the observability, data_catalog, cicd, and buckets modules.
- Produces:
  - One `archive_file` of `src/lambdas/agents` and five functions named `${name_prefix}-agent-{context,detection,rca,remediation,notify}`. Timeouts: context 120 s, detection, rca, and remediation 300 s, notify 30 s. Memory 256 MB.
  - One IAM role per function. Bedrock for detection, rca, and remediation only. CodeCommit read (`GetFile`, `GetBranch`) for context and remediation. CodeCommit write (`CreateBranch`, `CreateCommit`, `CreatePullRequest`, `ListPullRequests`, `GetPullRequest`, `PostCommentForPullRequest`) for remediation only. Glue, Athena, and artifacts read for context. SNS for notify. `events:PutEvents` on the bus for all.
  - State machine `${name_prefix}-agents` from the template, with `detection_threshold` and `rca_threshold` substituted as numbers.
  - Rule `${name_prefix}-start-agents` on the Observation Bus: `{"source": [event_source], "detail-type": ["Pipeline Run Completed", "Pipeline Run Failed"], "detail": {"anomaly_count": [{"numeric": [">", 0]}]}}`, targeting the state machine with a role that has `states:StartExecution`.
  - `agents_enabled` (bool, default true) sets the rule's `state` to `ENABLED` or `DISABLED`.
  - Root variables: `agent_detection_threshold = 0.75`, `agent_rca_threshold = 0.65`, `agents_enabled = true`. `bedrock_inference_profile_id` is shared with Task 2.
- ASL shape (states in order): `LoadContext` -> `Detection` -> `DetectionGate` (Choice: `$.detection.confidence >= detection_threshold`, else `EscalateLowDetection`) -> `RCA` -> `RCAGate` (Choice: `$.rca.top_confidence >= rca_threshold` AND `$.rca.top_fixable == true`, else `EscalateRCA`) -> `Remediation` -> `RemediationResult` (Choice: outcome `rejected` goes to `EscalateRejected`, else `NotifyPR`). Each agent Task: `ResultPath` `$.<name>` with `ResultSelector` on `$.Payload`. Retry on `ThrottlingException` and `Lambda.TooManyRequestsException` (3 attempts, backoff 2.0, interval 5 s). Catch `States.ALL` goes to a `NotifyError` Pass state that sets `failed_agent`, then the notify Task in `error` mode.

- [ ] **Step 1: Write failing tests** in `test_asl.py`
  - `test_gates_use_thresholds`: render with `detection_threshold=0.75`, `rca_threshold=0.65`. `States.DetectionGate.Choices[0]` uses `NumericGreaterThanEquals: 0.75` on `$.detection.confidence`. `RCAGate` has an `And` with `0.65` and `BooleanEquals: true`.
  - `test_every_agent_task_has_retry_and_catch`: Detection, RCA, and Remediation each have `ThrottlingException` in Retry and `States.ALL` in Catch.
  - `test_all_paths_end_in_notify`: every terminal state is a notify Task.
- [ ] **Step 2:** Run `uv run pytest tests/agents/test_asl.py -v`. Expected: FAIL.
- [ ] **Step 3:** Write the template and module. Wire `module "aiops_agents"` in `demo/main.tf`, and add outputs `agents_state_machine_arn` and `agent_function_names`.
- [ ] **Step 4:** Run `uv run pytest -q && terraform fmt -check -recursive infra && make validate`. Expected: all tests pass, no fmt diff, and every directory reports "Success!".
- [ ] **Step 5:** Commit: `git commit -m "feat(infra): aiops_agents module with gated Step Functions chain"`

### Task 9: Demo docs and helpers

**Files:**
- Create: `scripts/demo_bad_iam.sh` (adds `infra/modules/observability/demo_overbroad.tf` with an `aws_iam_policy` granting `Action = "*"` on `Resource = "*"`, and commits it with the message `demo: add helper policy`), `scripts/replay_anomalies.sh <start> <end>` (starts an EventBridge archive replay into the bus for agent testing)
- Modify: `docs/DEMO_RUNBOOK.md` (Phase 2 section: the three demo scenarios, each with commands, what to show, and how to reset; the drift scenario keeps the fault on until the clean rerun), `README.md` (Phase 2 architecture lines), `docs/DESIGN_DECISIONS.md` (the decisions from the spec), `docs/SETUP.md` (Bedrock access check, the `converse` smoke test, and syncing GitHub after merging agent PRs in CodeCommit)

- [ ] **Step 1:** Write the scripts with `set -euo pipefail`, sourcing `scripts/_common.sh`. Running `bash -n scripts/*.sh` should print nothing.
- [ ] **Step 2:** Update the docs. `grep -rn $'U+2014' docs README.md` should print nothing.
- [ ] **Step 3:** Commit: `git commit -m "docs: Phase 2 demo runbook and helpers"`

### Task 10: Deploy and end-to-end check (Trent runs, Claude guides)

- [ ] **Step 1:** Push to CodeCommit. The pipeline runs. Expected: Review passes, the AI review email arrives with "passed", approve, and Deploy succeeds. The first apply comes from the local `make plan && make apply` if the pipeline role lacks the new permissions. Claude confirms which one beforehand.
- [ ] **Step 2: Scenario 1.** Run `scripts/demo_bad_iam.sh` and push. Expected: AICodeReview fails, and the email shows a `high` finding on `demo_overbroad.tf`. Then revert with `git revert HEAD` and push. Expected: passes.
- [ ] **Step 3: Scenario 2.** Run `scripts/inject_fault.sh schema_drift air_quality_hourly && scripts/run_pipeline.sh`. Expected: `aiops-agents` runs through to NotifyPR, the PR edits `openmeteo_air_quality_hourly.sql`, and there's one PR, not two. Merge it in the console, then approve in the pipeline. Expected: the `RunDataPipeline` run publishes `anomaly_count = 0`, and no agent execution starts. Then run `scripts/inject_fault.sh none`.
- [ ] **Step 4: Scenario 3.** Run `scripts/inject_fault.sh api_timeout air_quality_hourly && scripts/run_pipeline.sh`. Expected: an escalation email whose top cause is an upstream outage, and no PR. Then reset with `scripts/inject_fault.sh none`.
- [ ] **Step 5:** Pull `main` into WSL and push to GitHub. Update `claude/phase1-environment-plan.md` or add a Phase 2 status doc in the project.
