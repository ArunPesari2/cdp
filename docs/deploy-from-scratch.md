# Deploy the CDP from scratch

From an empty Google Cloud project to a running care slice (vendor stream → Dataflow → Spanner +
BigQuery → dbt on Composer → Customer API), then back down to ~₹0/hour.

All commands are Windows PowerShell, run from the repository root unless a step says otherwise.

| Phase | What | How often | Time |
| --- | --- | --- | --- |
| 1–3 | Tools, project, state bucket | Once | 15 min |
| 4 | Foundation stack (admin) | Once, and when it changes | 3 min |
| 5 | Deploy (`cicd/deploy.yaml`) | Every session | 35–40 min |
| 6 | Verify | Every deploy | 5 min |
| 7 | Use it | — | — |
| 8 | Teardown (`cicd/teardown.yaml`) | End of every session | 10–15 min |

**Cost while deployed:** Spanner + Dataflow ~₹25–35/hour, Composer ~₹40–60/hour, so **~₹65–95/hour**.
After teardown: ~₹0 (BigQuery storage and buckets only). Always finish with phase 8.

---

## 1. Tools (once per machine)

| Tool | Version | Check |
| --- | --- | --- |
| Google Cloud CLI (`gcloud`, `bq`) | recent | `gcloud version` |
| Terraform | ≥ 1.5 (pipelines use 1.15.1) | `terraform version` |
| Python | 3.11 | `python --version` |
| Git, Git Bash | any | `git --version` |
| Java 21 + Maven | only for local Java tests | `mvn -v` |

Python environments (two, because dbt and Apache Beam pin clashing Google libraries):

```powershell
python -m venv .venv;     .venv\Scripts\pip install -r requirements-dev.txt          # pipelines, sources, tests
python -m venv .venv-dbt; .venv-dbt\Scripts\pip install -r transform/requirements.txt # dbt
```

Optional check that the code is healthy before spending money:

```powershell
.venv\Scripts\python -m pytest pipelines/tests -q    # 24 tests, no cloud access
mvn -q test
```

## 2. Project and login (once)

```powershell
gcloud auth login                         # gcloud as you
gcloud auth application-default login     # credentials file for dbt (and other client libraries)

$PROJECT = "learning-dev-2026-07"         # your project id
$REGION  = "us-central1"
$SA      = "projects/$PROJECT/serviceAccounts"
gcloud config set project $PROJECT
```

New project? Create it and link billing first (needs a billing account you can use):

```powershell
gcloud projects create $PROJECT
gcloud billing projects link $PROJECT --billing-account=<BILLING_ACCOUNT_ID>
```

Then edit [platform/terraform/envs/dev/terraform.tfvars](../platform/terraform/envs/dev/terraform.tfvars):
`project_id`, `region`, `bq_location`, `billing_account_id`, `monthly_budget`. Everything else derives
its names from `project_id` (`<project>-tfstate`, `<project>-cdp-dataflow`, ...).

## 3. Terraform state bucket (once per project)

```powershell
gcloud storage buckets create "gs://$PROJECT-tfstate" --location=$REGION --uniform-bucket-level-access
gcloud storage buckets update "gs://$PROJECT-tfstate" --versioning
```

Every stack keeps its state here (`cdp/dev/<stack>/default.tfstate`); versioning keeps old copies.

## 4. Foundation stack (admin, by hand)

APIs, Artifact Registry `cdp`, service accounts and their roles, budget alert. The deploy pipeline
runs as `cdp-deployer`, which this stack creates, so it must exist first; a pipeline never grants
itself permissions.

```powershell
cd platform/terraform/stacks/foundation
$env:GOOGLE_OAUTH_ACCESS_TOKEN = gcloud auth print-access-token      # Terraform calls GCP as you (~1 h)
terraform init "-backend-config=bucket=$PROJECT-tfstate" "-backend-config=prefix=cdp/dev/foundation"
terraform plan "-var-file=../../envs/dev/terraform.tfvars" "-out=foundation.tfplan"
terraform apply "foundation.tfplan"
Remove-Item "foundation.tfplan"
cd ../../../..
```

Read the plan before applying. In a new project expect about 50 resources to add and none to
destroy. Quote every `"-flag=value"` argument: PowerShell splits unquoted ones at the `.`.

**Identities it creates**

| Service account | Runs | Key permissions |
| --- | --- | --- |
| `cdp-deployer` | Cloud Build deploy and teardown | admin on BigQuery, Composer, Dataflow, Pub/Sub, Run, Spanner, Storage; may act as the runtime accounts |
| `cdp-dataflow` | Dataflow workers | Dataflow worker/developer; Spanner and Pub/Sub and BigQuery access granted per resource |
| `cdp-sources` | Cloud Run jobs (seed, mock vendor) | publish to the vendor topic; Spanner database user |
| `cdp-customer-api` | Customer API | Spanner database reader |
| `cdp-smoke` | Smoke test caller | may only invoke the Customer API |
| `cdp-composer` | Composer and its dbt pods | `composer.worker`, BigQuery `jobUser`, read `raw`/`ops`, write `clean`/`mart`, pull images |

## 5. Deploy

```powershell
$TAG = "v" + (Get-Date -Format "yyyyMMdd-HHmmss")     # image version, required
gcloud builds submit --project=$PROJECT --region=$REGION --config=cicd/deploy.yaml `
  --service-account="$SA/cdp-deployer@$PROJECT.iam.gserviceaccount.com" --substitutions="_TAG=$TAG"
```

Cloud Build uploads the working folder (uncommitted changes included; `.gcloudignore` filters it) and
runs [cicd/deploy.yaml](../cicd/deploy.yaml) as `cdp-deployer`:

| # | Step | What happens |
| --- | --- | --- |
| 1 | `check-inputs` | Fails if `_TAG` is missing |
| 2 | `test-python`, `test-java` | Unit tests; a failure stops the deploy |
| 3 | `build-*`, `push-images` | Images `customer-api`, `sources`, `care-pipeline`, `dbt` tagged `_TAG`; the dbt image runs `dbt parse` while building |
| 4 | `deploy-data` | Terraform `data`: BigQuery datasets and landing tables, buckets, dataset IAM |
| 5 | `build-flex-template` | Dataflow Flex Template file for this `_TAG` |
| 6 | `deploy-runtime` | Terraform `runtime`: Spanner, Pub/Sub, Cloud Run, **Composer (~25 min)** |
| 7 | `runtime-outputs` | Saves resource names to `.deploy/runtime/*` for later steps |
| 8 | `deploy-care-job` | Starts the Dataflow streaming job, or updates the running one |
| 9 | `smoke-test` | Seeds 10,000 customers, sends 1 contact, reads it back through the API |
| 10 | `upload-dag` | Uploads `dbt_care_daily` with this `_TAG`'s dbt image; its first run starts by itself |

Watch it: the build URL is printed at the start, or
`gcloud builds list --region=$REGION --limit=1`.

## 6. Verify

```powershell
# a. Build succeeded (all steps SUCCESS)
gcloud builds list --project=$PROJECT --region=$REGION --limit=1

# b. Landing has the smoke contact
bq query --use_legacy_sql=false "select count(*) from raw.interactions"
```

```bash
# c. The dbt DAG ran by itself (Git Bash: PowerShell drops the `--` these commands need)
gcloud composer environments run cdp-composer --location=us-central1 dags list-runs -- -d dbt_care_daily
gcloud composer environments run cdp-composer --location=us-central1 dags list-import-errors
```

The first run appears ~4 minutes after `upload-dag` and takes ~5 minutes (one task, `dbt_build`). Its date is yesterday's interval: that is `catchup=False` running the latest one.

```powershell
# d. dbt wrote the marts (computed_ts = the run's time)
bq query --use_legacy_sql=false "select * from mart.care_sequence_check order by business_date"
```

## 7. Use it

**Send contacts** (Cloud Run job `cdp-care-vendor`):

```powershell
# 200 clean contacts. Continue numbering with --start-seq (the smoke test used 1), or the loss check
# reports the reused numbers as duplicates.
gcloud run jobs execute cdp-care-vendor --region=$REGION --wait `
  --args="cdp_sources.care.mock_vendor,--count=200,--start-seq=2,--no-bad-records"
```

| Option | Effect |
| --- | --- |
| `--count N` / `--duration 10m` / `--rate 100` | How many, how long, how fast |
| `--no-bad-records` | No resends, unknown callers or missing fields |
| `--dup-pct`, `--unknown-pct`, `--invalid-pct` | Fault rates (defaults 4%, 2%, 2%) |
| `--skip-pct 0.05` | Use up 5% of numbers without sending them: tests the loss check |
| `--start-seq N` | First `sequence_id` |
| `--scenario demo` | The fixed demo story (Priya Sharma, 4 contacts over 3 weeks); once per deploy |

The job log ends with the numbers sent, and any skipped ones.

**Run dbt now** instead of waiting for 06:00 IST (to load today's test data, pass `history_load: true` with `ingest_start` and `ingest_end` both today), either way:

```bash
gcloud composer environments run cdp-composer --location=us-central1 dags trigger -- dbt_care_daily
```

```powershell
cd transform/cdp_dbt; $env:CDP_PROJECT = $PROJECT
..\..\.venv-dbt\Scripts\dbt build --profiles-dir .      # from the laptop, as you
cd ../..
```

**Read a customer through the API** (only `cdp-smoke` may call it):

```powershell
$url   = gcloud run services describe customer-api --region=$REGION --format="value(status.url)"
$token = gcloud auth print-identity-token --impersonate-service-account="cdp-smoke@$PROJECT.iam.gserviceaccount.com" `
  --audiences=$url --include-email
curl.exe -H "Authorization: Bearer $token" -H "Content-Type: application/json" `
  -d '{\"query\":\"{ customer(phone: \\\"+12065550101\\\") { firstName recentInteractions(limit: 5) { eventTs channel intent summary } } }\"}' `
  "$url/graphql"
```

**Check the loss check:** `select * from mart.care_sequence_check` after a dbt run. A good day has
`missed_records = 0` and `duplicated_records = 0`.

## 8. Teardown

```powershell
# Keep BigQuery history (recommended: dbt keeps working from the laptop at ~₹0)
gcloud builds submit --project=$PROJECT --region=$REGION --config=cicd/teardown.yaml `
  --service-account="$SA/cdp-deployer@$PROJECT.iam.gserviceaccount.com" --substitutions="_WIPE_BIGQUERY=false"

# Or wipe BigQuery too: leave out --substitutions. Afterwards run dbt with --full-refresh.
```

Order: stop the vendor job → cancel the Dataflow job → (wipe BigQuery) → destroy `runtime`
(Spanner, Pub/Sub, Cloud Run, Composer). Kept: foundation, buckets, BigQuery datasets, images.

Confirm nothing bills by the hour:

```powershell
gcloud composer environments list --locations=$REGION     # 0 items
gcloud spanner instances list                              # 0 items
gcloud dataflow jobs list --status=active --region=$REGION # 0 items
```

Composer leaves its bucket behind on every teardown (a few KB). Delete leftovers:

```powershell
gcloud storage buckets list --format="value(name)" | Select-String composer
gcloud storage rm -r gs://<that-bucket>
```

Next session: phase 5 again. Phases 1–4 stay done.

## Troubleshooting

| Symptom | Cause | Fix |
| --- | --- | --- |
| Terraform `401` / `oauth2: token expired` | Access token is ~1 hour | Re-run `$env:GOOGLE_OAUTH_ACCESS_TOKEN = gcloud auth print-access-token` |
| `Too many command line arguments` | Unquoted `-flag=x.y` in PowerShell | Quote the whole `"-flag=value"` |
| `Error acquiring the state lock` | A killed run left the lock | `terraform force-unlock <LOCK_ID>` |
| Foundation: `composer_agent` binding fails, account does not exist | Composer's service agent not created yet | Wait a minute, plan and apply again |
| `unable to read file cicd/...yaml` | Not in the repository root | `cd` to the root |
| `gcloud composer ... run` says `unrecognized arguments` | PowerShell dropped `--` | Run it in Git Bash |
| DAG listed but `does not exist in 'dag' table` | Scheduler has not saved it yet | Wait 1–3 minutes |
| DAG never runs | Paused, or import error | `dags list-import-errors`; the DAG sets `is_paused_upon_creation=False` |
| Smoke test fails after 10 min | Dataflow not processing | Dataflow console → job → logs |
| dbt: `Not found: Table ... clean.interactions` after a wipe | dbt tables were dropped | `dbt build --full-refresh` |
| Loss check shows duplicates you did not cause | A vendor run restarted at 1 | Use `--start-seq <last + 1>` |
