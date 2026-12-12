# 05 — Operations

All operations go through `deploy\windows\fcc.ps1` (Windows PowerShell 5.1, no admin rights).
It only acts on `source-dev-fcc*` resources and `%USERPROFILE%\.fcc-docker`.

| Task | Command |
| --- | --- |
| Status (state, health, restarts, image) | `.\deploy\windows\fcc.ps1 status` |
| Sanitized health report (saved to `reports\diagnose-*.md`) | `.\deploy\windows\fcc.ps1 diagnose` |
| Logs (last N lines, timestamps) | `.\deploy\windows\fcc.ps1 logs -Tail 300` |
| Start / ensure running | `.\deploy\windows\fcc.ps1 up` |
| Stop (keeps container) | `.\deploy\windows\fcc.ps1 stop` |
| Restart service | `.\deploy\windows\fcc.ps1 restart` |
| Recreate container (same image, same data) | `.\deploy\windows\fcc.ps1 recreate` |
| Remove container + network, keep data | `.\deploy\windows\fcc.ps1 down` |
| Build from current commit | `.\deploy\windows\fcc.ps1 build` |
| Run upstream CI gates in Docker | `.\deploy\windows\fcc.ps1 quality` |
| Acceptance tests | `.\deploy\windows\fcc-acceptance.ps1 -Suite functional` (or `lifecycle`) |
| Proxy token to clipboard / rotate | `fcc.ps1 copy-token` / `fcc.ps1 rotate-token` |
| Backup / restore test / restore | see [07](07-backup-and-recovery.md) |
| Upstream check now | `.\deploy\windows\fcc-upstream-check.ps1` |

Admin UI: <http://127.0.0.1:8082/admin>. API base: `http://127.0.0.1:8082` (Anthropic,
Gemini) or `http://127.0.0.1:8082/v1` (OpenAI).

## What `diagnose` reports

Host and Docker versions, repository branch/HEAD, container state, health, start time, restart
count, OOM flag, exit code, image ID, version and git revision labels, hardening flags
(read-only, capabilities, user, limits), port bindings, last five health checks, CPU/memory/PID
usage, volume, `/health`, FCC status (model, provider, per-provider status such as
`missing_key`), a summary of the project's own `fcc-doctor` run inside the container, and the
last warnings/errors from the container log. The proxy token and common API-key patterns are
redacted before the report is printed or saved.

## Observability notes

* Docker health: `docker inspect source-dev-fcc-app --format '{{.State.Health.Status}}'`.
* Restart history: `RestartCount` and `StartedAt` (in `status`/`diagnose`), and
  `docker events --filter container=source-dev-fcc-app` for live lifecycle events.
* Structured application logs: FCC's loguru file `logs/server.log` in the volume
  (`docker exec source-dev-fcc-app tail -n 100 /home/fcc/.fcc/logs/server.log`). Container
  stdout carries uvicorn access lines and startup diagnostics.
* No extra monitoring stack is deployed; Docker's health checks and these commands are enough
  for a single local service.

## Workstation start-up

Docker Desktop is set to start when the owner signs in to Windows (`AutoStart=true`). The
engine then starts `source-dev-fcc-app` automatically (`restart: unless-stopped`; verified by
Test C, which restarts Docker Desktop). FCC is therefore available shortly after sign-in, not
before. A container that was stopped deliberately with `fcc.ps1 stop` stays stopped.

## Maintenance

* Rotated logs are bounded (Docker 5 × 10 MB, FCC 5 × 50 MB).
* Reports and backups accumulate in `%USERPROFILE%\.fcc-docker`; upstream reports older than
  90 days are pruned automatically; prune backups manually when no longer needed.
* Image tags: keep `:current` and `:previous`; older versioned tags can be removed with
  `docker rmi source-dev-fcc/fcc:<tag>` (never with prune).

## Ports in use

If 8082 is taken by something else, set `FCC_HOST_PORT` (user environment variable) before
`fcc.ps1 up`. FCC inside the container stays on 8082; only the host side changes. Note that
native FCC launchers assume their configured `PORT`, see [08](08-desktop-integration.md).
