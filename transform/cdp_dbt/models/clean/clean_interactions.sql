{#
  clean.interactions: one row per event_id.
  raw.interactions can hold the same event_id more than once (Pub/Sub redelivery, a replay, or
  BigQuery streaming inserts, whose de-duplication is best effort only). This model keeps one.

  Scoped incremental merge, once a day:
    Source: all of T-1 in raw: one ingested_timestamp partition, by default yesterday.
            A history load (backfill) reads a range of raw days in the same single run; the dedupe
            and the scoped merge below work the same for one day or many.
    Target: the MERGE reads only the clean partitions whose dates appear in the batch's event_ts
            (macros/scoped_merge.sql, opted in with meta merge_scope_by). A late event is matched in its
            own partition, so reruns and retries update it, never insert it twice, however late it is.
  dbt build --full-refresh rebuilds it from all of raw.

  Cost: BigQuery skips partitions only when the filter compares to a constant: raw is filtered on the
  literal ingest days, clean on the literal list of batch dates (normally 2-4 partitions; a backfill
  touches every event date in its range).

  Variables ingest_start, ingest_end, run_date: which raw days to load, see macros/ingest_range.sql.
  Airflow passes the run's ds as run_date, so a rerun of a day loads that same day.
#}
{%- set ingest = ingest_range() -%}

{{ config(
    alias='interactions',
    materialized='incremental',
    incremental_strategy='merge',
    unique_key='event_id',
    meta={'merge_scope_by': 'event_ts'},
    partition_by={'field': 'event_ts', 'data_type': 'timestamp', 'granularity': 'day'},
    cluster_by=['customer_id', 'channel'],
    on_schema_change='append_new_columns'
) }}

with landed as (
    select *
    from {{ source('raw', 'interactions') }}
    {% if is_incremental() %}
    -- date() on the partition column still prunes to those partitions (checked with a dry run: 1 of 3 days scanned)
    where date(ingested_timestamp) between {{ ingest.start }} and {{ ingest.end }}
    {% endif %}
),

deduplicated as (
    select *
    from landed
    -- All copies of an event carry the same content; keep the most recently processed one.
    qualify row_number() over (partition by event_id order by ingested_timestamp desc) = 1
)

select
    event_id,
    customer_id,
    event_ts,
    date(event_ts) as event_date,
    event_type,
    source,
    vendor,
    sequence_id,
    channel,
    intent,
    agent_id,
    duration_sec,
    queue,
    summary,
    ingested_timestamp
from deduplicated
