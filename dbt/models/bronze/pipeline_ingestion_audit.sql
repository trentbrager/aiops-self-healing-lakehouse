{#
    Bronze: one row per API call the ingest Lambda made, including failures.
    This is how API timeouts become data that tests can see.
#}
{% set src = source('stage', 'ingestion_audit') %}
{% set cols = stage_columns(src) %}

with source as (

    select * from {{ src }}

)

select
    run_id                                               as ingest_run_id,
    source                                               as source_cd,
    location_id                                          as location_nk,
    {{ stage_column(cols, 'request_url') }}              as request_url,
    status                                               as status_cd,
    {{ stage_column(cols, 'http_status', 'integer') }}   as http_status,
    {{ stage_column(cols, 'error_type') }}               as error_type_cd,
    {{ stage_column(cols, 'error_message') }}            as error_message,
    {{ stage_column(cols, 'attempt_count', 'integer') }} as attempt_count,
    {{ stage_column(cols, 'latency_ms', 'integer') }}    as latency_ms,
    {{ stage_column(cols, 'record_count', 'integer') }}  as record_count,
    {{ stage_column(cols, 'fault_mode') }}               as fault_mode_cd,
    {{ stage_column(cols, 'attempt_log') }}              as attempt_log_json,
    {{ iso8601_to_utc_ts('ingested_at') }}                  as ingested_ts,
    cast(ingest_date as date)                            as ingest_date
from source
