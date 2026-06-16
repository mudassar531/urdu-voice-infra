#!/usr/bin/env bash
# ============================================================================
# run_mongodb_backup.sh — MongoDB -> age-encrypt -> GCS (urdu-voice-infra)
# ============================================================================
# Host-level backup job (run by the systemd timer in ../ops/systemd).
# Flow: mongodump --archive --gzip | age --encrypt -r <recipient> | gcloud storage cp
# Writes Prometheus textfile metrics so the staleness alerts in
# ../monitoring/alert-rules.yml can fire if backups stop.
#
# Required env (from EnvironmentFile, e.g. /opt/urdu-voice/.env):
#   MONGODB_URI, BACKUP_GCS_BUCKET, BACKUP_SERVICE_ACCOUNT_JSON, BACKUP_AGE_RECIPIENT
# Optional: BACKUP_DIR, BACKUP_GCS_PREFIX, BACKUP_GCP_PROJECT, BACKUP_TEXTFILE_DIR
# Requires: mongodump, age, gcloud.
# NO real bucket/project/paths are committed — all come from env.
# ============================================================================
set -euo pipefail

umask 077

readonly BACKUP_KIND="${1:-daily}"
readonly NOW_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
readonly EPOCH_NOW="$(date -u +%s)"
readonly TIMESTAMP="$(date -u +%Y%m%dT%H%M%SZ)"

require_env() {
  local key="$1"
  if [[ -z "${!key:-}" ]]; then
    echo "Missing required environment variable: ${key}" >&2
    exit 1
  fi
}

require_cmd() {
  local name="$1"
  if ! command -v "$name" >/dev/null 2>&1; then
    echo "Required command not found: ${name}" >&2
    exit 1
  fi
}

write_metric() {
  local success="$1"
  local textfile_dir="${BACKUP_TEXTFILE_DIR:-/var/lib/node_exporter/textfile_collector}"
  # Metric names kept as navai_backup_* for drop-in compatibility with
  # ../monitoring/alert-rules.yml. Rename in both files together if desired.
  local metric_file="${textfile_dir}/urdu_voice_backup.prom"
  local tmp_file="${metric_file}.tmp"
  local previous_success_timestamp=""

  if [[ -f "$metric_file" ]]; then
    previous_success_timestamp="$(awk '/^navai_backup_last_success_timestamp_seconds / {print $2}' "$metric_file" | tail -n 1)"
  fi

  mkdir -p "$textfile_dir"

  {
    echo "# HELP navai_backup_last_run_timestamp_seconds Unix timestamp of the most recent backup attempt."
    echo "# TYPE navai_backup_last_run_timestamp_seconds gauge"
    echo "navai_backup_last_run_timestamp_seconds ${EPOCH_NOW}"
    echo "# HELP navai_backup_last_run_success Whether the most recent backup attempt succeeded."
    echo "# TYPE navai_backup_last_run_success gauge"
    echo "navai_backup_last_run_success ${success}"

    if [[ "$success" == "1" || -n "$previous_success_timestamp" ]]; then
      echo "# HELP navai_backup_last_success_timestamp_seconds Unix timestamp of the most recent successful backup."
      echo "# TYPE navai_backup_last_success_timestamp_seconds gauge"
      if [[ "$success" == "1" ]]; then
        echo "navai_backup_last_success_timestamp_seconds ${EPOCH_NOW}"
      else
        echo "navai_backup_last_success_timestamp_seconds ${previous_success_timestamp}"
      fi
    fi

    if [[ "$success" == "1" ]]; then
      echo "# HELP navai_backup_last_archive_bytes Size in bytes of the last uploaded encrypted archive."
      echo "# TYPE navai_backup_last_archive_bytes gauge"
      echo "navai_backup_last_archive_bytes ${ARCHIVE_BYTES:-0}"
    fi
  } >"$tmp_file"

  mv "$tmp_file" "$metric_file"
}

cleanup() {
  rm -f "${ARCHIVE_PATH:-}" "${ENCRYPTED_PATH:-}"
}

on_error() {
  write_metric 0 || true
  cleanup
}

trap on_error ERR
trap cleanup EXIT

require_env MONGODB_URI
require_env BACKUP_GCS_BUCKET
require_env BACKUP_SERVICE_ACCOUNT_JSON
require_env BACKUP_AGE_RECIPIENT

require_cmd mongodump
require_cmd age
require_cmd gcloud

export GOOGLE_APPLICATION_CREDENTIALS="${BACKUP_SERVICE_ACCOUNT_JSON}"

readonly BACKUP_ROOT="${BACKUP_DIR:-/opt/urdu-voice/backups/mongodb}"
readonly BACKUP_GCS_PREFIX="${BACKUP_GCS_PREFIX:-urduvoice}"
readonly ARCHIVE_BASENAME="mongo-${TIMESTAMP}.archive.gz"
readonly ARCHIVE_PATH="${BACKUP_ROOT}/${ARCHIVE_BASENAME}"
readonly ENCRYPTED_PATH="${ARCHIVE_PATH}.age"

mkdir -p "$BACKUP_ROOT"

if [[ -n "${BACKUP_GCP_PROJECT:-}" ]]; then
  gcloud auth activate-service-account --key-file="${BACKUP_SERVICE_ACCOUNT_JSON}" --project="${BACKUP_GCP_PROJECT}" >/dev/null
else
  gcloud auth activate-service-account --key-file="${BACKUP_SERVICE_ACCOUNT_JSON}" >/dev/null
fi

echo "[backup] Starting MongoDB dump at ${NOW_UTC}"
mongodump \
  --uri="${MONGODB_URI}" \
  --archive="${ARCHIVE_PATH}" \
  --gzip

age --encrypt \
  -r "${BACKUP_AGE_RECIPIENT}" \
  -o "${ENCRYPTED_PATH}" \
  "${ARCHIVE_PATH}"

ARCHIVE_BYTES="$(wc -c < "${ENCRYPTED_PATH}" | tr -d ' ')"
readonly DAILY_OBJECT="gs://${BACKUP_GCS_BUCKET}/${BACKUP_GCS_PREFIX}/daily/${TIMESTAMP}.archive.gz.age"

echo "[backup] Uploading daily archive to ${DAILY_OBJECT}"
gcloud storage cp "${ENCRYPTED_PATH}" "${DAILY_OBJECT}"

if [[ "$(date -u +%u)" == "7" ]]; then
  readonly WEEKLY_OBJECT="gs://${BACKUP_GCS_BUCKET}/${BACKUP_GCS_PREFIX}/weekly/${TIMESTAMP}.archive.gz.age"
  echo "[backup] Uploading weekly archive to ${WEEKLY_OBJECT}"
  gcloud storage cp "${ENCRYPTED_PATH}" "${WEEKLY_OBJECT}"
fi

if [[ "$(date -u +%d)" == "01" ]]; then
  readonly MONTHLY_OBJECT="gs://${BACKUP_GCS_BUCKET}/${BACKUP_GCS_PREFIX}/monthly/${TIMESTAMP}.archive.gz.age"
  echo "[backup] Uploading monthly archive to ${MONTHLY_OBJECT}"
  gcloud storage cp "${ENCRYPTED_PATH}" "${MONTHLY_OBJECT}"
fi

if [[ "${BACKUP_KIND}" == "manual" ]]; then
  readonly MANUAL_OBJECT="gs://${BACKUP_GCS_BUCKET}/${BACKUP_GCS_PREFIX}/manual/${TIMESTAMP}.archive.gz.age"
  echo "[backup] Uploading manual archive to ${MANUAL_OBJECT}"
  gcloud storage cp "${ENCRYPTED_PATH}" "${MANUAL_OBJECT}"
fi

write_metric 1
echo "[backup] MongoDB backup completed successfully"
