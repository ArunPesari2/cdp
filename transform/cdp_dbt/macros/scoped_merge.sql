{#
  Scoped merge: the MERGE reads only the target partitions the batch actually touches.

  A model opts in with config(meta={'merge_scope_by': '<timestamp column>'}), e.g. event_ts.
  Before the MERGE, one small query lists the distinct dates of that column in the batch (dbt's temp
  table), and they are added to the MERGE as literal dates:
      and date(DBT_INTERNAL_DEST.event_ts) in (date '2026-12-15', date '2026-12-14', date '2026-11-24')
  BigQuery prunes to exactly those partitions (literal values only; a subquery would scan them all).
  A late event is matched in its own partition, so a rerun or retry updates it instead of inserting
  it again, however late it is; a normal day touches only 2-4 partitions.

  Why here: dbt fixes incremental_predicates when it parses the project, before the batch exists, and
  dbt-bigquery has no custom incremental strategies. A root-project bigquery__get_merge_sql is picked
  by adapter.dispatch before dbt's own default__get_merge_sql, so this wraps it for opted-in models
  only; every other model gets dbt's MERGE unchanged.
#}
{% macro bigquery__get_merge_sql(target, source, unique_key, dest_columns, incremental_predicates=none) -%}
    {%- set predicates = [] if incremental_predicates is none else [] + incremental_predicates -%}
    {%- set scope_by = (config.get('meta') or {}).get('merge_scope_by') -%}
    {%- if scope_by and execute -%}
        {%- set dates = run_query("select distinct cast(date(" ~ scope_by ~ ") as string) as d from " ~ source).columns[0].values() -%}
        {%- if dates | length > 0 -%}
            {%- set literals = [] -%}
            {%- for d in dates | sort -%}{%- do literals.append("date '" ~ d ~ "'") -%}{%- endfor -%}
            {%- do predicates.append("date(DBT_INTERNAL_DEST." ~ scope_by ~ ") in (" ~ literals | join(", ") ~ ")") -%}
        {%- else -%}
            {%- do predicates.append("false") -%}  {#- empty batch: match nothing, insert nothing -#}
        {%- endif -%}
    {%- endif -%}
    {{ default__get_merge_sql(target, source, unique_key, dest_columns, predicates) }}
{%- endmacro %}
