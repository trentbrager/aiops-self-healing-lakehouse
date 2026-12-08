{#
    Stage tables evolve with the source (schema drift). Bronze reads Stage
    through these macros so a column the producer drops or renames becomes
    null in Bronze instead of breaking the build. Elementary's schema_changes
    test on the source reports the drift itself.

    Usage in a model:
        {% set cols = stage_columns(source('stage', 'nws_hourly_forecast')) %}
        select {{ stage_column(cols, 'temperature', 'integer') }} as temperature
        select {{ stage_column_any(cols, ['pm2_5', 'pm25'], 'double') }} as pm2_5_ugm3
#}

{% macro stage_columns(relation) %}
    {%- if not execute -%}
        {{ return([]) }}
    {%- endif -%}
    {%- set columns = adapter.get_columns_in_relation(relation) -%}
    {{ return(columns | map(attribute='name') | map('lower') | list) }}
{% endmacro %}


{% macro stage_column(available_columns, column_name, data_type=none) %}
    {#- During parse (execute is false) the column list is empty; render a typed null. -#}
    {%- if not execute or column_name | lower not in available_columns -%}
        cast(null as {{ data_type or 'varchar' }})
    {%- elif data_type -%}
        cast(nullif(trim({{ column_name }}), '') as {{ data_type }})
    {%- else -%}
        nullif(trim({{ column_name }}), '')
    {%- endif -%}
{% endmacro %}


{% macro stage_column_any(available_columns, column_names, data_type=none) %}
    {#-
        First non-null value among several Stage columns, for a field the
        producer renamed (for example ['pm2_5', 'pm25']). Old rows keep the old
        name, new rows get the new one. Names missing from Stage are skipped.
        During parse it renders exactly like stage_column, so a mapping line can
        switch to this macro without changing the alias alignment sqlfluff checks.
    -#}
    {%- set present = [] -%}
    {%- for name in column_names -%}
        {%- if execute and name | lower in available_columns -%}
            {%- set _ = present.append(name) -%}
        {%- endif -%}
    {%- endfor -%}
    {%- if present | length == 0 -%}
        cast(null as {{ data_type or 'varchar' }})
    {%- elif present | length == 1 -%}
        {{ stage_column(available_columns, present[0], data_type) }}
    {%- else -%}
        coalesce({% for name in present %}{{ stage_column(available_columns, name, data_type) }}{% if not loop.last %}, {% endif %}{% endfor %})
    {%- endif -%}
{% endmacro %}


{% macro iso8601_to_utc_ts(expression) %}
{#- Stage timestamps are ISO-8601 strings with or without an offset. -#}
cast(from_iso8601_timestamp({{ expression }}) at time zone 'UTC' as timestamp)
{% endmacro %}


{% macro stable_hash(columns) %}
    {#- Stable surrogate key: md5 over the pipe-joined, null-safe natural key. -#}
lower(to_hex(md5(to_utf8(concat_ws('|', {% for c in columns %}coalesce(cast({{ c }} as varchar), '~null~'){% if not loop.last %}, {% endif %}{% endfor %})))))
{% endmacro %}
