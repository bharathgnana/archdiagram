locals {
  deployer_account = "github-archdiagram-deployer"
  runtime_account  = "archdiagram-runtime"
  pool_id          = "github-actions"
  provider_id      = "archdiagram"
  billing_secrets = var.billing_enabled ? {
    RAZORPAY_KEY_SECRET     = var.razorpay_key_secret_name
    RAZORPAY_WEBHOOK_SECRET = var.razorpay_webhook_secret_name
  } : {}
}

data "google_project" "current" {
  project_id = var.project_id
}

resource "google_project_service" "required" {
  for_each = toset([
    "artifactregistry.googleapis.com",
    "cloudresourcemanager.googleapis.com",
    "firestore.googleapis.com",
    "iamcredentials.googleapis.com",
    "run.googleapis.com",
    "secretmanager.googleapis.com",
    "sts.googleapis.com",
  ])

  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

resource "google_artifact_registry_repository" "images" {
  project       = var.project_id
  location      = var.region
  repository_id = var.artifact_repository
  description   = "ArchDiagram MCP images"
  format        = "DOCKER"

  depends_on = [google_project_service.required]
}

resource "google_service_account" "deployer" {
  project      = var.project_id
  account_id   = local.deployer_account
  display_name = "GitHub ArchDiagram deployer"
}

resource "google_service_account" "runtime" {
  project      = var.project_id
  account_id   = local.runtime_account
  display_name = "ArchDiagram MCP runtime"
}

resource "google_secret_manager_secret" "api_key_pepper" {
  project   = var.project_id
  secret_id = var.api_key_pepper_secret_id

  replication {
    auto {}
  }

  depends_on = [google_project_service.required]
}

resource "google_project_iam_member" "runtime_firestore" {
  project = var.project_id
  role    = "roles/datastore.user"
  member  = "serviceAccount:${google_service_account.runtime.email}"
}

resource "google_secret_manager_secret_iam_member" "runtime_billing" {
  for_each  = local.billing_secrets
  project   = var.project_id
  secret_id = each.value
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.runtime.email}"
}

resource "google_secret_manager_secret_iam_member" "runtime_api_key_pepper" {
  project   = var.project_id
  secret_id = google_secret_manager_secret.api_key_pepper.secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.runtime.email}"
}

resource "google_project_iam_member" "deployer_cloud_run_admin" {
  project = var.project_id
  role    = "roles/run.admin"
  member  = "serviceAccount:${google_service_account.deployer.email}"
}

# Terraform refreshes the existing infrastructure before each release.
resource "google_project_iam_member" "deployer_infrastructure_reader" {
  for_each = toset([
    "roles/viewer",
    "roles/iam.securityReviewer",
    "roles/serviceusage.serviceUsageViewer",
  ])
  project = var.project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.deployer.email}"
}

resource "google_storage_bucket_iam_member" "deployer_state" {
  bucket = var.state_bucket_name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.deployer.email}"
}

resource "google_artifact_registry_repository_iam_member" "deployer_writer" {
  project    = var.project_id
  location   = var.region
  repository = google_artifact_registry_repository.images.name
  role       = "roles/artifactregistry.writer"
  member     = "serviceAccount:${google_service_account.deployer.email}"
}

resource "google_service_account_iam_member" "deployer_uses_runtime" {
  service_account_id = google_service_account.runtime.name
  role               = "roles/iam.serviceAccountUser"
  member             = "serviceAccount:${google_service_account.deployer.email}"
}

resource "google_iam_workload_identity_pool" "github_actions" {
  project                   = var.project_id
  workload_identity_pool_id = local.pool_id
  display_name              = "GitHub Actions"
}

resource "google_iam_workload_identity_pool_provider" "github_actions" {
  project                            = var.project_id
  workload_identity_pool_id          = google_iam_workload_identity_pool.github_actions.workload_identity_pool_id
  workload_identity_pool_provider_id = local.provider_id
  display_name                       = "ArchDiagram GitHub Actions"
  attribute_mapping = {
    "google.subject"       = "assertion.sub"
    "attribute.repository" = "assertion.repository"
  }
  attribute_condition = "assertion.repository == '${var.github_repository}'"

  oidc {
    issuer_uri = "https://token.actions.githubusercontent.com"
  }
}

resource "google_service_account_iam_member" "github_actions_impersonates_deployer" {
  service_account_id = google_service_account.deployer.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principalSet://iam.googleapis.com/projects/${data.google_project.current.number}/locations/global/workloadIdentityPools/${google_iam_workload_identity_pool.github_actions.workload_identity_pool_id}/attribute.repository/${var.github_repository}"
}

resource "google_cloud_run_v2_service" "mcp" {
  count                = var.container_image == null ? 0 : 1
  name                 = var.service_name
  location             = var.region
  ingress              = "INGRESS_TRAFFIC_ALL"
  invoker_iam_disabled = true

  depends_on = [google_secret_manager_secret_iam_member.runtime_billing]

  lifecycle {
    precondition {
      condition     = !var.billing_enabled || (var.razorpay_key_id != "" && var.razorpay_plan_id != "" && var.firebase_web_api_key != "")
      error_message = "Billing requires a Razorpay key ID, plan ID, and configured Firebase sign-in."
    }
  }

  template {
    service_account                  = google_service_account.runtime.email
    timeout                          = "300s"
    max_instance_request_concurrency = 20

    scaling {
      max_instance_count = 2
    }

    containers {
      image = var.container_image

      env {
        name  = "ARCHDIAGRAM_BILLING_ENABLED"
        value = tostring(var.billing_enabled)
      }

      dynamic "env" {
        for_each = var.billing_enabled ? {
          RAZORPAY_KEY_ID                 = var.razorpay_key_id
          RAZORPAY_PLAN_ID                = var.razorpay_plan_id
          ARCHDIAGRAM_BILLING_ENVIRONMENT = "live"
          ARCHDIAGRAM_PLAN_AMOUNT         = tostring(var.plan_amount)
          ARCHDIAGRAM_PLAN_CURRENCY       = var.plan_currency
          ARCHDIAGRAM_MONTHLY_LIMIT       = "1000"
        } : {}
        content {
          name  = env.key
          value = env.value
        }
      }

      dynamic "env" {
        for_each = local.billing_secrets
        content {
          name = env.key
          value_source {
            secret_key_ref {
              secret  = env.value
              version = "latest"
            }
          }
        }
      }

      env {
        name  = "ARCHDIAGRAM_ACCESS_MODE"
        value = "api-key"
      }

      env {
        name  = "GOOGLE_CLOUD_PROJECT"
        value = var.project_id
      }

      env {
        name  = "ARCHDIAGRAM_FIREBASE_API_KEY"
        value = var.firebase_web_api_key
      }

      env {
        name  = "ARCHDIAGRAM_AUTH_DOMAIN"
        value = var.firebase_auth_domain
      }

      env {
        name  = "ARCHDIAGRAM_FIRESTORE_DATABASE"
        value = var.firestore_database
      }

      env {
        name = "ARCHDIAGRAM_API_KEY_PEPPER"
        value_source {
          secret_key_ref {
            secret  = google_secret_manager_secret.api_key_pepper.secret_id
            version = "latest"
          }
        }
      }

      ports {
        container_port = 8080
      }

      resources {
        limits = {
          cpu    = "1"
          memory = "512Mi"
        }
      }
    }
  }
}
