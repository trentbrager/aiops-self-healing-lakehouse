{#
    Latest forecast per location and hour, with the NWS text fields parsed
    into analysis-friendly columns.
#}

with ranked as (

    select
        *,
        row_number() over (
            partition by location_nk, forecast_start_ts
            order by forecast_generated_ts desc, ingested_ts desc
        ) as issuance_rank
    from {{ ref('nws_hourly_forecast') }}

),

latest as (

    select * from ranked
    where issuance_rank = 1

)

select
    {{ stable_hash(['location_nk', 'forecast_start_ts']) }}    as city_hourly_forecast_pk,
    location_nk,
    forecast_start_ts,
    forecast_end_ts,
    is_daytime,
    temperature,
    temperature_unit_cd,
    case
        when temperature_unit_cd = 'F' then round((temperature - 32) * 5.0 / 9.0, 1)
        else cast(temperature as double)
    end                                                          as temperature_c,
    precipitation_probability_pct,
    dewpoint_c,
    relative_humidity_pct,
    wind_speed_text,
    cast(regexp_extract(wind_speed_text, '(\d+)', 1) as integer) as wind_speed_min_mph,
    coalesce(
        cast(regexp_extract(wind_speed_text, 'to (\d+)', 1) as integer),
        cast(regexp_extract(wind_speed_text, '(\d+)', 1) as integer)
    )                                                            as wind_speed_max_mph,
    wind_direction_cd,
    short_forecast,
    case
        when short_forecast is null then null
        when lower(short_forecast) like '%thunder%' then 'storm'
        when lower(short_forecast) like '%snow%' or lower(short_forecast) like '%sleet%' then 'snow'
        when
            lower(short_forecast) like '%rain%' or lower(short_forecast) like '%shower%'
            or lower(short_forecast) like '%drizzle%' then 'rain'
        when lower(short_forecast) like '%fog%' or lower(short_forecast) like '%haze%' then 'fog'
        when lower(short_forecast) like '%cloudy%' then 'cloudy'
        when lower(short_forecast) like '%sunny%' or lower(short_forecast) like '%clear%' then 'clear'
        else 'other'
    end                                                          as sky_condition_cd,
    forecast_generated_ts,
    ingest_run_id,
    ingested_ts
from latest
