# Deploy the Urdu voice demo on Render (free tier)

This deploys the **web demo**: a landing page where a visitor enters their email
and talks to the Urdu agent in the browser (WebRTC). No phone/SIP.

Two services:

| Service | Repo | Type | What it does |
|---|---|---|---|
| `urdu-voice-agent` | `urdu-voice-agent` | Docker web service | LiveKit worker **+** token/lead API (one container) |
| `urdu-voice-landing` | `urdu-voice-platform` (`services/landing`) | Static site | The React landing page |

> **Free-tier reality.** Free web services have **512 MB / 0.1 CPU** and **sleep
> after 15 min idle** (~1 min cold start). Because our pipeline is all-remote
> (Soniox STT/TTS + Gemma on LiveKit), the container is light enough for **one
> concurrent call** — perfect for a demo, not for production. Static sites are
> always-on and free. For production, bump the agent to a paid instance.

---

## Option 0 — one command (scripts/render-deploy.sh)

Fastest hands-off path. On your machine (needs `bash`, `curl`, `python3`):

```bash
export RENDER_API_KEY=rnd_xxx           # rotate the shared one first
export LIVEKIT_URL=wss://cypher-llm-....livekit.cloud
export LIVEKIT_API_KEY=...  LIVEKIT_API_SECRET=...  SONIOX_API_KEY=...
./scripts/render-deploy.sh
```

It creates both free services from the public repos, wires the cross-URLs, and
triggers the deploys. Then do §0 (rotate) and the keep-alive step. If the Render
API rejects a field, paste the error back and it's a quick fix. Prefer clicks?
Use Option A.

---

## 0. Before you start — rotate your secrets 🔐

The LiveKit secret, Soniox key, and Render key were shared in chat, so treat
them as compromised and **regenerate them**:

- **LiveKit:** LiveKit Cloud → project **cypher-llm** → Settings → Keys → create
  a new API key/secret (delete the old one).
- **Soniox:** https://console.soniox.com/ → API keys → rotate.
- **Render:** Account Settings → API Keys → rotate if it was shared.

You'll paste the **new** values into Render env vars below. They are never
committed — `render.yaml` marks them `sync: false`.

---

## Option A — One-click Blueprint (recommended)

1. Connect all three GitHub repos to your Render account (Render → **New** →
   connect `mudassar531/urdu-voice-agent`, `-platform`, `-infra`).
2. Render → **New → Blueprint** → pick **`urdu-voice-infra`**, branch
   `claude/urdu-voice-agent-plan-rs1j4b`. Render reads `render.yaml` and shows
   both services.
3. It will prompt for the `sync: false` env vars. Set them (see **§ Env vars**).
   Leave the two cross-URLs blank for now.
4. **Apply** → both services build. Note the URLs Render assigns, e.g.
   `https://urdu-voice-agent.onrender.com` and
   `https://urdu-voice-landing.onrender.com`.
5. Wire the two cross-URLs (**§ Cross-URLs**) and redeploy the landing site.
6. Set up **keep-alive** (**§ Keep the agent awake**).

If the multi-repo Blueprint doesn't pick up both repos in your account, use
Option B.

---

## Option B — Manual (Render dashboard)

### B1. Agent web service (Docker)

- **New → Web Service** → repo `urdu-voice-agent`, branch
  `claude/urdu-voice-agent-plan-rs1j4b`.
- Runtime **Docker** (Render auto-detects the `Dockerfile`).
- Instance type **Free**. Health check path **`/health`**.
- Add the env vars from **§ Env vars** (agent).

### B2. Landing static site

- **New → Static Site** → repo `urdu-voice-platform`, branch
  `claude/urdu-voice-agent-plan-rs1j4b`.
- **Root Directory:** `services/landing`
- **Build Command:** `npm ci && npm run build`
- **Publish Directory:** `dist`
- **Redirect/Rewrite rule:** `/*` → `/index.html` (Rewrite).
- Add env var `VITE_TOKEN_API_URL` (**§ Cross-URLs**).

---

## Env vars

### Agent (`urdu-voice-agent`)

Committed defaults (already in `render.yaml`): `RUN_TOKEN_SERVER=1`,
`AGENT_NAME=voice-agent`, `SINGLE_TENANT_MODE=true`,
`MULTI_TENANT_STRICT_ROUTING=false`, `DEFAULT_TENANT_SLUG=urdu-demo`,
`NAVAI_NUM_IDLE_PROCESSES=1`, `NAVAI_PREWARM_KB=0`.

Set these yourself (secrets / URLs):

| Key | Value |
|---|---|
| `LIVEKIT_URL` | `wss://cypher-llm-<...>.livekit.cloud` (your project) |
| `LIVEKIT_API_KEY` | your **new** LiveKit key |
| `LIVEKIT_API_SECRET` | your **new** LiveKit secret |
| `SONIOX_API_KEY` | your **new** Soniox key |
| `ALLOWED_ORIGINS` | the landing URL, e.g. `https://urdu-voice-landing.onrender.com` |
| `GOOGLE_API_KEY` | *(optional)* only if you switch to the Gemini fallback |

> Gemma 4 31B runs on **LiveKit Inference** and authenticates with your
> `LIVEKIT_API_KEY`/`SECRET` — **no extra LLM key needed** for the default.

### Landing (`urdu-voice-landing`)

| Key | Value |
|---|---|
| `VITE_TOKEN_API_URL` | the agent URL, e.g. `https://urdu-voice-agent.onrender.com` |

---

## Cross-URLs

Chicken-and-egg: each service needs the other's URL. After the first deploy:

1. Agent → set `ALLOWED_ORIGINS` to the **landing** URL.
2. Landing → set `VITE_TOKEN_API_URL` to the **agent** URL, then **Manual Deploy
   → Clear build cache & deploy** (it's baked in at build time).

---

## Keep the agent awake

Free services sleep after 15 min idle; a sleeping worker can't answer calls.
Ping the agent's `/health` every ~10 min:

- **cron-job.org** (free): new cron job → URL
  `https://urdu-voice-agent.onrender.com/health`, interval 10 min.
- or **UptimeRobot**: HTTP(s) monitor, 5-min interval.

> One always-on free web service uses ~730 of the 750 free instance-hours/month,
> so keep exactly **one** agent warm. Cold start after sleep is ~1 min.

---

## Smoke test

1. Open the landing URL. The page + Urdu (Nastaliq) text should render.
2. `curl https://urdu-voice-agent.onrender.com/health` → `{"status":"ok"}`.
3. Enter an email → **بات شروع کریں** → allow the mic → the agent should greet
   you in Urdu within a couple of seconds. Speak; you should see the transcript
   and hear an Urdu reply.
4. Check the agent service **Logs** for `dispatch` + `SonioxSTT` / `SonioxTTS` /
   inference lines. Captured emails are in the container at `LEAD_STORE_PATH`
   (set `LEAD_WEBHOOK_URL` to also POST them somewhere durable).

---

## Tuning the LLM (Urdu quality vs latency)

Edit `configs/tenants/urdu-demo.yaml` in the agent repo:

- **Default:** `provider: inference`, `model: google/gemma-4-31b-it` — fastest
  (~192 ms TTFT), no extra key.
- **Higher Urdu quality:** `model: google/gemini-2.5-flash` (still
  `provider: inference`, still no key), or `provider: gemini_api` +
  `model: gemini-2.5-flash` + set `GOOGLE_API_KEY`.

---

## Scaling to production

- Agent → **Standard** instance (or higher) for concurrency + no cold starts.
- Add a real KB (Qdrant Cloud + embeddings) by re-enabling
  `knowledge_base` in the tenant and setting `QDRANT_URL`.
- Add telephony (SIP/Twilio) via `urdu-voice-infra` if you later want phone
  calls (out of scope for this web demo).
