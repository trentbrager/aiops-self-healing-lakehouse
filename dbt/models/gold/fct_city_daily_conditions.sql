{#
    Daily conditions per city (UTC day). Grain: one row per location per date.
#}

with hourly as (

    select * from {{ ref('city_hourly_conditions') }}

),

dominant_sky as (

    select
        location_nk,
        hour_date,
        sky_condition_cd,
        row_number() over (
            partition by location_nk, hour_date
            order by count(*) desc, sky_condition_cd
        ) as sky_rank
    from hourly
    where sky_condition_cd is not null
    group by location_nk, hour_date, sky_condition_cd

)

select
    {{ stable_hash(['h.location_nk', 'h.hour_date']) }}  as city_daily_conditions_pk,
    {{ stable_hash(['h.location_nk']) }}                 as location_fk,
    h.location_nk,
    h.hour_date                                         as condition_date,
    round(min(h.temperature_c), 1)                      as min_temperature_c,
    round(max(h.temperature_c), 1)                      as max_temperature_c,
    round(avg(h.temperature_c), 1)                      as avg_temperature_c,
    max(h.wind_speed_max_mph)                           as max_wind_speed_mph,
    max(h.precipitation_probability_pct)                as max_precipitation_probability_pct,
    max(ds.sky_condition_cd)                            as dominant_sky_condition_cd,
    round(avg(h.pm2_5_ugm3), 2)                         as avg_pm2_5_ugm3,
    max(h.us_aqi)                                       as max_us_aqi,
    count(*)                                            as air_quality_hour_count,
    count_if(h.has_forecast)                            as forecast_hour_count
from hourly as h
left join dominant_sky as ds
    on
        h.location_nk = ds.location_nk
        and h.hour_date = ds.hour_date
        and ds.sky_rank = 1
group by h.location_nk, h.hour_date
