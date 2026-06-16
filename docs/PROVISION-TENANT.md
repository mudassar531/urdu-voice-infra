# Runbook — Provision a New Pakistani Tenant (end to end)

> Adds one Pakistani call-center tenant with its own `+92` phone number across
> all three planes. **Five telephony artifacts plus the agent + platform records
> must all agree on the same dialed DID** (the `called` digits), or tenant
> resolution fails. This is the canonical onboarding path — it is config +
> provisioning, **not** a code change to the agent binary.

## The five-artifact agreement (memorize this)

| # | Artifact | Repo / system | Must match on |
|---|----------|---------------|---------------|
| 1 | Asterisk PSTN trunk (`pjsip_wizard.conf`) | urdu-voice-infra | carrier creds, `context=inc` |
| 2 | Asterisk `[inc]` exten (`extensions.conf`) | urdu-voice-infra | dialed DID → `@livekit` |
| 3 | LiveKit inbound trunk | LiveKit Cloud | `+92…` DID + Asterisk IP allowlist |
| 4 | LiveKit dispatch rule | LiveKit Cloud | `--agent-name` = `AGENT_NAME` |
| 5 | Agent tenant YAML | urdu-voice-agent | `tenant.phone_numbers` = `+92…` |
| 6 | Platform `Tenant` record + operators | urdu-voice-platform | `phone_numbers`, operator `ext_number` |

---

## A. Agent config (urdu-voice-agent)

1. Copy `configs/tenants/_template.yaml` → `configs/tenants/<slug>.yaml`. Set:
   - `tenant.id` — the 24-char Mongo ObjectId of the platform Tenant record
     (created in step D; do that first or come back and fill it in).
   - `tenant.slug`, `tenant.name`.
   - `tenant.phone_numbers: ["+92XXXXXXXXXX"]` — the DID, E.164.
2. Author `personality.system_prompt` + `greeting` in Urdu. Set:
   ```yaml
   languages: { default: ur, available: [ur] }   # or [ur, en] for bilingual
   voice:
     stt_provider: urdu_stt          # TODO seam — see the agent repo's Urdu STT stub
     tts_provider: urdu_tts          # TODO seam — see the agent repo's Urdu TTS stub
     voices: { ur: "<urdu_voice_id>" }
   ```
   > Until the Urdu STT/TTS engine is wired (it ships as a clearly-marked stub in
   > urdu-voice-agent), point `stt_provider`/`tts_provider` at a managed default
   > (e.g. deepgram/cartesia) so the tenant is callable while the Urdu engine is
   > built.
3. Set `transfer` (`transfer_mode: web` or `sip`, `transfer_number`,
   `office_hours_*`) and the **office timezone to `Asia/Karachi`** (the one
   code-level TZ coupling — default `Asia/Tashkent` in the source must be
   tenant-config-driven / changed for PK).
4. Set `knowledge_base.collection: <slug>_faq`.
5. Add `prod` + `dev` entries (id + phone) to `configs/environments.yaml`.

## B. Knowledge base (urdu-voice-agent)

6. Create `knowledge/<dir>/faq_source.json` — entries of
   `{id, category, question, answer, keywords, source}`.
7. Populate Qdrant (idempotent; embeddings via Gemini/Vertex ADC):
   ```bash
   PYTHONPATH=src python scripts/populate_qdrant.py \
     --source knowledge/<dir>/faq_source.json --collection <slug>_faq
   ```
   Or set the `repopulate_kb.<dir>: true` toggle in `_defaults.yaml` and run the
   `repopulate-kb.yml` workflow (re-embeds in place, no redeploy).
8. Verify retrieval: `python eval/check_kb.py --ssh ...`.

## C. Phone number / SIP (urdu-voice-infra)

9. **Asterisk** — add a carrier trunk + an `[inc]` exten for the DID:
   - In `asterisk/pjsip_wizard.conf`, clone `[trunk-carrier]` for the PK carrier
     that terminates this DID (or reuse it if the same carrier serves all DIDs),
     `endpoint/context = inc`.
   - In `asterisk/extensions.conf`, add to `[inc]`:
     ```ini
     exten => <DDI_LABEL_OR_DID>,1,Macro(timed-dial-livekit,PJSIP/+92XXXXXXXXXX@livekit,,,<TENANT_AGENT_NAME>)
     ```
     The user part `+92XXXXXXXXXX` is what LiveKit's inbound trunk expects and
     what the agent reads as the `called` number.
   - Deploy + reload: `sudo asterisk -rx "pjsip reload"` and
     `sudo asterisk -rx "dialplan reload"`.
10. **LiveKit** — create the inbound trunk + dispatch rule (see
    `livekit/provision-number.sh`):
    ```bash
    livekit sip inbound create --numbers '+92XXXXXXXXXX' \
      --allowed-addresses '<ASTERISK_PUBLIC_IP>'        # returns ST_xxxxxxxx
    livekit sip dispatch create --trunks 'ST_xxxxxxxx' \
      --individual --room-prefix '' \
      --agent-name '<AGENT_NAME>' --empty-timeout 300   # returns SDR_xxxxxxxx
    ```
    **`--agent-name` MUST equal the agent worker's `AGENT_NAME` env** or no agent
    joins and the caller hears silence. The inbound trunk has **no SIP auth** —
    the Asterisk-IP allowlist is the security boundary.

## D. Platform record (urdu-voice-platform)

11. Super-admin → `/admin/tenants/provision`: creates the `Tenant`
    (`phone_numbers: ["+92XXXXXXXXXX"]`, `kb_collection_name: <slug>_faq`,
    branding/features) + admin user + agent config **atomically**. Copy the
    returned tenant ObjectId back into the agent YAML `tenant.id` (step A1) if you
    didn't already.
12. Create operator `User`s (`role: operator`, `ext_number` set) for transfers
    (the reconciliation matcher keys on `ext_number` + caller phone).
13. Provision the per-tenant agent API key and set it in the agent env (the
    data-driven key resolver replaces per-tenant code edits).
14. If using the carrier's recording/history CRM API, set `PBX_DOMAIN` /
    `PBX_API_KEY` / `PBX_NUMBER` / `PBX_CRM_TOKEN` and point the PBX webhook at
    `POST /api/v1/webhooks/pbx`. If the PK carrier exposes no CRM API, this layer
    no-ops gracefully and recordings come from LiveKit egress instead.

## E. Verify

15. Deploy/restart the agent worker; confirm the log line `Tenants loaded: [...]`
    includes the new slug.
16. Place a **test call** to the DID. Expect:
    - `Tenant resolved: <slug>` in the agent log + KB warmup.
    - A call record appears in the dashboard.
    - Operator handoff works (web mode: operator joins the LiveKit room; sip
      mode: caller is REFERred to the human extension/queue).
17. Confirm metrics flow to Grafana (`navai_*` series tagged with the tenant) and
    that a call transcript shows in the live-conversation-debug dashboard.

---

## Carrier-swap seam (Uzbekistan → Pakistan)

The PSTN provider is fully abstracted behind **Asterisk trunk endpoints**.
Nothing above Asterisk (LiveKit, agent, platform business logic) names a carrier.
A carrier swap touches exactly:

1. The Asterisk trunk wizard(s) in `asterisk/pjsip_wizard.conf` (new
   `<CARRIER_SIP_HOST>` + creds, inbound `context=inc`, outbound via
   `[outbound-calls]` → `trunk-out`).
2. The numbering plan in `asterisk/extensions.conf` `[outbound-calls]`
   (`_+92XXXXXXXXXX` / `_92XXXXXXXXXX`).
3. The platform `PBX_*` env (only if the new carrier offers a recording/history
   CRM API) + the webhook source.
4. The escalation office-hours timezone → `Asia/Karachi` (the single code-level
   coupling in the agent).

## Common failure modes

| Symptom | Likely cause |
|---------|--------------|
| Caller hears silence, room created but no agent | `--agent-name` ≠ agent `AGENT_NAME` |
| Call drops immediately, "no tenant" | DID mismatch across the 5 artifacts; strict routing fails closed |
| Agent answers wrong tenant | conflated caller vs called number — tenant resolution uses the **called** number from dispatch/room metadata, not the room name |
| LiveKit rejects the inbound INVITE | Asterisk public IP not in the inbound-trunk allowlist |
| Urdu speech falls back to Uzbek locale | `_LANG_MAP` missing `"ur": "ur-PK"` in the agent's `voice_factory.py` |
