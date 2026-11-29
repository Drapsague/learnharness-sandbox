# learnharness-sandbox

Hardened Docker deployment of [LearnHarness](https://github.com/amosblomqvist/learnharness) for a strict threat model, with a macOS-specific twist: **the risky part runs in a container, and the microphone keeps working** — because dictation is captured by your browser, not by the server.

> Unofficial community deployment kit. Not affiliated with, endorsed by, or connected to the upstream project or its author. Upstream code is **not** redistributed here: the image builds from the pinned official source at image build time.

---

## What this is

LearnHarness ships as a desktop app (Electron) plus a local Next.js server. This kit runs **only the server** in a container on Linux VM (Docker for Mac), and you use the app from your normal browser at `http://127.0.0.1:3000`.

```
┌─────────────────────────── Mac ────────────────────────────┐
│  Chrome / Safari — the UI                                   │
│    • microphone capture (getUserMedia) for dictation        │
│    • audio → api.deepgram.com directly (opt-in, BYO key)    │
│          ↕ http://127.0.0.1:3000 (loopback only)            │
│  Docker (Linux VM via Virtualization.framework)             │
│    └─ learnharness-sandbox                                  │
│        agent · tools · plugins · code-exec · filesystem     │
│        credentials (plaintext) · learning records           │
│          → your LLM provider (BYOK)                         │
│          → web content the agent fetches (research tool)    │
└─────────────────────────────────────────────────────────────┘
```

Why this split matters for a strict threat model — the container absorbs every high-severity finding of a code audit performed on v0.7.0 (see [Security notes](#security-notes-audit-of-upstream-v070)):

| Upstream risk (when run baremetal) | In this sandbox |
| --- | --- |
| Agent file-read tools can read arbitrary files in your user profile | They see the **container filesystem only**. Mount nothing and there is nothing of yours to read. Prompt injection cannot exfiltrate files that are not present. |
| Coding-questions plugin executes model-written code unsandboxed, with your user permissions | Execution still happens — **inside the container**, capped (`cap_drop: ALL`, `no-new-privileges`, read-only rootfs). |
| Community / core plugins are trusted local code, not sandboxed | Same process-level trust, but the process is jailed. |
| API keys, provider tokens, learning records as plaintext JSON in your user profile | Contained in the `/data` volume, outside your macOS user profile. |
| Electron shell attack surface + self-updater (`autoDownload: true`) | **Gone** — no Electron, no updater. Updates are a deliberate, pinned action (see [Updating](#updating-the-pinned-commit)). |

## Requirements

- A Mac (Apple Silicon or Intel) with Docker Desktop or OrbStack.
- That's it. The image builds from source; nothing is pulled from a container registry except base images and (optionally) Ollama. Verify what you trust by reading the files of this repo — they are short.

## Quickstart

```sh
git clone <this-repo>
cd learnharness-sandbox
docker compose up -d --build
open http://127.0.0.1:3000
```

First run, pick a model path:

- **Cloud (API key):** in the app UI, add your API key / OpenAI-compatible endpoint. Keys are stored in the `/data` volume (`auth.json`), not in this environment.
- **Fully local (`--profile local`, recommended for strict threat models):**

```sh
docker compose --profile local up -d --build
docker compose --profile local exec ollama ollama pull qwen3:14b   # pick your model
```

  Then in the app UI add a custom OpenAI-compatible provider with base URL `http://ollama:11434/v1`. With this profile, inference never leaves your machine; the only outbound traffic left is what the agent's web tools intentionally fetch (and whatever you host behind a custom endpoint).

## Dictation & the microphone

This is why the container approach works without losing features:

- The **browser** captures the mic (`navigator.mediaDevices.getUserMedia`) and opens a WebSocket **directly** to Deepgram. The server only exchanges your key for a short-lived (300 s) token. The container carries no audio.
- macOS shows its normal TCC prompt ("allow microphone") for your **browser** on first use.
- Requirements: publish the port exactly as this compose file does — `127.0.0.1:3000` — because `127.0.0.1` is a secure context (`getUserMedia` works without TLS; a LAN IP over HTTP does not).
- Dictation is **opt-in**: without `DEEPGRAM_API_KEY` the feature is simply unavailable. The key needs ≥ Member permission (the token-mint route requires it). Without it, no audio ever leaves your machine.

## Access via a local domain (OrbStack — optional)

On OrbStack, the container can be reached over a named local URL with zero-setup HTTPS (OrbStack generates a local root CA on your Mac and issues per-domain certificates; no reverse proxy needed). To opt in, load the override file alongside the base one — the base compose stays unchanged and portable to any Docker:

```sh
docker compose -f docker-compose.yml -f docker-compose.orbstack.yml up -d
# → https://learnharness.local   (+ first-visit CA trust prompt in OrbStack)
```

What `docker-compose.orbstack.yml` adds, and why:

- `dev.orbstack.domains=learnharness.local` — the short domain (OrbStack supports `.local` TLDs only).
- `dev.orbstack.http-port=3000` — pins the port OrbStack's HTTPS proxy forwards to; Next listens on 3000, which is not a standard web port that auto-detection reliably finds.
- `LH_ALLOWED_HOSTS=learnharness.local` — upstream's API only accepts `localhost` and IP host names unless the exact name is allow-listed (no wildcards by design).

Notes:

- `https://learnharness.local` is a secure context, so **dictation works over the domain too**. `http://127.0.0.1:3000` from the base file keeps working alongside it — use whichever.
- The domain resolves only on your machine (OrbStack's own resolution); it adds no LAN exposure, and the container's only published port remains bound to `127.0.0.1`.
- Not on OrbStack? Simply don't load the override file — nothing in the default stack references it. (On Docker Desktop the equivalent would mean `/etc/hosts` edits plus a TLS-terminating proxy; that setup is deliberately out of scope here.)
- Shortcut so plain `docker compose` commands keep working: `export COMPOSE_FILE=docker-compose.yml:docker-compose.orbstack.yml`

## Plugins under the sandbox

LearnHarness is pluggable, and where plugin code actually runs differs by side of the stack:

**Backend (Node) — inside the container.**

- **Core plugins** (Flashcards, Coding Questions, Drawing Pad, Rich Code Blocks) ship with the upstream source and are bundled into the image at build time (validated by `scripts/build-server.mjs`). Their code stays read-only inside the image — coherent with the `read_only: true` filesystem.
- **Community plugins** are not part of the image: they install under `<learning data>/plugins/<id>/` — with this kit, inside the `/data` **volume**. Their backend runs in the jailed process: anything it spawns (e.g. the Coding Questions test runner executing `sh` / `python3`) lands inside `cap_drop: ALL`, `no-new-privileges:true` and the read-only rootfs, with temp directories on the `/tmp` tmpfs.

**Frontend (UI) — in your browser, on the Mac.**

- Plugin UI code is served by the server and executes in the application page (upstream design: same-origin JavaScript, not an iframe). In this web mode there is no Electron bridge, so the frontend has none of the desktop-only APIs — but it is not a sandbox. Enabling a plugin means trusting both its backend (in the container) and its UI code (in your tab).

Practical notes:

- Every newly discovered package starts **disabled**; enabling happens in **Settings → Core plugins / Community plugins**. Community packages whose ID collides with a reserved Core ID are skipped by the host, not substituted.
- Installing a community package: copy it so that `/data/plugins/<id>/dist/` (+ its manifest) exists inside the volume, then hit **Refresh** in Settings. `docker cp` works, to a running or stopped container:

  ```sh
  docker cp ./my-plugin learnharness-sandbox-learnharness-1:/data/plugins/my-plugin
  ```

- Changes to already-loaded plugin code take effect after a restart: `docker compose restart learnharness` (no hot reload, by upstream design).
- **Plugin installs persist across image rebuilds** — they live in the volume, not the image. The container jail is what contains enabled plugins, so after re-pinning a new upstream version, re-review your enabled plugins deliberately.

## Updating the pinned commit

The Dockerfile pins one exact upstream commit (`LH_REF`). This is deliberate: there is no auto-updater, and an upgrade is an explicit audit step.

```sh
# 1. Read the upstream release notes/tag you're considering
#    https://github.com/amosblomqvist/learnharness/releases
# 2. Resolve its commit hash
git ls-remote https://github.com/amosblomqvist/learnharness.git v0.7.1^{}
# 3. Update ARG LH_REF in the Dockerfile, review the tag's diff yourself, rebuild:
docker compose up -d --build
```

Current pin: **v0.7.0 → `0292b85bcce080cc685f85d174a8cb2cc553a0ad`**

## Security notes (audit of upstream v0.7.0)

Condensed from a line-level audit of the upstream repo (v0.7.0 plus `main@2112f61f` at audit time). Upstream's own `SECURITY.md` and `docs/architecture.md` are notably honest; nothing deceptive was found in first-party code, no telemetry, no `postinstall` scripts.

Upstream strengths (relevant even in this kit's server-only mode):

- Agent tools are **read-only by design** — no shell/write tool; sensitive-path denylist (`.ssh`, `.gnupg`, `.aws`, `.kube`, `.env*`, browser profiles, the app's own credential files) with realpath symlink-escape resistance; SSRF guard on `web_fetch` that blocks loopback/private/metadata IPs on the resolved address (anti-DNS-rebinding).
- Agent file reads transit to your **chosen** LLM provider — disclosed, by design, and limited here by what the container can even see.
- No arbitrary MCP servers; no embedded browser harvesting cookies; no analytics endpoints (only your provider, your configured search/STT services, `r.jina.ai` as a JS-render fallback, upstream release/config URLs).

What the sandbox does **not** protect against:

- **Container escape** (e.g. a Linux kernel 0-day breaking out of the VM). This kit mitigates *application-level* compromise; it is not a hardware security boundary. Docker Desktop/OrbStack themselves install privileged helper components on your Mac — know your stack.
- **By-design data flows:** lesson context and whatever the agent reads goes to your LLM provider; dictation audio (if enabled) goes to Deepgram; fetched pages (some via Jina Reader fallback) come from the public web. Local storage does not mean offline processing.
- **Whatever you mount:** if you bind-mount personal folders (e.g. notes), make them read-only and treat their content as reachable by the provider. The cleanest `docker-compose.yml` mounts nothing personal.
- Plaintext credentials inside `/data` remain plaintext — use FileVault on your Mac.

## Hardening inventory

Already done by this kit:

- [x] Port published on `127.0.0.1` only (no LAN exposure; required for mic capture anyway)
- [x] Read-only container root filesystem; writes confined to `/data` volume + `tmpfs`
- [x] `cap_drop: ALL`, `no-new-privileges:true`
- [x] No personal folders mounted
- [x] Upstream source pinned to one commit; no registry-hosted app image
- [x] No secrets in the repo; `.env` git-ignored, `.env.example` documents the optional ones

Your responsibilities:

- [ ] Read the two files before running: `Dockerfile` (~40 lines) and `docker-compose.yml` (~60 lines)
- [ ] Keep core/community plugins off in Settings unless you need one; treat community plugins as running code inside this container
- [ ] Update deliberately by re-pinning (above), never by "latest"
- [ ] With `--profile local`, verify in the app UI that the custom provider points at `http://ollama:11434/v1` — not at a cloud endpoint
- [ ] If you want stricter egress, add Docker network policies or run behind a pfctl/Proxy profile restricting sandbox traffic to what you allow

## License & attribution

- This kit (`Dockerfile`, Compose file, README, config): MIT — see [LICENSE](LICENSE).
- LearnHarness: [AGPL-3.0-only](https://github.com/amosblomqvist/learnharness) by Amos Blomqvist. This repository builds it at image build time from the pinned upstream commit and redistributes none of its code.
