#!/bin/bash
################################################################################
# rollback.sh — restore a service to its uv-<svc>:backup image (urdu-voice-infra)
#
# deploy.sh tags the previous image as uv-<svc>:backup before each deploy.
# This script restores that image and restarts the service, then verifies via
# health-check.sh.
#
# Usage:
#   ./rollback.sh <service>
# Services: api | dashboard | agent | agent-monitor | mongodb | redis | prometheus | grafana
################################################################################
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log_info()    { echo -e "${BLUE}[INFO]${NC} $1"; }
log_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
log_warning() { echo -e "${YELLOW}[WARNING]${NC} $1"; }
log_error()   { echo -e "${RED}[ERROR]${NC} $1"; }

ROLLBACK_TIMEOUT=120
# Where rollback metadata is written. Adjust to your install path.
ROLLBACK_DIR="${ROLLBACK_DIR:-/opt/urdu-voice/rollbacks}"

# Map a service name to the compose file that owns it.
compose_for() {
  case "$1" in
    api|dashboard|mongodb|redis|node-exporter|cadvisor|promtail) echo "${COMPOSE_PLATFORM:-docker-compose-platform.yml}" ;;
    agent|agent-monitor|qdrant) echo "${COMPOSE_AGENT:-docker-compose-agent.yml}" ;;
    prometheus|grafana|loki|alertmanager|caddy) echo "${COMPOSE_MONITORING:-docker-compose-monitoring.yml}" ;;
    *) echo "" ;;
  esac
}

check_backup_exists() {
  local svc=$1
  if docker images --format '{{.Repository}}:{{.Tag}}' | grep -q "^uv-${svc}:backup$"; then
    log_success "Backup image found: uv-${svc}:backup"; return 0
  fi
  log_error "No backup image uv-${svc}:backup found — cannot rollback"; return 1
}

rollback_to_backup() {
  local svc=$1 compose_file=$2
  local container="uv-${svc}"
  log_info "Rolling back $svc..."
  docker compose -f "$compose_file" stop "$svc" 2>/dev/null || true
  # Point the running tag at the backup image then recreate.
  docker tag "uv-${svc}:backup" "${container}:current"
  docker compose -f "$compose_file" up -d --no-deps "$svc"

  local timeout=$ROLLBACK_TIMEOUT
  while [ $timeout -gt 0 ]; do
    if docker ps --format '{{.Names}}' | grep -q "^${container}$"; then
      log_success "$svc running on backup image"; return 0
    fi
    sleep 2; timeout=$((timeout - 2))
  done
  log_error "$svc failed to start on backup image"; return 1
}

verify_rollback() {
  local svc=$1
  sleep 10
  if [ -f "./scripts/health-check.sh" ]; then
    if ./scripts/health-check.sh "$svc"; then
      log_success "Rollback verified for $svc"; return 0
    fi
    log_error "Rollback verification failed for $svc"; return 1
  fi
  log_warning "health-check.sh not found; skipping verification"; return 0
}

save_metadata() {
  local svc=$1
  mkdir -p "$ROLLBACK_DIR"
  local f="$ROLLBACK_DIR/${svc}_$(date +%Y%m%d_%H%M%S).json"
  cat > "$f" <<EOF
{
  "service": "$svc",
  "timestamp": "$(date -u +"%Y-%m-%dT%H:%M:%SZ")",
  "backup_image": "uv-${svc}:backup",
  "triggered_by": "${USER:-unknown}"
}
EOF
  log_info "Rollback metadata: $f"
}

main() {
  local svc=${1:-""}
  if [ -z "$svc" ]; then
    log_error "Usage: $0 <api|dashboard|agent|agent-monitor|mongodb|redis|prometheus|grafana>"
    exit 1
  fi
  local compose_file; compose_file=$(compose_for "$svc")
  if [ -z "$compose_file" ]; then
    log_error "Unknown service: $svc"; exit 1
  fi

  log_info "=== Rollback $svc ($compose_file) — $(date '+%Y-%m-%d %H:%M:%S') ==="

  if [ -t 0 ]; then
    read -p "Rollback $svc to its backup image? (yes/no): " confirm
    [ "$confirm" = "yes" ] || { log_warning "Cancelled"; exit 0; }
  fi

  check_backup_exists "$svc" || exit 1
  if rollback_to_backup "$svc" "$compose_file"; then
    verify_rollback "$svc" || log_warning "Rollback done but verification failed"
    save_metadata "$svc"
    log_success "=== Rollback complete: $svc on previous image ==="
    exit 0
  fi
  log_error "=== Rollback failed for $svc ==="
  docker logs "uv-${svc}" --tail 50 || true
  exit 1
}

main "$@"
