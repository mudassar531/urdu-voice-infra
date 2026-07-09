#!/usr/bin/env bash
# Run the full Urdu voice demo locally (macOS/Linux): LiveKit worker + token API
# + landing page. No Render, no resource limits — LiveKit Cloud is the bridge.
#
# Usage:
#   export LIVEKIT_URL=...  LIVEKIT_API_KEY=...  LIVEKIT_API_SECRET=...  SONIOX_API_KEY=...
#   bash run-local.sh          # set up + start everything (opens http://localhost:5173)
#   bash run-local.sh logs     # tail all logs
#   bash run-local.sh stop     # stop everything
set -euo pipefail

BRANCH="${BRANCH:-claude/urdu-voice-agent-plan-rs1j4b}"
ROOT="${ROOT:-$HOME/cypher-urdu-local}"
RUN="$ROOT/.run"; mkdir -p "$RUN"

stop() {
  for p in worker token landing; do
    if [ -f "$RUN/$p.pid" ]; then kill "$(cat "$RUN/$p.pid")" 2>/dev/null || true; rm -f "$RUN/$p.pid"; fi
  done
  # vite/uvicorn sometimes leave children — best-effort cleanup by port
  (lsof -ti tcp:5173 tcp:8080 2>/dev/null | xargs kill 2>/dev/null) || true
  echo "stopped."
}
case "${1:-}" in
  stop) stop; exit 0 ;;
  logs) tail -n 60 -f "$RUN"/*.log ; exit 0 ;;
esac

: "${LIVEKIT_URL:?export LIVEKIT_URL first}"
: "${LIVEKIT_API_KEY:?export LIVEKIT_API_KEY first}"
: "${LIVEKIT_API_SECRET:?export LIVEKIT_API_SECRET first}"
: "${SONIOX_API_KEY:?export SONIOX_API_KEY first}"

echo "==> checking tools (uv, node)"
if ! command -v uv >/dev/null; then
  command -v brew >/dev/null && brew install uv || curl -LsSf https://astral.sh/uv/install.sh | sh
  export PATH="$HOME/.local/bin:$PATH"
fi
command -v node >/dev/null || { command -v brew >/dev/null && brew install node || { echo "install Node.js first"; exit 1; }; }

echo "==> repos in $ROOT (branch $BRANCH)"
cd "$ROOT"
[ -d urdu-voice-agent ]    || git clone -b "$BRANCH" https://github.com/mudassar531/urdu-voice-agent.git
[ -d urdu-voice-platform ] || git clone -b "$BRANCH" https://github.com/mudassar531/urdu-voice-platform.git
( cd urdu-voice-agent    && git checkout "$BRANCH" -q && git pull --ff-only -q 2>/dev/null || true )
( cd urdu-voice-platform && git checkout "$BRANCH" -q && git pull --ff-only -q 2>/dev/null || true )

echo "==> agent Python env (3.12 via uv — avoids 3.14 wheel gaps)"
cd "$ROOT/urdu-voice-agent"
uv venv --python 3.12 .venv >/dev/null
uv pip install -e . >"$RUN/agent-pip.log" 2>&1 || { echo "!! pip install failed:"; tail -25 "$RUN/agent-pip.log"; exit 1; }

stop  # clear any previous run

export PYTHONPATH="$ROOT/urdu-voice-agent/src"
export AGENT_NAME=voice-agent
export SINGLE_TENANT_MODE=true MULTI_TENANT_STRICT_ROUTING=false DEFAULT_TENANT_SLUG=urdu-demo
export NAVAI_PREWARM_KB=0 RUN_TOKEN_SERVER=1          # lean mode: no prewarm/BVC
export ALLOWED_ORIGINS=http://localhost:5173 TOKEN_SERVER_PORT=8080

echo "==> starting token API (:8080) + LiveKit worker"
.venv/bin/python -m webapp.token_server >"$RUN/token.log" 2>&1 &  echo $! >"$RUN/token.pid"
.venv/bin/python src/main.py start       >"$RUN/worker.log" 2>&1 & echo $! >"$RUN/worker.pid"

echo "==> landing page (:5173)"
cd "$ROOT/urdu-voice-platform/services/landing"
npm install >"$RUN/landing-npm.log" 2>&1
printf "VITE_TOKEN_API_URL=http://localhost:8080\n" > .env.local
npm run dev >"$RUN/landing.log" 2>&1 & echo $! >"$RUN/landing.pid"

sleep 6
cat <<EOF

======================================================================
 Urdu voice demo running locally 🎙️
   Landing : http://localhost:5173
   Token   : http://localhost:8080/health
   Logs    : bash run-local.sh logs
   Stop    : bash run-local.sh stop
 First call takes ~10s (worker cold start + Silero VAD download).
======================================================================
EOF
( command -v open >/dev/null && open http://localhost:5173 ) 2>/dev/null || true
