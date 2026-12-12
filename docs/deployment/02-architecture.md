# 02 — Architecture

## Overview

```
 Windows 11 (IDANZAMIR)                       Docker Desktop (WSL 2 backend)
 ┌──────────────────────────┐                 ┌──────────────────────────────────────────────┐
 │ browser / CLI clients    │  127.0.0.1:8082 │ network source-dev-fcc-net (bridge, 1 member)│
 │ (Admin UI, SDKs, agents) │ ──────────────► │ container source-dev-fcc-app (UID 10001)     │
 └──────────────────────────┘  loopback only  │  tini (init)                                 │
                                              │   └ python fcc_container_entrypoint.py       │
 $HOME\.fcc-docker\ (owner-only ACL)          │       ├ relay thread 0.0.0.0:18082 ─┐        │
   secrets\proxy-auth-token.txt               │       └ fcc-server  127.0.0.1:8082 ◄┘        │
   backups\  reports\                         │  /home/fcc/.fcc ◄── volume source-dev-fcc-data│
                                              └──────────────────────────────────────────────┘
```

| Resource | Name |
| --- | --- |
| Compose project | `source-dev-fcc` (`deploy/docker/compose.yaml`) |
| Container | `source-dev-fcc-app` |
| Image | `source-dev-fcc/fcc:<version>` plus moving tags `:current`, `:previous` |
| Network | `source-dev-fcc-net` |
| State volume | `source-dev-fcc-data` |
| Host files | `%USERPROFILE%\.fcc-docker\{secrets,backups,reports}` |
| Scheduled task | `\FCC\FCC Upstream Check` |

## Image

`deploy/docker/Dockerfile`, build context = repository root, filtered by
`Dockerfile.dockerignore`.

* Base: `python:3.14.10-slim-trixie`, pinned by digest (the project requires exactly
  Python 3.14.10). uv `0.13.15` copied from `ghcr.io/astral-sh/uv`, pinned by digest.
* `builder` stage: `uv sync --locked --no-dev` from the project's `uv.lock` into `/opt/venv`,
  then the project itself (`--no-editable`). The version comes from `git describe` via
  `SETUPTOOLS_SCM_PRETEND_VERSION` because `.git` is not sent to the build.
* `runtime` stage: same base, pending Debian security updates applied, pip removed, fixed
  user `fcc` (10001:10001), venv copied in, no compilers, no credentials. OCI labels record
  version and git revision.
* `quality` stage: adds the locked `dev` group and git, used only for CI-equivalent checks.

## Why a relay (documented workaround)

FCC's Admin UI and Admin API admit only loopback clients
(`src/free_claude_code/api/admin_security.py`). With a plain published port, Docker Desktop
delivers host traffic from a bridge address. This was verified: a disposable container with
FCC bound to `0.0.0.0` answered `403 Admin UI is local-only` to the workstation, and its log
showed the client as `172.17.0.1`.

The deployment therefore runs FCC on `127.0.0.1:8082` inside the container and a byte-level TCP
relay (stdlib `asyncio`, `deploy/docker/fcc_container_entrypoint.py`) on `0.0.0.0:18082` in the
same process. Compose publishes only `127.0.0.1:8082 -> 18082`. FCC sees relay connections as
loopback, which is exactly the population that can reach the published port: processes on
this workstation. The Host-header and Origin checks are unchanged and still enforced
(tests F05/F06). No upstream code was modified.

If the relay thread ever stops, it sends SIGTERM to its own process so FCC shuts down
gracefully and the restart policy recreates both together.

## Networking

* Only one host port: `127.0.0.1:8082`. Nothing is bound to `0.0.0.0` on the host, no LAN or
  internet exposure, no reverse proxy, no tunnel, no host networking.
* `HOST`, `PORT`, `FCC_RELAY_PORT`, `FCC_OPEN_BROWSER` are set as process environment in
  Compose. FCC gives process environment precedence over `~/.fcc/.env`, so the Admin UI shows
  them as locked and cannot move the listener (verified: `source=process, locked=true`).
* Outbound internet is allowed (providers are remote APIs).
* A Windows-local provider (LM Studio, Ollama, llama.cpp) must be addressed as
  `http://host.docker.internal:<port>` from the container, not `localhost`.

## Persistence

The real state directory was taken from source, not guessed:
`config/paths.py` → `Path.home() / ".fcc"`. Contents:

| Path in `~/.fcc` | Purpose | Backed up |
| --- | --- | --- |
| `.env` (mode 0600) | managed settings, provider keys, proxy token (`FCC_CONFIG_SCHEMA=…`) | yes |
| `fcc.db` (+ `-wal`/`-shm`) | shared SQLite database (Code sessions etc.) | yes, via the SQLite backup API; WAL/SHM excluded |
| `codex-model-catalog.json` | generated model catalog | yes |
| `auth/` | OAuth credentials (ChatGPT, Copilot state) — created on first connect | yes |
| `agent_workspace/` | messaging state — created when messaging is used | yes |
| `logs/` | `server.log` (loguru, 50 MB × 5 rotation) | no |
| `code/code.lock`, `config.lock`, `server.owner.lock`, `tmp/` | interprocess locks, launcher temp files | no |

Verified contents on 2026-12-12: `.env`, `fcc.db`, `codex-model-catalog.json`, `logs/`, and
the lock files listed above.

`/home/fcc/.fcc` is the named volume `source-dev-fcc-data`. The root filesystem is read-only;
`/tmp` and `/home/fcc/.cache` are size-limited tmpfs, so caches never persist.

## Lifecycle

* `restart: unless-stopped`, `init: true` (tini reaps children, forwards signals),
  `stop_grace_period: 20s`. Measured graceful stop: 0.6 s (uvicorn shutdown completes).
* Health check every 30 s (2 s during start) against `/health` through the relay, so
  "healthy" proves both the published path and the HTTP app.
* Limits: 2 CPUs, 2 GiB memory (no swap), 512 PIDs. Observed idle use: ~180 MiB, 13 PIDs.
* Logs: Docker `json-file`, 10 MB × 5 files per container, plus FCC's own rotated file log in
  the volume.

## Integration boundary

The container serves the HTTP APIs and the Admin UI. Anything FCC does on the *client's*
machine (writing VS Code / Claude Desktop / Codex config, launching agent CLIs, folder pickers,
tray icon) cannot happen from inside the container. See
[08 — Desktop Integration](08-desktop-integration.md).
