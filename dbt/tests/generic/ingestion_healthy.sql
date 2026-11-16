{#
    Fails (warns) when any API call in the most recent ingest run failed after
    exhausting its retries. Each returned row is one failed call, so the
    failure count equals the number of failed source/location pairs.
#}
{% test ingestion_healthy(model, run_column='ingest_run_id', status_column='status_cd', ts_column='ingested_ts') %}

with latest_run as (

    select {{ run_column }} as run_id
    from {{ model }}
    order by {{ ts_column }} desc
    limit 1

)

select audit.*
from {{ model }} as audit
inner join latest_run
    on audit.{{ run_column }} = latest_run.run_id
where audit.{{ status_column }} <> 'success'

{% endtest %}
