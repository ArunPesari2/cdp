{#
  ingest_range(): the raw ingestion days (UTC) one run loads, as two SQL date literals {start, end}.

  Variables (the Airflow DAG passes all four; '' counts as not given):
    history_load              true: load ingest_start..ingest_end (inclusive), both required.
                              false (default): load run_date only; ingest_start/ingest_end must be empty,
                              so dates given by mistake are refused, never silently ignored.
    ingest_start, ingest_end  'YYYY-MM-DD', used only with history_load. start = end loads one past day.
    run_date                  the day a normal run loads: the DAG passes its ds.
  Normal run without run_date (a laptop run with no --vars): yesterday (UTC).

  Checked here, so a laptop run is checked too: a real date (YYYY-MM-DD) and start <= end.
  Returned as literals ("date '2026-12-01'"): BigQuery prunes partitions only on constants.
#}
{% macro ingest_range() %}
    {#- 'true', True and 1 all count as true: a laptop --vars and the DAG's rendered param differ in type -#}
    {%- set history_load = (var('history_load', false) | string | lower) in ['true', '1', 'yes'] -%}
    {%- set start = var('ingest_start', none) or none -%}
    {%- set end = var('ingest_end', none) or none -%}
    {%- set run_date = var('run_date', none) or none -%}

    {%- if history_load -%}
        {%- if not (start and end) -%}
            {{ exceptions.raise_compiler_error("history_load needs both ingest_start and ingest_end") }}
        {%- endif -%}
    {%- else -%}
        {%- if start or end -%}
            {{ exceptions.raise_compiler_error("ingest_start/ingest_end are used only with history_load: true") }}
        {%- endif -%}
        {%- if run_date is none -%}
            {%- set yesterday = "date_sub(current_date(), interval 1 day)" -%}
            {{ return({'start': yesterday, 'end': yesterday}) }}
        {%- endif -%}
        {%- set start = run_date -%}
        {%- set end = run_date -%}
    {%- endif -%}

    {%- for d in [start, end] -%}
        {%- if not modules.re.match('^\d{4}-\d{2}-\d{2}$', d | string) -%}
            {{ exceptions.raise_compiler_error("not a YYYY-MM-DD date: " ~ d) }}
        {%- endif -%}
        {#- strptime also rejects impossible dates such as 2026-02-30 -#}
        {%- do modules.datetime.datetime.strptime(d | string, '%Y-%m-%d') -%}
    {%- endfor -%}
    {%- if start | string > end | string -%}
        {{ exceptions.raise_compiler_error("ingest_start " ~ start ~ " is after ingest_end " ~ end) }}
    {%- endif -%}

    {{ return({'start': "date '" ~ start ~ "'", 'end': "date '" ~ end ~ "'"}) }}
{% endmacro %}
