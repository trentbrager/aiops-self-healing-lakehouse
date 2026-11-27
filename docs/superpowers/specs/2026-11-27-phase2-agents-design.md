# Phase 2 design: AI coding agent and AIOps agents

Date: 2026-11-27. Status: approved by Trent 2026-11-27. Demo day: 2026-12-14.

## Intent

Phase 1 built the environment: a daily pipeline that publishes `Anomaly Detected` events when Elementary finds schema drift, null spikes, or API failures. Phase 2 adds the AI half of the AIDev-AIOps loop from the assignment, following the AutonomETL paper (Detection, Root Cause Analysis, Remediation agents with confidence gates):

1. An **AI coding agent** that reviews each commit in the CodePipeline Review stage.
2. An **AIOps agent chain** that reads a run's anomalies, finds the likely root cause, and either opens a pull request with a fix or emails Trent.

A human approves every change. Agents never change infrastructure, data, or the `main` branch themselves.

## Goals

- Show the full loop live: commit, AI review, human approval, deploy, monitor, anomaly, agent fix as a PR, human approval, redeploy, clean run.
- Demo scenarios (from the proposal):
  1. AI code review flags an over-broad IAM policy in a commit (design time).
  2. Air quality schema drift (`pm2_5` to `pm25`) gets healed through an agent PR.
  3. API timeout gets escalated to a human by email.
- Follow the repo's IaC conventions: everything in Terraform, one new module, no console-only resources.
- Stay well inside the $25/month budget.

## Non-goals

- No evaluation metrics (MTTD, MTTR, ARR, FPR) and no manual-baseline comparison.
- No vector store or Bedrock Knowledge Base (too expensive).
- No auto-merge, no agent-run `terraform apply`, no agent writes to S3 data or Glue.
- No multi-environment promotion (single `demo` environment).

## Anti-goals (would count as failure even if it "works")

- Agents read the fault switch or `telemetry.fault_injection` and "diagnose" from it. The diagnosis must come from the evidence.
- One root cause opens two PRs (drift raises both `schema_drift` and `null_spike`).
- A run with no anomalies starts the chain, or the chain loops on its own rerun.
- Row-level data sent to the model. Only metadata goes in: test results, column names, counts, SQL, config.

## Constraints

- Personal AWS account, us-east-1, IAM only. Terraform 1.16.5, AWS provider ~> 6.0, S3 backend.
- Python 3.12, uv, ruff, pytest (same as Phase 1).
- Model: Claude on Amazon Bedrock through a US cross-region inference profile, called with the Converse API. The profile ID is a Terraform variable, default `us.anthropic.claude-sonnet-4-6` (confirmed callable in Trent's account on 2026-11-27 with a Converse smoke test; Sonnet 5.x and Haiku 5.5 returned AccessDenied; the `us.` profile keeps inference in US regions).
- The CodePipeline source action currently uses `CODE_ZIP`, so CodeBuild has no git history.
- The pipeline is triggered by changes to `main` (EventBridge rule, `PollForSourceChanges = false`). A PR merged in CodeCommit therefore starts the delivery pipeline.

## Approaches considered

| Approach | Trade-offs | Decision |
|---|---|---|
| **A. Step Functions + one Lambda per agent** | Each agent gathers context in code, makes one Bedrock call, returns structured JSON. Gates are Choice states. Predictable, testable, matches Phase 1, and the Step Functions graph shows each handoff in the demo. Less "free-roaming" than a tool loop. | **Chosen by Trent** |
| B. One Lambda with a tool-use loop | The model decides which queries to run. More agentic, but less predictable live and harder to show. | Not chosen |
| C. Bedrock Agents or AgentCore | Managed agent runtime. Much more Terraform and new services for little gain at this size. | Not chosen |

Context for the RCA agent (decided by Trent): **no vector store**. The Lambda puts the playbook, the relevant dbt model SQL and YAML, Stage column lists, recent Elementary results, and ingestion audit rows straight into the prompt.

## Design

### Part 1: AI coding agent (Review stage)

- Switch the Source action to `OutputArtifactFormat = "CODEBUILD_CLONE_REF"` so CodeBuild gets a git clone. Add `codecommit:GitPull` to the review role (and to the pipeline role as the source action requires).
- `buildspecs/ai_code_review.yml` runs `uv run python -m agents.code_review`. The script:
  - Diffs the commit against its parent (`git diff HEAD~1`), skipping `uv.lock`, `.terraform.lock.hcl`, and binary files, capped at a size limit.
  - Sends the diff plus `agents/prompts/code_review.md` (review checklist: IAM least privilege, secrets, S3 public access, dbt conventions, Terraform conventions) to Bedrock.
  - Asks for JSON findings: `severity` (high, medium, low), `file`, `line`, `issue`, `suggestion`.
  - Prints a readable report to the build log and writes `ai-review/<commit>.md` to the artifacts bucket.
- **Block on high, findings by email (decided by Trent)**: on every run the script publishes a short findings summary to the existing SNS alerts topic, so Trent sees it without opening logs. If any finding is `high`, the action fails and the pipeline stops before approval. A commit message containing `[skip-ai-review]` still sends the email but does not fail the stage (override for false positives). If Bedrock itself errors, the action fails with a clear message.
- Demo: a commit that adds an IAM policy with `Action = "*"` gets a high finding, the Review stage turns red, and the findings email arrives.

### Part 2: AIOps agent chain

**Trigger, once per run.**
- `publish_results` also writes the run's anomaly events to `s3://<artifacts>/dbt-runs/<run_id>/anomalies.json` and adds `anomalies_key` to the run event.
- A new EventBridge rule on the Observation Bus matches `Pipeline Run Completed` or `Pipeline Run Failed` with `anomaly_count > 0` (numeric match) and starts the `aiops-agents` state machine.

**State machine `aiops-agents`:**

```
LoadContext (Lambda)
  -> Detection agent (Lambda + Bedrock)
  -> Choice: confidence >= 0.75 ? -> else Escalate
  -> RCA agent (Lambda + Bedrock)
  -> Choice: top cause confidence >= 0.65 and cause is fixable ? -> else Escalate
  -> Remediation agent (Lambda + Bedrock + CodeCommit)
  -> Notify (SNS: PR link)
Escalate -> Notify (SNS: summary, ranked causes, why no PR)
```

Every agent output is also published to the Observation Bus (`Agent Decision` detail type), so CloudWatch Logs and the archive keep a full audit trail.

**LoadContext** (code only, no model):
- Reads `anomalies.json` and drops `telemetry.fault_injection` from every event.
- Collects metadata: Stage column lists from Glue, the last N Elementary results for the affected tables, `silver.ingestion_runs` and Bronze audit failure rows (error types and counts, no payload values), the affected dbt model SQL and YAML files, and the current `retry_policy` values.
- Reads repo files through the CodeCommit API (`GetFile` on `main`), so the agents see the same code a PR would change.

**Detection agent:** confirms the anomaly is real and groups related anomalies. Output: `confidence` (0 to 1), `anomaly_classes`, `grouped_signals`, `reasoning`. Gate at 0.75 (paper).

**RCA agent:** ranks hypotheses using the evidence and `agents/playbook.md`. Output: a ranked list of `{cause, confidence, evidence, fixable_by}`, where `fixable_by` is one of the playbook levers or `none`. Gate at 0.65 (paper) and `fixable_by != none`.

**Remediation agent:** uses the top cause's playbook lever to produce a file edit. It's limited to an allow-list of paths:
- `dbt/models/bronze/*.sql` (column mappings, such as coalescing a renamed column)
- `infra/environments/demo/terraform.tfvars` (only `ingest_retry_policy`)
- `dbt/models/**/_*.yml` (Elementary test settings)

The Lambda checks that the edited paths are on the allow-list, then calls CodeCommit `CreateBranch` (`agent/<run_id>`), `CreateCommit`, and `CreatePullRequest` with a description: anomaly, ranked causes, the fix, and how to verify. If an open PR from an `agent/` branch already exists for the same anomaly class, it posts a comment there instead of opening a new one.

**Playbook** (`agents/playbook.md`, committed): one entry per failure class with symptoms, how to tell causes apart, the allowed lever, and when to escalate. Key rules:
- Renamed Stage column plus a null spike on the mapped Bronze column means one cause (schema drift). Fix the Bronze mapping.
- Every call to one source fails with timeouts across all locations while the other source is healthy: upstream outage. Escalate, because retry tuning won't fix it.
- Intermittent timeouts with some successes: raise `request_timeout_seconds` or `max_attempts` within the Terraform validation limits.
- A null spike with no schema change: upstream data quality. Escalate.

**Closing the loop:** Trent merges the PR in CodeCommit, which starts the delivery pipeline (AI review, approval, deploy, `RunDataPipeline`). For the drift scenario, the fault stays on: the fixed mapping fills `pm2_5_ugm3` from `pm25`, and `schema_changes` passes because the columns match the last run, so the rerun is clean and the chain doesn't start. Afterwards, Trent pulls `main` into WSL and pushes to GitHub so the mirror stays in sync.

### Shared code and infra

- `src/agents/` Python package: `bedrock.py` (Converse wrapper, JSON output through a tool schema, retries), `context.py`, `detection.py`, `rca.py`, `remediation.py`, `code_review.py`, `prompts/`, `playbook.md`. Unit tests in `tests/agents/` with stubbed Bedrock and CodeCommit clients.
- New Terraform module `infra/modules/aiops_agents`: Lambdas (packaged like Phase 1), IAM roles (one per agent, least privilege: Bedrock `InvokeModel` on the one inference profile and its foundation models; CodeCommit write only for Remediation), the state machine, the EventBridge rule, and log groups.
- Edits to existing modules: `cicd` (source format, review role permissions including `sns:Publish` on the alerts topic, Bedrock access and env vars for the review project), `orchestration` / `publish_results` (anomalies.json), `observability` (outputs used by the new module).
- Variables: `bedrock_inference_profile_id = "us.anthropic.claude-sonnet-4-6"`, `agent_detection_threshold = 0.75`, `agent_rca_threshold = 0.65`, `agents_enabled`.
- Cost: a few cents per run in Bedrock tokens, and Lambda and Step Functions costs that round to zero.

## Decided by Trent

- Approach A.
- RCA context goes straight into the prompt, with no vector store.
- No evaluation metrics.
- Every fix is a PR that Trent approves.
- AI code review blocks on high-severity findings and emails the findings on every run, with a `[skip-ai-review]` override.

## Calls made by Claude (check these)

- The chain runs once per run, not once per anomaly event.
- `fault_injection` is stripped before anything reaches a model.
- Only metadata goes to the model, no row values.
- The source changes to `CODEBUILD_CLONE_REF`.
- Remediation is limited to the path allow-list above. Duplicate PRs become comments.
- One inference profile serves all agents (a variable, so it's easy to change).

## Left to the builder

- Exact prompt wording and JSON schemas.
- Size caps for the diff and the context.
- Lambda memory and timeouts.
- Step Functions retry settings on Bedrock throttling.
