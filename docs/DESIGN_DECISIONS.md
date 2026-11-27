# Design decisions

Short records of the choices that shape this repo, written so they can go straight into the class report.

## IaC conventions

- **Bootstrap stack with local state.** `infra/bootstrap` creates the versioned, encrypted, TLS-only state bucket with `prevent_destroy`. Every other stack uses the S3 backend with native locking (`use_lockfile = true`, Terraform 1.10+), so no DynamoDB lock table is needed.
- **Partial backend configuration.** `backend "s3" {}` holds no values; `backend.hcl` (local) and `-backend-config` flags (CI) supply them. Account-specific values stay out of committed code.
- **Root module wires, modules build.** `infra/environments/demo` only calls modules. Each module has `versions.tf`, `variables.tf` (typed, described, validated), `main.tf`, and `outputs.tf`.
- **Version pinning.** Root pins `aws ~> 6.0` and `archive ~> 2.7`; modules state minimums. The committed `.terraform.lock.hcl` pins exact provider builds. CI installs a pinned Terraform and verifies its SHA-256.
- **Tags by default.** `default_tags` on the provider applies Project, Environment, Owner, ManagedBy, and Repository to everything.
- **Least privilege per role.** Each Lambda, the ECS task, Step Functions, the scheduler, and each CodeBuild project gets its own role with `aws_iam_policy_document` statements scoped to specific ARNs. Trust policies include `aws:SourceAccount` conditions.
- **No secrets or personal values in git.** Emails and the state bucket name live in a git-ignored `personal.auto.tfvars` locally and in SSM SecureString parameters for CI.
- **Secure storage defaults.** Every bucket: public access blocked, `BucketOwnerEnforced`, SSE-S3 with bucket keys, a TLS-only bucket policy, and lifecycle hygiene. The raw and artifacts buckets are versioned.
- **Cost guardrails.** AWS Budgets alert ($25/month), an Athena per-query scan cap (10 GiB), log retention on every log group, ECR lifecycle (keep 10 images), and public subnets with no NAT gateway.

## Runtime state Terraform deliberately ignores

Two SSM parameters hold values the system changes at runtime. Terraform creates them and then uses `lifecycle { ignore_changes }`:

- `/aiops/ingest/fault-injection`: flipped by the demo scripts. Reverting it on every apply would break the demo.
- `/aiops/dbt/image-tag`: written by the Build stage (commit SHA). Terraform reads the current value into the task definition, so any apply (local or CI) uses the deployed image and never rolls back to an older one.

## Terraform owns databases, tools own table schemas

Terraform creates the Glue databases and the Athena workgroup. The stage loader owns Stage table schemas (it evolves them when the source drifts), and dbt owns Bronze, Silver, Gold, and Elementary tables. If Terraform declared the Stage table schemas, every plan after a drift event would try to revert the drift the pipeline is supposed to surface.

## Stage loader uses the AWS SDK for pandas layer

The plan called for PyIceberg in a container-image Lambda. The build uses `awswrangler.athena.to_iceberg` from the AWS-managed AWS SDK for pandas layer instead. It provides the same behavior that mattered (schema evolution by column name, `schema_evolution=True`), packages as a plain zip through Terraform's `archive_file`, and needs no Docker build on your machine. The layer ARN comes from AWS's public SSM parameter, so nothing account-specific is hardcoded.

## Stage is all strings; Bronze types

Stage stores every source value as a string with column names derived from the payload. A renamed or added field becomes a new column, which Elementary's `schema_changes` test detects. Bronze casts types with `cast` (never `try_cast`) and reads Stage through the `stage_column` macro, which returns a typed null for a missing column. That keeps a dropped field from crashing the build, so the run continues and reports the drift.

## Bronze keeps history; Silver keeps the latest

Bronze holds every pull (NWS re-issues forecasts; air quality re-fetches yesterday). Silver picks the latest value per location and hour. Anomaly tests sit where their grain is stable:

| Test | Model | Bucket | Why there |
|---|---|---|---|
| `schema_changes` | Stage sources | per run | Drift lands in Stage first |
| `column_anomalies` null_percent | Silver `city_hourly_air_quality` | hour | Stable 4 rows per hour; 92-day backfill gives a baseline on day one |
| `column_anomalies` null_percent | Bronze `nws_hourly_forecast` | ingest day | One NWS pull per day per city; needs 7 days before it judges |
| `volume_anomalies` (drop only) | Bronze tables | ingest day | Catches missing pulls; spikes from extra deploy runs are ignored |
| `ingestion_healthy` (custom) | Bronze `pipeline_ingestion_audit` | latest run | Deterministic API failure signal |

All tests use `severity: warn`, so `dbt build` finishes every model and the publish step reports every signal from a run together.

## Anomalies are events; crashes are failures

The Step Functions run succeeds when anomalies are found and publishes them. It fails only when a step crashes (Lambda error, dbt exit code 2, or no dbt status file). That split matches the paper: detected anomalies feed the agents, and infrastructure faults page a human.

## CI/CD shape

`Source -> Review (Validate | TerraformPlan | AICodeReview) -> Approve -> Build -> Deploy (TerraformApply -> RunDataPipeline)`

- The plan in Review is informational for the human approver. Deploy re-plans after Build so the task definition picks up the new image tag. The tradeoff: the applied plan can differ from the reviewed one if someone changes infrastructure between the two stages. For a single-developer class project that risk is small; a team setup would apply the reviewed plan file.
- The Terraform CodeBuild role has `PowerUserAccess` plus IAM rights limited to `aiops-*` roles and policies, so the pipeline can manage this stack without touching other IAM in the account.
- `AICodeReview` runs `src/lambdas/agents/code_review.py` with Claude on Bedrock. The Source action outputs a git clone (`CODEBUILD_CLONE_REF`) so the review can diff the commit against its parent. It emails the findings on every run and fails the stage on any high-severity finding, unless the commit message contains `[skip-ai-review]`. It has its own CodeBuild role, so Validate never gets Bedrock or SNS rights.

## Mapping to the AutonomETL paper

| Paper concept | Implementation |
|---|---|
| Pipeline Instrumentation Layer | Ingestion audit rows, Elementary metrics, dbt run artifacts |
| Observation Bus | EventBridge bus `aiops-observation-bus` with an archive for replay |
| Z-score null spike rule, Z >= 3 (Eq. 1) | Elementary `null_percent` with `anomaly_sensitivity: 3` |
| Exponential backoff with jitter (Eq. 3) | `retry.py` in the ingest Lambda |
| Typed inter-agent JSON envelope (IV.D) | `Anomaly Detected` event detail |
| Human Escalation Gateway | SNS email from the Notify step, plus the pull request and the pipeline's manual approval |
| Detection, RCA, and Remediation agents | `aiops-agents` state machine, one Lambda per agent (`src/lambdas/agents/`) |
| Confidence thresholds 0.75 and 0.65 | `DetectionGate` and `RCAGate` Choice states (Terraform variables) |

## Phase 2: AIOps agents

- **Step Functions with one Lambda per agent.** Each agent gathers its context in code, makes one Bedrock Converse call with a forced tool schema, and returns JSON. The confidence gates are Choice states, so the console graph shows every handoff. A free-roaming tool loop or Bedrock AgentCore were considered and set aside: less predictable for a live demo and much more to build.
- **No vector store.** The RCA agent gets the playbook (`src/lambdas/agents/playbook.md`), the dbt code a fix could touch, Stage column names, Elementary history, and API call outcomes straight in the prompt. A Bedrock Knowledge Base on OpenSearch Serverless would cost far more than the $25 monthly budget.
- **Once per run, not once per event.** Schema drift on air quality raises both `schema_drift` and `null_spike`. The chain starts from the run event (`anomaly_count > 0`) and sees every anomaly of the run, so one cause opens one pull request.
- **The agents cannot see the fault switch.** LoadContext drops `telemetry.fault_injection`, and any column, field, or code line about `fault_mode`, so the diagnosis comes from evidence.
- **Metadata only.** The model sees test results, column names, counts, SQL, YAML, and configuration, never row values. In a FERPA setting the same rule keeps student records out of prompts.
- **Guard rails in code, not only in prompts.** The Remediation Lambda allows edits only to Bronze SQL, schema YAML, and the `ingest_retry_policy` block in `terraform.tfvars`. Each `old_text` must match exactly once. A second anomaly of the same class comments on the open agent PR instead of opening another. Agents never merge, push to `main`, or run Terraform.
- **Errors reach a human.** Throttling retries three times; anything else (including model access denied) goes to the `NotifyError` email with the failed agent and the error.
- **Model.** `us.anthropic.claude-sonnet-4-6` through a US inference profile, set by `bedrock_inference_profile_id`. Newer models were listed in the account but returned AccessDenied on 2026-11-27.
