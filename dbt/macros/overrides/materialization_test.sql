{#
    Since dbt 1.8, packages cannot override built-in materializations unless
    the root project opts in. Elementary wraps the test materialization to
    capture failed-row samples and counts for elementary_test_results.
#}
{% materialization test, default %}
    {{ return(elementary.materialization_test_default()) }}
{% endmaterialization %}
