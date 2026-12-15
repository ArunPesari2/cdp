# Foundation: long-lived, ~free, applied by a platform admin (not by CI).
# APIs, Artifact Registry, service accounts and their roles, budget.
# Cloud Build pipelines (cicd/*.yaml) are started by hand with `gcloud builds submit`; see README.

terraform {
  required_version = ">= 1.5"
  required_providers {
    google = { source = "hashicorp/google", version = "~> 6.0" }
  }
  backend "gcs" {}
}

provider "google" {
  project               = var.project_id
  region                = var.region
  user_project_override = true
  billing_project       = var.project_id
}

locals {
  services = [
    "artifactregistry.googleapis.com",
    "bigquery.googleapis.com",
    "billingbudgets.googleapis.com",
    "cloudbuild.googleapis.com",
    "cloudresourcemanager.googleapis.com",
    "composer.googleapis.com",
    "compute.googleapis.com",
    "dataflow.googleapis.com",
    "iam.googleapis.com",
    "logging.googleapis.com",
    "monitoring.googleapis.com",
    "pubsub.googleapis.com",
    "run.googleapis.com",
    "spanner.googleapis.com",
    "storage.googleapis.com",
  ]

  # One identity per component, least privilege.
  service_accounts = {
    dataflow     = { id = "cdp-dataflow", name = "CDP Dataflow workers" }
    customer_api = { id = "cdp-customer-api", name = "CDP Customer API (Cloud Run)" }
    sources      = { id = "cdp-sources", name = "CDP mock source systems (Cloud Run jobs)" }
    deployer     = { id = "cdp-deployer", name = "CDP CD: builds and deploys data + runtime stacks" }
    smoke        = { id = "cdp-smoke", name = "CDP smoke test: may only call the Customer API" }
    composer     = { id = "cdp-composer", name = "CDP Composer environment and its dbt pods" }
  }
  runtime_identities = ["dataflow", "customer_api", "sources", "composer"]

  # Deployer manages the data and runtime stacks only; foundation stays with admins.
  deployer_roles = [
    "roles/bigquery.admin",
    "roles/composer.admin",
    "roles/dataflow.admin",
    "roles/logging.logWriter",
    "roles/pubsub.admin",
    "roles/run.admin",
    "roles/spanner.admin",
    "roles/storage.admin",
  ]
}

resource "google_project_service" "services" {
  for_each           = toset(local.services)
  service            = each.value
  disable_on_destroy = false
}

resource "google_service_account" "sa" {
  for_each     = local.service_accounts
  account_id   = each.value.id
  display_name = each.value.name
  depends_on   = [google_project_service.services]
}

resource "google_artifact_registry_repository" "cdp" {
  location      = var.region
  repository_id = "cdp"
  format        = "DOCKER"
  description   = "CDP container images"
  labels        = var.labels
  depends_on    = [google_project_service.services]

  cleanup_policies {
    id     = "keep-recent"
    action = "KEEP"
    most_recent_versions {
      keep_count = 10
    }
  }
}

# ── CD identity (cdp-deployer) ────────────────────────────────────────────────

resource "google_project_iam_member" "deployer" {
  for_each = toset(local.deployer_roles)
  project  = var.project_id
  role     = each.value
  member   = "serviceAccount:${google_service_account.sa["deployer"].email}"
}

resource "google_artifact_registry_repository_iam_member" "deployer_writer" {
  location   = google_artifact_registry_repository.cdp.location
  repository = google_artifact_registry_repository.cdp.name
  role       = "roles/artifactregistry.writer"
  member     = "serviceAccount:${google_service_account.sa["deployer"].email}"
}

# Deployment is different and Running is different in GCP.
# The deployer may run workloads as the runtime identities, and only those.
# . The deployer creates the Cloud Run service and stamps "run as cdp-customer-api" on it. From then on, every request the service makes uses cdp-customer-api's permissions, not the deployer's
resource "google_service_account_iam_member" "deployer_act_as" {
  for_each           = toset(local.runtime_identities)
  service_account_id = google_service_account.sa[each.value].name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.sa["deployer"].email}"
}

# The smoke test calls the Customer API as cdp-smoke (invoker only, granted in the runtime
# stack); the deployer mints short-lived ID tokens for it by impersonation.
resource "google_service_account_iam_member" "deployer_impersonates_smoke" {
  service_account_id = google_service_account.sa["smoke"].name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:${google_service_account.sa["deployer"].email}"
}

# ── Runtime identities ────────────────────────────────────────────────────────

# dataflow.developer: the Flex Template launcher runs as this account and must find and
# update the running job on each release (in-place streaming update).
# keep it simple single SA for dataflow must have all roles required.
resource "google_project_iam_member" "dataflow_worker" {
  for_each = toset(["roles/dataflow.worker", "roles/dataflow.developer", "roles/monitoring.metricWriter", "roles/logging.logWriter"])
  project  = var.project_id
  role     = each.value
  member   = "serviceAccount:${google_service_account.sa["dataflow"].email}"
}

resource "google_artifact_registry_repository_iam_member" "dataflow_reader" {
  location   = google_artifact_registry_repository.cdp.location
  repository = google_artifact_registry_repository.cdp.name
  role       = "roles/artifactregistry.reader"
  member     = "serviceAccount:${google_service_account.sa["dataflow"].email}"
}


# Google client libraries (Spanner) export their own built-in metrics.
resource "google_project_iam_member" "client_metrics" {
  for_each = toset(["sources", "customer_api"])
  project  = var.project_id
  role     = "roles/monitoring.metricWriter"
  member   = "serviceAccount:${google_service_account.sa[each.value].email}"
}

# Composer: the environment and the dbt pods it starts (KubernetesPodOperator) run as cdp-composer.
# composer.worker runs the environment; jobUser lets dbt run BigQuery queries (dataset access is
# granted per dataset in the data stack); the repo reader lets the pods pull the dbt image.
resource "google_project_iam_member" "composer" {
  for_each = toset(["roles/composer.worker", "roles/bigquery.jobUser"])
  project  = var.project_id
  role     = each.value
  member   = "serviceAccount:${google_service_account.sa["composer"].email}"
}

resource "google_artifact_registry_repository_iam_member" "composer_reader" {
  location   = google_artifact_registry_repository.cdp.location
  repository = google_artifact_registry_repository.cdp.name
  role       = "roles/artifactregistry.reader"
  member     = "serviceAccount:${google_service_account.sa["composer"].email}"
}

# Google's own Composer service agent manages the environment on our behalf; with a user-managed
# environment account it needs this extension role on that account, or creation fails.
# The agent appears when the Composer API is enabled.
resource "google_service_account_iam_member" "composer_agent" {
  service_account_id = google_service_account.sa["composer"].name
  role               = "roles/composer.ServiceAgentV2Ext"
  member             = "serviceAccount:service-${data.google_project.this.number}@cloudcomposer-accounts.iam.gserviceaccount.com"
  depends_on         = [google_project_service.services]
}

# ── Budget alert ──────────────────────────────────────────────────────────────

# `data` reads an existing thing from GCP's API on every plan; it never creates or deletes it.
# The project was created by hand outside Terraform, so it is read here, not a `resource`.
# Empty {} means project_id falls back to the provider's `project` (var.project_id, from
# terraform.tfvars), so the call is GET .../projects/learning-dev-2026-07. GCP returns the
# project's record and the provider exposes it as computed attributes: number, name, ...
# The budget filter needs the number, which Google assigned at creation and is in no file here.
# "this" is only a local name (convention for "the only one of this type").
data "google_project" "this" {}

resource "google_billing_budget" "cdp" {
  count           = var.billing_account_id == "" ? 0 : 1
  billing_account = var.billing_account_id
  display_name    = "CDP ${var.project_id}"

  budget_filter {
    projects = ["projects/${data.google_project.this.number}"]
  }
  amount {
    specified_amount {
      units = tostring(var.monthly_budget)
    }
  }
  dynamic "threshold_rules" {
    for_each = [0.5, 0.8, 1.0]
    content {
      threshold_percent = threshold_rules.value
    }
  }
  depends_on = [google_project_service.services]
}
