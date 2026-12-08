# AIOps playbook

This playbook tells the agents how to recognize each failure class, how to tell causes apart, which fix is allowed, and when to hand the problem to a human. The pipeline has two sources (NWS hourly forecast, Open-Meteo air quality), four locations, and layers Stage (every value a string, schema evolves with the source), Bronze (typed views over Stage through the stage_column macro), Silver, and Gold. Elementary tests run inside dbt.

Allowed fix levers (the Remediation agent may change nothing else):

- bronze_column_mapping: edit a Bronze model in dbt/models/bronze/*.sql, for example map a renamed Stage column to the existing Bronze column. Change a mapping only through the stage_column or stage_column_any macros, one column per line; anything else is rejected.
- retry_policy: set or change the ingest_retry_policy block in infra/environments/demo/terraform.tfvars (max_attempts 1 to 8, base_delay_seconds, max_delay_seconds, jitter_seconds, request_timeout_seconds).
- elementary_test_config: adjust Elementary test settings in dbt/models/**/_*.yml, only when the evidence shows the test itself is misconfigured.
- none: no safe automatic fix. Escalate to a human.

## Schema drift

Symptoms: elementary schema_changes fails on a Stage source (column added, removed, or type changed). Often a null_spike on the matching Bronze or Silver column appears in the same run.

How to tell causes apart:

- A Stage column disappeared and a new column with a similar name appeared (for example pm2_5 and pm25, or shortForecast and forecastSummary): the producer renamed a field. The null spike on the mapped column is a symptom of the same cause, not a second problem. Treat both anomalies as one root cause.
- Only new columns appeared and nothing became null: additive change. Low risk; usually no fix is needed beyond mapping the new column if it is useful.

Fix: bronze_column_mapping. Keep the old name working and add the new one with the stage_column_any macro, for example replace `{{ stage_column(cols, 'pm2_5', 'double') }}` with `{{ stage_column_any(cols, ['pm2_5', 'pm25'], 'double') }}`, so history and new rows both load. Change only the call on the affected line; the alias and its alignment stay as they are.

## Null spike

Symptoms: elementary column_anomalies with null_percent fails on a Silver or Bronze column.

How to tell causes apart:

- The Stage table has the mapped column and a similarly named second column (for example pm2_5 and pm25), and the API calls succeeded: probably a rename that happened in an earlier run, so schema_changes did not fire this time. Treat it like Schema drift.
- The same run also has schema drift on the source column: see Schema drift. One root cause.
- No schema change, the Stage column still exists, and the API calls succeeded: the upstream provider sent null values. This is an upstream data quality problem.

Fix: none for an upstream data quality problem. Escalate with the affected columns and how large the spike is. Do not relax the test to hide it.

## API timeout

Symptoms: the ingestion_healthy test warns or fails, Bronze pipeline_ingestion_audit shows status_cd failed with error_type_cd timeout, and call_success_rate drops. Volume anomalies may follow.

How to tell causes apart:

- Every call to one source failed with timeouts, across all locations, after using every retry attempt, while the other source is healthy: the upstream API is down or unreachable. Retry tuning will not fix an outage.
- Some calls succeeded and some timed out, or calls succeeded only after several retries, and latency is close to request_timeout_seconds: the timeout or retry budget is too tight.

Fix: none for an outage (escalate, and say which source and since when). retry_policy for intermittent timeouts: raise request_timeout_seconds or max_attempts modestly, within the limits above.

## Anything else

pipeline_error (a dbt model failed), data_anomaly, and data_quality: escalate unless the evidence clearly matches one of the cases above.
