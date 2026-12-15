"""Build storage rows from a resolved canonical event."""

from datetime import datetime, timezone

INTERACTION_SPANNER_COLUMNS = (
    "customer_id", "event_ts", "event_id", "event_type", "channel", "intent",
    "agent_id", "duration_sec", "summary", "source",
)


def _ts(value: str) -> datetime:
    return datetime.fromisoformat(value.replace("Z", "+00:00")).astimezone(timezone.utc)


def interaction_spanner_row(event: dict) -> dict:
    p = event["payload"]
    return {
        "customer_id": event["customer_id"],
        "event_ts": _ts(event["event_ts"]),
        "event_id": event["event_id"],
        "event_type": event["event_type"],
        "channel": p.get("channel"),
        "intent": p.get("intent"),
        "agent_id": p.get("agent_id"),
        "duration_sec": p.get("duration_sec"),
        "summary": p.get("summary"),
        "source": event["source"],
    }


def interaction_bigquery_row(event: dict) -> dict:
    p = event["payload"]
    return {
        "event_id": event["event_id"],
        "customer_id": event["customer_id"],
        "event_ts": event["event_ts"],  # already canonical UTC ISO-8601 (adapter)
        "event_type": event["event_type"],
        "source": event["source"],
        "vendor": event.get("vendor"),
        "sequence_id": event.get("sequence_id"),
        "channel": p.get("channel"),
        "intent": p.get("intent"),
        "agent_id": p.get("agent_id"),
        "duration_sec": p.get("duration_sec"),
        "queue": p.get("queue"),
        "summary": p.get("summary"),
        # Stamped as the row is handed to BigQuery: raw.interactions is partitioned on it, so a late
        # event lands in the partition of the day it arrived, which dbt loads the next day.
        "ingested_timestamp": datetime.now(timezone.utc).isoformat(),
    }
