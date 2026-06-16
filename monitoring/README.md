# Monitoring Stack

Prometheus + Grafana (+ optional Loki / Alertmanager / Caddy / Langfuse via
compose profiles). Mounted by `../compose/docker-compose-monitoring.yml`.

| File | Purpose |
|------|---------|
| `prometheus.yml` | Scrape config. Targets are `<PLACEHOLDER>` hosts — use service names on one VM (`agent:8082`, `api:9091`) or VM IPs when split. Agent metrics live on the **health port 8082** (not a separate metrics port). |
| `alert-rules.yml` | MongoDB-backup staleness alerts (the only codified rules). Job label `node-platform` must match `prometheus.yml`. |
| `alertmanager.yml` | Routing + Telegram/SMTP/Slack receivers. **Telegram token + chat id are env placeholders** (`${TELEGRAM_BOT_TOKEN}` / `${TELEGRAM_CHAT_ID}`) — never committed. |
| `promtail-config.yml` | Ships `uv-*` container logs to Loki with structured labels. |
| `Caddyfile` | TLS reverse proxy for Grafana. **Upstream fixed to `grafana:3200`** (matches the container's listener). |
| `grafana/provisioning/` | Auto-provisioned Prometheus+Loki datasources and two dashboards. |

## Ports

- Prometheus `:9090`, Grafana **`:3200`** (3200 so it doesn't clash with the
  platform API on 3000 when co-located), Loki `:3100`, Alertmanager `:9093`,
  Langfuse web `:3300`.

## Grafana dashboards

Two JSON dashboards under `grafana/provisioning/dashboards/json/`:

- `operations.json` — agent/platform ops (latency p50/p95/p99, call success
  rate, errors, external-service health).
- `live_conversation_debug.json` — live call transcripts + KB match rate from
  Loki.

> **Metric / label notes after genericization:**
> - The PromQL still references `navai_*` metric families because **the voice
>   agent emits them under that prefix** (`navai_calls_total`, `navai_turn_*`,
>   `navai_backup_*`, …). Keep the names in sync with the agent's
>   `prometheus_metrics.py`; if you rename the agent prefix, update these
>   dashboards + `alert-rules.yml` together.
> - The Loki debug dashboard's service label was rewritten from the old
>   `voice-agent-youth` to **`agent`**, matching the promtail relabel rule
>   (`uv-agent` → `service="agent"`).

## Alertmanager env expansion

Alertmanager does not expand env in its config by default. To use the
`${TELEGRAM_*}` placeholders, either run it with `--config.expand-env=true`,
render the file with `envsubst` at deploy time, or fill the values on the host
only. See the header of `alertmanager.yml`.
