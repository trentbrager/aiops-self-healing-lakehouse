# Demo runbook: failure classes

Part 1 injects each of the three failure classes from the AutonomETL paper, runs the pipeline, and shows the signal the agents receive. Part 2 is the live demo with the agents. Reset the switch after each scenario.

The switch is an SSM parameter the ingest Lambda reads on every run:

```bash
scripts/inject_fault.sh status
scripts/inject_fault.sh <none|schema_drift|null_spike|api_timeout> [nws_hourly_forecast|air_quality_hourly|all] [null_fraction]
```

Run the pipeline and watch the events:

```bash
scripts/run_pipeline.sh          # about 5 to 8 minutes end to end
scripts/show_events.sh 30
```

## Scenario 1: schema drift

The producer renames `shortForecast` to `forecastSummary` and starts sending `windGust` (NWS), or renames `pm2_5` to `pm25` (air quality).

```bash
scripts/inject_fault.sh schema_drift nws_hourly_forecast
scripts/run_pipeline.sh
scripts/show_events.sh 30
scripts/inject_fault.sh none
```

What to show:

| Layer | Evidence |
|---|---|
| Raw | `forecastSummary` in the landed JSON |
| Stage | New columns `forecast_summary` and `wind_gust` in `aiops_stage.nws_hourly_forecast` (the loader evolved the Iceberg schema) |
| Bronze | `short_forecast` is null for the new rows; the build still succeeds |
| Elementary | `schema_changes` on the source reports the added columns |
| Event | `Anomaly Detected`, `anomaly_class = schema_drift` |

Teaching point: with air quality drift (`pm2_5` to `pm25`) the same run also raises `null_spike` on `pm2_5_ugm3`. One root cause, two symptoms. That is exactly what the RCA agent must untangle.

## Scenario 2: null spike

70% of `pm2_5` and `us_aqi` values (air quality) or `temperature` and `shortForecast` (NWS) arrive null.

```bash
scripts/inject_fault.sh null_spike air_quality_hourly 0.7
scripts/run_pipeline.sh
scripts/show_events.sh 30
scripts/inject_fault.sh none
```

What to show:

| Layer | Evidence |
|---|---|
| Silver | `city_hourly_air_quality` keeps the latest pull per hour, so yesterday and today now carry the nulls |
| Elementary | `column_anomalies` (`null_percent`, hourly buckets, sensitivity 3) fails against the backfilled baseline. Sensitivity 3 is the paper's Z >= 3 rule (Eq. 1). |
| Event | `Anomaly Detected`, `anomaly_class = null_spike` |

Run a normal pipeline afterwards: the next pull overwrites the bad hours in Silver and the test passes again.

## Scenario 3: API timeout

Requests use a 1 ms timeout, so every attempt times out. The retry policy backs off with jitter (paper Eq. 3) and gives up after `max_attempts`.

```bash
scripts/inject_fault.sh api_timeout air_quality_hourly
scripts/run_pipeline.sh
scripts/show_events.sh 30
scripts/inject_fault.sh none
```

What to show:

| Layer | Evidence |
|---|---|
| Ingest Lambda log | Each attempt, the backoff delay chosen, and the final failure |
| Bronze | `pipeline_ingestion_audit` rows with `status_cd = 'failed'`, `error_type_cd = 'timeout'`, `attempt_count = 4` |
| dbt | `ingestion_healthy` test warns on the latest run |
| Gold | `fct_pipeline_health_daily.call_success_rate` drops |
| Event | `Anomaly Detected`, `anomaly_class = api_timeout` |

The pipeline itself still succeeds, and the API failure is recorded as data. After 7 or more days of history, `volume_anomalies` on the Bronze tables also flags the drop.

## Useful queries

```sql
-- Latest test outcomes
select detected_at, test_short_name, table_name, column_name, status, test_results_description
from aiops_elementary.elementary_test_results
order by detected_at desc
limit 30;

-- API health by run
select * from aiops_silver.ingestion_runs order by ingested_ts desc limit 20;

-- Did drift reach Stage?
select column_name from information_schema.columns
where table_schema = 'aiops_stage' and table_name = 'nws_hourly_forecast'
order by ordinal_position;
```

## Event envelope (input for the agents)

Every `Anomaly Detected` event carries the fields the paper's inter-agent protocol needs (Section IV.D). Phase 1 fills detection; the agents fill the rest.

```json
{
  "envelope_version": "1.0",
  "pipeline_id": "aiops-pipeline",
  "run_id": "manual-20261120T150102",
  "failure_timestamp": "2026-11-20T15:07:44+00:00",
  "anomaly_class": "null_spike",
  "detection": {"detector": "elementary", "signal_count": 2, "confidence": null},
  "evidence": [{"test_short_name": "column_anomalies", "table_name": "city_hourly_air_quality", "column_name": "pm2_5_ugm3", "status": "warn", "...": "..."}],
  "telemetry": {"ingest_summary": {"...": "..."}, "fault_injection": {"mode": "null_spike"}, "dbt_exit_code": 0},
  "root_causes": [],
  "remediation": null,
  "summary": "2 null_spike signal(s) on city_hourly_air_quality"
}
```

## Part 2: live demo with the agents

Before class:

1. Close any open agent pull requests and set the switch to `none`.
2. If you have run the air quality drift before, reset Stage so the rename is new again. Stage keeps every column it ever saw, so a leftover `pm25` would mean only a null spike fires:
   ```bash
   scripts/reset_stage_column.sh air_quality_hourly pm25
   ```
   It pauses the agents, drops the column in Athena, runs dbt once (Elementary notes the removed column), and turns the agents back on.
3. Run the pipeline once with the switch at `none` and check that the last run event shows 0 anomaly classes.

Watch the agents with:

```bash
scripts/show_agents.sh 5     # path each aiops-agents execution took
scripts/show_events.sh 30    # includes "Agent Decision" events
```

### Demo 1: AI code review blocks an over-broad IAM policy (design time)

```bash
scripts/demo_bad_iam.sh       # commits infra/modules/observability/demo_overbroad.tf
git push origin main
```

What to show:

| Where | Evidence |
|---|---|
| CodePipeline | Review stage: `AICodeReview` fails, so the pipeline stops before approval |
| Email | `AI code review: BLOCKED <sha>` with a high finding on `demo_overbroad.tf` (`Action = "*"` on `Resource = "*"`) |
| S3 | `ai-review/<sha>.md` in the artifacts bucket |

Reset: `git revert --no-edit HEAD && git push origin main`. That review passes.

### Demo 2: schema drift healed through an agent pull request

```bash
scripts/inject_fault.sh schema_drift air_quality_hourly
scripts/run_pipeline.sh
scripts/show_agents.sh 1
```

What to show:

| Where | Evidence |
|---|---|
| Event | One run event with `anomaly_classes = [null_spike, schema_drift]` |
| Step Functions | `aiops-agents`: LoadContext, Detection, DetectionGate, RCA, RCAGate, Remediation, NotifyPR |
| RCA output | One root cause (`pm2_5` renamed to `pm25`) explaining both anomalies, lever `bronze_column_mapping` |
| CodeCommit | One pull request from `agent/<run_id>` changing one line of `openmeteo_air_quality_hourly.sql`: `stage_column(cols, 'pm2_5', 'double')` becomes `stage_column_any(cols, ['pm2_5', 'pm25'], 'double')`, with the alias column unchanged so sqlfluff passes |
| Email | `AIOps: PR opened for schema_drift` with the PR link and ranked causes |

Guard rails worth pointing out: the Remediation agent may change a Bronze mapping only through the `stage_column` and `stage_column_any` macros, and the Lambda keeps each alias in its column, because the Validate stage's sqlfluff check requires aligned aliases. A free-form `coalesce(...)` edit is rejected and escalated instead.

Then close the loop with the switch still on:

1. Merge the pull request in the CodeCommit console. That starts `aiops-delivery`.
2. The AI code review passes. Approve the pipeline.
3. Deploy runs the pipeline again. The Bronze column fills from `pm25`, so there is no null spike, and `schema_changes` passes because the columns match the last run. The run event shows `anomaly_count = 0`, so the agents do not start.

Reset: `scripts/inject_fault.sh none`, then `git pull origin main && git push origin main` to sync GitHub.

### Demo 3: API timeout escalated to a human

```bash
scripts/inject_fault.sh api_timeout air_quality_hourly
scripts/run_pipeline.sh
scripts/show_agents.sh 1
scripts/inject_fault.sh none
```

What to show:

| Where | Evidence |
|---|---|
| Step Functions | `aiops-agents` stops at RCAGate and ends at EscalateRCAGate |
| RCA output | Top cause: the air quality API is unreachable (every call timed out across all four cities while NWS is healthy), lever `none` |
| Email | `AIOps: needs a human for api_timeout` with the ranked causes and why no PR was opened |

Teaching point: retry tuning cannot fix an outage, so the playbook sends it to a human instead of guessing.

### Testing the agents without a full pipeline run

`scripts/replay_anomalies.sh <start> <end>` replays archived Observation Bus events from that window. Every run event with anomalies starts `aiops-agents` again.
