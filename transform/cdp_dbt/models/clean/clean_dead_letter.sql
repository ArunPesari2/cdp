{#
  clean.dead_letter: rejected records without raw_payload.
  raw_payload is the vendor record as received (phone number, free text), so it stays in ops,
  where only the pipeline and operators read it. Everything else is kept for data-quality checks (mart.care_sequence_check).
#}
{{ config(
    alias='dead_letter',
    partition_by={'field': 'failed_ts', 'data_type': 'timestamp', 'granularity': 'day'},
    cluster_by=['source', 'error_code']
) }}

select
    source,
    stage,
    error_code,
    error_detail,
    event_id,
    sequence_id,
    failed_ts,
    date(failed_ts) as failed_date
from {{ source('ops', 'dead_letter') }}
