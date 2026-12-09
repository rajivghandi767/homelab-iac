#!/bin/bash
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/sbin:/usr/bin:/bin"

# --- Core Parameters ---
readonly BASE_DIR="/opt/homelab-iac"
readonly TMPFS_SIZE="1536M"
readonly CURL_TIMEOUT_SECONDS=10
readonly DISCORD_COLOR_ERROR=16711680
readonly DISCORD_COLOR_SUCCESS=65280
readonly ERROR_LOG_TAIL_LINES=5
DEFAULT_GCS_BUCKET_NAME="homelab-backups-rajiv-wallace"

# ENFORCE STRICT FILE CREATION MASK
umask 077

# --- Derived Paths ---
BACKUP_ROOT="${BASE_DIR}/backups/staging"
DOWNLOAD_ROOT="${BASE_DIR}/backups/downloads"
POSTGRES_SECRETS="${BASE_DIR}/services/database/postgres-core/.env"
GLOBAL_SECRETS="${BASE_DIR}/secrets/.env"
RUN_PREFIX=$(date +%Y-%m-%d_%H%M%S)
STOPPED_CONTAINER=""

# --- Observability: Structured JSON Logging ---
log_event() {
    local level="$1"
    local message="$2"
    local timestamp
    timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    printf '{"timestamp": "%s", "level": "%s", "service": "backup_job", "message": "%s"}\n' \
        "$timestamp" "$level" "${message//\"/\\\"}"
}

# --- Pre-Flight Assertions ---
for bin in docker pigz age curl python3 openssl; do
    if ! command -v "$bin" >/dev/null 2>&1; then
        log_event "FATAL" "Required binary '$bin' is missing. Run ansible foundation.yml first."
        exit 1
    fi
done

if [ ! -f "$GLOBAL_SECRETS" ] || [ ! -f "$POSTGRES_SECRETS" ]; then
    log_event "FATAL" "Required .env files are missing. Did the Ansible dynamic templating task run?"
    exit 1
fi

# shellcheck source=/dev/null
source "$GLOBAL_SECRETS"
# shellcheck source=/dev/null
source "$POSTGRES_SECRETS"

GCS_BUCKET_NAME="${GCS_BUCKET_NAME:-$DEFAULT_GCS_BUCKET_NAME}"
GCS_BUCKET="gs://${GCS_BUCKET_NAME}"

if [ -z "${GCS_SA_KEY_JSON:-}" ] || [ -z "${BACKUP_AGE_RECIPIENT:-}" ] || [ -z "${POSTGRES_ROOT_USER:-}" ]; then
    log_event "FATAL" "Missing required backup environment variables (GCS_SA_KEY_JSON, BACKUP_AGE_RECIPIENT, or POSTGRES_ROOT_USER)."
    exit 1
fi

SECONDS=0
HOSTNAME=$(hostname)

# --- Resilience: Container Recovery, Alerting & Cleanup Exit Trap ---
cleanup_and_alert() {
    local exit_code=$?
    set +e

    if [ -n "$STOPPED_CONTAINER" ]; then
        log_event "WARN" "Restarting container '$STOPPED_CONTAINER' during exit cleanup."
        docker start "$STOPPED_CONTAINER" >/dev/null 2>&1 || log_event "ERROR" "Failed to restart '$STOPPED_CONTAINER'!"
        STOPPED_CONTAINER=""
    fi

    local duration_minutes=$((SECONDS / 60))
    local duration_seconds=$((SECONDS % 60))
    local timestamp
    timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

    if [ -n "${BACKUP_DISCORD_WEBHOOK_URL:-}" ]; then
        if [ "$exit_code" -ne 0 ]; then
            log_event "ERROR" "Backup pipeline encountered a fatal error (rc=${exit_code}) after ${duration_minutes}m ${duration_seconds}s."
            local error_snippet
            error_snippet=$(tail -n "$ERROR_LOG_TAIL_LINES" "${BASE_DIR}/backups/logs/homelab_backup.log" 2>/dev/null | awk '{gsub(/["\\]/,"\\\\&"); printf "%s\\n", $0}')
            curl -s --max-time "$CURL_TIMEOUT_SECONDS" -H "Content-Type: application/json" -X POST -d "{
              \"embeds\": [{
                \"title\": \"🚨 Backup Failed (${HOSTNAME})\",
                \"description\": \"The backup script exited prematurely (prefix: ${RUN_PREFIX}). \\n\\n**Last Output:**\\n\`\`\`\\n${error_snippet}\`\`\`\",
                \"color\": ${DISCORD_COLOR_ERROR},
                \"timestamp\": \"${timestamp}\"
              }]
            }" "$BACKUP_DISCORD_WEBHOOK_URL" >/dev/null || true
        else
            log_event "INFO" "Backup pipeline executed successfully (prefix=${RUN_PREFIX}) in ${duration_minutes}m ${duration_seconds}s."
            curl -s --max-time "$CURL_TIMEOUT_SECONDS" -H "Content-Type: application/json" -X POST -d "{
              \"embeds\": [{
                \"title\": \"✅ Backup Complete (${HOSTNAME})\",
                \"description\": \"All Docker volumes and databases encrypted with age and uploaded to \`${RUN_PREFIX}/\` in ${duration_minutes}m ${duration_seconds}s.\",
                \"color\": ${DISCORD_COLOR_SUCCESS},
                \"timestamp\": \"${timestamp}\"
              }]
            }" "$BACKUP_DISCORD_WEBHOOK_URL" >/dev/null || true
        fi
    fi

    log_event "INFO" "Executing file cleanup and staging environment takedown."
    rm -rf "${BACKUP_ROOT:?}"/*
    if mountpoint -q "$BACKUP_ROOT"; then
        umount "$BACKUP_ROOT" || log_event "WARN" "Failed to cleanly unmount $BACKUP_ROOT."
    fi
}

trap 'cleanup_and_alert' EXIT

# --- Storage Layer: Idempotent tmpfs Mount with Disk Fallback ---
mkdir -p -m 0700 "$BACKUP_ROOT"
mkdir -p -m 0700 "$DOWNLOAD_ROOT"

if ! mountpoint -q "$BACKUP_ROOT"; then
    log_event "INFO" "Attempting to mount ${TMPFS_SIZE} tmpfs partition to $BACKUP_ROOT to preserve flash memory health."
    if ! mount -t tmpfs -o "size=${TMPFS_SIZE}" tmpfs "$BACKUP_ROOT"; then
        log_event "WARN" "tmpfs mounting failed. Spawning staging area directly on physical disk instead."
    fi
fi

# --- Security: Write-Only GCS Upload (Single Unique Timestamped Prefix, ifGenerationMatch=0) ---
upload_to_gcs() {
    local file_path="$1"
    local filename
    filename=$(basename "$file_path")

    log_event "INFO" "Uploading ${filename} to ${GCS_BUCKET}/${RUN_PREFIX}/${filename}"

    GCS_SA_KEY_JSON="$GCS_SA_KEY_JSON" python3 "${BASE_DIR}/scripts/gcs_upload.py" \
        --bucket "$GCS_BUCKET_NAME" \
        --object "${RUN_PREFIX}/${filename}" \
        --file "$file_path" \
        --staging-dir "$BACKUP_ROOT"
}

# --- Execution Matrix: Grouped by Container so Multi-Volume Services Stop/Start Once ---
# Format: "container|vol1:archive1,vol2:archive2"
CONTAINER_GROUPS=(
    # Tier 1: Peripheral & Observability Applications
    "jellyfin|jellyfin_config:jellyfin_config"
    "grafana|grafana_data:grafana_data"
    "portainer|portainer_data:portainer_data"
    "pgadmin|pgadmin_data:pgadmin_data"

    # Tier 2: State Services
    "unifi-db|unifi_db_data:unifi_db_data,unifi_config:unifi_config"

    # Tier 3: Core Edge Ingress & Network DNS
    "nginx-proxy-manager|npm_data:npm_data,npm_letsencrypt:npm_letsencrypt"
    "pihole|pihole_config:pihole_config,pihole_dnsmasq:pihole_dnsmasq"

    # Tier 4: Mission-Critical Secret Backend
    "vault|vault_data:vault_data"
)

log_event "INFO" "Starting scheduled asymmetric backup run (prefix=${RUN_PREFIX})."

# 1. DOCKER VOLUME BACKUPS LOOP (Streamed tar -> host pigz -> host age; zero unencrypted staging archives)
for group in "${CONTAINER_GROUPS[@]}"; do
    IFS='|' read -r container vol_specs <<< "$group"
    IFS=',' read -r -a pairs <<< "$vol_specs"

    was_running=$(docker inspect -f '{{.State.Running}}' "$container" 2>/dev/null || echo "false")
    if [ "$was_running" = "true" ]; then
        log_event "INFO" "Stopping container '${container}' for consistent snapshot."
        docker stop "$container" >/dev/null
        STOPPED_CONTAINER="$container"
    else
        log_event "WARN" "Container '${container}' was not running prior to backup."
    fi

    staged_files=()
    for pair in "${pairs[@]}"; do
        IFS=':' read -r volume archive_name <<< "$pair"
        out_file="${BACKUP_ROOT}/${archive_name}.tar.gz.age"
        log_event "INFO" "Streaming & encrypting volume '${volume}' -> ${archive_name}.tar.gz.age"
        docker run --rm \
            -v "${volume}:/source:ro" \
            alpine tar -cf - -C /source . \
            | pigz \
            | age -r "$BACKUP_AGE_RECIPIENT" -o "$out_file"
        staged_files+=("$out_file")
    done

    # Restart container immediately after all its volumes are snapshotted, BEFORE uploading over WAN
    if [ "$was_running" = "true" ]; then
        docker start "$container" >/dev/null
        STOPPED_CONTAINER=""
        log_event "INFO" "Restarted container '${container}'."
    fi

    for staged in "${staged_files[@]}"; do
        upload_to_gcs "$staged"
        rm -f "$staged"
    done
done

# 2. LOGICAL DATABASE BACKUP (Maintains postgres_logical.tar.gz -> postgres_logical.sql contract for deploy.yml)
log_event "INFO" "Initiating logical engine dump for postgres-core container."
docker exec postgres-core pg_dumpall -U "$POSTGRES_ROOT_USER" > "${BACKUP_ROOT}/postgres_logical.sql"
tar -cf - -C "$BACKUP_ROOT" postgres_logical.sql \
    | pigz \
    | age -r "$BACKUP_AGE_RECIPIENT" -o "${BACKUP_ROOT}/postgres_logical.tar.gz.age"
rm -f "${BACKUP_ROOT}/postgres_logical.sql"
upload_to_gcs "${BACKUP_ROOT}/postgres_logical.tar.gz.age"
rm -f "${BACKUP_ROOT}/postgres_logical.tar.gz.age"

# 3. NATIVE UNIFI BACKUPS
log_event "INFO" "Backing up native UniFi .unf backup files."
UNIFI_BACKUP_DIR="${BASE_DIR}/services/core/unifi-controller/config/data/backup/autobackup"
if [ -d "$UNIFI_BACKUP_DIR" ]; then
    tar -cf - -C "$UNIFI_BACKUP_DIR" . \
        | pigz \
        | age -r "$BACKUP_AGE_RECIPIENT" -o "${BACKUP_ROOT}/unifi_autobackups.tar.gz.age"
    upload_to_gcs "${BACKUP_ROOT}/unifi_autobackups.tar.gz.age"
    rm -f "${BACKUP_ROOT}/unifi_autobackups.tar.gz.age"
else
    log_event "WARN" "UniFi backup directory not found. Skipping."
fi

exit 0