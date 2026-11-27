# AIOps Self-Healing Lakehouse

A small AWS lakehouse built with Terraform, used as the "current environment" for an AIDev-AIOps class project. Phase 1 builds the environment and its anomaly signals. Phase 2 adds Claude on Amazon Bedrock as an AI coding agent in the Review stage and as AIOps agents that follow the AutonomETL design (Detection, Root Cause Analysis, Remediation). A human approves every change: agents only open pull requests.

## What it does

Once a day, the pipeline:

1. **Ingests** hourly weather forecasts from the National Weather Service API (text-heavy: `"10 to 15 mph"`, `"Partly Sunny"`) and hourly air quality from the Open-Meteo Air Quality API for St. Paul, Minneapolis, New York City, and Los Angeles. Raw JSON lands in S3.
2. **Loads Stage**: a Lambda appends the raw data to Apache Iceberg tables, evolving the schema when the source changes.
3. **Runs dbt** (dbt-core 1.12, dbt-athena 1.11) on Fargate to build Bronze, Silver, and Gold, with Elementary anomaly tests for schema drift, null spikes, and API failures.
4. **Publishes results** to an EventBridge "Observation Bus": one run summary plus one typed `Anomaly Detected` event per anomaly class.
5. **Runs the AIOps agents** when a run has anomalies: a Step Functions chain gathers metadata, then Detection, Root Cause Analysis, and Remediation agents either open a CodeCommit pull request with a fix or email a human.

A fault-injection switch makes the upstream sources misbehave on demand for the live demo.

## Architecture

```mermaid
flowchart LR
  subgraph Sources
    NWS[NWS API]
    OM[Open-Meteo AQ API]
  end
  SCHED[EventBridge Scheduler<br/>daily 6:00 CT] --> SFN
  subgraph SFN[Step Functions: aiops-pipeline]
    ING[Ingest Lambda<br/>backoff + jitter<br/>fault switch] --> STG[Stage loader Lambda<br/>awswrangler to Iceberg]
    STG --> DBT[ECS Fargate<br/>dbt build + Elementary]
    DBT --> PUB[Publish results Lambda]
  end
  NWS --> ING
  OM --> ING
  ING --> RAW[(S3 raw)]
  STG --> STAGE[(S3 Stage<br/>Iceberg)]
  DBT --> CUR[(S3 curated<br/>Bronze / Silver / Gold<br/>Elementary)]
  PUB --> BUS{{Observation Bus<br/>EventBridge}}
  BUS --> LOGS[CloudWatch Logs + archive]
  BUS --> SNS[SNS email]
  BUS -->|run with anomalies| AGENTS[Step Functions: aiops-agents<br/>Detection / RCA / Remediation]
  AGENTS -->|pull request| REPO[(CodeCommit)]
  AGENTS -->|escalation| SNS
  ATH[Athena workgroup] --- STAGE
  ATH --- CUR
```

CI/CD follows the assignment loop:

```mermaid
flowchart LR
  C[Commit to CodeCommit] --> R[Review<br/>Validate + Terraform plan + AI code review]
  R --> A[Manual approval]
  A --> B[Build dbt image<br/>tag = commit SHA]
  B --> D[Deploy<br/>terraform apply, then run pipeline]
  D --> O[Operate and monitor<br/>daily runs + Elementary]
  O --> E[Anomaly event] --> AI[AIOps agents open a PR] -->|human merges| C
```

## Repository layout

| Path | What it holds |
|---|---|
| `infra/bootstrap/` | Remote state bucket (run once, local state) |
| `infra/environments/demo/` | The single environment's root module: wires modules together |
| `infra/modules/` | `s3_bucket`, `network`, `data_catalog`, `observability`, `ingestion`, `dbt_runtime`, `orchestration`, `cicd`, `aiops_agents` |
| `src/lambdas/` | `ingest`, `stage_loader`, `publish_results`, `agents` (AIOps agents, AI code review, prompts, playbook) |
| `dbt/` | dbt project (Bronze, Silver, Gold, Elementary tests) |
| `docker/dbt-runner/` | Fargate image for dbt + Elementary |
| `buildspecs/` | CodeBuild specs for each pipeline action |
| `scripts/` | Demo helpers: run, backfill, inject faults, show events |
| `tests/` | Lambda unit tests |
| `docs/` | Setup guide, demo runbook, design decisions |

## Start here

1. [docs/SETUP.md](docs/SETUP.md): deploy everything, step by step.
2. [docs/DEMO_RUNBOOK.md](docs/DEMO_RUNBOOK.md): inject each failure class and show the signal.
3. [docs/DESIGN_DECISIONS.md](docs/DESIGN_DECISIONS.md): IaC conventions and why things are built this way.

## Versions

| Component | Version |
|---|---|
| Terraform | >= 1.10 (CI pins 1.16.5) |
| AWS provider | ~> 6.0 |
| dbt-core | 1.12.7 |
| dbt-athena | 1.11.1 |
| Elementary dbt package / CLI | 0.26.1 / 0.26.1 |
| Lambda runtime | Python 3.12 with the AWS SDK for pandas layer 3.18.0 |
| Python tooling | uv, locked in `uv.lock` (`uv sync --locked`) |
| Athena | engine version 3, Iceberg tables |

## Data attribution

Weather data: U.S. National Weather Service (api.weather.gov). Air quality data: Open-Meteo.com, licensed CC BY 4.0.
