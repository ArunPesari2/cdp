# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A reference Customer 360 / CDP on Google Cloud with synthetic telco data. Sources stream
interactions in, Dataflow resolves them to one customer, Spanner holds current state, BigQuery
holds history, and a GraphQL API serves the profile. Only slice 1 (care) is
built; web/app, network, store, billing, CRM CDC, identity resolution and MCP are planned.
See [README.md](README.md), [docs/architecture/CDP-High-Level-Architecture.md](docs/architecture/CDP-High-Level-Architecture.md)
and [docs/contracts/care-data-contract.md](docs/contracts/care-data-contract.md).

Language split: Java 21 + Spring Boot 3.5 for APIs; Python 3.11 for pipelines and mock sources; dbt (SQL) for
the BigQuery clean and mart layers.

## Commands

Dev shell is Windows PowerShell; the cicd scripts are bash/sh run inside Cloud Build containers.

```powershell
# One venv for all Python packages (editable installs of libs/cdp_common, sources, pipelines)
python -m venv .venv; .venv\Scripts\pip install -r requirements-dev.txt

# Python tests (DirectRunner, no cloud access)
.venv\Scripts\python -m pytest pipelines/tests -q
.venv\Scripts\python -m pytest pipelines/tests/test_care_pipeline.py::test_good_duplicate_unknown_and_invalid_records -q

# Java tests (root pom.xml is the parent; modules: serving/customer-api)
mvn -q test
mvn -q -pl serving/customer-api test -Dtest=CustomerControllerTest

# dbt has its own venv (dbt and Beam pin overlapping Google libraries). Setup from the repo root:
python -m venv .venv-dbt; .venv-dbt\Scripts\pip install -r transform/requirements.txt
gcloud auth application-default login   # dbt authenticates with ADC

# dbt commands run from transform/cdp_dbt; CDP_PROJECT picks the project (profiles.yml)
$env:CDP_PROJECT = "dummy"; ..\..\.venv-dbt\Scripts\dbt parse --profiles-dir .   # offline check, no BigQuery
$env:CDP_PROJECT = "<project>"
..\..\.venv-dbt\Scripts\dbt build --profiles-dir . --select clean_interactions+  # one model and downstream
..\..\.venv-dbt\Scripts\dbt build --profiles-dir . --full-refresh                # after a teardown wiped BigQuery
```

Deploy and teardown are Cloud Build pipelines started by hand from the repo root, always with an
explicit `--project` and `--service-account` (cdp-deployer); `_TAG` is required. Exact commands are
in the README "Day to day" section; a first deploy into a new project (state bucket, foundation, then
deploy) is in [docs/deploy-from-scratch.md](docs/deploy-from-scratch.md). `deploy.yaml` runs the Python and Java tests first, so a failing
test blocks the deploy. There is no local runtime (no Spanner emulator or compose setup): beyond the
unit tests, the only end-to-end check is a deploy plus its smoke test. Teardown (`cicd/teardown.yaml`) cancels any running mock-vendor
execution (`cicd/stop_care_vendor.sh`), cancels or drains the Dataflow job (`cicd/stop_care_job.sh`,
mode from `CARE_ON_STOP` in `care-pipeline.env`), drops the BigQuery tables (landing and dbt) unless
`_WIPE_BIGQUERY=false` (`cicd/wipe_bigquery.sh`; the next deploy's `deploy-data` recreates them),
then destroys the `runtime` stack to stop hourly billing. No linter or formatter is configured.

Running Terraform locally (foundation, or inspecting a stack) is in the README "Terraform commands"
section. Key points: state lives at `gs://<project>-tfstate/cdp/<env>/<stack>`; Terraform authenticates via
`$env:GOOGLE_OAUTH_ACCESS_TOKEN = gcloud auth print-access-token` (expires in about an hour), not the gcloud
login session; `runtime` also needs `-var=customer_api_image=...` and `-var=sources_image=...` with an
already pushed `_TAG`. In PowerShell, quote every whole `"-flag=value"` argument, because an unquoted
`-out=x.tfplan` is split at the `.`.

## Architecture

**Code layout by role**
- `libs/cdp_common` — settings from env vars (`Settings.from_env`), canonical event constants, `REPO_ROOT`. `REPO_ROOT` is computed from the file's own path, so it is correct only with the editable install (`-e libs/cdp_common`); a regular install breaks tests that read `contracts/`.
- `sources/cdp_sources` — mock source systems run as Cloud Run jobs. One `sources` image has `ENTRYPOINT ["python", "-m"]`, so the module is the first job arg (e.g. `--args="cdp_sources.care.mock_vendor,--count=50"`): `world/` generates the synthetic customer world to GCS and loads Spanner; `care/mock_vendor.py` publishes vendor CTRs to Pub/Sub.
- `pipelines/cdp_beam` — reusable Beam library: `adapters/` (vendor format → canonical event), `transforms/` (parse/validate, dedupe, resolve identity, to rows), `io/` (Spanner/BigQuery sinks), `dead_letter.py`.
- `pipelines/cdp_pipelines/<slice>/main.py` — one Dataflow job per slice, composed from `cdp_beam`. `build()` is kept separate from `run()` so tests can run the graph on the DirectRunner with a fake identity lookup.
- `serving/customer-api` — Spring Boot GraphQL (`schema.graphqls`) reading Spanner through a `CustomerRepository` interface; tests use `@GraphQlTest` with a mocked repository.
- `transform/cdp_dbt` — dbt project for BigQuery: `clean` (one row per `event_id` from at-least-once `raw.interactions`, scoped incremental merge: reads one raw day, or a range for a history load (`macros/ingest_range.sql`: `history_load: true` loads `ingest_start`..`ingest_end`, both required; otherwise `run_date`, then yesterday, and any dates are refused; checks start <= end; the DAG runs 00:30 UTC and passes `ds` as `run_date`) and merges it reading only the clean partitions whose dates appear in the batch's `event_ts` (`macros/scoped_merge.sql`: overrides `bigquery__get_merge_sql` for models with `meta={'merge_scope_by': ...}`, adds the dates as literals so BigQuery prunes); `dead_letter` without `raw_payload`) and `mart` (`customer_care_summary` with an enforced contract; `care_sequence_check` with per-ingestion-day missed and duplicated `sequence_id`s, `insert_overwrite` of the last `lookback_days` dates, or from `ingest_start` when earlier; marts read only `clean`). `macros/generate_schema_name.sql` makes `+schema` the literal dataset name. `profiles.yml` is in the repo (oauth/ADC, project from `CDP_PROJECT`, 1 GB `maximum_bytes_billed`, overridable with env `DBT_MAX_BYTES_BILLED`). `transform/Dockerfile` builds a dbt image (runs `dbt parse` at build time); `transform/dags/dbt_care_daily.py` runs one `dbt build --select {{ params.select }}` (default `tag:care`; a manual run can pass any dbt selection, `history_load` with `ingest_start`/`ingest_end`, `lookback_days`, `max_gb_billed`) in a `KubernetesPodOperator` pod as `cdp-composer`, daily 00:30 UTC. One DAG per group of models on one schedule (dbt tag), not per model. `deploy.yaml`'s `upload-dag` step (`cicd/upload_dag.sh`, fills in image and project) uploads it after the smoke test, so its first run starts right after a deploy (`catchup=False`, fixed past `start_date`, `is_paused_upon_creation=False`). Can also be run by hand from a laptop.
- `learning/` — the user's study notes (Terraform, GCP concepts) and `cdp-review-guide.md`, a top-to-bottom review of the whole system with self-check questions; not code, nothing builds from it. When the design changes, update the review guide too.
- `contracts/` — the single source of truth for schemas: vendor samples, canonical Avro events, BigQuery table JSON, Spanner migrations. Terraform reads these directly (`data` stack loads `contracts/bigquery`, `runtime` stack applies `contracts/spanner/migrations/*.sql` in order), and tests read the vendor sample via `REPO_ROOT`.

**Care data flow**: Pub/Sub `vendor-care-ctr` → ParseAndAdapt → Validate → Dedupe by `event_id` → ResolveIdentity (Spanner `IdentityMap` lookup by phone) → upsert Spanner `Interaction` + append BigQuery `raw.interactions`. Every stage emits failures on the `dead_letter` tagged output (via `RejectedRecord` with an error code), flattened into BigQuery `ops.dead_letter`. Adding a new source means a new adapter plus a new `cdp_pipelines/<slice>`, reusing the transforms.

**Conventions that matter**
- Spanner migrations are append-only: add `000N_*.sql`, never edit an applied one.
- `libs/cdp_common/cdp_common/events.py` mirrors `contracts/events/*.avsc` (enums and required fields only); change both together, and update the data contract doc. A new event field also touches the adapter, `to_rows.py`, and the BigQuery JSON in `contracts/bigquery/` (plus `dead_letter.py` and `ops/dead_letter.json` if rejects should carry it).
- `sequence_id` (set by the mock vendor, optional on the event) is the loss check: every number must land exactly once in `raw.interactions` or `ops.dead_letter`, including adapter rejects. `test_every_sequence_id_lands_once_in_events_or_dead_letters` guards this.
- Demo customers (`sources/cdp_sources/demo_stories.py`) are fixed people with scripted care journeys: the world generator adds them, the mock vendor sends their contacts only with `--scenario demo`, random contacts and the smoke test (which skips `example.com` customers) never touch them. Story contacts are dated `days_ago` so they stay inside Spanner's 90-day row deletion policy on `Interaction`, and their intents must be in `CARE_INTENTS` or the pipeline rejects them. `pipelines/tests/test_demo_story.py` guards this.
- BigQuery ownership: Terraform `data` stack creates every dataset; tables in `raw`/`ops` come from `contracts/bigquery/`, tables in `clean`/`mart` belong to dbt only (no `google_bigquery_table` for them). `wipe_bigquery.sh` drops the dbt tables by reading `INFORMATION_SCHEMA`, so after a wipe run `dbt build --full-refresh`. The dbt `accepted_values` tests for channel and intent mirror `CARE_CHANNELS`/`CARE_INTENTS`; change them together.
- Spanner writes are upserts so at-least-once delivery and replays are safe; timestamps without an explicit offset are rejected, never guessed.

**Infra and delivery**
- Terraform stacks in `platform/terraform/stacks/`: `foundation` (APIs, Artifact Registry, service accounts/IAM, budget — applied manually by an admin), `data` (BigQuery, GCS — permanent), `runtime` (Spanner, Pub/Sub, Cloud Run, Composer — destroyed when idle; Composer adds ~25 min to a deploy and leaves its bucket behind on destroy). Per-env values in `platform/terraform/envs/<env>/` (`terraform.tfvars`, `care-pipeline.env`); only `dev` exists.
- A deploy costs real money: while `runtime` and the Dataflow job are up, Spanner (100 PU) and one Dataflow worker run about ₹25–35/hour, and Composer another ₹40–60/hour. It drops to about zero after teardown, so don't deploy without asking, and point out that teardown is needed afterwards.
- The foundation stack must exist before `deploy.yaml` can run: the pipeline runs as `cdp-deployer` and pushes to the `cdp` Artifact Registry repo, both created by foundation, and it never grants itself permissions.
- `deploy.yaml` sets `CLOUDSDK_CORE_PROJECT` (plus `ENV`, `REGION`, `TF_STATE_BUCKET`) for every step, so the cicd scripts call `gcloud` without `--project`.
- In `deploy.yaml`, `waitFor` can only name steps defined earlier in the file, so step order follows dependencies (e.g. `deploy-data` precedes `build-flex-template` because it creates the Dataflow bucket the template is written to).
- `cicd/tf.sh <stack> <plan|apply|destroy|output>` wraps init/backend config; `output` writes each stack output's bare value to `.deploy/<stack>/<name>`, which `deploy_care_job.sh` reads with `cat` so resource names are never retyped.
- The cicd scripts run in a pinned gcloud image (`_GCLOUD_IMAGE` in `deploy.yaml` and `teardown.yaml`), which has no `python3` or `jq`. Use only gcloud (`--format=value(...)`), bash, sed and cat in them. The Dataflow base image in `pipelines/Dockerfile` is pinned to a gzip-layer digest because Cloud Build's Docker can't unpack its newer zstd layers.
- The Dataflow job is a release, not Terraform-managed: `cicd/deploy.yaml` builds a Flex Template per `_TAG` and `cicd/deploy_care_job.sh` starts it or `--update`s the running job. `pipelines/Dockerfile` assembles `cdp_common + cdp_beam + cdp_pipelines` into one tree packaged for workers by `pipelines/dataflow/setup.py` — a new Python package used by a pipeline must be added to both.
- All Docker builds use the repo root as context. `.gcloudignore` controls what Cloud Build uploads.
- The deploy ends with `cicd/smoke_test.sh`: seed, send one contact for a known customer, read it back through the authenticated Customer API (only `cdp-smoke` may invoke it).

## Working with this user

Walkthroughs/reviews: explain one file or block per reply, check understanding, and move on only when confirmed.

Comments in the code that explain GCP, Terraform, Beam or Cloud Build mechanics are the user's learning notes. Keep them when editing nearby code, and don't remove them as "obvious".
