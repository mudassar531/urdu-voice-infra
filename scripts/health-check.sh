#!/bin/bash
################################################################################
# health-check.sh — verify Urdu Voice services after deploy (urdu-voice-infra)
#
# Checks container status, Docker health, and HTTP/metrics endpoints.
#
# PORTS (drift fixed vs the original NavAI script):
#   api        -> 3000 /health   + 9091 /metrics
#   dashboard  -> 8080  (was 3001)
#   grafana    -> 3200 /api/health  (was 3002)
#   agent      -> 8082 /health   (health/metrics port; 8088 is outbound-only)
#   prometheus -> 9090 /-/healthy
#   loki       -> 3100 /ready
#
# Usage: ./health-check.sh <all|agent|platform|monitoring|api|dashboard|mongodb|redis|prometheus|grafana|loki>
################################################################################
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log_info()    { echo -e "${BLUE}[INFO]${NC} $1"; }
log_success() { echo -e "${GREEN}[✓]${NC} $1"; }
log_warning() { echo -e "${YELLOW}[!]${NC} $1"; }
log_error()   { echo -e "${RED}[✗]${NC} $1"; }

MAX_RETRIES=10; RETRY_INTERVAL=5; TIMEOUT=60

check_container_running() {
  local c=$1
  if docker ps --format '{{.Names}}' | grep -q "^${c}$"; then
    log_success "Container $c is running"; return 0
  fi
  log_error "Container $c is not running"; return 1
}

check_container_health() {
  local c=$1
  local h; h=$(docker inspect --format='{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$c" 2>/dev/null || echo "none")
  if [ "$h" = "healthy" ]; then log_success "Container $c is healthy"; return 0
  elif [ "$h" = "none" ]; then log_warning "Container $c has no healthcheck"; return 0
  else log_error "Container $c health: $h"; return 1; fi
}

check_http() {
  local url=$1 desc=$2 retries=0
  log_info "Checking $desc at $url..."
  while [ $retries -lt $MAX_RETRIES ]; do
    if curl -f -s -m $TIMEOUT "$url" > /dev/null 2>&1; then
      log_success "$desc is responding"; return 0
    fi
    retries=$((retries + 1))
    [ $retries -lt $MAX_RETRIES ] && { log_warning "Retry $retries/$MAX_RETRIES for $desc..."; sleep $RETRY_INTERVAL; }
  done
  log_error "$desc not responding after $MAX_RETRIES attempts"; return 1
}

check_api() {
  log_info "Checking API..."
  check_container_running "uv-api" || return 1
  check_container_health "uv-api" || return 1
  check_http "http://localhost:3000/health" "API /health" || return 1
  check_http "http://localhost:9091/metrics" "API /metrics" || return 1
  log_success "API healthy"; return 0
}

check_dashboard() {
  log_info "Checking Dashboard..."
  check_container_running "uv-dashboard" || return 1
  check_http "http://localhost:8080" "Dashboard" || return 1   # FIXED: 8080 (was 3001)
  log_success "Dashboard healthy"; return 0
}

check_mongodb() {
  log_info "Checking MongoDB..."
  check_container_running "uv-mongodb" || return 1
  check_container_health "uv-mongodb" || return 1
  if docker exec uv-mongodb mongosh --eval "db.adminCommand('ping')" > /dev/null 2>&1; then
    log_success "MongoDB accepting connections"
  else log_error "MongoDB not accepting connections"; return 1; fi
}

check_redis() {
  log_info "Checking Redis..."
  check_container_running "uv-redis" || return 1
  check_container_health "uv-redis" || return 1
  if docker exec uv-redis redis-cli ping > /dev/null 2>&1; then
    log_success "Redis accepting connections"
  else log_error "Redis not accepting connections"; return 1; fi
}

check_agent() {
  log_info "Checking Agent..."
  check_container_running "uv-agent" || return 1
  check_http "http://localhost:8082/health" "Agent /health" || return 1   # 8082 health port
  check_http "http://localhost:8082/metrics" "Agent /metrics" || return 1
  log_success "Agent healthy"; return 0
}

check_prometheus() {
  log_info "Checking Prometheus..."
  check_container_running "uv-prometheus" || return 1
  check_container_health "uv-prometheus" || return 1
  check_http "http://localhost:9090/-/healthy" "Prometheus" || return 1
  local down; down=$(curl -s http://localhost:9090/api/v1/targets 2>/dev/null | jq -r '.data.activeTargets[] | select(.health=="down") | .scrapeUrl' 2>/dev/null | wc -l | tr -d ' ')
  if [ "${down:-0}" -gt 0 ]; then
    log_warning "Prometheus has $down targets down"
    curl -s http://localhost:9090/api/v1/targets | jq -r '.data.activeTargets[] | select(.health=="down") | .scrapeUrl' 2>/dev/null || true
  else log_success "All Prometheus targets healthy"; fi
  return 0
}

check_grafana() {
  log_info "Checking Grafana..."
  check_container_running "uv-grafana" || return 1
  check_container_health "uv-grafana" || return 1
  check_http "http://localhost:3200/api/health" "Grafana" || return 1   # FIXED: 3200 (was 3002)
  log_success "Grafana healthy"; return 0
}

check_loki() {
  log_info "Checking Loki..."
  check_container_running "uv-loki" || return 1
  check_http "http://localhost:3100/ready" "Loki" || return 1
  log_success "Loki healthy"; return 0
}

check_platform()   { local ok=true; check_mongodb||ok=false; check_redis||ok=false; check_api||ok=false; check_dashboard||ok=false; $ok; }
check_agent_plane(){ check_agent; }
check_monitoring() { local ok=true; check_prometheus||ok=false; check_grafana||ok=false; $ok; }

main() {
  local target=${1:-"all"}
  log_info "Health checks: $target  ($(date '+%Y-%m-%d %H:%M:%S'))"
  local rc=0
  case "$target" in
    all)        check_platform||rc=1; check_agent_plane||rc=1; check_monitoring||rc=1 ;;
    platform)   check_platform||rc=1 ;;
    agent)      check_agent_plane||rc=1 ;;
    monitoring) check_monitoring||rc=1 ;;
    api)        check_api||rc=1 ;;
    dashboard)  check_dashboard||rc=1 ;;
    mongodb)    check_mongodb||rc=1 ;;
    redis)      check_redis||rc=1 ;;
    prometheus) check_prometheus||rc=1 ;;
    grafana)    check_grafana||rc=1 ;;
    loki)       check_loki||rc=1 ;;
    *) log_error "Unknown target: $target"; exit 1 ;;
  esac
  [ $rc -eq 0 ] && log_success "All health checks passed!" || log_error "Some health checks failed"
  exit $rc
}

main "$@"
