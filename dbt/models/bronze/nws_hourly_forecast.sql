{#
    Bronze: typed copy of every NWS forecast issuance (full history, no dedup).
    Silver picks the latest forecast per hour.
#}
{% set src = source('stage', 'nws_hourly_forecast') %}
{% set cols = stage_columns(src) %}

with source as (

    select * from {{ src }}

)

select
    location_id                                                          as location_nk,
    location_name,
    {{ stage_column(cols, 'grid_id') }}                                  as grid_id,
    {{ stage_column(cols, 'grid_x', 'integer') }}                        as grid_x,
    {{ stage_column(cols, 'grid_y', 'integer') }}                        as grid_y,
    {{ stage_column(cols, 'forecast_office_time_zone') }}                as forecast_office_time_zone,
    {{ stage_column(cols, 'number', 'integer') }}                        as period_number,
    {{ iso8601_to_utc_ts(stage_column(cols, 'start_time')) }}           as forecast_start_ts,
    {{ iso8601_to_utc_ts(stage_column(cols, 'end_time')) }}             as forecast_end_ts,
    {{ stage_column(cols, 'is_daytime', 'boolean') }}                    as is_daytime,
    {{ stage_column(cols, 'temperature', 'integer') }}                   as temperature,
    {{ stage_column(cols, 'temperature_unit') }}                         as temperature_unit_cd,
    {{ stage_column(cols, 'temperature_trend') }}                        as temperature_trend,
    {{ stage_column(cols, 'probability_of_precipitation', 'double') }}   as precipitation_probability_pct,
    {{ stage_column(cols, 'dewpoint', 'double') }}                       as dewpoint_c,
    {{ stage_column(cols, 'relative_humidity', 'double') }}              as relative_humidity_pct,
    {{ stage_column(cols, 'wind_speed') }}                               as wind_speed_text,
    {{ stage_column(cols, 'wind_direction') }}                           as wind_direction_cd,
    {{ stage_column(cols, 'short_forecast') }}                           as short_forecast,
    {{ stage_column(cols, 'detailed_forecast') }}                        as detailed_forecast,
    {{ stage_column(cols, 'icon') }}                                     as icon_url,
    {{ iso8601_to_utc_ts(stage_column(cols, 'forecast_generated_at')) }} as forecast_generated_ts,
    ingest_run_id,
    {{ iso8601_to_utc_ts('ingested_at') }}                              as ingested_ts,
    cast(ingest_date as date)                                            as ingest_date,
    source_object_key
from source
