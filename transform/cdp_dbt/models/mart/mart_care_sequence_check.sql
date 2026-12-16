{#
  mart.care_sequence_check: the care loss check, one row per business_date.
  The mock vendor numbers every contact 1, 2, 3, ... and each number must land exactly once, either
  accepted (clean.interactions) or rejected (clean.dead_letter). A good day has missed_records = 0
  and duplicated_records = 0.

  business_date: the day the record was ingested (ingested_timestamp, or failed_ts for a reject),
  not the day of the call: demo contacts are backdated, so event dates would scatter one run over weeks.

  A record is one contact (event_id) per number. A resend is not a duplicate: clean.interactions keeps
  one row per event_id, and the distinct below collapses a rejected resend that is twice in dead_letter.
    total_records             = total_unique_sequence_ids + duplicated_records
    missed_records            = numbers from start_seq_id to end_seq_id that never landed
    duplicated_records        = extra records on a number already used (another contact, or accepted and rejected)

  Limits: each day is checked on its own, so a number lost at a day boundary, or reused on another
  day, is not counted. Each vendor run restarts at 1 unless given --start-seq, so two runs on one day
  show as duplicates. Numbers sent in the last minutes count as missed until dbt runs again.

  Incremental insert_overwrite: business_date is the ingestion day, and raw is partitioned on ingestion,
  so a day stops changing once it is past. Each run recomputes only the last lookback_days dates and
  replaces those partitions whole; older days are left as they are. --full-refresh recomputes every day.
  A history load of clean (ingest_start..ingest_end, macros/ingest_range.sql) changes those ingestion
  days, so the window starts at ingest_start when that is earlier: from there to today is recomputed.
#}
{%- set ingest = ingest_range() -%}
{%- set since = "least(" ~ ingest.start ~ ", date_sub(current_date(), interval " ~ var('lookback_days') ~ " day))" -%}
{{ config(
    alias='care_sequence_check',
    materialized='incremental',
    incremental_strategy='insert_overwrite',
    partition_by={'field': 'business_date', 'data_type': 'date', 'granularity': 'day'}
) }}

with landed as (
    select distinct date(ingested_timestamp) as business_date, sequence_id, event_id, 'accepted' as outcome
    from {{ ref('clean_interactions') }}
    where sequence_id is not null
    {% if is_incremental() %}
    and ingested_timestamp >= timestamp({{ since }})
    {% endif %}
    union all
    select distinct failed_date, sequence_id, coalesce(event_id, ''), 'rejected'
    from {{ ref('clean_dead_letter') }}
    where sequence_id is not null
    {% if is_incremental() %}
    and failed_date >= {{ since }}
    {% endif %}
)

select
    business_date,
    min(sequence_id) as start_seq_id,
    max(sequence_id) as end_seq_id,
    count(*) as total_records,
    (max(sequence_id) - min(sequence_id) + 1) - count(distinct sequence_id) as missed_records,
    count(*) - count(distinct sequence_id) as duplicated_records,
    count(distinct sequence_id) as total_unique_sequence_ids,
    current_timestamp() as computed_ts
from landed
group by business_date
