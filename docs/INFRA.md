> **NOTE (urdu-voice-infra blueprint):** This document was copied from the
> NavAI architecture research and **genericized** — every real IP, host,
> carrier name, phone number, GCS bucket, LiveKit project/trunk/dispatch id, and
> Telegram token has been replaced with a `<PLACEHOLDER>`. The `+998…` /
> `_998…` strings that remain are dialplan *patterns* shown to illustrate the
> Uzbekistan→Pakistan numbering-plan migration (the PK plan is `_+92…`).

# 07 — Platform Deployment, Infrastructure & Monitoring

Complete map of how the NavAI voice-agent SaaS platform is deployed, run, observed, and recovered. Sourced from `/Users/mudassar/Desktop/nov-ai/platform`: the two compose stacks, `monitoring/`, `ops/`, `scripts/`, `.github/workflows/`, and `docs/`.

> **Scope note.** This blueprint covers the *platform* repo (API, Dashboard, MongoDB, Redis) and the *monitoring* stack that runs alongside it. The Python voice agents (Youth + Finance) live in a separate `docker-compose-agents.yml` on VM1 and are referenced here only as scrape targets / deploy peers — they are not defined in the files surveyed.

---

## 0. Topology at a glance

Three logical VMs (GCP, `<YOUR_DOMAIN>` / `<YOUR_DOMAIN>`):

| VM | Role | IP (from configs) | Key containers / ports |
| --- | --- | --- | --- |
| **VM1** | Voice agents | `<AGENT_VM_IP>` | youth agent (HTTP `8082`, metrics `9092`→9090), finance agent (HTTP `8083`, metrics `9093`→9091), node-exporter `9100`, cAdvisor `8081`, promtail |
| **VM2** | Platform | `<PLATFORM_VM_IP>` (Prometheus also calls `<PLATFORM_HOST>`) | api `3000`+metrics `9091`, dashboard `8080`/`3001`→80, mongodb `27017`, redis `6379`, node-exporter `9100`, cAdvisor `8081`, promtail |
| **VM3** | Monitoring | `<MONITORING_VM_IP>` / `<MONITORING_HOST>` | prometheus `9090`, grafana `3200`, (profile-`full`: loki `3100`, alertmanager `9093`, caddy `80/443`), optional langfuse `3300` |

External model services (referenced in `.env.example`, not part of compose): NavAI STT `<STT_HOST_IP>:8080`, Operator STT `<OPERATOR_STT_HOST_IP>:8080`, NavAI TTS `<TTS_HOST_IP>:8080`, Qdrant `:6333`, LiveKit Cloud (SIP), Gemini.

A real subtlety: the monitoring stack is documented as "runs alongside `docker-compose-platform.yml` on the same VM" (header comment in `docker-compose-monitoring.yml`), but `prometheus.yml` scrapes VM1/VM2/VM3 as separate hosts and `promtail` defaults to shipping cross-VM to `<MONITORING_HOST>:3100` / `<MONITORING_VM_IP>:3100`. The deployment docs (`CICD_SETUP.md`, `DEPLOYMENT_QUICK_REFERENCE.md`) describe a 3-VM split; the compose comments describe a collapsed single-VM observability box. Both modes are supported by the same files — Grafana listens on `3200` specifically so it does not collide with the platform API on `3000` when co-located.

---

## 1. Platform compose stack — `docker-compose-platform.yml`

Network: single bridge `navai-platform-network` (compose `default`). All services attach to it; cross-container DNS uses service names (`mongodb`, `redis`, `api`).

Volumes (named, local driver): `mongodb_data`, `redis_data`.

Every service has CPU caps (both `cpus:` and `deploy.resources.limits.cpus`) and `json-file` logging with `max-size`/`max-file` rotation. Restart policy is `unless-stopped` throughout.

### 1.1 mongodb (`navai-mongodb`)
- Image `mongo:7.0`, CPU cap `1.00`.
- Env: `MONGO_INITDB_ROOT_USERNAME=${MONGO_USER:-navai}`, `MONGO_INITDB_ROOT_PASSWORD=${MONGO_PASSWORD:-changeme_mongo_pw}`, `MONGO_INITDB_DATABASE=navai`.
- Volumes: `mongodb_data:/data/db` (persistent) + `./backups/mongodb:/backups` (host bind for restores).
- Port `27017:27017` published on host (used by the systemd backup job and ops tooling).
- Healthcheck: `mongosh --eval "db.adminCommand('ping')"`, 10s interval, 5 retries, 30s start period.

### 1.2 redis (`navai-redis`)
- Image `redis:7-alpine`, CPU cap `0.35`.
- Command: `redis-server --requirepass ${REDIS_PASSWORD:?...}` — `REDIS_PASSWORD` is a **hard-required** var (compose errors if unset).
- Volume `redis_data:/data`. Port `6379:6379`.
- Healthcheck: `redis-cli --no-auth-warning -a $REDIS_PASSWORD ping`.

### 1.3 api (`navai-api`, Node.js)
- Image `${DOCKER_REGISTRY:-ghcr.io}/${GITHUB_REPOSITORY:-<OWNER>/<PLATFORM_REPO>}/api:${IMAGE_TAG:-latest}`; local build context `./services/api`.
- `extra_hosts: host.docker.internal:host-gateway` (so it can reach host-published agent/Qdrant/Prometheus ports).
- Loads `.env` via `env_file`, plus an explicit `environment:` block that **overrides/derives** wiring:
  - `NODE_ENV=production`, `PORT=3000`.
  - `MONGODB_URI=mongodb://${MONGO_USER}:${MONGO_PASSWORD}@mongodb:27017/navai?authSource=admin` (built from the same creds the mongo container uses).
  - Redis: `REDIS_URL=redis://:${REDIS_PASSWORD}@redis:6379`, `REDIS_HOST=redis`, `REDIS_PORT=6379`.
  - JWT: `JWT_SECRET` (required), `JWT_ALGORITHM=${...:-RS256}`, `JWT_PRIVATE_KEY`/`JWT_PUBLIC_KEY`, access `15m` / refresh `7d`.
  - `CORS_ORIGIN`, `INTERNAL_API_KEY` (required), `GEMINI_API_KEY`.
  - PBX: `PBX_DOMAIN` (default `<CARRIER_SIP_HOST>`), `PBX_API_KEY`, `PBX_NUMBER`.
  - `METRICS_PORT=9091`.
  - **System-health dashboard sources** — the API aggregates these for its own `/system-health` view: `SYSTEM_HEALTH_AGENT_URL` (`host.docker.internal:8082/health`), `_QDRANT_URL` (`:6333/healthz`), `_PROMETHEUS_URL` (`:9090`), `_GRAFANA_URL` (`:3200/api/health`), `_CADVISOR_URL` (`cadvisor:8080/metrics`), `_NODE_EXPORTER_URL` (`node-exporter:9100/metrics`), plus optional `_AGENT_MONITOR_STATE_PATH` / `_SIP_STATUS_URL`.
  - **Langfuse**: `LANGFUSE_BASE_URL` (`http://navai-langfuse-web:3000`), `LANGFUSE_PUBLIC_KEY`, `LANGFUSE_SECRET_KEY`, `LANGFUSE_ENVIRONMENT=prod` — read by the API to power metrics from LiveKit traces.
- Ports: `3000:3000` (HTTP) and `9091:9091` (Prometheus metrics).
- `depends_on` mongodb + redis with `condition: service_healthy`.
- Healthcheck: `wget --spider http://localhost:3000/health`, 30s/10s/3 retries, 40s start.

### 1.4 dashboard (`navai-dashboard`, React/Nginx)
- Image `.../dashboard:${IMAGE_TAG:-latest}`; build `./services/dashboard`.
- Env `VITE_API_URL=${VITE_API_URL:-http://<PLATFORM_HOST>:3000}` (build/runtime API base; CI README notes the dashboard normally talks to the API through an nginx relative proxy, so no build-time URL injection is required).
- Ports: `8080:80` **and** `3001:80` (two host ports → same nginx). Smoke tests hit `8080`; the older health-check script hits `3001`.
- `depends_on: api (service_healthy)`. Healthcheck `curl -f http://localhost:80`.

### 1.5 VM-level monitoring agents (defined in the *platform* compose, not the monitoring one)
- **node-exporter** (`navai-node-exporter`, `prom/node-exporter:latest`): port `9100`, mounts `/proc`,`/sys`,`/` read-only, and `--collector.textfile.directory=/var/lib/node_exporter/textfile_collector` (this is how the MongoDB backup metric reaches Prometheus).
- **cadvisor** (`navai-cadvisor`, `gcr.io/cadvisor/cadvisor:latest`): port `8081:8080`, `privileged: true`, mounts docker/sys/disk; exposes per-container metrics.
- **promtail** (`<OWNER>mtail`, `grafana/promtail:3.0.0`): mounts docker container logs + socket + `./monitoring/promtail-config.yml`; `LOKI_URL=${LOKI_URL:-http://<MONITORING_HOST>:3100}`; runs with `-config.expand-env=true`.

> Important ownership note: node-exporter, cAdvisor and promtail are **owned by the platform compose** and deliberately **not** re-declared in `docker-compose-monitoring.yml` (a comment explains this would collide on `container_name` and host port).

---

## 2. Monitoring compose stack — `docker-compose-monitoring.yml`

Networks: `default` = `navai-monitoring-network`; plus two **external** networks joined for cross-stack DNS — `platform` (`${NAVAI_PLATFORM_NETWORK:-navai-platform-network}`) and `agent` (`${NAVAI_AGENT_NETWORK:-navai-agent_navai}`). Langfuse-web aliases itself as `navai-langfuse-web` on all three so the API and agents can resolve it.

Profiles gate what actually starts:
- **default `up -d`** → `prometheus` + `grafana` only.
- **`--profile full`** → adds `loki`, `promtail` (as `<OWNER>mtail-monitoring`), `alertmanager`, `caddy`.
- **`--profile langfuse`** → adds the full Langfuse stack (postgres, clickhouse, minio, redis, worker, web).

Named volumes: `prometheus_data`, `grafana_data`, `loki_data`, `alertmanager_data`, `caddy_data`, `caddy_config`, and the langfuse_* set. These persist across deploys — metrics, dashboards and traces survive redeploys.

### 2.1 prometheus (`<OWNER>metheus`)
- `prom/prometheus:v2.47.0`, caps 0.5 CPU / 512M.
- Flags: config `/etc/prometheus/prometheus.yml`, TSDB `/prometheus`, **retention 30d**, `--web.enable-lifecycle` (allows `kill -HUP`/`/-/reload` used by `deploy.sh deploy_monitoring`).
- Mounts `prometheus.yml` + `alert-rules.yml` read-only, `prometheus_data` writable. Port `9090`.

#### Scrape targets (`monitoring/prometheus.yml`)
Global `scrape_interval: 30s`, `external_labels: {environment, cluster=navai-voice-agent}`. Alertmanager target `alertmanager:9093`. Rule file `/etc/prometheus/alert-rules.yml`.

| Job | Target | Labels | Notes |
| --- | --- | --- | --- |
| `voice-agent-tenant-1` | `<AGENT_VM_IP>:9092` | agent_type=<tenant-1>, ministry=<tenant-1-slug>, vm1 | 15s scrape, Python `prometheus_client` |
| `voice-agent-tenant-2` | `<AGENT_VM_IP>:9093` | agent_type=<tenant-2>, ministry=<tenant-2-slug>, vm1 | 15s scrape |
| `navai-api` | `<PLATFORM_VM_IP>:9091` | vm2 | Node.js `prom-client`, 30s |
| `prometheus` | `localhost:9090` | — | self, 60s |
| `node-vm1-voice-agents` | `<AGENT_VM_IP>:9100` | vm1, role=voice-agents | node-exporter |
| `node-vm2-platform` | `<PLATFORM_VM_IP>:9100` | vm2, role=platform | node-exporter (backup metric lives here) |
| `node-vm3-monitoring` | `localhost:9100` | vm3, role=monitoring | node-exporter |
| `cadvisor-vm1` | `<AGENT_VM_IP>:8081` | vm1 | container metrics |
| `cadvisor-vm2` | `<PLATFORM_VM_IP>:8081` | vm2 | container metrics |

Commented-out (not active): `mongodb_exporter:9216`, `redis_exporter:9121`, and a blackbox-exporter HTTP probe for the **GPU STT (`<STT_HOST_IP>:8080`) and TTS (`<TTS_HOST_IP>:8080`)** services. GPU STT/TTS health today is surfaced via the API's `navai_external_service_health` metric (see Grafana ops dashboard) rather than a direct Prometheus probe.

### 2.2 grafana (`navai-grafana`)
- `grafana/grafana:10.2.0`, caps 0.4 CPU / 256M. **Listens on `3200`** (`GF_SERVER_HTTP_PORT=3200`) to avoid colliding with the API on 3000 when co-located. Port `3200:3200`.
- Admin `${GRAFANA_USER:-admin}` / `${GRAFANA_PASSWORD:-changeme_grafana_pw}`, sign-up disabled, `GF_SERVER_ROOT_URL=${GRAFANA_ROOT_URL:-https://<MONITORING_HOST>}`, plugins `grafana-clock-panel,grafana-piechart-panel`, anonymous access off by default.
- Mounts `grafana_data` + `./monitoring/grafana/provisioning` (datasources + dashboards) read-only. `depends_on prometheus (healthy)`.

#### Provisioned datasources (`grafana/provisioning/datasources/datasources.yml`)
- **Prometheus** (uid `prometheus`, default, `http://prometheus:9090`, POST method, high cache).
- **Loki** (uid `loki`, `http://loki:3100`, maxLines 1000, derived field `TraceID` from `"trace_id":"…"`).

#### Provisioned dashboards (`grafana/provisioning/dashboards/dashboards.yml`)
Provider "NavAI Dashboards" → folder `NavAI` (uid `navai`), reads `/etc/grafana/provisioning/dashboards/json`, 30s reload, UI updates allowed. Two JSON dashboards:

**`operations.json` — "NavAI Voice Agent - Operations"** (uid `navai-operations`). Panels and the PromQL behind them:
- System Health (stat): `navai_external_service_health{service="stt"|"tts"|"api"}`, `sum(navai_active_calls)`.
- Latency: Turn latency p50/p95/p99 via `histogram_quantile(…, rate(navai_turn_latency_seconds_bucket[5m]))`; p95 breakdown across `navai_stt_latency_seconds`, `navai_llm_ttft_seconds`, `navai_tts_first_chunk_seconds`.
- Call metrics: `increase(navai_calls_total{status="completed"|"transferred"|"failed"}[1h])`; success rate `rate(navai_calls_total{status=~"completed|transferred"})/rate(navai_calls_total)`; call rate `rate(navai_calls_total[5m])`.
- Errors: `increase(navai_errors_total[1h])` by component; per-service error rates `navai_{stt,tts,llm}_requests_total{result!="success"}`.

**`live_conversation_debug.json` — "Live Call Conversation Debugging"** (uid `live-conversation-debug`, Loki-driven). Panels: Live Call Conversations (logs, `{service="voice-agent-youth", tenant=~"$tenant"}` filtered for `User said`/`[KB]`/`Agent response`); Single-call deep dive by `$room`; KB Match Rate over 5m; Active Calls over 30s; Conversation activity (turns/min via `rate({…} |= "User said"/"Agent response" [1m]) * 60`). Deployed separately by `scripts/deploy_conversation_debug_dashboard.sh`, which can also patch promtail to extract `room`/`project` labels. (Documented in `docs/operations/LIVE_CALL_DEBUGGING_GRAFANA.md` and `CONVERSATION_DEBUG_*`.)

### 2.3 loki (`navai-loki`, profile `full`)
`grafana/loki:2.9.2`, `local-config.yaml`, volume `loki_data`, port `3100`, health `/ready`.

### 2.4 promtail (`<OWNER>mtail-monitoring`, profile `full`)
Reserved for a future monitoring-only VM split; the **active** promtail is the one in the platform compose. Config `monitoring/promtail-config.yml`:
- Server on `9080`, positions `/tmp/positions.yaml`.
- Client → `${LOKI_URL:-http://<MONITORING_VM_IP>:3100}/loki/api/v1/push`, 1MB batches.
- `docker_sd_configs` filtered to `navai-*` containers; relabels container name → `service`/`container`, log stream → `stream`.
- Pipeline parses JSON (`timestamp, level, msg/message, trace_id, call_id, tenant, tenant_id, room, project, agent_type, error/err`), promotes `level, trace_id, call_id, tenant, room, project, agent_type` to labels, normalizes level from message regex, and stamps `environment` static label.

### 2.5 alertmanager (`navai-alertmanager`, profile `full`)
`prom/alertmanager:v0.26.0`, port `9093`, `alertmanager_data` volume, `--log.level=debug`. Config `monitoring/alertmanager.yml`:
- Global: `resolve_timeout 5m`, SMTP (Gmail placeholder), Slack webhook placeholder.
- Route: default receiver `default-receiver`; group by `[alertname, cluster, service]`; `group_wait 30s`, `group_interval 5m`, `repeat_interval 4h`.
- Severity child routes: **critical** → `critical-alerts` (group_wait 10s, repeat 1h, `continue: true`), **warning** → `warning-alerts` (repeat 4h), **info** → `info-alerts` (repeat 12h).
- Inhibition: critical suppresses warning; warning suppresses info (matched on alertname/service/instance).
- Receivers: `critical-alerts` and `warning-alerts` post to **Telegram** (bot token `<TELEGRAM_BOT_TOKEN>`, chat `<TELEGRAM_CHAT_ID>`, HTML-formatted firing/resolved templates). `default-receiver`/`info-alerts` POST to a local webhook.

> Security finding worth flagging: a live Telegram bot token and chat ID are committed in `alertmanager.yml`, and SMTP/Slack placeholders sit next to them. These should move to secrets/env.

#### Alert rules (`monitoring/alert-rules.yml`)
Only one group today — **`navai-backup-alerts`**, both tied to the VM2 node-exporter textfile metric:
- `NavaiMongoBackupMissingMetric` — `absent(navai_backup_last_success_timestamp_seconds{job="node-vm2-platform"})` for 15m → **warning** (textfile collector or timer broken).
- `NavaiMongoBackupStale` — `time() - max(...navai_backup_last_success_timestamp_seconds{job="node-vm2-platform"}) > 129600` (36h) for 15m → **critical**.

The application/latency/error alerts referenced in the runbook (`runbook.md` "Alerting Reference") are aspirational — they are not yet codified as Prometheus rules.

### 2.6 caddy (`navai-caddy`, profile `full`) — reverse proxy + SSL
`caddy:2-alpine`, ports `80/443`, mounts `monitoring/Caddyfile` + `caddy_data`/`caddy_config`, `depends_on grafana`. **Caddyfile** is one block:
```
<MONITORING_HOST> {
    reverse_proxy grafana:3000
}
```
Caddy auto-provisions Let's Encrypt TLS on first run. (Note the `grafana:3000` upstream vs the container's `3200` listener — only correct if the proxied Grafana exposes 3000; with the current `GF_SERVER_HTTP_PORT=3200` this would need to read `grafana:3200`. A latent mismatch.) The CI README explicitly states platform VMs sit behind their own reverse proxy; Caddy here only fronts Grafana. The `deployment-guide.md` documents the alternative **nginx + certbot** path for Dashboard/API (`<DASHBOARD_HOST>`, `<API_HOST>`).

### 2.7 Langfuse self-hosted stack (profile `langfuse`)
LLM/voice trace observability for LiveKit. Six containers, all gated behind the profile, wired via the shared `x-langfuse-env` anchor:
- `langfuse-postgres` (`postgres:17`) — relational store.
- `langfuse-clickhouse` (`clickhouse/clickhouse-server:24.8`, 2G) — analytics/traces.
- `langfuse-minio` (`cgr.dev/chainguard/minio`) — S3-compatible event/media/export buckets.
- `langfuse-redis` (`redis:7-alpine`, noeviction) — queue.
- `langfuse-worker` (`langfuse/langfuse-worker:3`) — ingestion.
- `langfuse-web` (`langfuse/langfuse:3`) — UI on host `3300:3000`, joined to default + platform + agent networks as `navai-langfuse-web`. Auto-init org/project/user from `LANGFUSE_INIT_*`.

---

## 3. CI/CD — `.github/workflows/`

Three workflows (the README is authoritative; the older `CICD_SETUP.md`/`DEPLOYMENT_QUICK_REFERENCE.md` describe a now-superseded VM1/VM2/VM3 + Telegram pipeline with `ci.yml`/`cd.yml`/`deploy-voice-agents` that no longer exist as files).

| File | Trigger | Action |
| --- | --- | --- |
| `test.yml` | PRs into `staging`/`main` | Parallel: API lint+jest, Dashboard lint+typecheck. Jest and typecheck are `continue-on-error` (informational, not gates yet). No deploy. |
| `deploy.yml` | push to `staging` (auto) **or** `workflow_dispatch` (pick staging/prod, services both/api/dashboard) | Builds api+dashboard → GHCR → SSH deploy → smoke. |
| `deploy-monitoring.yml` | push to `staging` filtered to `monitoring/**` + compose, **or** `workflow_dispatch` | Hash-gate → sync config → `compose pull` upstream images → recreate → smoke. **No build step.** |

### 3.1 `deploy.yml` (platform) — build to GHCR + SSH deploy
Pipeline `setup → build → deploy → smoke`, concurrency grouped per environment (staging vs prod don't block each other).
- **setup**: resolves `environment` + `services` (push ⇒ `staging`/`both`; dispatch ⇒ inputs).
- **build**: matrix `[api, dashboard]`, `docker/build-push-action@v6`, logs into GHCR with `secrets.GITHUB_TOKEN`. Pushes **two tags per image**: `ghcr.io/<repo-lc>/<service>:<environment>` (moving pointer compose reads via `IMAGE_TAG`) and `:sha-<short>` (immutable, for rollback). GHA build cache scoped per service+env.
- **deploy** (`environment: <staging|prod>` — prod hits the required-reviewer gate):
  1. SSH "clear stale compose file" (deploy user must own `DEPLOY_DIR`; no sudo fallback by design).
  2. `scp docker-compose-platform.yml` to `DEPLOY_DIR`.
  3. SSH "pull, recreate, verify with rollback": ephemeral `docker login ghcr.io`; snapshot previous image IDs into a `PREV` map; `trap rollback EXIT` retags the previous image as the env tag and force-recreates on any failure (then dumps 100 log lines); best-effort appends `IMAGE_TAG/DOCKER_REGISTRY/GITHUB_REPOSITORY` to `.env`; explicit `docker pull` per service; `docker rm -f` orphans (self-healing against "name already in use"); `compose up -d --force-recreate --pull always`; verifies each container runs the exact pulled image ID and status `running`; `docker image prune -f`; `docker logout`.
  4. On failure: dump `docker ps -a` + 200 log lines per container.
- **smoke**: SSH loop (10×3s) hitting `http://127.0.0.1:3000/health` and `http://127.0.0.1:8080` on the VM itself (avoids public DNS noise).

### 3.2 `deploy-monitoring.yml` — config sync, no build
Pipeline `check → deploy → smoke` (+ `skipped` no-op job), concurrency `deploy-monitoring`.
- **check**: computes a deterministic sha256 over `docker-compose-monitoring.yml` + everything under `monitoring/`, SSHes to read the stored `.monitoring-hash` on the VM, and skips the whole deploy if unchanged (unless `force=true`). Environment is `staging` on push, `monitoring` on dispatch.
- **deploy**: backs up current compose + `monitoring/` into `.backup-<ts>/` (keeps 5); `scp`s compose + the entire `monitoring/` dir; `trap rollback EXIT` restores from the latest backup on failure; selects services + profiles from inputs (`include_full_profile`, `include_langfuse_profile`, or `services=langfuse*`); `compose pull`, heal orphans, `up -d --force-recreate`, verify targeted containers `running`, `image prune`, then write the new hash last (so a mid-deploy failure leaves the old hash, forcing a retry).
- **smoke**: curls `9090/-/healthy` (Prometheus) + `3200/api/health` (Grafana), plus `3100/ready`+`9093/-/healthy` when `full`, plus `3300/api/public/health` when langfuse.

### 3.3 Secrets & one-time setup (per `.github/workflows/README.md`)
Three GitHub **Environments**: `staging` (no reviewer), `prod` (required reviewer, restrict to `main`), `monitoring` (required reviewer). Each carries the **same 5 secret names**, different values per VM: `SSH_HOST`, `SSH_USER`, `SSH_PORT` (default 22), `SSH_PRIVATE_KEY`, `DEPLOY_DIR`. One ed25519 key per VM. **No persistent GHCR creds on any VM** — platform deploy pipes `GITHUB_TOKEN` over SSH for a short-lived login; monitoring uses only public upstream images. No build-time variables required (dashboard uses nginx relative proxy). Branch/env contract: staging branch ⇒ staging env (dev VM); main ⇒ prod env (gated). Monitoring is single-VM (serves both envs).

### 3.4 Image-tag & rollback model
- Per build: `:<environment>` (moving) + `:sha-<short>` (immutable).
- Platform rollback is automatic via the deploy trap; manual rollback = `docker pull …:sha-abc1234`, retag to `:prod`, `IMAGE_TAG=prod compose up -d --force-recreate`.
- Monitoring rollback = restore from `.backup-<ts>/` + recreate.
- DB migrations/seeds are **not** part of CD — run `docker compose exec api npm run seed` manually after a fresh deploy.

### 3.5 Local helper scripts (`scripts/`)
- `deploy.sh <target>` — operator-side blue/green-ish helper (backup image → pull → `up -d --no-deps --force-recreate` → wait), targets `platform | voice-agents | monitoring | <service>`. Tags previous image `navai-<svc>:backup` for `rollback.sh`. Note it references voice-agent services not in this compose (assumes a combined `docker-compose.yml`).
- `rollback.sh <service>` — restores `navai-<svc>:backup`, restarts, verifies via `health-check.sh`, writes JSON metadata to `/opt/urdu-voice/rollbacks/`.
- `health-check.sh <target>` — container running + Docker health + HTTP/metrics endpoint checks; for Prometheus also reports down targets via the API. Note: it probes Grafana on `3002` and Dashboard on `3001` (drifted from the compose's `3200`/`8080`).
- `dev-vm.sh` — SSH helpers for the **voice-agent VM** (`<SSH_USER>@<AGENT_VM_IP>`): logs, restart, source sync, edit. Uses `.ssh/vm_key`.
- `local-dev.sh` — laptop dev: forces `DEPLOY_MODE=local`, local LiveKit (`ws://livekit-server:7880`, devkey/secret), runs `docker-compose-agents.yml --profile local`.

---

## 4. Backups, systemd, SSL

### 4.1 MongoDB → GCS backup (`scripts/run_mongodb_backup.sh`)
Host-level (not in-container) job. Flow:
1. Requires env `MONGODB_URI`, `BACKUP_GCS_BUCKET`, `BACKUP_SERVICE_ACCOUNT_JSON`, `BACKUP_AGE_RECIPIENT`; requires cmds `mongodump`, `age`, `gcloud`.
2. `mongodump --archive --gzip` → `age --encrypt -r <recipient>` (asymmetric, public-key) → `gcloud storage cp`.
3. Uploads to `gs://<BACKUP_GCS_BUCKET>/navai/daily/<ts>.archive.gz.age`; also **weekly** on Sundays (`date +%u == 7`), **monthly** on the 1st, **manual** path when run with arg `manual`.
4. Writes Prometheus textfile metrics to `${BACKUP_TEXTFILE_DIR:-/var/lib/node_exporter/textfile_collector}/navai_backup.prom`: `navai_backup_last_run_timestamp_seconds`, `navai_backup_last_run_success`, `navai_backup_last_success_timestamp_seconds`, `navai_backup_last_archive_bytes`. `trap on_error ERR` writes a `success=0` metric (preserving the prior success timestamp) so the staleness alert fires. These feed the two `navai-backup-alerts` rules.

### 4.2 GCS bucket `<BACKUP_GCS_BUCKET>` (`ops/gcs/<BACKUP_GCS_BUCKET>.lifecycle.json`)
Lifecycle delete rules by prefix: `navai/daily/` after **7d**, `navai/weekly/` after **28d**, `navai/monthly/` after **93d**. Bucket versioning enabled. Service account scoped minimally to `roles/storage.objectCreator` + `roles/storage.objectViewer` (no bucket admin). Restore drill (decrypt with `age -i …agekey`, `mongorestore --drop --gzip`, mongosh smoke) is documented in `docs/operations/mongodb-backup-runbook.md`.

### 4.3 systemd units (`ops/systemd/`)
- `navai-mongodb-backup.service` — oneshot, `User=root`, `EnvironmentFile=/opt/urdu-voice/.env`, `ExecStart=/opt/urdu-voice/scripts/run_mongodb_backup.sh`, `Nice=10` + best-effort IO priority.
- `navai-mongodb-backup.timer` — `OnCalendar=*-*-* 20:00:00 UTC` (daily 20:00 UTC ≈ 01:00 Asia/Tashkent), `Persistent=true` (catch-up after downtime). Enable: `systemctl enable --now navai-mongodb-backup.timer`.

### 4.4 SSL / reverse proxy
- **Monitoring**: Caddy (profile `full`) terminates TLS for `<MONITORING_HOST>` via automatic Let's Encrypt; certs persist in `caddy_data`.
- **Platform**: per CI README + `deployment-guide.md`, platform VMs sit behind their own reverse proxy. Documented path is **nginx + certbot** for `<DASHBOARD_HOST>` / `<API_HOST>` (proxy to `:80` and `:3000`, with WebSocket upgrade headers), `certbot --nginx`. Containers otherwise serve plain HTTP internally.

---

## 5. Full env var reference (`.env.example`)

Grouped as in the file. Required-and-validated by compose: `REDIS_PASSWORD`, `JWT_SECRET`, `INTERNAL_API_KEY`.

| Group | Vars |
| --- | --- |
| Deploy mode | `DEPLOY_MODE` (local/dev/prod), `AGENT_CLI_MODE` |
| App | `NODE_ENV`, `PORT` |
| Database | `MONGODB_URI`, `MONGO_USER`, `MONGO_PASSWORD` |
| Redis | `REDIS_PASSWORD`, `REDIS_URL`, `REDIS_HOST`, `REDIS_PORT` |
| JWT | `JWT_ALGORITHM` (RS256), `JWT_PRIVATE_KEY`, `JWT_PUBLIC_KEY`, (`JWT_SECRET` for HS256), `JWT_ACCESS_EXPIRES_IN`, `JWT_REFRESH_EXPIRES_IN` |
| CORS / cookies | `CORS_ORIGIN`, `COOKIE_DOMAIN`, `COOKIE_SAME_SITE` |
| Rate limit | `RATE_LIMIT_WINDOW_MS`, `RATE_LIMIT_MAX_REQUESTS` |
| Internal | `INTERNAL_API_KEY` (≥32 chars) |
| LLM | `GEMINI_API_KEY`, `GEMINI_SUMMARIZATION_MODEL`, `LEXANTEI_API_BASE_URL` |
| RAG / Qdrant | `QDRANT_URL`, `QDRANT_COLLECTION`, `GEMINI_EMBEDDING_MODEL`, `RAG_HIGH_CONFIDENCE`, `RAG_MEDIUM_CONFIDENCE`, `RAG_TIMEOUT_EMBED/SEARCH/LLM` |
| LiveKit | `LIVEKIT_URL`, `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET` |
| STT/TTS | `NAVAI_STT_URL`, `OPERATOR_STT_URL`, `NAVAI_TTS_URL`, `NAVAI_VOICE_ID`, `NAVAI_API_KEY`, `NAVAI_TTS_*` (min/max length, conn limits, timeouts, retries, backoff), `EMOTIONAL_TTS_URL`, `EMOTIONAL_VOICE_ID`, `STT_PROVIDER`, `TTS_PROVIDER`, optional `YANDEX_*` / `AISHA_API_KEY` |
| Voice agent | `AGENT_NAME`, `AGENT_HTTP_PORT` (8082), `PLATFORM_API_URL`, `API_URL`, `AGENT_PHONE_NUMBER`, `YOSHLAR_CALLED_PHONE`, `MINFIN_CALLED_PHONE` |
| Prompt fetching | `PROMPT_LOGIN_URL`, `PROMPT_ADMIN_PHONE`, `PROMPT_ADMIN_PASSWORD`, `PROMPT_API_URL`, `PROMPT_API_TIMEOUT`, `USE_FALLBACK_PROMPT` |
| PBX + backups | `PBX_DOMAIN`, `PBX_API_KEY`, `PBX_NUMBER`, `BACKUP_DIR`, `BACKUP_GCS_BUCKET=<BACKUP_GCS_BUCKET>`, `BACKUP_GCS_PREFIX=navai`, `BACKUP_GCP_PROJECT`, `BACKUP_AGE_RECIPIENT`, `BACKUP_SERVICE_ACCOUNT_JSON`, `BACKUP_TEXTFILE_DIR` |
| Call transfer | `OPERATOR_HANDOFF_MODE`, `OPERATOR_SIP_FALLBACK`, `OPERATOR_PHONE_YOUTH`, `OPERATOR_PHONE_FINANCE`, `TEST_xxxxxxxx_NUMBER` |
| Audio / NC | `AUDIO_SAMPLE_RATE`, `AUDIO_NUM_CHANNELS`, `NOISE_CANCELLATION_PROVIDER`, `AI_COUSTICS_MODEL`, `AI_COUSTICS_ENHANCEMENT_LEVEL`, `KRISP_MODEL` |
| Logging | `LOG_LEVEL`, `DEBUG_CONVERSATION_LOGS` |
| Soundflare | `SOUNDFLARE_API_KEY`, `SOUNDFLARE_HOST_URL` (+ auto-gen JWT/anon/service keys in `.env.soundflare`) |
| Langfuse | `LANGFUSE_BASE_URL`, `LANGFUSE_NEXTAUTH_URL`, `LANGFUSE_PUBLIC_KEY`, `LANGFUSE_SECRET_KEY`, `LANGFUSE_ENVIRONMENT`, `LANGFUSE_INIT_USER_EMAIL/PASSWORD`, `LANGFUSE_NEXTAUTH_SECRET`, `LANGFUSE_SALT`, `LANGFUSE_ENCRYPTION_KEY`, `LANGFUSE_POSTGRES_PASSWORD`, `LANGFUSE_CLICKHOUSE_PASSWORD`, `LANGFUSE_REDIS_AUTH`, `LANGFUSE_MINIO_ROOT_PASSWORD` |
| Monitoring-VM-only (README, not in `.env.example`) | `GRAFANA_USER`, `GRAFANA_PASSWORD`, `GRAFANA_ROOT_URL`, `ENVIRONMENT`, `LOKI_URL`, `NAVAI_PLATFORM_NETWORK`, `NAVAI_AGENT_NETWORK` |

---

## 6. Cross-cutting findings / drift to flag
1. **Committed Telegram bot token + chat ID** in `monitoring/alertmanager.yml` — move to env/secrets.
2. **Caddy upstream `grafana:3000` vs Grafana listener `3200`** — latent mismatch if/when the `full` profile fronts Grafana.
3. **Port drift in `health-check.sh`** (Grafana `3002`, Dashboard `3001`) vs compose (`3200`, `8080`). Smoke jobs in CI use the correct ports.
4. **`deploy.sh` / older docs assume a combined `docker-compose.yml`** with voice-agent services; the real layout is split (`docker-compose-platform.yml`, `docker-compose-monitoring.yml`, `docker-compose-agents.yml`).
5. **Stale CI docs**: `CICD_SETUP.md` and `DEPLOYMENT_QUICK_REFERENCE.md` describe `ci.yml`/`cd.yml`/auto-deploy-on-merge + per-VM secrets + Telegram notifications that no longer match the three actual workflows (manual/gated, GHCR, 5-secret-per-env model). Treat `.github/workflows/README.md` as authoritative.
6. **Only backup alerts are codified**; latency/error/disk alerts in the runbook are not yet Prometheus rules. No mongodb/redis exporters and no blackbox STT/TTS probe are active (all commented out).
