{#
    Ingestion health per day and source, for the demo dashboard and for the
    AIOps agents' context. Grain: one row per ingest date per source.
#}

select
    {{ stable_hash(['ingest_date', 'source_cd']) }}           as pipeline_health_daily_pk,
    ingest_date,
    source_cd,
    count(*)                                                                  as run_count,
    sum(call_count)                                                           as call_count,
    sum(failed_call_count)                                                    as failed_call_count,
    sum(retry_count)                                                          as retry_count,
    sum(record_count)                                                         as record_count,
    round(1.0 - sum(failed_call_count) * 1.0 / nullif(sum(call_count), 0), 4) as call_success_rate,
    round(avg(avg_latency_ms), 0)                                             as avg_latency_ms,
    max(fault_mode_cd)                                                        as fault_mode_cd
from {{ ref('ingestion_runs') }}
where not is_backfill
group by ingest_date, source_cd
