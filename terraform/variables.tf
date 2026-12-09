variable "gcp_project_id" {
  description = "GCP project hosting homelab backup, KMS, and secret resources"
  type        = string
  default     = "homelab-iac-rajiv"
}

variable "gcp_region" {
  description = "Default region for resources"
  type        = string
  default     = "us-east1"
}

variable "backup_bucket_name" {
  description = "Globally unique name for the backup bucket"
  type        = string
  default     = "homelab-backups-rajiv-wallace"
}

variable "backup_bucket_location" {
  description = "GCS location for the backup bucket"
  type        = string
  default     = "US"
}

variable "backup_retention_days" {
  description = "Number of days to retain backup objects in GCS"
  type        = number
  default     = 30
}

variable "kms_rotation_period" {
  description = "Automatic rotation interval for the Vault KMS auto-unseal key"
  type        = string
  default     = "7776000s"
}

variable "domain_name" {
  description = "Primary Cloudflare DNS zone"
  type        = string
  default     = "rajivwallace.com"
}

variable "ddns_target" {
  description = "Dynamic DNS hostname for public CNAME records"
  type        = string
  default     = "ddns.rajivwallace.com"
}
