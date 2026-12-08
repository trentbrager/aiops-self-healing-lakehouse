{#
    Bronze: typed copy of every Open-Meteo air quality pull (full history).
    Each scheduled pull re-fetches yesterday and today, so hours repeat
    across runs; Silver keeps the latest value per hour.
#}
{% set src = source('stage', 'air_quality_hourly') %}
{% set cols = stage_columns(src) %}

with source as (

    select * from {{ src }}

)

select
    location_id                                                as location_nk,
    location_name,
    {{ stage_column(cols, 'latitude', 'double') }}             as latitude,
    {{ stage_column(cols, 'longitude', 'double') }}            as longitude,
    {{ stage_column(cols, 'elevation_m', 'double') }}          as elevation_m,
    {{ iso8601_to_utc_ts(stage_column(cols, 'observed_at')) }}  as observed_ts,
    {{ stage_column(cols, 'pm10', 'double') }}                 as pm10_ugm3,
    {{ stage_column(cols, 'pm2_5', 'double') }}                as pm2_5_ugm3,
    {{ stage_column(cols, 'carbon_monoxide', 'double') }}      as carbon_monoxide_ugm3,
    {{ stage_column(cols, 'nitrogen_dioxide', 'double') }}     as nitrogen_dioxide_ugm3,
    {{ stage_column(cols, 'ozone', 'double') }}                as ozone_ugm3,
    {{ stage_column(cols, 'us_aqi', 'double') }}               as us_aqi,
    {{ stage_column(cols, 'us_aqi_pm2_5', 'double') }}         as us_aqi_pm2_5,
    {{ stage_column(cols, 'hourly_units') }}                   as hourly_units_json,
    ingest_run_id,
    {{ iso8601_to_utc_ts('ingested_at') }}                      as ingested_ts,
    cast(ingest_date as date)                                  as ingest_date,
    source_object_key
from source
