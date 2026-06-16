# urdu-voice-infra

> **Telephony + deployment + monitoring building block** for the Urdu voice-agent
> system. This repo is config + IaC: Asterisk dialplan templates, LiveKit
> provisioning, the Docker Compose stacks, Prometheus/Grafana/Loki/Alertmanager,
> backups, and the CI/CD workflows. It is the **third leg** of a three-repo
> system and contains **no application code** — both runtimes depend on it, but
> neither owns it.
>
> This is a **blueprint / building block**, not a finished Urdu deployment.
> Telephony configs are TEMPLATES (`<PLACEHOLDER>` tokens), the Urdu STT/TTS
> engine is a seam wired in the agent repo (clearly-marked stubs), and every real
> secret / IP / host / phone / trunk credential / GCS bucket / token has been
> replaced with a placeholder or `.env` reference.

## The three repos

| Repo | Role | Runtime |
|------|------|---------|
| [`urdu-voice-agent`](https://github.com/mudassar531/urdu-voice-agent) | Python LiveKit voice agent — the conversational core (one binary, N tenants). The Urdu STT/TTS seams live here. | Python / `uv` / Docker |
| [`urdu-voice-platform`](https://github.com/mudassar531/urdu-voice-platform) | Control plane — Express API + React dashboard + MongoDB/Redis. Tenant provisioning, call records, operator handoff, KB sync. | Node / pnpm / Docker |
| **`urdu-voice-infra`** (this repo) | Telephony (Asterisk) + LiveKit provisioning + compose stacks + monitoring + backups + CI/CD. | Asterisk / Docker Compose / GitHub Actions |

## Three planes, clean seams

The system spans three independent control planes that meet only at well-defined
seams. **The agent never speaks SIP; Asterisk never speaks to the LLM; LiveKit is
the bridge.** Routing to a tenant is by the **called (destination) phone number**.

```
 PSTN caller                          ┌─────────────────────────────────────────────┐
 dials a +92 DID                      │            EXTERNAL MODEL PROVIDERS          │
      │                               │  STT: Urdu STT (seam) / managed default      │
      ▼                               │  TTS: Urdu TTS (seam) / managed default      │
 ┌──────────────┐                     │  LLM: Gemini (Vertex) / openai / vLLM        │
 │ PK SIP        │                     │  Embeddings: gemini-embedding-001            │
 │ carrier       │                     └──────────────▲────────────────▲─────────────┘
 └──────┬───────┘                                     │ STT/TTS/LLM     │ embeddings
        │ SIP (registered trunk)                      │                 │
        ▼                                      ┌──────┴─────────┐  ┌────┴────────┐
 ┌──────────────────────┐  TLS 5061   ┌──────► │  VOICE AGENT   │  │   Qdrant    │
 │  ASTERISK PJSIP       │────────────┤        │  LiveKit worker│◄►│ <tenant>_faq│
 │  [inc] DID→@livekit   │            │        │   :8088 (out)  │  │  (per tenant)│
 │  [outbound-calls]→out │◄───────────┤        │   health :8082 │  └─────────────┘
 │  [from-internal]      │  REFER/out │        └───┬────────────┘
 │  trunk-out / -human   │            │            │ outbound (PlatformClient, x-api-key)
 └──────────────────────┘            │            ▼
        ▲                            │   ┌──────────────────────────────────────┐
        │ PBX webhook + CRM API      │   │       PLATFORM API (Express :3000)    │
        │ (recordings/history)       │   │  /internal/* /auth /calls /kb         │
        │                            │   │  /operator /webhooks/pbx /admin       │
 ┌──────┴────────────┐              │   │  metrics :9091                        │
 │  LiveKit Cloud     │◄─────────────┘   └───┬───────────┬────────────┬─────────┘
 │  inbound SIP trunk │  agent dispatched     │ MongoDB   │ Redis      │ Qdrant KB sync
 │  dispatch rule     │  by AGENT_NAME        ▼           ▼            ▼
 │  room=<caller>_xx  │                  ┌─────────┐ ┌──────────┐
 └──────┬─────────────┘                  │ calls,  │ │ queue,   │
        │ operator joins room (WebRTC)   │ tenants,│ │ blacklist│
        │ for web-mode transfer          │ users…  │ │ pub/sub  │
        ▼                                └─────────┘ └────┬─────┘
 ┌────────────────────┐                                   │ SSE/WS realtime
 │ DASHBOARD (nginx)   │───────────────────────────────────┴── operator console / admin / KB UI
 └────────────────────┘

 OBSERVABILITY: agent /metrics:8082 + platform /metrics:9091 → Prometheus :9090 → Grafana :3200;
                Loki/promtail logs; Langfuse LLM traces; Alertmanager → Telegram.
```

## End-to-end call flow

### Inbound
1. PSTN caller dials the tenant `+92` DID → PK carrier → Asterisk registered
   trunk → context `[inc]`.
2. `[inc]` exten runs `Macro(timed-dial-livekit, PJSIP/<DID>@livekit)` → TLS 5061
   to `*.sip.livekit.cloud`. The dialed user part is the `called` number.
3. LiveKit inbound SIP trunk (number + **Asterisk-IP allowlist, no SIP auth**)
   matches → dispatch rule creates room `<caller>_<suffix>` and dispatches the
   agent **by `AGENT_NAME`**.
4. Agent resolves the tenant from the **called** number (dispatch/room metadata,
   strict fail-closed), builds STT/TTS/LLM, warms the KB, creates the call
   record, and starts the conversation.

### Outbound
- **Operator outbound (today):** human dials from a softphone → Asterisk
  `[outbound-calls]` → `trunk-out` → PK carrier → callee. The platform learns of
  it only via the PBX `OUTGOING` webhook.
- **Programmatic (seam, not wired):** LiveKit → `[livekit-inbound]` (identify by
  source IP) → `[outbound-calls]` → `trunk-out`. Provisioned end-to-end; no app
  code originates it yet.

### Transfer (human handoff)
- **web (default):** operator joins the **same LiveKit room** over WebRTC; the
  agent removes itself; caller ↔ operator remain.
- **sip:** LiveKit `transfer_sip_participant` REFER moves the caller's SIP leg
  via Asterisk `[inc]` `_XXX` → `trunk-human` / queue. Operator-leg outcome is
  reconciled later by PBX webhook + cron.

## How telephony bridges PSTN ↔ LiveKit ↔ agent

| Hop | Owner | Mechanism |
|-----|-------|-----------|
| Carrier → Asterisk | PSTN/SIP plane | registered trunk (`pjsip_wizard.conf`), inbound → `[inc]` |
| Asterisk → LiveKit | PSTN/SIP plane | `[inc]` exten dials `PJSIP/<DID>@livekit` over TLS 5061 |
| LiveKit → room | Media plane | inbound trunk (IP allowlist) + dispatch rule (`--agent-name`) |
| room → agent | Application plane | agent dispatched by `AGENT_NAME`, resolves tenant by called number |
| agent → platform | Application plane | `PlatformClient` (x-api-key) call records / caller history / operator |

## Pakistani-carrier integration seam

The carrier is **fully abstracted behind Asterisk trunk endpoints** — nothing
above Asterisk names a carrier. A Uzbekistan→Pakistan swap touches exactly:
1. Asterisk trunk wizard(s) (`asterisk/pjsip_wizard.conf`) — new PK
   `<CARRIER_SIP_HOST>` + creds.
2. The numbering plan (`asterisk/extensions.conf` `[outbound-calls]`): `_+92XXXXXXXXXX`
   / `_92XXXXXXXXXX`.
3. The platform `PBX_*` env + webhook source (only if the carrier offers a
   recording/history CRM API; otherwise it no-ops and LiveKit egress records).
4. The escalation office-hours timezone → `Asia/Karachi` (the one code-level
   coupling, in the agent repo).

## Layout

```
asterisk/      Asterisk PJSIP templates (pjsip.conf, pjsip_wizard.conf, extensions.conf) + README
livekit/       LiveKit SIP provisioning (provision-number.sh) + README
compose/       docker-compose-{agent,platform,monitoring}.yml + docker-compose.full.yml (single-VM dev)
monitoring/    prometheus.yml, alert-rules.yml, alertmanager.yml, promtail-config.yml, Caddyfile, grafana/
ops/           gcs/ (backup lifecycle), systemd/ (backup service+timer)
scripts/       deploy.sh, rollback.sh, health-check.sh, run_mongodb_backup.sh
.github/workflows/  deploy.yml, deploy-agent.yml, deploy-monitoring.yml, repopulate-kb.yml, test.yml (TEMPLATES)
docs/          MASTER-ARCHITECTURE.md, TELEPHONY.md, INFRA.md, PROVISION-TENANT.md
.env.example   consolidated infra/telephony env template
```

## Bring up the full stack (single-VM dev)

```bash
cp .env.example .env            # fill REQUIRED vars (MONGO_PASSWORD, REDIS_PASSWORD,
                                # JWT_SECRET, INTERNAL_API_KEY, LIVEKIT_*, GRAFANA_PASSWORD, AGENT_NAME)
cd compose
cp -r ../monitoring .           # prometheus/grafana mounts are relative
docker compose -f docker-compose.full.yml up -d --build
```

- API health `http://localhost:3000/health` · Dashboard `http://localhost:8080`
- Grafana `http://localhost:3200` · Agent health `http://localhost:8082/health`

For production, deploy each plane from its own compose file via the CI workflows
(`.github/workflows/`). See `compose/README.md` for the per-plane commands.

## Two-port rule (the recurring confusion)

- **Agent `:8088`** — LiveKit worker; **outbound-only**, not published.
- **Agent `:8082`** — health/metrics (`/health`, `/metrics`, `/network/*`); the
  only published agent port.
- **API `:3000`** HTTP · **API `:9091`** metrics · **Grafana `:3200`** (3200 to
  avoid clashing with the API on 3000 when co-located).

## Provision a new tenant

Full end-to-end runbook (agent YAML + KB + Qdrant + Asterisk exten/trunk +
LiveKit trunk/dispatch + platform tenant record + operators + verify):
**[`docs/PROVISION-TENANT.md`](docs/PROVISION-TENANT.md)**.

## Security / sanitization

Every config here is a template. There are **no** real secrets, IPs, hosts,
phone numbers, trunk credentials, GCS buckets, registries, or Telegram tokens in
git — they are `<PLACEHOLDER>` tokens or `${ENV}` references. `.gitignore`
excludes `.env`, keys/certs, `asterisk/keys/`, service-account JSON, and backups.
Run a secret scanner (gitleaks/trufflehog) before any push. Notable fixes baked
in vs the source: Telegram token/chat-id stripped from `alertmanager.yml`, Caddy
upstream corrected to `grafana:3200`, and `health-check.sh` ports corrected
(API 3000 / dashboard 8080 / grafana 3200 / agent 8082).
