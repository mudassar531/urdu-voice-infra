# LiveKit Provisioning (Media / room plane)

LiveKit Cloud is the **SIP ↔ WebRTC bridge**. For each tenant phone number you
create two LiveKit objects:

1. **Inbound SIP trunk** — maps the DID and restricts the allowed source IP to
   the Asterisk host. **The IP allowlist IS the auth — there is no SIP
   credential on the inbound trunk.** Lock the Asterisk public IP accordingly.
2. **Individual dispatch rule** — creates a per-call room named
   `<caller>_<suffix>` and dispatches the agent **by name**.

## The `--agent-name` rule (read this twice)

```
livekit sip dispatch create ... --agent-name '<AGENT_NAME>' ...
```

`<AGENT_NAME>` **MUST equal** the agent worker's registered name — the
`AGENT_NAME` env var the agent reads when it calls
`@server.rtc_session(agent_name=AGENT_NAME)`. If they don't match, LiveKit
creates the room but **no agent ever joins** and the caller hears silence. A
single agent binary serves all tenants; routing is by the **called number**, not
by a per-tenant worker — so the same `AGENT_NAME` is used for every tenant's
dispatch rule.

## CLI commands (templated)

```bash
# 1. Inbound trunk (IP allowlist = auth). Returns ST_xxxxxxxx.
livekit sip inbound create \
  --numbers '+92XXXXXXXXXX' \
  --allowed-addresses '<ASTERISK_PUBLIC_IP>'

# 2. Individual dispatch rule -> per-call room, dispatch agent by name. Returns SDR_xxxxxxxx.
livekit sip dispatch create \
  --trunks 'ST_xxxxxxxx' \
  --individual --room-prefix '' \
  --agent-name '<AGENT_NAME>' \
  --empty-timeout 300
```

Newer CLI builds use `lk sip ...`; older builds use `livekit-cli sip ...`.
`provision-number.sh` in this directory wraps both with placeholders.

## Auth / secrets

The CLI needs `LIVEKIT_URL`, `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET` (or
`lk cloud auth`). **Never commit these** — they live in your `.env` (see
`../.env.example`) or the CLI's own credential store.

## The five-artifact agreement

The DID (`+92XXXXXXXXXX`) must be identical across:

| Plane | Artifact |
|-------|----------|
| PSTN/SIP | Asterisk `pjsip_wizard.conf` trunk + `extensions.conf` `[inc]` exten |
| Media | **this** LiveKit inbound trunk + dispatch rule (`--agent-name`) |
| Agent | tenant YAML `tenant.phone_numbers` |
| Platform | `Tenant.phone_numbers` record |

See `../docs/PROVISION-TENANT.md` for the full runbook.
