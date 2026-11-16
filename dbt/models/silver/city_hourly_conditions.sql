{#
    Hourly conditions per city: air quality hours as the spine, joined to the
    latest forecast for the same hour.
#}

select
    {{ stable_hash(['aq.location_nk', 'aq.observed_ts']) }}  as city_hourly_conditions_pk,
    aq.location_nk,
    aq.observed_ts                                          as hour_ts,
    cast(aq.observed_ts as date)                            as hour_date,
    fc.temperature_c,
    fc.precipitation_probability_pct,
    fc.wind_speed_max_mph,
    fc.wind_direction_cd,
    fc.short_forecast,
    fc.sky_condition_cd,
    aq.pm2_5_ugm3,
    aq.ozone_ugm3,
    aq.us_aqi,
    aq.aqi_category_cd,
    fc.forecast_start_ts is not null                        as has_forecast
from {{ ref('city_hourly_air_quality') }} as aq
left join {{ ref('city_hourly_forecast') }} as fc
    on
        aq.location_nk = fc.location_nk
        and aq.observed_ts = fc.forecast_start_ts
