{#
  mart.customer_care_summary: one row per customer with care history and simple care traits.
  Rebuilt in full each run (a few thousand customers). Windows like "last 30 days" are measured
  from computed_ts, the time of the run, so a daily run keeps them current.

  care_risk (a rule, not a model; see docs/contracts/care-data-contract.md):
    high   - asked to cancel in the last 30 days, or 3+ contacts in the last 30 days
    medium - 2 contacts in the last 30 days
    low    - otherwise
#}
{{ config(alias='customer_care_summary', cluster_by=['customer_id']) }}

with interactions as (
    select * from {{ ref('clean_interactions') }}
),

computed as (
    select current_timestamp() as computed_ts
),

per_customer as (
    select
        i.customer_id,
        count(*) as total_contacts,
        countif(i.event_ts >= timestamp_sub(c.computed_ts, interval 30 day)) as contacts_last_30d,
        countif(i.channel = 'call') as calls,
        countif(i.channel = 'chat') as chats,
        countif(i.intent = 'cancel_request'
                and i.event_ts >= timestamp_sub(c.computed_ts, interval 30 day)) as cancel_requests_last_30d,
        min(i.event_ts) as first_contact_ts,
        max(i.event_ts) as last_contact_ts,
        sum(i.duration_sec) as total_duration_sec,
        cast(round(avg(i.duration_sec)) as int64) as avg_duration_sec,
        -- Latest contact's channel and intent (ties broken by event_id so reruns agree).
        array_agg(struct(i.channel, i.intent) order by i.event_ts desc, i.event_id desc limit 1)[offset(0)] as last_contact,
        any_value(c.computed_ts) as computed_ts
    from interactions i
    cross join computed c
    group by i.customer_id
),

top_intent as (
    select customer_id, intent as top_intent
    from interactions
    group by customer_id, intent
    -- Most frequent intent; on a tie, the most recent one wins.
    qualify row_number() over (partition by customer_id order by count(*) desc, max(event_ts) desc, intent) = 1
)

select
    p.customer_id,
    p.total_contacts,
    p.contacts_last_30d,
    p.calls,
    p.chats,
    p.cancel_requests_last_30d,
    p.first_contact_ts,
    p.last_contact_ts,
    p.last_contact.channel as last_channel,
    p.last_contact.intent as last_intent,
    t.top_intent,
    p.total_duration_sec,
    p.avg_duration_sec,
    case
        when p.cancel_requests_last_30d > 0 or p.contacts_last_30d >= 3 then 'high'
        when p.contacts_last_30d = 2 then 'medium'
        else 'low'
    end as care_risk,
    p.computed_ts
from per_customer p
join top_intent t using (customer_id)
