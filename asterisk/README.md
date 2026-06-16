# Asterisk Telephony Templates (PSTN / SIP plane)

> **These are TEMPLATES, not a working config.** Every `<PLACEHOLDER>` must be
> replaced with real values before Asterisk will route a single call. Nothing
> here contains real credentials, hosts, IPs, or phone numbers.

This directory is the **PSTN/SIP plane** of the urdu-voice system. Asterisk
(PJSIP, Asterisk 20.x) bridges the carrier-facing SIP trunks to LiveKit Cloud
over TLS. The voice agent never speaks SIP; Asterisk never speaks to the LLM —
**LiveKit is the bridge**.

## Files

| File | Purpose |
|------|---------|
| `pjsip.conf` | Transports (udp/tls/tcp) + the LiveKit interconnect endpoints (`[livekit]` outbound to LiveKit for inbound calls; `[livekit-inbound]` + `[livekit-identify]` for the programmatic-outbound seam). |
| `pjsip_wizard.conf` | Generic PSTN trunk wizards: `[trunk-carrier]` (inbound+outbound base), `[trunk-out]` (egress), `[trunk-human]` (SIP-REFER transfer target), `[queue-agent]` (operator seat user-template). |
| `extensions.conf` | The `[macro-timed-dial-livekit]` macro + `[inc]` (inbound DID → LiveKit), `[outbound-calls]` (PK `+92` numbering plan), `[from-internal]` (human transfer / operator extensions). |

## Install

1. Copy each file to the Asterisk config dir on the PBX host:
   ```bash
   sudo cp pjsip.conf          /etc/asterisk/pjsip.conf
   sudo cp pjsip_wizard.conf   /etc/asterisk/pjsip_wizard.conf
   sudo cp extensions.conf     /etc/asterisk/extensions.conf
   ```
2. Place the TLS cert/key for the LiveKit interconnect under `/etc/asterisk/keys/`
   (`asterisk.crt`, `asterisk.key`). **Never commit these** — `asterisk/keys/`
   is gitignored.
3. Replace all `<PLACEHOLDER>` tokens (carrier host/creds, public IPs, LiveKit
   SIP host, DIDs, agent name).
4. Reload Asterisk:
   ```bash
   sudo asterisk -rx "pjsip reload"
   sudo asterisk -rx "dialplan reload"
   ```
5. Verify:
   ```bash
   sudo asterisk -rx "pjsip show registrations"   # carrier trunk should be Registered
   sudo asterisk -rx "pjsip show endpoints"
   sudo asterisk -rx "dialplan show inc"
   ```

## Placeholders you must fill in

| Token | Meaning |
|-------|---------|
| `<ASTERISK_PUBLIC_IP>` / `<ASTERISK_NAT_SIGNALING_IP>` | This host's external/NAT addresses for media + signaling. |
| `<LIVEKIT_SIP_HOST>` | LiveKit project SIP host → `<this>.sip.livekit.cloud`. |
| `<LIVEKIT_SIP_USERNAME>` / `<LIVEKIT_SIP_PASSWORD>` | Outbound auth to the LiveKit SIP endpoint (if the project requires it). |
| `<LIVEKIT_SIP_IP_RANGE_*>` / `<LIVEKIT_EXTRA_IP>` | LiveKit Cloud SIP source ranges for the `identify` (outbound seam). Confirm current ranges in the LiveKit docs. |
| `<CARRIER_SIP_HOST>` / `<TRUNK_USER>` / `<TRUNK_PASS>` | PSTN carrier registration (your PTA-licensed PK SIP provider). |
| `<OUTBOUND_CARRIER_HOST>` / `<OUTBOUND_TRUNK_USER>` / `<OUTBOUND_TRUNK_PASS>` | Egress termination vendor. |
| `<HUMAN_PBX_HOST>` / `<HUMAN_PBX_USER>` / `<HUMAN_PBX_PASS>` / `<HUMAN_AGENT_USER>` | The human-operator PBX / queue for SIP transfers. |
| `<QUEUE_AGENT_USER>` / `<QUEUE_AGENT_PASS>` | Per-seat operator softphone creds. |
| `<TENANT_AGENT_NAME>` | The exten label the carrier presents / your tenant routing label. |
| `+92XXXXXXXXXX` / `<DEFAULT_E164>` | The tenant DID(s) in E.164. |

## How it fits the call flow

- **Inbound:** carrier → `trunk-carrier` (context `inc`) → `[inc]` exten →
  `Macro(timed-dial-livekit, PJSIP/<DID>@livekit)` → TLS 5061 → LiveKit inbound
  trunk → dispatch rule → agent.
- **Outbound (operator):** softphone → `[outbound-calls]` → `trunk-out` → PSTN.
- **Outbound (programmatic seam):** LiveKit (identify-matched) → `[livekit-inbound]`
  → `[outbound-calls]` → `trunk-out`. Not wired by application code today.
- **Transfer (sip mode):** LiveKit REFER on the existing SIP leg → `[inc]` `_XXX`
  → `trunk-human` / queue.

See `../docs/TELEPHONY.md` for the full hop-by-hop reference and
`../docs/PROVISION-TENANT.md` for the end-to-end number-provisioning runbook.
