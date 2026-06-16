> **NOTE (urdu-voice-infra blueprint):** This document was copied from the
> NavAI architecture research and **genericized** — every real IP, host,
> carrier name, phone number, GCS bucket, LiveKit project/trunk/dispatch id, and
> Telegram token has been replaced with a `<PLACEHOLDER>`. The `+998…` /
> `_998…` strings that remain are dialplan *patterns* shown to illustrate the
> Uzbekistan→Pakistan numbering-plan migration (the PK plan is `_+92…`).

# 09 — Telephony Integration (Asterisk + LiveKit + NavAI)

> Definitive end-to-end telephony reference for the NavAI voice-agent system. Cross-referenced
> against the verified production Asterisk/LiveKit config and the live source in
> `navai-agent/src` (Python LiveKit agent) and `platform/services/api/src` (TypeScript Platform API).
>
> **Three-plane mental model.** Voice telephony in this system spans three independent control
> planes that meet only at well-defined seams:
>
> | Plane | Owns | Tech |
> |-------|------|------|
> | **PSTN / SIP plane** | Carrier interconnect, number registration, NAT traversal, codec | Asterisk 20.6 PJSIP (`pjsip.conf`, `pjsip_wizard.conf`, `extensions.conf`) |
> | **Media / room plane** | Per-call WebRTC room, SIP↔WebRTC bridge, dispatch | LiveKit Cloud (SIP inbound trunk + dispatch rule + rooms) |
> | **Application plane** | Tenant resolution, STT/LLM/TTS, transfer logic, call records, reconciliation | `navai-agent` worker + Platform API + MongoDB |
>
> The agent **never** talks SIP. Asterisk **never** talks to the LLM. LiveKit is the bridge.
> The Platform API learns about telephony only through (a) the agent's call-record PATCHes and
> (b) the PBX webhook + CRM-API polling. Keep these seams clean and the system stays portable.

---

## 0. Verified infrastructure inventory

### 0.1 Asterisk PBX host
- **Host:** `<ASTERISK_PUBLIC_IP>` (hostname `<ASTERISK_HOSTNAME>`), Ubuntu 24.04, Asterisk 20.6.
- **Transports** (`pjsip.conf`):
  - `simpletrans` — UDP `0.0.0.0:5060`
  - `transport-tls` — TLS `5061` (used for the LiveKit interconnect)
  - `transport-tcp` — TCP `5060`
  - NAT: `external_media_address=<ASTERISK_PUBLIC_IP>`, `external_signaling_address=<ASTERISK_NAT_SIGNALING_IP>`.
- **LiveKit interconnect endpoints** (TLS, to `*.sip.livekit.cloud`):
  - `[livekit]` → DEV project `<LIVEKIT_DEV_PROJECT>`, inbound context `inc`.
  - `[livekit_min_fin_agent]`, `[livekit_testagent2]` → PROD project `<LIVEKIT_PROD_PROJECT>`, with `outbound_auth` + `from_domain`.
  - `[livekit-inbound]` — the endpoint LiveKit uses to reach Asterisk for **outbound** calls. `context=outbound-calls`, auth user `livekit`, `identify` matches LiveKit IP ranges `<LIVEKIT_SIP_IP_RANGE>`–`<LIVEKIT_SIP_IP_RANGE>` and `<LIVEKIT_EXTRA_IP>`.
- **PSTN trunks** (`pjsip_wizard.conf`, `type=wizard`, register to provider):
  - `trunk-8000` / `trunk-8001` → `<CARRIER_SIP_HOST>` (Axona PBX), users `admin` and `navai_agent`.
  - `trunk-min_fin_agent` (user `debt_collector_agent`), `trunk-testagent2`.
  - `trunk-human` (user `testagent`, `sends_registrations=no`) — used for human-operator legs.
  - `trunk-out` → `<OUTBOUND_CARRIER_HOST>`, user `<OUTBOUND_TRUNK_USER>` — the **outbound PSTN** trunk.
  - `queue1`..`queue10` — queue-agent endpoints (user-template, `inbound_auth`).
- **CRM/recording API:** `<CARRIER_SIP_HOST>/crmapi/v1` (consumed by the Platform API — see §7).

### 0.2 LiveKit Cloud (PROD project `<LIVEKIT_PROD_PROJECT>`)
- **Inbound SIP trunk** `ST_xxxxxxxx` — number `<E164_NUMBER>`, allowed source `<ASTERISK_PUBLIC_IP>` (IP whitelist, **no SIP auth** — security is the IP allowlist).
- **Dispatch rule** `SDR_xxxxxxxx` — type `individual`, room name `<caller>_<suffix>`, `empty_timeout 300s`. Dispatches the agent **by name** into the freshly-created room.

### 0.3 Where the code lives
| Concern | File |
|---------|------|
| Agent entrypoint / room join | `navai-agent/src/main.py` |
| Tenant resolution from SIP metadata | `navai-agent/src/config/routing.py`, `navai-agent/src/utils/phone.py` |
| SIP-REFER transfer to operator | `navai-agent/src/agents/tenant_agent.py` (`_sip_transfer`, `_record_sip_transfer_initiated`) |
| Web (LiveKit-room) transfer | `tenant_agent.py` (`do_forward_to_operator`, `_poll_operator_status`, `_wait_for_operator_in_room`, `_remove_ai_from_room`) |
| Escalation decision core | `navai-agent/src/tools/platform/{escalate.py,transfer_guardian.py}` |
| SIP-participant timing telemetry | `navai-agent/src/observability/telephony_latency.py` (wired in `main.py`) |
| Operator LiveKit token mint / AI removal | `platform/services/api/src/services/livekit.service.ts` |
| Operator handoff API | `platform/.../controllers/operator.controller.ts` (`requestOperator`, `getCallStatus`) |
| PBX CRM-API client (recordings + inner history) | `platform/.../services/pbx.service.ts` |
| PBX webhook ingestion (events + history) | `platform/.../controllers/webhook.controller.ts` |
| Outbound/transfer reconciliation cron | `platform/.../services/call-reconciliation.service.ts` |

---

## 1. End-to-end INBOUND call path

```
 PSTN caller
    │  dials <E164_NUMBER>
    ▼
 Axona / <CARRIER_SIP_HOST>  (PSTN-facing carrier/PBX)
    │  SIP, over registered trunk
    ▼
 Asterisk  trunk-8000/8001 (registered as navai_agent)
    │  inbound lands in context [inc]
    │  exten navai_agent  ─►  Macro(timed-dial-livekit, PJSIP/<E164_NUMBER>@livekit, ...)
    ▼  TLS 5061 → *.sip.livekit.cloud
 LiveKit inbound SIP trunk  ST_xxxxxxxx  (number <E164_NUMBER>, src-IP allowlist <ASTERISK_PUBLIC_IP>)
    │  matched by dispatch rule
    ▼
 Dispatch rule  SDR_xxxxxxxx  (individual)
    │  creates room  "<caller>_<suffix>"  (empty_timeout 300s)
    │  dispatches agent BY NAME into the room
    ▼
 NavAI agent worker  (AgentServer :8088, @server.rtc_session(agent_name=...))
    │  main.py entrypoint:
    │   1. extract_called_phone(ctx)  ← SIP/dispatch metadata (NOT room name)
    │   2. resolve_tenant_for_call()  ← TenantRegistry phone→config
    │   3. extract_caller_phone(ctx)  ← sip.phoneNumber attr / room-name head
    │   4. caller history → effective language → STT/TTS/LLM
    │   5. create_call() record on Platform API
    │   6. session.start(agent, room) + ctx.connect()
    ▼
 STT → LLM → TTS conversation  (Yandex STT / Gemini / Yandex TTS, Silero VAD)
    │  optional: caller asks for a human →
    ▼
 Transfer (web room handoff OR SIP-REFER back to Asterisk _XXX → queue)  [see §3]
```

### 1.1 Hop-by-hop config objects

**Hop A — Carrier → Asterisk trunk.** The PSTN number terminates on the Axona PBX, which forwards
to Asterisk over a registered trunk (`pjsip_wizard.conf`):
```ini
[trunk-8000](!)
type = wizard
sends_registrations = yes
remote_hosts = <CARRIER_SIP_HOST>
outbound_auth/username = navai_agent
endpoint/context = inc          ; inbound from the carrier lands in [inc]
```

**Hop B — Asterisk dialplan `[inc]` → LiveKit endpoint.** (`extensions.conf`)
```ini
[inc]
exten => navai_agent,1,Macro(timed-dial-livekit,PJSIP/<E164_NUMBER>@livekit,,,navai_agent)
exten => debt_collector_agent,1,Macro(timed-dial-livekit,PJSIP/<E164_NUMBER>@livekit_min_fin_agent,,,debt_collector_agent)
exten => testagent2,1,Macro(timed-dial-livekit,PJSIP/<E164_NUMBER>@livekit_testagent2,,,testagent2)
exten => _+X.,1,Macro(timed-dial-livekit,PJSIP/<E164_NUMBER>@livekit,,,catchall)   ; E.164 catch-all → DEV
exten => _XXX,1,Dial(PJSIP/${EXTEN}@trunk-human)                                    ; 3-digit → human operator
```
`macro-timed-dial-livekit` stamps `CDR(userfield)` and emits a `CELGenUserEvent` (for latency
correlation), then `Dial(${ARG1},${ARG2},${ARG3})`. The number in `PJSIP/<E164_NUMBER>@livekit`
is the **dialed user part** sent to LiveKit; it becomes the `called` number the agent reads.

**Hop C — LiveKit SIP endpoint (`[livekit]`).** TLS to `*.sip.livekit.cloud`. PROD endpoints
(`[livekit_min_fin_agent]`, `[livekit_testagent2]`) carry `outbound_auth` + `from_domain` so the
LiveKit project authenticates the leg.

**Hop D — LiveKit inbound trunk `ST_xxxxxxxx`.** Maps the inbound number `<E164_NUMBER>` and
allows source IP `<ASTERISK_PUBLIC_IP>` only. No SIP credential — the IP allowlist *is* the auth.

**Hop E — Dispatch rule `SDR_xxxxxxxx`.** `individual`, room `<caller>_<suffix>`,
`empty_timeout 300s`, dispatch agent by name. This is why `utils/phone.extract_caller_phone`
parses the **room-name head** (`<E164_NUMBER>_7m4SYf...` → `<E164_NUMBER>`) as a fallback for the
caller number, and why `extract_called_phone` explicitly **ignores** the room name (it encodes the
caller, not the agent).

**Hop F — Agent worker (`main.py`).** `AgentServer(port=8088, num_idle_processes=5)` pre-warms
idle worker processes (Silero VAD + per-tenant Qdrant KB) so an inbound SIP leg is answered in
~1 s instead of the ~9 s cold-start. `entrypoint(ctx)`:
1. `phone = extract_called_phone(ctx)` — reads `ctx.job.metadata` (dispatch) → `ctx.room.metadata`, keys `called_phone`/`destination_phone`/`agent_phone`/`phone`.
2. `resolve_tenant_for_call(called_phone=phone, tenant_registry=...)` — strict by default (`MULTI_TENANT_STRICT_ROUTING=true`): an unknown called-number **fails closed** (no tenant → entrypoint returns, call terminated). `SINGLE_TENANT_MODE=true` + strict off falls back to the default tenant.
3. `extract_caller_phone(ctx)` — first `participant.attributes["sip.phoneNumber"]`, else room-name head.
4. Caller history → effective language → STT/TTS/LLM (per-language voices).
5. `create_call(...)` writes the inbound call record (`call_sid = room_name`, `metadata.room_name`, `agent_identity`, `language`).
6. `session.start(agent, room)` then `ctx.connect()`.
7. Room events wire SIP-participant timing into `TelephonyLatencyTracker`: `participant_connected` / `participant_attributes_changed` (reads `sip.callStatus`) / `track_subscribed`. Already-connected SIP participants (inbound arrives before the entrypoint runs) are marked retroactively.

> **Inbound = caller-initiated, agent answers.** No platform code originates an inbound call.
> The Platform API may *also* receive a PBX `INCOMING` webhook for the same call (it creates a
> parallel `direction:'inbound'` record keyed by `pbx_call_id`) — the two records are later
> stitched by reconciliation (§7).

---

## 2. End-to-end OUTBOUND call path

There are **two distinct outbound flows**, and neither is programmatically originated by code in
`navai-agent/src` or `platform/services/api/src` (verified — no `create_sip_participant`,
`CreateSIPParticipant`, `AgentDispatch`, or `originate` calls exist in either `src` tree).

### 2.1 Operator outbound (human places a PSTN call)
The dominant outbound path today. A human operator dials out from the Axona/CRM softphone:

```
 Operator softphone (CRM / queue agent)
    │
    ▼
 Asterisk  context [outbound-calls]   (also reached by LiveKit via [livekit-inbound])
    │  _+998XXXXXXXXX / _998XXXXXXXXX  →  strip leading '+'  →  Dial(PJSIP/${num}@trunk-out)
    ▼
 trunk-out  →  <OUTBOUND_CARRIER_HOST>  →  PSTN  →  callee
```
The Platform API learns about it **only via the PBX webhook**: `webhook.controller.ts`
`processEvent`/`processHistory` handle `OUTGOING` / `type:'out'` and create a `direction:'outbound'`
call with `metadata.source='operator_outbound'` (`createOutboundCallFromEvent`), resolving the
operator by `ext`/`user`. Status transitions `ringing → in_progress (ACCEPTED) → completed/failed
(COMPLETED/CANCELLED)`.

### 2.2 Agent-/LiveKit-initiated outbound (the seam for future programmatic dialing)
The infra path exists end to end:
```
 LiveKit (asked to dial a PSTN number)
    │  TLS, identify-matched as user 'livekit'
    ▼
 Asterisk endpoint [livekit-inbound]  →  context [outbound-calls]
    │  _+998XXXXXXXXX  →  strip '+'  →  Dial(PJSIP/${num}@trunk-out)   (timing CDR stamped)
    ▼
 trunk-out → <OUTBOUND_CARRIER_HOST> → PSTN
```
This is the **integration seam** for outbound campaigns / callbacks. The carrier-facing identify
(LiveKit IP ranges) and the `outbound-calls` dialplan are already provisioned. To use it, a
caller would issue a LiveKit `CreateSIPParticipant` against an **outbound** SIP trunk that points
at `[livekit-inbound]` — *not currently called from these repos.* The only "dial-out" the agent
performs today is the SIP-REFER transfer (§3.2), which reuses the existing inbound SIP leg rather
than originating a new one.

### 2.3 OTP voice origination (`[otp-*]`, NAV-219)
A separate Asterisk-native outbound: the `[otp-*]` contexts originate a call (CallerID
`NavAI/<OUTBOUND_TRUNK_USER>`) and play a generated `custom/<file>.sln` audio file for OTP delivery.
Triggered by Asterisk-side automation (call files / AMI / ARI), not by the Python agent or the
Platform API. Listed here for completeness as a third outbound seam.

---

## 3. Human / operator TRANSFER path

The escalation **decision** is shared (`transfer_guardian.py`); the **fire** has two
implementations selected by `config.transfer.transfer_mode` (`web` default, or `sip`).

### 3.0 Decision core (both modes)
1. LLM calls `request_escalation(reason_for_transfer)` (`tools/platform/escalate.py`).
2. `transfer_guardian.evaluate_request` applies, in order:
   - **Out-of-hours gate** (`_is_within_office_hours`, Asia/Tashkent, half-open `[start,end)`): outside office hours → hand off to the `AppealAgent` sub-agent (record a callback) instead of an operator.
   - **Strict reasons** (`kb_miss`) → return a reflection prompt; the LLM must call `confirm_escalation(reasoning=...)`. **Loop-break**: after `_LOOP_BREAK_THRESHOLD = 2` unconfirmed requests the transfer fires anyway (caller never gets stuck on a silent line).
   - **Lenient reasons** (`out_of_scope`, `psychological_confirmed`, `user_dissatisfied`) → fire immediately (self-justifying).
3. On a `FireDecision`, `buffer_metadata(...)` writes `metadata.transfer.{ai_attempt_summary,reason_for_transfer,loop_break}` for the shutdown PATCH, then `do_forward_to_operator()` runs.
4. `do_forward_to_operator` re-checks the schedule (transfer number containing `"105"` is a priority transfer that bypasses time constraints), sets `transfer_reason`, and branches on `transfer_mode`.

### 3.1 WEB transfer (default — operator joins the LiveKit room)
No SIP leg to a phone; the operator joins the **same** LiveKit room over WebRTC.
```
 Agent.do_forward_to_operator() [transfer_mode=web]
    │ 1. PATCH call record (status, transfer_reason, metadata.room_name) via PlatformClient
    │ 2. POST /api/v1/internal/calls/:id/operator   (PlatformClient.request_operator)
    ▼
 Platform API  operator.controller.requestOperator → operatorService.requestOperator
    │  enqueues call, notifies operators (realtime), assigns on pickup
    ▼
 Operator dashboard accepts → operator.controller.createLiveKitToken
    │  livekit.service.createOperatorConnection: mints AccessToken
    │  identity = operator:<operatorId>:<callId>, grant {room, roomJoin, canPublish, canSubscribe}
    ▼
 Operator WebRTC client joins the room
    ▼
 Agent._poll_operator_status() sees status='transferred'
    │  → _wait_for_operator_in_room() (3 stable observations of an identity prefixed 'operator:')
    │  → _remove_ai_from_room()  (agent disconnects; caller ↔ operator remain)
```
Server-side AI removal safety net: `livekit.service.removeAiParticipant` removes the agent
participant **only** when a `sip_*` or `operator:*` participant is present, and never removes a
`sip_*` / `operator:*` / explicitly-protected SIP identity. The web path requires
`call_db_id` + `platform_client`; if missing, `transfer_mode=web` does **not** fall back to SIP.

### 3.2 SIP transfer (`transfer_mode=sip` — REFER back to Asterisk → queue)
The agent issues a LiveKit **SIP REFER** on the existing inbound SIP participant; LiveKit drives
Asterisk to bridge the caller to a human extension.
```
 Agent._sip_transfer(transfer_number)  [transfer_mode=sip]   (tenant_agent.py)
    │  LiveKitAPI(url, key, secret).sip.transfer_sip_participant(
    │     TransferSIPParticipantRequest(
    │        participant_identity=<the SIP participant>,
    │        room_name=<room>,
    │        transfer_to = "tel:<number>"  (or pass-through "sip:105@host"/"tel:+998...")))
    ▼
 LiveKit  → REFER on the SIP leg → Asterisk
    ▼
 Asterisk  [inc]  _XXX (3-digit)  →  Dial(PJSIP/${EXTEN}@trunk-human)
    │  OR  [from-internal]: exten human → PJSIP/testagent@trunk-human ; _XXX → operator ext
    ▼
 Human queue (queue1..10) / operator extension
```
Immediately after LiveKit accepts the REFER, `_record_sip_transfer_initiated` PATCHes the call:
`status='transferred'`, `metadata.handoff_mode='sip'`, `handoff_completed=False`,
`sip_transfer_to=<target>`. The **operator-leg outcome** (did a human actually answer?) is
unknown to the agent and is resolved later by reconciliation (§7) and PBX webhooks, which set
`second_callid` / `operator_pbx_call_id`, `operator_answered`, `operator_no_answer`, and the
terminal status (`completed` / `transferred` / `abandoned`).

> **Why two transfer modes?** `web` keeps the conversation in LiveKit (full transcript, recording,
> and realtime dashboard state for an in-house operator pool). `sip` punts the caller back onto the
> PBX queue (legacy call-center, PBX recordings). The blueprint default is `web`; `sip` is the seam
> for integrating an existing carrier-side call center.

---

## 4. Provisioning a NEW tenant phone number (the replication recipe)

This is the concrete blueprint to add a number — e.g. **a Pakistani number** — end to end.
Five artifacts must agree on the **same dialed number** (the `called` digits) so tenant
resolution works: Asterisk trunk, Asterisk dialplan exten, LiveKit inbound trunk, LiveKit
dispatch rule, and the agent tenant config.

### Step 1 — Carrier / PSTN trunk (Asterisk `pjsip_wizard.conf`)
Register a trunk to the carrier that terminates the new number.
```ini
[trunk-<TENANT>](!)
type = wizard
sends_registrations = yes              ; 'no' if the carrier delivers DIDs without registration
remote_hosts = <CARRIER_SIP_HOST>      ; e.g. sip.<pk-carrier>.pk
outbound_auth/username = <TENANT_SIP_USER>
outbound_auth/password = <TENANT_SIP_PASSWORD>
endpoint/context = inc                  ; inbound from carrier lands in [inc]
endpoint/from_domain = <CARRIER_SIP_HOST>
```

### Step 2 — Dialplan exten (Asterisk `extensions.conf`, context `[inc]`)
Map the inbound number to a LiveKit endpoint via the timed-dial macro:
```ini
[inc]
exten => <TENANT_AGENT_NAME>,1,Macro(timed-dial-livekit,PJSIP/<E164_NUMBER>@livekit_<PROJECT>,,,<TENANT_AGENT_NAME>)
```
The user part (`<E164_NUMBER>`) must equal the number LiveKit's inbound trunk expects, and the
agent's tenant config must list it in `tenant.phone_numbers`.

### Step 3 — LiveKit inbound SIP trunk
Create an inbound trunk for the number, restricted to the Asterisk host IP:
```
livekit sip inbound create \
  --numbers '<E164_NUMBER>' \
  --allowed-addresses '<ASTERISK_PUBLIC_IP>'   # IP allowlist = the auth; no SIP credential
# → returns trunk id ST_xxxxxxxx
```

### Step 4 — LiveKit dispatch rule
Create an individual dispatch rule that creates a per-call room and dispatches the agent by name:
```
livekit sip dispatch create \
  --trunks 'ST_xxxxxxxx' \
  --individual --room-prefix '' \         # room becomes "<caller>_<suffix>"
  --agent-name '<AGENT_NAME>' \           # MUST match @server.rtc_session(agent_name=...)
  --empty-timeout 300
# → returns rule id SDR_xxxxxxxx
```
`<AGENT_NAME>` must equal the agent worker's registered name (env `AGENT_NAME`, default
`navai-agent`). A single agent binary serves all tenants; routing is by **called number**, not by
a per-tenant worker.

### Step 5 — Agent tenant config (`navai-agent/configs/tenants/<slug>.yaml`)
```yaml
tenant:
  id: <mongo-objectid>
  slug: <tenant-slug>
  name: <Tenant Name>
  phone_numbers: ["<E164_NUMBER>"]   # registry maps this → this config
languages:
  available: ["uz", "ru"]            # or ["en", "ur"] for a PK deployment
  default: "uz"
transfer:
  enabled: true
  transfer_mode: web                 # or "sip"
  transfer_number: "<EXT_OR_E164>"   # only used in sip mode; "105" = priority bypass
  office_days: [0,1,2,3,4]           # Mon–Fri (Asia/Tashkent clock — change TZ for PK)
  office_hours_start: 9
  office_hours_end: 18
voice:  { ... }   # per-language STT/TTS voices
knowledge_base: { enabled: true, collection: <qdrant-collection> }
```
`TenantRegistry` maps each entry in `phone_numbers` → this config at load time. **No code change
and no redeploy of the agent binary** is needed for a new number — drop the YAML, restart the
worker (or hot-reload), provision steps 1–4.

### Step 6 — Platform side (operator transfer + reconciliation)
- Create the Tenant in MongoDB with the same `phone_numbers` so `resolveTenantByPhone` (webhook +
  reconciliation) finds it from `telnum`/`diversion`.
- For SIP-mode transfers, create operator `User`s with `role:'operator'`, `ext_number` set (the
  reconciliation matcher keys on `ext_number` and caller phone).
- Point the PBX webhook (`POST /api/v1/webhooks/pbx`) at the Platform API with the shared
  `PBX_CRM_TOKEN`, and set `PBX_DOMAIN`/`PBX_API_KEY`/`PBX_NUMBER` for recording fetch.

### Provisioning checklist
| # | Artifact | Must match on |
|---|----------|---------------|
| 1 | Asterisk PSTN trunk (`pjsip_wizard.conf`) | carrier creds, `context=inc` |
| 2 | Asterisk `[inc]` exten | dialed number → `@livekit_<project>` |
| 3 | LiveKit inbound trunk | `<E164_NUMBER>` + Asterisk IP allowlist |
| 4 | LiveKit dispatch rule | `--agent-name` = `AGENT_NAME` |
| 5 | Agent tenant YAML | `tenant.phone_numbers` = `<E164_NUMBER>` |
| 6 | Platform Tenant + operators | `phone_numbers`, operator `ext_number` |

---

## 5. PSTN provider abstraction (Uzbekistan today → Pakistan tomorrow)

### 5.1 Today's providers
- **Inbound carrier:** Axona / `<CARRIER_SIP_HOST>` — terminates the Uzbek DIDs, Asterisk
  registers to it (`trunk-8000/8001`). Also exposes the CRM API (`/crmapi/v1`) the Platform uses
  for recordings and inner-call history.
- **Outbound carrier:** `<OUTBOUND_CARRIER_HOST>` (`trunk-out`, user `<OUTBOUND_TRUNK_USER>`) — egress to PSTN.

### 5.2 The integration seam
The provider is fully abstracted behind **Asterisk trunk endpoints**. Nothing above Asterisk
knows the carrier identity:
- LiveKit only ever speaks SIP/TLS to the Asterisk `[livekit*]`/`[livekit-inbound]` endpoints.
- The agent only speaks LiveKit (rooms, REFER) — it never names a carrier.
- The Platform API touches the carrier only through (a) the CRM-API base URL
  (`https://<PBX_DOMAIN>/crmapi/v1`, `pbx.service.ts`) and (b) the inbound webhook. Both are
  config-driven (`PBX_DOMAIN`, `PBX_API_KEY`, `PBX_NUMBER`, `PBX_CRM_TOKEN`).

So a carrier swap touches exactly three things: the Asterisk trunk wizard(s), the
`PBX_DOMAIN`/keys env (if the new carrier offers a recording/history CRM API), and the webhook
source pointing at `/api/v1/webhooks/pbx`.

### 5.3 What a Pakistani deployment substitutes (identify only — do not implement)
- **Inbound DID + outbound termination:** a Pakistani SIP carrier (e.g. a PTA-licensed LDI / class-4
  SIP-trunk provider, or an OTT termination vendor) replaces Axona/<OUTBOUND_CARRIER_HOST>. Provision two trunk
  wizards (inbound `context=inc`, outbound via `[outbound-calls]` → `trunk-out`).
- **Numbering plan:** the `[outbound-calls]` patterns (`_+998XXXXXXXXX` / `_998XXXXXXXXX`) become
  Pakistan E.164 (`_+92XXXXXXXXXX` / `_92XXXXXXXXXX`); the `+`-strip + `Dial(@trunk-out)` shape is
  unchanged. Inbound exten uses the PK DID.
- **Recording/history API:** if the PK carrier exposes no `/crmapi/v1`-style API, the
  `pbx.service.ts` recording-fetch + reconciliation degrade gracefully (the service already no-ops
  when `PBX_DOMAIN`/`PBX_API_KEY` are unset) — fall back to LiveKit egress recording instead.
- **Time zone / office hours:** the escalation OOH clock is hard-coded to `Asia/Tashkent`
  (`tools/platform/escalate._TASHKENT_TZ`). A PK deployment must change this to `Asia/Karachi`
  (this is the one code-level change a carrier swap implies).
- **Language:** tenant YAML `languages.available` → `["en","ur"]` (+ matching STT/TTS voices);
  default user-facing strings are Uzbek and would need localization.

**Seam summary:** SIP trunk in/out at Asterisk + (optional) carrier recording API + webhook.
Everything else (LiveKit, agent, Platform business logic) is carrier-agnostic.

---

## 6. TEMPLATE Asterisk configs (genericized blueprint — no NavAI secrets)

> Commit-ready placeholders. Replace `<...>` tokens. These mirror the verified prod config with
> secrets and tenant identities stripped. Macro `timed-dial-livekit` stamps CDR + a user event for
> latency correlation, then dials.

### 6.1 `pjsip.conf` — transports + LiveKit interconnect endpoints
```ini
;========================= TRANSPORTS =========================
[transport-udp]
type = transport
protocol = udp
bind = 0.0.0.0:5060
external_media_address = <ASTERISK_PUBLIC_IP>
external_signaling_address = <ASTERISK_NAT_SIGNALING_IP>

[transport-tls]
type = transport
protocol = tls
bind = 0.0.0.0:5061
cert_file = /etc/asterisk/keys/asterisk.crt
priv_key_file = /etc/asterisk/keys/asterisk.key
method = tlsv1_2

[transport-tcp]
type = transport
protocol = tcp
bind = 0.0.0.0:5060

;========== LIVEKIT OUTBOUND ENDPOINT (Asterisk → LiveKit, inbound calls) ==========
[livekit]
type = endpoint
transport = transport-tls
context = inc
disallow = all
allow = ulaw,alaw,opus
outbound_auth = livekit-auth
from_domain = <LIVEKIT_PROJECT>.sip.livekit.cloud
aors = livekit-aor
direct_media = no

[livekit-aor]
type = aor
contact = sip:<LIVEKIT_PROJECT>.sip.livekit.cloud:5061\;transport=tls

[livekit-auth]
type = auth
auth_type = userpass
username = <LIVEKIT_SIP_USERNAME>
password = <LIVEKIT_SIP_PASSWORD>

;========== LIVEKIT INBOUND ENDPOINT (LiveKit → Asterisk, outbound calls) ==========
[livekit-inbound]
type = endpoint
transport = transport-tls
context = outbound-calls
disallow = all
allow = ulaw,alaw,opus
direct_media = no

[livekit-identify]
type = identify
endpoint = livekit-inbound
match = <LIVEKIT_SIP_IP_RANGE>
match = <LIVEKIT_SIP_IP_RANGE>
match = <LIVEKIT_SIP_IP_RANGE>
match = <LIVEKIT_SIP_IP_RANGE>
match = <LIVEKIT_EXTRA_IP>
```

### 6.2 `pjsip_wizard.conf` — generic PSTN trunks
```ini
;========== INBOUND/OUTBOUND PSTN TRUNK (carrier-facing) ==========
[trunk-pstn](!)
type = wizard
sends_registrations = yes
remote_hosts = <CARRIER_SIP_HOST>
outbound_auth/username = <CARRIER_SIP_USER>
outbound_auth/password = <CARRIER_SIP_PASSWORD>
endpoint/context = inc
endpoint/from_domain = <CARRIER_SIP_HOST>
endpoint/disallow = all
endpoint/allow = ulaw,alaw

;========== OUTBOUND-ONLY EGRESS TRUNK ==========
[trunk-out](trunk-pstn)
remote_hosts = <OUTBOUND_CARRIER_HOST>
outbound_auth/username = <OUTBOUND_CARRIER_USER>
outbound_auth/password = <OUTBOUND_CARRIER_PASSWORD>

;========== HUMAN-OPERATOR TRUNK (no registration; for SIP-REFER transfers) ==========
[trunk-human](trunk-pstn)
sends_registrations = no
remote_hosts = <HUMAN_PBX_HOST>
outbound_auth/username = <HUMAN_PBX_USER>
outbound_auth/password = <HUMAN_PBX_PASSWORD>
```

### 6.3 `extensions.conf` — macro + contexts `inc` / `outbound-calls` / `from-internal`
```ini
;========================= TIMED-DIAL MACRO =========================
; ARG1 = dial target (e.g. PJSIP/<E164>@livekit)
; ARG2 = Dial timeout/options  ARG3 = Dial flags  ARG4 = agent/label (for CDR)
[macro-timed-dial-livekit]
exten => s,1,Set(CDR(userfield)=${ARG4}:${EPOCH})
 same => n,UserEvent(CallTiming,Agent: ${ARG4},Epoch: ${EPOCH},Channel: ${CHANNEL})
 same => n,Dial(${ARG1},${ARG2},${ARG3})
 same => n,Hangup()

;========================= INBOUND (PSTN → LiveKit) =========================
[inc]
; one exten per tenant agent — dialed number's user part must match the LiveKit inbound trunk
exten => <TENANT_AGENT_NAME>,1,Macro(timed-dial-livekit,PJSIP/<E164_NUMBER>@livekit,,,<TENANT_AGENT_NAME>)
; E.164 catch-all → default LiveKit project
exten => _+X.,1,Macro(timed-dial-livekit,PJSIP/<DEFAULT_E164>@livekit,,,catchall)
; 3-digit dialed → human operator extension (also the SIP-REFER transfer target)
exten => _XXX,1,Dial(PJSIP/${EXTEN}@trunk-human)
 same => n,Hangup()

;========================= OUTBOUND (LiveKit/operator → PSTN) =========================
[outbound-calls]
; strip leading '+' then egress via the outbound trunk, with timing CDR
exten => _+<CC>X.,1,Set(CDR(userfield)=out:${EPOCH})
 same => n,Set(num=${EXTEN:1})
 same => n,Dial(PJSIP/${num}@trunk-out)
 same => n,Hangup()
exten => _<CC>X.,1,Set(CDR(userfield)=out:${EPOCH})
 same => n,Dial(PJSIP/${EXTEN}@trunk-out)
 same => n,Hangup()
; <CC> = country code digits, e.g. 998 (UZ) or 92 (PK)

;========================= INTERNAL (operator/queue) =========================
[from-internal]
exten => human,1,Dial(PJSIP/<HUMAN_AGENT_USER>@trunk-human)
 same => n,Hangup()
exten => _XXX,1,Dial(PJSIP/${EXTEN})        ; operator extension
 same => n,Hangup()
```

### 6.4 LiveKit provisioning (templated CLI)
```bash
# Inbound trunk (IP allowlist = auth)
livekit sip inbound create --numbers '<E164_NUMBER>' --allowed-addresses '<ASTERISK_PUBLIC_IP>'
# Individual dispatch rule → per-call room, dispatch agent by name
livekit sip dispatch create --trunks 'ST_xxxx' --individual --room-prefix '' \
  --agent-name '<AGENT_NAME>' --empty-timeout 300
```

---

## 7. PBX reconciliation & recording ingestion (Platform side)

The agent's view of a call ends when it leaves the room; the **operator-leg truth** (did a human
pick up? how long? recording URL?) comes from the PBX. Two mechanisms stitch this in:

1. **Webhook ingestion** (`webhook.controller.ts`, `POST /api/v1/webhooks/pbx`, auth via
   `crm_token` == `PBX_CRM_TOKEN`). `cmd:'event'` handles `INCOMING/OUTGOING/ACCEPTED/
   TRANSFERRED/CANCELLED/COMPLETED`; `cmd:'history'` ingests final status + recording `link`.
   It links the operator leg to the original call via `second_callid` / `operator_pbx_call_id`
   (NAV-186: `<carrier>` does not emit `TRANSFERRED` for SIP REFER, so the operator-leg
   `INCOMING` is matched to the original call by recent caller phone, then linked). Terminal
   statuses derive `completed` / `transferred` / `abandoned` and operator-answered/no-answer.

2. **Polling reconciliation cron** (`call-reconciliation.service.ts`, every cycle, lookback
   `CALL_RECONCILIATION_LOOKBACK_MINUTES=90`). For completed inbound calls with no assigned
   operator, and for transfer outcomes with a `second_callid`, it queries
   `pbx.service.getInnerHistory` (`/history/inner/json`) and matches by **caller `from` phone +
   operator `to_extension`** within a time window around `transferred_at`/`picked_up_at`/`ended_at`.
   On match it sets `assigned_operator_id`, `operator_leg_status` (`success`/`noanswer`),
   `operator_wait_seconds`, `operator_talk_seconds`, and the resolved status.

3. **Recording fetch** (`pbx.service.getRecordingsForMurojat`, `/history/json`, `X-API-KEY`)
   pulls call recordings filtered by caller phone + `diversion` (agent phone) + success status.
   Degrades to no-op when `PBX_DOMAIN`/`PBX_API_KEY` are unset.

These three are the carrier-side data seam: a non-`<carrier>` carrier either implements an
equivalent CRM API (re-point `PBX_DOMAIN`) or this layer no-ops and recordings come from LiveKit
egress instead.

---

## 8. Key gotchas & invariants
- **Tenant resolution is by *called* number, not room name.** Room name encodes the *caller*.
  `extract_called_phone` reads dispatch/room **metadata**; `extract_caller_phone` reads
  `sip.phoneNumber` or the room-name head. Don't conflate them.
- **Strict routing fails closed.** Unknown called-number → entrypoint returns, call drops. Use
  `SINGLE_TENANT_MODE=true` + `MULTI_TENANT_STRICT_ROUTING=false` only for dev/single-tenant.
- **Inbound LiveKit trunk has no SIP auth** — the `<ASTERISK_PUBLIC_IP>` IP allowlist is the security
  boundary. Lock the Asterisk public IP; rotate carefully.
- **`AGENT_NAME` must match the dispatch rule's `--agent-name`** or the agent never joins.
- **`transfer_mode=web` never falls back to SIP** (by design). SIP needs `transfer_number` +
  job context; web needs `call_db_id` + `platform_client`.
- **One binary, N tenants.** Adding a number is config + infra provisioning, not a code change.
- **OOH clock is Asia/Tashkent** in `escalate.py` — the single TZ-coupling to fix for non-UZ.
- **Two ports:** agent worker `:8088` (LiveKit), health/observability `:8082`
  (`/health`, `/network/telephony`).
