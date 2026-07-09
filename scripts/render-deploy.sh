#!/usr/bin/env bash
#
# One-command Render deploy for the Urdu voice web demo.
#
# Creates (or reuses) two FREE services from the public GitHub repos and wires
# them together:
#   1) urdu-voice-agent    — Docker web service: LiveKit worker + token/email API
#   2) urdu-voice-landing  — static site: the React landing page
#
# Run this on YOUR machine (this cannot run from the Claude sandbox — Render's
# API is firewalled there). Requires: bash, curl, python3.
#
# Usage:
#   export RENDER_API_KEY=rnd_xxx           # rotate the one shared in chat first!
#   export LIVEKIT_URL=wss://cypher-llm-....livekit.cloud
#   export LIVEKIT_API_KEY=...
#   export LIVEKIT_API_SECRET=...
#   export SONIOX_API_KEY=...
#   # optional: REGION=oregon  BRANCH=claude/urdu-voice-agent-plan-rs1j4b
#   ./render-deploy.sh
#
set -euo pipefail

: "${RENDER_API_KEY:?set RENDER_API_KEY}"
: "${LIVEKIT_URL:?set LIVEKIT_URL}"
: "${LIVEKIT_API_KEY:?set LIVEKIT_API_KEY}"
: "${LIVEKIT_API_SECRET:?set LIVEKIT_API_SECRET}"
: "${SONIOX_API_KEY:?set SONIOX_API_KEY}"

REGION="${REGION:-oregon}"
BRANCH="${BRANCH:-claude/urdu-voice-agent-plan-rs1j4b}"
OWNER_GH="mudassar531"
API="https://api.render.com/v1"
AUTH="Authorization: Bearer ${RENDER_API_KEY}"

jqget() { python3 -c "import sys,json;d=json.load(sys.stdin);print(eval(sys.argv[1]))" "$1"; }

api() { # method path [json-body]
  local method="$1" path="$2" body="${3:-}"
  if [ -n "$body" ]; then
    curl -sS -X "$method" "$API$path" -H "$AUTH" -H "Content-Type: application/json" -d "$body"
  else
    curl -sS -X "$method" "$API$path" -H "$AUTH" -H "Accept: application/json"
  fi
}

echo "==> Resolving Render owner…"
OWNER_ID="$(api GET "/owners?limit=1" | python3 -c "import sys,json;d=json.load(sys.stdin);print(d[0]['owner']['id'])")"
echo "    ownerId=$OWNER_ID"

# Find an existing service id by name (empty if none).
find_service() { # name
  api GET "/services?name=$1&limit=1" \
    | python3 -c "import sys,json;d=json.load(sys.stdin);print(d[0]['service']['id'] if d else '')"
}

service_url() { # id
  api GET "/services/$1" \
    | python3 -c "import sys,json;d=json.load(sys.stdin);print(d.get('serviceDetails',{}).get('url',''))"
}

# ---- 1) Agent (Docker web service) ---------------------------------------
AGENT_ID="$(find_service urdu-voice-agent || true)"
if [ -z "$AGENT_ID" ]; then
  echo "==> Creating urdu-voice-agent (Docker web service, free)…"
  RESP="$(api POST /services "$(cat <<JSON
{
  "type": "web_service",
  "name": "urdu-voice-agent",
  "ownerId": "$OWNER_ID",
  "repo": "https://github.com/$OWNER_GH/urdu-voice-agent",
  "branch": "$BRANCH",
  "autoDeploy": "yes",
  "serviceDetails": {
    "runtime": "docker",
    "plan": "free",
    "region": "$REGION",
    "healthCheckPath": "/health",
    "envSpecificDetails": { "dockerfilePath": "./Dockerfile", "dockerContext": "." }
  },
  "envVars": [
    {"key":"RUN_TOKEN_SERVER","value":"1"},
    {"key":"AGENT_NAME","value":"voice-agent"},
    {"key":"SINGLE_TENANT_MODE","value":"true"},
    {"key":"MULTI_TENANT_STRICT_ROUTING","value":"false"},
    {"key":"DEFAULT_TENANT_SLUG","value":"urdu-demo"},
    {"key":"NAVAI_NUM_IDLE_PROCESSES","value":"1"},
    {"key":"NAVAI_PREWARM_KB","value":"0"},
    {"key":"LOG_LEVEL","value":"INFO"},
    {"key":"LIVEKIT_URL","value":"$LIVEKIT_URL"},
    {"key":"LIVEKIT_API_KEY","value":"$LIVEKIT_API_KEY"},
    {"key":"LIVEKIT_API_SECRET","value":"$LIVEKIT_API_SECRET"},
    {"key":"SONIOX_API_KEY","value":"$SONIOX_API_KEY"},
    {"key":"ALLOWED_ORIGINS","value":"*"}
  ]
}
JSON
)")"
  AGENT_ID="$(printf '%s' "$RESP" | python3 -c "import sys,json;d=json.load(sys.stdin);print(d.get('service',d).get('id',''))" 2>/dev/null || true)"
  [ -z "$AGENT_ID" ] && { echo "!! agent create failed:"; printf '%s\n' "$RESP"; exit 1; }
fi
echo "    agent id=$AGENT_ID"

# ---- 2) Landing (static site) --------------------------------------------
LAND_ID="$(find_service urdu-voice-landing || true)"
if [ -z "$LAND_ID" ]; then
  echo "==> Creating urdu-voice-landing (static site, free)…"
  RESP="$(api POST /services "$(cat <<JSON
{
  "type": "static_site",
  "name": "urdu-voice-landing",
  "ownerId": "$OWNER_ID",
  "repo": "https://github.com/$OWNER_GH/urdu-voice-platform",
  "branch": "$BRANCH",
  "autoDeploy": "yes",
  "rootDir": "services/landing",
  "serviceDetails": {
    "buildCommand": "npm ci && npm run build",
    "publishPath": "dist"
  },
  "envVars": [ {"key":"VITE_TOKEN_API_URL","value":"https://placeholder.onrender.com"} ]
}
JSON
)")"
  LAND_ID="$(printf '%s' "$RESP" | python3 -c "import sys,json;d=json.load(sys.stdin);print(d.get('service',d).get('id',''))" 2>/dev/null || true)"
  [ -z "$LAND_ID" ] && { echo "!! landing create failed:"; printf '%s\n' "$RESP"; exit 1; }
fi
echo "    landing id=$LAND_ID"

# ---- 3) Wire the cross-URLs ----------------------------------------------
echo "==> Waiting for service URLs…"
for _ in $(seq 1 30); do
  AGENT_URL="$(service_url "$AGENT_ID")"; LAND_URL="$(service_url "$LAND_ID")"
  [ -n "$AGENT_URL" ] && [ -n "$LAND_URL" ] && break
  sleep 3
done
echo "    agent  : ${AGENT_URL:-<pending>}"
echo "    landing: ${LAND_URL:-<pending>}"

if [ -n "${AGENT_URL:-}" ] && [ -n "${LAND_URL:-}" ]; then
  echo "==> Wiring ALLOWED_ORIGINS + VITE_TOKEN_API_URL…"
  api PUT "/services/$AGENT_ID/env-vars/ALLOWED_ORIGINS" "{\"value\":\"$LAND_URL\"}" >/dev/null || true
  api PUT "/services/$LAND_ID/env-vars/VITE_TOKEN_API_URL" "{\"value\":\"$AGENT_URL\"}" >/dev/null || true
  echo "==> Triggering deploys…"
  api POST "/services/$AGENT_ID/deploys" '{"clearCache":"do_not_clear"}' >/dev/null || true
  api POST "/services/$LAND_ID/deploys" '{"clearCache":"clear"}' >/dev/null || true
fi

echo
echo "Done. Open the landing URL once both deploys go live (first build ~3-5 min):"
echo "  Landing : ${LAND_URL:-<check dashboard>}"
echo "  Agent   : ${AGENT_URL:-<check dashboard>}  (health: \$AGENT/health)"
echo
echo "Keep the free agent awake: add an external cron (cron-job.org / UptimeRobot)"
echo "hitting \$AGENT/health every ~10 min. See docs/DEPLOY-RENDER.md."
