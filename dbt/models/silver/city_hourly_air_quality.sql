{#
    Latest air quality value per location and hour. A later pull replaces an
    earlier one for the same hour, so a bad pull shows up here immediately.
#}

with ranked as (

    select
        *,
        row_number() over (
            partition by location_nk, observed_ts
            order by ingested_ts desc
        ) as pull_rank
    from {{ ref('openmeteo_air_quality_hourly') }}

),

latest as (

    select * from ranked
    where pull_rank = 1

)

select
    {{ stable_hash(['location_nk', 'observed_ts']) }}  as city_hourly_air_quality_pk,
    location_nk,
    observed_ts,
    pm10_ugm3,
    pm2_5_ugm3,
    carbon_monoxide_ugm3,
    nitrogen_dioxide_ugm3,
    ozone_ugm3,
    us_aqi,
    us_aqi_pm2_5,
    case
        when us_aqi is null then null
        when us_aqi <= 50 then 'good'
        when us_aqi <= 100 then 'moderate'
        when us_aqi <= 150 then 'unhealthy_sensitive'
        when us_aqi <= 200 then 'unhealthy'
        when us_aqi <= 300 then 'very_unhealthy'
        else 'hazardous'
    end                                               as aqi_category_cd,
    ingest_run_id,
    ingested_ts
from latest
