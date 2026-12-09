resource "google_storage_bucket" "homelab_backups" {
  name          = var.backup_bucket_name
  location      = var.backup_bucket_location
  force_destroy = false # Prevent accidental deletion if bucket has data

  uniform_bucket_level_access = true

  # 1. Versioning: Keep history if a backup is corrupted/overwritten
  versioning {
    enabled = true
  }

  # 2. Lifecycle: Automatically delete old backups to save money
  lifecycle_rule {
    condition {
      age = var.backup_retention_days
    }
    action {
      type = "Delete"
    }
  }

  # 3. Security: Ensure encryption is enabled (Google manages keys by default)
  # But we explicitly block public access
  public_access_prevention = "enforced"
}

# Output the URL so we can use it in our scripts later
output "backup_bucket_url" {
  value = google_storage_bucket.homelab_backups.url
}

# --- SPLIT LEAST-PRIVILEGE BACKUP SERVICE ACCOUNTS ---

# 1. Edge Pi Uploader: Write-only (can create new backup objects, cannot read/list/delete/overwrite)
resource "google_service_account" "backup_uploader" {
  account_id   = "homelab-backup-uploader"
  display_name = "Homelab Backup Uploader (Write-Only)"
  project      = var.gcp_project_id
}

resource "google_storage_bucket_iam_member" "backup_uploader" {
  bucket = google_storage_bucket.homelab_backups.name
  role   = "roles/storage.objectCreator"
  member = "serviceAccount:${google_service_account.backup_uploader.email}"
}

# 2. Control Node Restorer: Read-only (can list and download backups during DR, cannot mutate or delete)
resource "google_service_account" "backup_restorer" {
  account_id   = "homelab-backup-restorer"
  display_name = "Homelab Backup Restorer (Read-Only)"
  project      = var.gcp_project_id
}

resource "google_storage_bucket_iam_member" "backup_restorer" {
  bucket = google_storage_bucket.homelab_backups.name
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${google_service_account.backup_restorer.email}"
}

output "backup_uploader_service_account" {
  value       = google_service_account.backup_uploader.email
  description = "Write-only GCS uploader SA for the Raspberry Pi (store JSON key in Ansible Vault as gcs_uploader_sa_key_json)."
}

output "backup_restorer_service_account" {
  value       = google_service_account.backup_restorer.email
  description = "Read-only GCS restorer SA for the Control Node (store JSON key in Ansible Vault as gcs_restorer_sa_key_json)."
}

# --- GCP SECRET MANAGER DATA BLOCKS ---

data "google_secret_manager_secret_version" "cf_token" {
  project = var.gcp_project_id
  secret  = "cloudflare_api_token"
  version = "latest"
}


data "google_secret_manager_secret_version" "local_ip" {
  project = var.gcp_project_id
  secret  = "local_network_ip"
  version = "latest"
}