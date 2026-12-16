# Data: long-lived, cents per month. BigQuery datasets/tables and Cloud Storage buckets.
# History survives `down`; only the runtime stack is destroyed between sessions.

terraform {
  required_version = ">= 1.5"
  required_providers {
    google = { source = "hashicorp/google", version = "~> 6.0" }
  }
  backend "gcs" {}
}

provider "google" {
  project = var.project_id
  region  = var.region
}

locals {
  contracts = "${path.module}/../../../../contracts/bigquery"
  sa = {
    dataflow = "cdp-dataflow@${var.project_id}.iam.gserviceaccount.com"
    sources  = "cdp-sources@${var.project_id}.iam.gserviceaccount.com"
    composer = "cdp-composer@${var.project_id}.iam.gserviceaccount.com"
  }
}

# ── Cloud Storage ─────────────────────────────────────────────────────────────

resource "google_storage_bucket" "dataflow" {
  name                        = "${var.project_id}-cdp-dataflow"
  location                    = var.region
  uniform_bucket_level_access = true
  force_destroy               = true
  labels                      = var.labels

  lifecycle_rule {
    condition {
      age            = 7
      matches_prefix = ["temp/", "staging/"]
    }
    action { type = "Delete" }
  }
}

resource "google_storage_bucket" "world" {
  name                        = "${var.project_id}-cdp-world"
  location                    = var.region
  uniform_bucket_level_access = true
  force_destroy               = true
  labels                      = var.labels
}

resource "google_storage_bucket_iam_member" "dataflow_bucket" {
  bucket = google_storage_bucket.dataflow.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${local.sa.dataflow}"
}

resource "google_storage_bucket_iam_member" "sources_world" {
  bucket = google_storage_bucket.world.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${local.sa.sources}"
}

# ── BigQuery ──────────────────────────────────────────────────────────────────

resource "google_bigquery_dataset" "raw" {
  dataset_id                 = "raw"
  location                   = var.bq_location
  description                = "Raw landing data as ingested (at-least-once), partitioned on ingested_timestamp"
  labels                     = var.labels
  delete_contents_on_destroy = true
}

resource "google_bigquery_dataset" "ops" {
  dataset_id                 = "ops"
  location                   = var.bq_location
  description                = "Operational data: dead letters, reconciliation"
  labels                     = var.labels
  delete_contents_on_destroy = true
}

# clean and mart: Terraform owns the datasets (location, labels, IAM); dbt (transform/cdp_dbt) owns
# every table inside them. That is why no google_bigquery_table resources point at these two.
resource "google_bigquery_dataset" "clean" {
  dataset_id                 = "clean"
  location                   = var.bq_location
  description                = "Cleaned landing data: one row per event, PII trimmed (built by dbt)"
  labels                     = var.labels
  delete_contents_on_destroy = true
}

resource "google_bigquery_dataset" "mart" {
  dataset_id                 = "mart"
  location                   = var.bq_location
  description                = "Consumer-facing tables: customer care summary, sequence_id loss check (built by dbt)"
  labels                     = var.labels
  delete_contents_on_destroy = true
}

resource "google_bigquery_table" "interactions" {
  dataset_id          = google_bigquery_dataset.raw.dataset_id
  table_id            = "interactions"
  deletion_protection = false
  schema              = file("${local.contracts}/raw/interactions.json")
  clustering          = ["customer_id", "channel"]

  # Partitioned on arrival (ingested_timestamp, set by the pipeline), not on event_ts: a late contact lands
  # in today's partition, so dbt's load of one arrival day (or a range, for a history load) always picks it up.
  # Changing the partition field makes Terraform replace the table (its data is dropped).
  time_partitioning {
    type  = "DAY"
    field = "ingested_timestamp"
  }
}

resource "google_bigquery_table" "dead_letter" {
  dataset_id          = google_bigquery_dataset.ops.dataset_id
  table_id            = "dead_letter"
  deletion_protection = false
  schema              = file("${local.contracts}/ops/dead_letter.json")
  clustering          = ["source", "error_code"]

  time_partitioning {
    type  = "DAY"
    field = "failed_ts"
  }
}

resource "google_bigquery_dataset_iam_member" "dataflow_writes" {
  for_each   = { raw = google_bigquery_dataset.raw.dataset_id, ops = google_bigquery_dataset.ops.dataset_id }
  dataset_id = each.value
  role       = "roles/bigquery.dataEditor"
  member     = "serviceAccount:${local.sa.dataflow}"
}

# dbt runs as cdp-composer (Composer's KubernetesPodOperator pods): it reads landing, and creates and
# replaces the tables in clean and mart. Running queries needs bigquery.jobUser (foundation stack).
resource "google_bigquery_dataset_iam_member" "dbt_reads" {
  for_each   = { raw = google_bigquery_dataset.raw.dataset_id, ops = google_bigquery_dataset.ops.dataset_id }
  dataset_id = each.value
  role       = "roles/bigquery.dataViewer"
  member     = "serviceAccount:${local.sa.composer}"
}

resource "google_bigquery_dataset_iam_member" "dbt_writes" {
  for_each   = { clean = google_bigquery_dataset.clean.dataset_id, mart = google_bigquery_dataset.mart.dataset_id }
  dataset_id = each.value
  role       = "roles/bigquery.dataEditor"
  member     = "serviceAccount:${local.sa.composer}"
}
