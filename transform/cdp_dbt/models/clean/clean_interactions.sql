{#
  clean.interactions: one row per event_id.
  core.interactions can hold the same event_id more than once (Pub/Sub redelivery, a replay, or
  BigQuery streaming inserts, whose de-duplication is best effort only). This model keeps one.

  Incremental merge: each run re-reads the last late_arrival_days (dbt_project.yml) of events and
  MERGEs them on event_id, so a re-sent event updates its existing row instead of adding a second one.
  dbt build --full-refresh rebuilds it from all of core.

  Cost: core.interactions is partitioned on event_ts, and BigQuery skips partitions only when the
  filter compares to a constant. current_timestamp() counts as one, so each run reads just the last
  late_arrival_days partitions. An event older than that is skipped until the next --full-refresh.
#}
{{ config(
    alias='interactions',
    materialized='incremental',
    incremental_strategy='merge',
    unique_key='event_id',
    partition_by={'field': 'event_ts', 'data_type': 'timestamp', 'granularity': 'day'},
    cluster_by=['customer_id', 'channel'],
    on_schema_change='append_new_columns'
) }}

with landed as (
    select *
    from {{ source('core', 'interactions') }}
    {% if is_incremental() %}
    where event_ts >= timestamp_sub(current_timestamp(), interval {{ var('late_arrival_days') }} day)
    {% endif %}
),

deduplicated as (
    select *
    from landed
    -- All copies of an event carry the same content; keep the most recently processed one.
    qualify row_number() over (partition by event_id order by processed_ts desc) = 1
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
    processed_ts
from deduplicated
