# CDP review guide

The whole care slice from top to bottom: what each part does, why it is built that way, and how the
parts connect. Each section ends with questions to check yourself; answers are at the end.

Deploying it step by step: [docs/deploy-from-scratch.md](../docs/deploy-from-scratch.md).

---

## 1. The big picture

A Customer 360: every contact a customer has with the telco lands on **one customer profile**,
readable in milliseconds by channels and agents, with full history for analytics.

```
 Mock vendor (Cloud Run job)
      │  vendor-format contact records (CTRs), each with a sequence_id
      ▼
 Pub/Sub  vendor-care-ctr
      │
      ▼
 Dataflow  care-pipeline (streaming, Apache Beam, Python)
   ParseAndAdapt → Validate → Dedupe → ResolveIdentity
      │                                   │
      │ accepted                          │ rejected at any stage
      ├──────────────┬───────────────     ▼
      ▼              ▼              BigQuery ops.dead_letter
 Spanner          BigQuery
 Interaction      raw.interactions                     ← landing
 (current state)  (history, at-least-once)
      │              │
      │              ▼  dbt (Composer DAG, daily, or by hand)
      │         BigQuery clean.interactions, clean.dead_letter   ← one row per event
      │              │
      │              ▼
      │         BigQuery mart.customer_care_summary, mart.care_sequence_check
      ▼
 Customer API (Spring Boot GraphQL, Cloud Run)  → channels, agents
```

| Store | Role | Why this store |
| --- | --- | --- |
| Spanner | Current profile and recent interactions | Millisecond reads by key, strong consistency, scales |
| BigQuery | Full history, analytics, data quality | Cheap storage, SQL over billions of rows |

**Check yourself**
1. Why are there two stores and not one?
2. What is the only way a contact can leave the pipeline without reaching `raw.interactions`?

## 2. Repository layout

| Folder | Holds | Language |
| --- | --- | --- |
| `contracts/` | Single source of truth for schemas: vendor sample, Avro event, BigQuery JSON, Spanner migrations | JSON, Avro, SQL |
| `libs/cdp_common` | Settings from env vars, canonical event constants | Python |
| `sources/cdp_sources` | Mock systems: customer world generator, mock vendor, demo stories | Python |
| `pipelines/cdp_beam` | Reusable Beam pieces: adapters, transforms, sinks, dead letter | Python |
| `pipelines/cdp_pipelines/care` | The care job, built from `cdp_beam` | Python |
| `serving/customer-api` | GraphQL API over Spanner | Java 21, Spring Boot |
| `transform/` | dbt project, its Dockerfile, the Composer DAG | SQL, Python |
| `platform/terraform` | Stacks `foundation`, `data`, `runtime`; per-env values | Terraform |
| `cicd/` | Cloud Build pipelines and their scripts | YAML, bash |

**Rule:** Terraform and tests read `contracts/` directly, so a schema is written once.

## 3. Contracts

| File | Defines | Used by |
| --- | --- | --- |
| `vendor/connect/ctr.sample.json` | The vendor's own format (modelled on Amazon Connect CTRs) | Adapter tests |
| `events/care/contact_ended.v1.avsc` | The canonical event every source is converted to | Mirrored in `cdp_common/events.py` |
| `bigquery/raw/interactions.json`, `ops/dead_letter.json` | Landing table schemas | Terraform `data` stack |
| `spanner/migrations/0001_init.sql` | `Customer`, `IdentityMap`, `Interaction` | Terraform `runtime` stack, applied in order |

Conventions:
- **Spanner migrations are append-only:** add `000N_*.sql`, never edit one already applied.
- **A new event field touches:** the `.avsc`, `events.py`, the adapter, `to_rows.py`, the BigQuery
  JSON, and the data contract doc.

Full field mapping: [docs/contracts/care-data-contract.md](../docs/contracts/care-data-contract.md).

## 4. Sources (mock systems)

| Job | Does |
| --- | --- |
| `cdp-seed` (`world/seed.py`) | Generates 10,000 synthetic customers to Cloud Storage (Parquet) and loads `Customer` + `IdentityMap` into Spanner |
| `cdp-care-vendor` (`care/mock_vendor.py`) | Publishes contact records to Pub/Sub, with realistic faults |

**Injected faults** (with bad records on): resends of the previous contact (4%), unknown callers (2%),
missing `DisconnectTimestamp` (2%), and on request `--skip-pct` (numbers used up but never sent).

**`sequence_id`:** the vendor numbers every contact 1, 2, 3, … A resend repeats the number. Rule: every
number lands **exactly once**, accepted or rejected. This is the end-to-end loss check.

**Demo customers** (`demo_stories.py`): fixed people with scripted journeys, sent only with
`--scenario demo`. Random traffic and the smoke test never touch them. Their contacts are dated
`days_ago` to stay inside Spanner's 90-day deletion policy.

**Check yourself**
3. Why does a resend repeat the `sequence_id` instead of taking a new one?
4. What does `--skip-pct` simulate, and how would you see it?

## 5. The care pipeline (Dataflow)

One streaming Beam job, `pipelines/cdp_pipelines/care/main.py`. `build()` holds the graph and is kept
apart from `run()` so tests run it on the DirectRunner with a fake identity lookup.

| Stage | Does | Rejects as |
| --- | --- | --- |
| `ParseAndAdapt` | Bytes → JSON → canonical event (`connect_ctr.py`): UTC timestamps, channel mapping, `sequence_id` as integer | `INVALID_ENCODING`, `INVALID_JSON`, `MISSING_FIELD`, `INVALID_TYPE`, `INVALID_TIMESTAMP` |
| `Validate` | Required fields, allowed channels and intents | validation codes |
| `Dedupe` | Drops a repeated `event_id` seen in the last 24 hours (state + timer per key) | (dropped, counted in a metric) |
| `ResolveIdentity` | Phone → `customer_id` via Spanner `IdentityMap` | `UNKNOWN_IDENTITY` |
| Sinks | Spanner `Interaction` (insert-or-update) and BigQuery `raw.interactions` (streaming inserts) | — |

Every stage sends failures to a **dead-letter output**, flattened into `ops.dead_letter` with
stage, error code, raw payload, `event_id` and `sequence_id`.

**Design points**
- **At-least-once:** Pub/Sub can redeliver, so writes must tolerate repeats. Spanner uses
  insert-or-update on the primary key (a replay is harmless); BigQuery may get a duplicate row, which
  dbt removes later.
- **Timestamps without an offset are rejected**, never guessed.
- **Adding a source** = a new adapter + a new `cdp_pipelines/<slice>`, reusing the transforms.
- **Release, not infrastructure:** the deploy starts the job from a Flex Template, or `--update`s the
  running one in place; teardown cancels it (`CARE_ON_STOP` in `care-pipeline.env`).

**Check yourself**
5. Dedupe runs in the pipeline. Why can `raw.interactions` still hold the same `event_id` twice?
6. Why is the Spanner write an upsert, not an insert?

## 6. Spanner (current state)

| Table | Key | Notes |
| --- | --- | --- |
| `Customer` | `customer_id` | Profile |
| `IdentityMap` | `(id_type, id_value)` | Phone/email → customer; what `ResolveIdentity` reads |
| `Interaction` | `(customer_id, event_ts DESC, event_id)` | Interleaved in `Customer`; 90-day row deletion policy |

- **Interleaving** stores a customer's interactions next to the customer row, so "customer + recent
  interactions" is one read on one split.
- **`event_ts DESC` in the key** makes "newest first" a plain scan.
- **The 90-day TTL** keeps Spanner small; BigQuery has the full history.

## 7. BigQuery landing

| Table | Partitioned by (day) | Clustered by | Written by |
| --- | --- | --- | --- |
| `raw.interactions` | `ingested_timestamp` (arrival) | `customer_id`, `channel` | Dataflow |
| `ops.dead_letter` | `failed_ts` | `source`, `error_code` | Dataflow |

Both come from `contracts/bigquery/` through the Terraform `data` stack.

- **Partitioning** means a filter on the partition column reads only those days (cost).
- **Raw on arrival, clean on event time:** `raw` is partitioned on `ingested_timestamp`, so a late contact
  lands in today's partition and the next dbt run reads it. `clean.interactions` is partitioned on
  `event_ts`, because people query by when the contact happened.
- **Clustering** sorts rows inside a partition, so lookups by customer read less.

**Check yourself**
7. Which filter makes BigQuery skip partitions of `raw.interactions`: `ingested_timestamp` or `event_ts`?

## 8. dbt: clean and mart layers

Project `transform/cdp_dbt`. Terraform creates the datasets `clean` and `mart`; **dbt owns every
table in them** (no Terraform table resources). `profiles.yml` signs in with Google credentials and
caps every query at 1 GB scanned.

### clean.interactions

One row per `event_id`. Incremental `merge`:

| Run | Reads | Writes |
| --- | --- | --- |
| First run, or `--full-refresh` | All of `raw.interactions` | `create or replace table` |
| Later runs (daily) | One raw day (T-1): `date(ingested_timestamp) between start and end`, both = the run's `ds` (`macros/ingest_range.sql`) | Temp table, then a **scoped** `merge` on `event_id`: only the clean partitions whose dates appear in the batch's `event_ts` are read (`macros/scoped_merge.sql`) |

- `qualify row_number() over (partition by event_id order by ingested_timestamp desc) = 1` removes
  duplicates inside the batch. Without it the `merge` fails when one batch holds the same key twice.
- **Scoped merge:** one small query lists the batch's distinct `event_ts` dates, and the merge gets
  them as literals: `date(DBT_INTERNAL_DEST.event_ts) in (date '2026-11-24', ..., date '2026-12-15')`.
  BigQuery reads only those clean partitions (normally 2-4); an empty day merges with `on (false)`.
- **Late arrivals:** every T-1 event is loaded, however late, and matched in its own partition, so
  reruns and retries update it, never insert it twice. (Tested 2026-12-15: a day with events 4, 12 and
  21 days late, rerun twice, `unique(event_id)` passed.)
- **Why a macro:** dbt fixes `incremental_predicates` at parse time, before the batch exists, and
  dbt-bigquery has no custom strategies. The project's `bigquery__get_merge_sql` wraps dbt's merge for
  models with `meta={'merge_scope_by': 'event_ts'}` only.
- **Reruns:** Airflow passes the run's `ds` as `run_date`, so rerunning a day reloads that day.
- **History load (backfill):** DAG param `history_load: true` with `ingest_start` and `ingest_end` loads a
  range of raw days in one run (without `history_load` the dates are refused): one read of the range, one dedupe across all its days, one scoped merge over every event date
  in it. Not one run per day (10 pods, 10 merges), and not dbt `microbatch`, whose batches overwrite one
  `event_ts` day from one ingestion day, so late arrivals would be lost. dbt checks the range (both dates
  with history_load, none without, start <= end, real dates) before building anything. A long load can raise the cost cap
  (`max_gb_billed`, default 1 GB). (Tested 2026-12-16: Dec 1-10 in one run, rerun, overlapping Dec 8-12:
  no duplicates; a contact 26 days late sent twice landed once.)

### clean.dead_letter

`ops.dead_letter` without `raw_payload` (phone numbers, free text stay in `ops`). Full rebuild each run.

### mart.customer_care_summary

One row per customer: counts, last contact, top intent, and a rule-based `care_risk`
(`high`: a cancel request or 3+ contacts in 30 days; `medium`: 2; else `low`).
**Enforced contract** in `mart.yml`: dbt fails the build if the columns or types drift.
Full rebuild each run (small: one row per customer), so late events always count.

### mart.care_sequence_check

The loss check, one row per `business_date` (the day the record was ingested). Incremental
`insert_overwrite`: each run recomputes only the last `lookback_days` dates and replaces those
partitions; older days no longer change, because raw is partitioned on ingestion. A history load
recomputes from `ingest_start` on, since those ingestion days changed:

| Column | Meaning |
| --- | --- |
| `start_seq_id`, `end_seq_id` | Lowest and highest number seen that day |
| `total_records` | Contacts landed (one per `event_id` per number; resends count once) |
| `missed_records` | `(end − start + 1) − unique` |
| `duplicated_records` | `total − unique`: a number used by another contact, or both accepted and rejected |
| `total_unique_sequence_ids` | Distinct numbers |

A good day: `missed = 0`, `duplicated = 0`. Limits: each day is checked alone; a vendor run that
restarts at 1 shows as duplicates; numbers sent just before a run count as missed until the next.

### Tests

`clean.yml`, `mart.yml`: `unique`, `not_null`, `accepted_values` (channels, intents and stages mirror
`events.py` and the pipeline; change both together). `dbt build` runs each model, then its tests; a
failing test skips what depends on it.

**Check yourself**
8. What happens on the second incremental run to an event already in `clean`?
9. Why does `missed_records` not need a list of every number?
10. A teardown wiped BigQuery. What must the next dbt run use?

## 9. Orchestration: Composer

| Piece | What |
| --- | --- |
| Environment | `cdp-composer`, Composer 3 small, in the `runtime` stack (destroyed at teardown), runs as `cdp-composer` |
| dbt image | `transform/Dockerfile`: dbt + project; runs `dbt parse` at build time |
| DAG | `transform/dags/dbt_care_daily.py`: one task, `dbt build --select {{ params.select }}` (default `tag:care`), daily 06:00 IST. A manual run can pick any model with `select` |
| Operator | `KubernetesPodOperator`: each task is a pod running the dbt image in Composer's cluster |
| Upload | `cicd/upload_dag.sh` fills in the image tag and project, copies the DAG to the environment bucket |

**Why pods, not dbt installed in Airflow:** dbt and Airflow pin clashing Google libraries. A pod keeps
them apart and pins dbt's version per release.

**Why it runs straight after a deploy:**
- `start_date` is fixed and in the past, and `catchup=False`: the scheduler creates **one** run for
  the latest finished interval at once, not one per missed day.
- `is_paused_upon_creation=False`: a new DAG would otherwise start paused.
- Schedule `30 0 * * *` UTC = 06:00 IST, just after the UTC day closes; `ds` is that day.
- `max_active_runs=1`: two `merge`s at once must not happen.

**Production note:** in a real setup Composer is always on and shared; a release only ships code,
and the schedule (or a data-aware trigger) starts runs. Here it lives in `runtime` to save cost.

**Check yourself**
11. The DAG was uploaded at 10:19 UTC on Dec 13. Which interval did its first run cover?
12. Uploading the same DAG again the same day: does it run again?

## 10. Serving: Customer API

Spring Boot 3.5, Java 21, GraphQL (`schema.graphqls`): `customer(id | phone | email)` with
`recentInteractions(limit, channel)`. Reads Spanner through a `CustomerRepository` interface (tests
mock it with `@GraphQlTest`). Cloud Run, authenticated callers only: today only `cdp-smoke` may invoke it.

## 11. Infrastructure (Terraform)

| Stack | Holds | Applied by | Lifetime |
| --- | --- | --- | --- |
| `foundation` | APIs, Artifact Registry, service accounts, project IAM, budget | You, by hand | Permanent |
| `data` | BigQuery datasets and landing tables, buckets, dataset IAM | Deploy pipeline | Permanent |
| `runtime` | Spanner, Pub/Sub, Cloud Run service and jobs, Composer | Deploy pipeline | Destroyed when idle |

- **State:** `gs://<project>-tfstate/cdp/<env>/<stack>/default.tfstate`, versioned, locked during runs.
- **`cicd/tf.sh output`** writes each output to `.deploy/<stack>/<name>`, which later steps `cat`, so
  resource names are never retyped.
- **Identities:** one service account per component, least privilege. The deployer may *act as* the
  runtime accounts but never grants itself roles.

**Check yourself**
13. Why can't `deploy.yaml` create `cdp-deployer` itself?
14. Why is Composer in `runtime` and not `data`?

## 12. Delivery (Cloud Build)

**Deploy** (`cicd/deploy.yaml`): tests → images (`_TAG`) → `data` → Flex Template → `runtime` →
outputs → start/update Dataflow → smoke test → upload DAG.

**Teardown** (`cicd/teardown.yaml`): stop vendor → cancel Dataflow → wipe BigQuery (unless
`_WIPE_BIGQUERY=false`) → destroy `runtime`.

Rules worth knowing:
- `waitFor` can only name earlier steps, so step order follows dependencies.
- cicd scripts run in a pinned gcloud image with no `python3` or `jq`: only gcloud, bash, sed, cat.
- All Docker builds use the repository root as context; `.gcloudignore` filters the upload.
- The smoke test is the only end-to-end check: no emulator, no local runtime.

## 13. Data quality, end to end

| Layer | Guard |
| --- | --- |
| Pipeline | Every reject in `ops.dead_letter` with a code; `sequence_id` carried even for adapter rejects |
| Unit tests | `test_every_sequence_id_lands_once_in_events_or_dead_letters` |
| dbt tests | Uniqueness, not-null, allowed values, enforced mart contract |
| Mart | `care_sequence_check`: missed and duplicated numbers per day |

**Tested on 2026-12-13:** 411 records sent (2 smoke + 200 clean + 199 faulty incl. 6 resends + 10
reused). The mart showed 405 records, 7 missed (exactly the 7 skipped), 11 duplicated (10 reused + 1
smoke reuse), 394 unique, matching a recount straight from landing.

## 14. Cost

| Up | ₹/hour |
| --- | --- |
| Spanner (100 PU) + one Dataflow worker | 25–35 |
| Composer 3 small | 40–60 |
| After teardown | ~0 |

Budget alert: ₹2,000/month at 50/80/100%.

## 15. Deliberately dev-grade

- Deploys started by hand (no Git triggers, no approval step).
- Runtime, Composer included, destroyed when idle.
- BigQuery streaming inserts (Storage Write API deferred).
- Customer API callable only by the smoke account.
- Composer leaves its bucket behind at every teardown.

---

## Answers

1. Spanner serves fast key reads of current state; BigQuery stores cheap, scannable history. Neither does both well.
2. Being rejected: it goes to `ops.dead_letter` instead. Anything in neither table was lost.
3. A resend is the same contact sent again; the same number lets the check tell a resend from a new contact.
4. A record lost between vendor and pipeline. `mart.care_sequence_check.missed_records` rises by the skipped count.
5. Dedupe state lives 24 hours, and BigQuery streaming inserts are at-least-once; a replay or retry can add a row.
6. Delivery is at-least-once; insert-or-update makes a repeat overwrite the same row instead of failing.
7. `ingested_timestamp`, the partition column (arrival time).
8. Nothing: each run reads only the previous raw day. A resend ingested later is matched in its own partition (scoped merge) and updates it, however late.
9. Unique numbers between the lowest and highest seen are known; whatever is short of the range size is missing.
10. `--full-refresh` (the tables were dropped).
11. Dec 12 00:30 → Dec 13 00:30 UTC, the latest finished interval (`ds` Dec 12), so it loads raw day Dec 12.
12. No; that interval already has a run. A fresh environment (new deploy after teardown) runs again.
13. A pipeline cannot create the identity it runs as, and must not grant itself permissions.
14. It bills by the hour; `runtime` is what teardown destroys. `data` keeps permanent, near-free things.
