#!/bin/bash
################################################################################
# deploy.sh — operator-side deploy helper (urdu-voice-infra)
#
# Pull latest image(s) and recreate service(s) with a health wait. Tags the
# previous image as uv-<svc>:backup so rollback.sh can restore it.
#
# Reconciled to the SPLIT-compose layout (one file per plane):
#   COMPOSE_AGENT=docker-compose-agent.yml        (agent, agent-monitor, qdrant)
#   COMPOSE_PLATFORM=docker-compose-platform.yml  (api, dashboard, mongodb, redis, ...)
#   COMPOSE_MONITORING=docker-compose-monitoring.yml (prometheus, grafana, ...)
# Override these env vars if your filenames/paths differ.
#
# Usage:
#   ./deploy.sh <target>
# Targets:
#   agent | platform | monitoring        (whole plane)
#   api | dashboard                      (single platform service)
#   agent-only                           (just the agent container, not monitor)
################################################################################
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log_info()    { echo -e "${BLUE}[INFO]${NC} $1"; }
log_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
log_warning() { echo -e "${YELLOW}[WARNING]${NC} $1"; }
log_error()   { echo -e "${RED}[ERROR]${NC} $1"; }

DEPLOYMENT_TIMEOUT=300

COMPOSE_AGENT="${COMPOSE_AGENT:-docker-compose-agent.yml}"
COMPOSE_PLATFORM="${COMPOSE_PLATFORM:-docker-compose-platform.yml}"
COMPOSE_MONITORING="${COMPOSE_MONITORING:-docker-compose-monitoring.yml}"

dc() { docker compose "$@"; }

# Back up the current image of a container so rollback.sh can restore it.
backup_container() {
  local svc=$1
  local current_image
  current_image=$(docker inspect --format='{{.Config.Image}}' "uv-${svc}" 2>/dev/null || echo "")
  if [ -n "$current_image" ]; then
    docker tag "$current_image" "uv-${svc}:backup"
    log_success "Backed up uv-${svc} -> uv-${svc}:backup"
  else
    log_warning "No running uv-${svc}, skipping backup"
  fi
}

# Recreate one service from a given compose file, waiting until it is running.
deploy_service() {
  local compose_file=$1 svc=$2
  log_info "Deploying $svc (from $compose_file)..."
  backup_container "$svc"
  dc -f "$compose_file" pull "$svc" || true
  dc -f "$compose_file" up -d --no-deps --force-recreate --pull always "$svc"

  local timeout=$DEPLOYMENT_TIMEOUT
  while [ $timeout -gt 0 ]; do
    if docker ps --format '{{.Names}}' | grep -q "^uv-${svc}$"; then
      log_success "uv-${svc} is running"
      return 0
    fi
    sleep 2; timeout=$((timeout - 2))
  done
  log_error "$svc failed to start within timeout"
  return 1
}

deploy_platform() {
  log_info "Deploying platform (api + dashboard)..."
  deploy_service "$COMPOSE_PLATFORM" api
  sleep 10
  deploy_service "$COMPOSE_PLATFORM" dashboard
  log_success "Platform deployed"
}

deploy_agent() {
  log_info "Deploying agent plane..."
  deploy_service "$COMPOSE_AGENT" agent
  sleep 5
  deploy_service "$COMPOSE_AGENT" agent-monitor || log_warning "agent-monitor did not come up; agent itself is deployed"
  log_success "Agent plane deployed"
}

deploy_monitoring() {
  log_info "Deploying monitoring (prometheus + grafana)..."
  for svc in prometheus grafana; do
    dc -f "$COMPOSE_MONITORING" pull "$svc" || true
    dc -f "$COMPOSE_MONITORING" up -d --no-deps --force-recreate "$svc"
    sleep 5
  done
  log_info "Reloading Prometheus config..."
  docker exec uv-prometheus kill -HUP 1 || true
  log_success "Monitoring updated"
}

main() {
  local target=${1:-""}
  if [ -z "$target" ]; then
    log_error "Usage: $0 <agent|platform|monitoring|api|dashboard|agent-only>"
    exit 1
  fi
  log_info "Deploy target: $target  ($(date '+%Y-%m-%d %H:%M:%S'))"
  case "$target" in
    platform)    deploy_platform ;;
    agent)       deploy_agent ;;
    monitoring)  deploy_monitoring ;;
    api|dashboard) deploy_service "$COMPOSE_PLATFORM" "$target" ;;
    agent-only)  deploy_service "$COMPOSE_AGENT" agent ;;
    *)           log_error "Unknown target: $target"; exit 1 ;;
  esac
  log_success "Deployment completed!"
  log_info "Run: ./scripts/health-check.sh $target"
}

main "$@"
