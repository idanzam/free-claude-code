# 03 — Installation

Exact procedure used for this deployment. Run in Windows PowerShell 5.1 from the repository
root. Nothing here needs administrator rights.

## Prerequisites (verified, not installed by this procedure)

* Docker Desktop with the WSL 2 backend and Linux containers, context `desktop-linux`.
* Git for Windows.
* Network access to Docker Hub, ghcr.io, PyPI (build) and GitHub (upstream check).

## 1. Source

```powershell
git clone https://github.com/idanzam/free-claude-code.git
cd free-claude-code
git remote add upstream https://github.com/Alishahryar1/free-claude-code.git
git remote set-url --push upstream DISABLED     # upstream is fetch-only
git fetch upstream --tags
git switch feature/docker-deployment            # deployment files live on this branch until merged
```

Verify the revision you are about to deploy:

```powershell
git rev-parse HEAD
git describe --tags
git rev-list --left-right --count upstream/main...origin/main
```

## 2. Build

```powershell
.\deploy\windows\fcc.ps1 build
```

* Refuses to build from a dirty working tree (pass `-Force` only for experiments; the image is
  then labelled `<sha>-dirty`).
* Tags the result `source-dev-fcc/fcc:<version>` and `:current`; the previous `:current` is
  kept as `:previous` for rollback.
* Dependencies come only from `uv.lock` (`uv sync --locked`). No global Python packages are
  installed on Windows.

## 3. Validate configuration

```powershell
$env:FCC_VERSION='check'; docker compose -f deploy/docker/compose.yaml config --quiet; Remove-Item Env:FCC_VERSION
```

## 4. Start

```powershell
.\deploy\windows\fcc.ps1 up
```

Creates `source-dev-fcc-net`, `source-dev-fcc-data` and `source-dev-fcc-app`, then waits for
Docker to report the container `healthy` (no fixed sleeps).

## 5. Enable proxy authentication

```powershell
.\deploy\windows\fcc.ps1 enable-auth
```

Generates a 256-bit random token in `%USERPROFILE%\.fcc-docker\secrets\proxy-auth-token.txt`
(ACL: you and SYSTEM only), applies `PROXY_AUTH_ENABLED=true` and `ANTHROPIC_AUTH_TOKEN`
through FCC's own Admin API (so it lands in FCC's managed `.env` inside the volume), and waits
until an unauthenticated `/v1/models` returns 401. `copy-token` puts the token on the
clipboard without printing it.

## 6. Configure a provider

Open <http://127.0.0.1:8082/admin>, open a provider under **Providers**, add its key, choose a
model under **Model Config**, click **Apply**. Keys are stored only in the volume.

## 7. Verify

```powershell
.\deploy\windows\fcc-acceptance.ps1 -Suite functional
.\deploy\windows\fcc.ps1 diagnose
```

## 8. Upstream monitoring

```powershell
.\deploy\windows\register-upstream-check.ps1          # daily 09:00, per-user, read-only
```

## Uninstall (FCC resources only)

```powershell
.\deploy\windows\fcc.ps1 backup                       # keep your data first
.\deploy\windows\fcc.ps1 down                         # removes container + network, KEEPS the volume
.\deploy\windows\register-upstream-check.ps1 -Unregister
# Only if you really want to delete FCC state too (irreversible):
# docker volume rm source-dev-fcc-data
```

Never use `docker system prune` or `docker volume prune` for this.
