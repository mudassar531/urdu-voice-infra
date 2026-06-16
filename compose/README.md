# Compose Stacks

Four compose files, three deployment planes + one dev convenience overlay.

| File | Plane | Services |
|------|-------|----------|
| `docker-compose-agent.yml` | Agent (urdu-voice-agent) | `agent` (LiveKit worker + health :8082), `agent-monitor` (watchdog sidecar), `qdrant` |
| `docker-compose-platform.yml` | Platform (urdu-voice-platform) | `api` (:3000 + metrics :9091), `dashboard` (:8080→80), `mongodb`, `redis`, `node-exporter`, `cadvisor`, `promtail` |
| `docker-compose-monitoring.yml` | Monitoring | `prometheus` (:9090), `grafana` (:3200); `--profile full` adds `loki`/`promtail`/`alertmanager`/`caddy`; `--profile langfuse` adds Langfuse |
| `docker-compose.full.yml` | **all three on one VM (dev)** | the whole stack wired together for a single-VM bring-up |

## Production layout (per plane)

```bash
# Agent VM (from the urdu-voice-agent repo root, with this file copied in):
docker compose -f docker-compose-agent.yml up -d

# Platform VM (from the urdu-voice-platform repo root):
docker compose -f docker-compose-platform.yml up -d

# Monitoring VM (or co-located on the platform VM):
docker compose -f docker-compose-monitoring.yml up -d
docker compose -f docker-compose-monitoring.yml --profile full up -d       # + loki/alertmanager/caddy
docker compose -f docker-compose-monitoring.yml --profile langfuse up -d    # + langfuse
```

The CI workflows in `../.github/workflows` (`deploy.yml`, `deploy-agent.yml`,
`deploy-monitoring.yml`) do exactly this over SSH with image pull + rollback.

## Single-VM dev bring-up

```bash
cp ../.env.example .env            # fill REQUIRED vars (see file header)
cp -r ../monitoring .              # prometheus/grafana mounts are relative
docker compose -f docker-compose.full.yml up -d --build
```

Then:
- API health: `curl http://localhost:3000/health`
- Dashboard:  `http://localhost:8080`
- Grafana:    `http://localhost:3200`
- Agent health: `curl http://localhost:8082/health`

Telephony (Asterisk + LiveKit Cloud) is **not** containerized — the agent
connects outbound to LiveKit Cloud, and Asterisk runs on its own PBX host (see
`../asterisk`). For a no-SIP local test you can drive the agent via a text/console
probe.

## Naming / sanitization notes

Container names use the `uv-` prefix and the project network is
`urdu-voice-*-network`. Images default to `ghcr.io/mudassar531/urdu-voice-*`
(override via `DOCKER_REGISTRY` / `*_REPOSITORY`). All credentials, hosts, and
phone numbers are `.env` references or `<PLACEHOLDER>` tokens — there are no real
values in any compose file. Required vars use the `${VAR:?error}` form so compose
fails fast if they are unset.
