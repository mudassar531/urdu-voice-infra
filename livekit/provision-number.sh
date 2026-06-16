#!/usr/bin/env bash
# ============================================================================
# provision-number.sh — LiveKit SIP provisioning TEMPLATE (urdu-voice-infra)
# ============================================================================
# Creates the LiveKit-side artifacts for a new tenant phone number:
#   1. an INBOUND SIP trunk (number + Asterisk-IP allowlist; IP allowlist is the
#      auth — there is NO SIP credential on the inbound trunk), and
#   2. an INDIVIDUAL dispatch rule that creates a per-call room and dispatches
#      the agent BY NAME.
#
# This is a TEMPLATE. Fill the placeholders below (or pass them as env vars),
# review, then run. Requires the LiveKit CLI (`lk`, formerly `livekit-cli`) and
# LIVEKIT_URL / LIVEKIT_API_KEY / LIVEKIT_API_SECRET in your environment
# (e.g. via `lk cloud auth` or exported vars — NEVER commit them).
#
# Docs: https://docs.livekit.io/sip/   — confirm exact flag names for your CLI
# version; older builds use `livekit-cli sip ...`, newer use `lk sip ...`.
# ============================================================================
set -euo pipefail

# ---- REQUIRED placeholders (edit or export before running) -----------------
E164_NUMBER="${E164_NUMBER:-+92XXXXXXXXXX}"          # the tenant DID, E.164
ASTERISK_PUBLIC_IP="${ASTERISK_PUBLIC_IP:-<ASTERISK_PUBLIC_IP>}"  # IP allowlist = auth
AGENT_NAME="${AGENT_NAME:-urdu-voice-agent}"          # MUST equal the worker's AGENT_NAME
EMPTY_TIMEOUT="${EMPTY_TIMEOUT:-300}"                 # seconds an empty room lingers

# Pick the CLI binary: prefer `lk`, fall back to `livekit-cli`.
LK_BIN="${LK_BIN:-lk}"
command -v "$LK_BIN" >/dev/null 2>&1 || LK_BIN="livekit-cli"

echo "== Creating LiveKit INBOUND SIP trunk for ${E164_NUMBER} =="
echo "   (allowed source IP = Asterisk host ${ASTERISK_PUBLIC_IP}; IP allowlist is the auth)"
# Returns a trunk id like ST_xxxxxxxx — capture it and feed it to the dispatch rule.
"$LK_BIN" sip inbound create \
  --numbers "${E164_NUMBER}" \
  --allowed-addresses "${ASTERISK_PUBLIC_IP}"
# Copy the returned ST_... id into TRUNK_ID below (or scripts can parse JSON output).

TRUNK_ID="${TRUNK_ID:-ST_xxxxxxxx}"   # <-- paste the trunk id from the step above

echo "== Creating INDIVIDUAL dispatch rule (per-call room, dispatch by name) =="
echo "   --agent-name '${AGENT_NAME}' MUST equal the agent worker's AGENT_NAME env"
"$LK_BIN" sip dispatch create \
  --trunks "${TRUNK_ID}" \
  --individual \
  --room-prefix '' \
  --agent-name "${AGENT_NAME}" \
  --empty-timeout "${EMPTY_TIMEOUT}"
# Returns a dispatch rule id like SDR_xxxxxxxx.

echo "== Done. Verify with: =="
echo "   ${LK_BIN} sip inbound list"
echo "   ${LK_BIN} sip dispatch list"
echo
echo "Reminder: the SAME DID (${E164_NUMBER}) must appear in:"
echo "  - Asterisk pjsip_wizard.conf trunk + extensions.conf [inc] exten"
echo "  - this LiveKit inbound trunk + dispatch rule"
echo "  - the agent tenant YAML  tenant.phone_numbers"
echo "  - the platform Tenant record  phone_numbers"
