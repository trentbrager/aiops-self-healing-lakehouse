with air_quality as (

    select
        location_nk,
        max(location_name) as location_name,
        avg(latitude)      as latitude,
        avg(longitude)     as longitude,
        avg(elevation_m)   as elevation_m
    from {{ ref('openmeteo_air_quality_hourly') }}
    group by location_nk

),

forecast_grid as (

    select
        location_nk,
        max(grid_id)                   as nws_grid_id,
        max(forecast_office_time_zone) as time_zone
    from {{ ref('nws_hourly_forecast') }}
    group by location_nk

)

select
    {{ stable_hash(['aq.location_nk']) }}  as location_pk,
    aq.location_nk,
    aq.location_name,
    aq.latitude,
    aq.longitude,
    aq.elevation_m,
    fg.nws_grid_id,
    fg.time_zone
from air_quality as aq
left join forecast_grid as fg
    on aq.location_nk = fg.location_nk
