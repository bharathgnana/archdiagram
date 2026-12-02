# Isolated test payments use their own database, API keys, and key pepper.
variable "billing_staging_enabled" {
  type    = bool
  default = false
}

variable "staging_razorpay_key_id" {
  type    = string
  default = ""
}

variable "staging_razorpay_plan_id" {
  type    = string
  default = ""
}

locals {
  staging_billing_secrets = var.billing_staging_enabled ? {
    RAZORPAY_KEY_SECRET        = "archdiagram-razorpay-test-key-secret"
    RAZORPAY_WEBHOOK_SECRET    = "archdiagram-razorpay-test-webhook-secret"
    ARCHDIAGRAM_API_KEY_PEPPER = "archdiagram-test-api-key-pepper"
  } : {}
}

resource "google_secret_manager_secret_iam_member" "runtime_staging_billing" {
  for_each  = local.staging_billing_secrets
  project   = var.project_id
  secret_id = each.value
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.runtime.email}"
}

resource "google_firestore_database" "billing_staging" {
  count       = var.billing_staging_enabled ? 1 : 0
  project     = var.project_id
  name        = "archdiagram-billing-test"
  location_id = var.region
  type        = "FIRESTORE_NATIVE"
  depends_on  = [google_project_service.required]
}

resource "google_cloud_run_v2_service" "billing_staging" {
  count                = var.billing_staging_enabled ? 1 : 0
  name                 = "${var.service_name}-billing-test"
  location             = var.region
  ingress              = "INGRESS_TRAFFIC_ALL"
  invoker_iam_disabled = true
  depends_on           = [google_secret_manager_secret_iam_member.runtime_staging_billing]

  lifecycle {
    precondition {
      condition     = var.container_image != null && startswith(var.staging_razorpay_key_id, "rzp_test_") && var.staging_razorpay_plan_id != ""
      error_message = "Billing staging requires a container image, test-mode Razorpay key, and test plan."
    }
  }

  template {
    service_account                  = google_service_account.runtime.email
    timeout                          = "300s"
    max_instance_request_concurrency = 20
    scaling {
      max_instance_count = 1
    }
    containers {
      image = var.container_image
      dynamic "env" {
        for_each = {
          ARCHDIAGRAM_ACCESS_MODE         = "api-key"
          ARCHDIAGRAM_BILLING_ENABLED     = "true"
          ARCHDIAGRAM_BILLING_ENVIRONMENT = "test"
          GOOGLE_CLOUD_PROJECT            = var.project_id
          ARCHDIAGRAM_FIRESTORE_DATABASE  = google_firestore_database.billing_staging[0].name
          ARCHDIAGRAM_FIREBASE_API_KEY    = var.firebase_web_api_key
          ARCHDIAGRAM_AUTH_DOMAIN         = var.firebase_auth_domain
          RAZORPAY_KEY_ID                 = var.staging_razorpay_key_id
          RAZORPAY_PLAN_ID                = var.staging_razorpay_plan_id
          ARCHDIAGRAM_PLAN_AMOUNT         = tostring(var.plan_amount)
          ARCHDIAGRAM_PLAN_CURRENCY       = var.plan_currency
          ARCHDIAGRAM_MONTHLY_LIMIT       = "1000"
        }
        content {
          name  = env.key
          value = env.value
        }
      }
      dynamic "env" {
        for_each = local.staging_billing_secrets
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

output "billing_staging_url" {
  value = var.billing_staging_enabled ? google_cloud_run_v2_service.billing_staging[0].uri : null
}
