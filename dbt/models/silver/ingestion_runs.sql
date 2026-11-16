{#
    One row per ingest run and source: how many calls, how many failed, how
    hard the retry policy had to work.
#}

select
    {{ stable_hash(['ingest_run_id', 'source_cd']) }}           as ingestion_run_pk,
    ingest_run_id,
    source_cd,
    min(ingested_ts)                                              as ingested_ts,
    min(ingest_date)                                              as ingest_date,
    count(*)                                                      as call_count,
    count_if(status_cd = 'failed')                                as failed_call_count,
    sum(greatest(attempt_count - 1, 0))                           as retry_count,
    sum(record_count)                                             as record_count,
    avg(latency_ms)                                               as avg_latency_ms,
    max(latency_ms)                                               as max_latency_ms,
    max(case when fault_mode_cd <> 'none' then fault_mode_cd end) as fault_mode_cd,
    ingest_run_id like '{{ var("backfill_run_prefix") }}%'        as is_backfill
from {{ ref('pipeline_ingestion_audit') }}
group by ingest_run_id, source_cd
