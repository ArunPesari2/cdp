{#
  ingest_range(): the raw ingestion days (UTC) one run loads, as two SQL date literals {start, end}.
  A daily run loads one day (start = end); a history load (backfill) loads a range in one run.

  Variables (the Airflow DAG passes all three; '' counts as not given):
    ingest_start, ingest_end  'YYYY-MM-DD', inclusive. Only ingest_start: that one day.
                              Only ingest_end: refused, so a typo can't silently load from run_date.
    run_date                  the default day when no range is given: the DAG passes its ds.
  Nothing given (a laptop run): yesterday (UTC).

  Checked here, so a laptop run is checked too: a real date (YYYY-MM-DD) and start <= end.
  Returned as literals ("date '2026-12-01'"): BigQuery prunes partitions only on constants.
#}
{% macro ingest_range() %}
    {%- set start = var('ingest_start', none) or none -%}
    {%- set end = var('ingest_end', none) or none -%}
    {%- set run_date = var('run_date', none) or none -%}

    {%- if end and not start -%}
        {{ exceptions.raise_compiler_error("ingest_end given without ingest_start") }}
    {%- endif -%}
    {%- set start = start or run_date -%}
    {%- set end = end or start -%}

    {%- if start is none -%}
        {%- set yesterday = "date_sub(current_date(), interval 1 day)" -%}
        {{ return({'start': yesterday, 'end': yesterday}) }}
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
