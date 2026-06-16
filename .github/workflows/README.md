# CI/CD Workflows (TEMPLATES)

These are **template** workflows captured from the production NavAI pipelines and
genericized for the urdu-voice building block. Each is annotated with the repo it
belongs in and the secrets it needs. Copy the relevant ones into the matching
repo and configure secrets before first run.

| File | Belongs in | Triggers | What it does |
|------|-----------|----------|--------------|
| `test.yml` | urdu-voice-platform | PRs into staging/main | Lint + jest (api) / lint + typecheck (dashboard). No deploy. |
| `deploy.yml` | urdu-voice-platform | push staging / dispatch | Build api+dashboard → GHCR (dual tag) → SSH deploy (rollback trap) → smoke. |
| `deploy-agent.yml` | urdu-voice-agent | push staging / dispatch | tests+eval gate → build → GHCR → SSH deploy (24× health gate + rollback) → smoke. |
| `deploy-monitoring.yml` | urdu-voice-infra (or platform) | push staging (monitoring/**) / dispatch | Hash-gated config sync → `compose pull` → recreate → smoke. No build. |
| `repopulate-kb.yml` | urdu-voice-agent | manual only | Re-embed Qdrant KB inside the running agent container (no redeploy). |

## Image names

All images are `ghcr.io/${{ github.repository }}/...`, which for these repos
resolves to:
- `ghcr.io/mudassar531/urdu-voice-platform/api`
- `ghcr.io/mudassar531/urdu-voice-platform/dashboard`
- `ghcr.io/mudassar531/urdu-voice-agent`

Each build pushes a moving `:<env>` tag (compose reads it via `IMAGE_TAG`) plus
an immutable `:sha-<short>` tag for rollback.

## Required secrets (per GitHub Environment)

Create **`staging`** (no reviewer), **`prod`** (required reviewer), and
**`monitoring`** (required reviewer) Environments. Each needs the **same 5
secret names**, different values per VM:

| Secret | Meaning |
|--------|---------|
| `SSH_HOST` | Target VM hostname/IP |
| `SSH_USER` | SSH user (must own `DEPLOY_DIR`) |
| `SSH_PORT` | usually `22` |
| `SSH_PRIVATE_KEY` | private key matching the VM's `authorized_keys` (full PEM) |
| `DEPLOY_DIR` | dir on the VM holding the compose file(s) + `.env` |

`GITHUB_TOKEN` is provided automatically and piped over SSH for an ephemeral GHCR
login — **no persistent registry creds live on any VM**.

> All container names use the `uv-` prefix; the deploy scripts and these
> workflows expect `uv-api`, `uv-dashboard`, `uv-agent`, `uv-prometheus`, etc.
> Keep the compose `container_name:` values in sync.
