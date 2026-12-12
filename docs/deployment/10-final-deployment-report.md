# 10 — Final Deployment Report

Handover for the owner, 2026-12-12. Details and evidence are in documents 01–09.

## Infrastructure

| Item | Value |
| --- | --- |
| Host | IDANZAMIR, Windows 11 IoT Enterprise LTSC 2024 (10.0.26100) |
| Docker | Desktop 4.102.0, Engine 29.10.1, Compose v5.8.1, WSL 2 backend |
| Deployment directory | `C:\Users\Idan Zamir\Desktop\MyFcc\free-claude-code` (branch `feature/docker-deployment`) |
| FCC source | upstream `v6.19.73` = `5ef29f542c94bf5950ef5e5b10a781abed0309e5` (no application code changed) |
| Running image | `source-dev-fcc/fcc:6.19.73_fork.3.g103a5040` (= `:current`), rollback image `:previous` |
| Container | `source-dev-fcc-app`, healthy, `restart: unless-stopped` |
| Exposed port | `127.0.0.1:8082` only (Admin: <http://127.0.0.1:8082/admin>) |
| Persistent volume | `source-dev-fcc-data` → `/home/fcc/.fcc` |
| Host files | `%USERPROFILE%\.fcc-docker\` (token, backups, reports; owner-only ACL) |
| Upstream monitor | Task Scheduler `\FCC\FCC Upstream Check`, daily 09:00, read-only |

## Acceptance criteria

| ID | Requirement | Status | Evidence |
| --- | --- | --- | --- |
| FCC-01 | Fork and upstream configured | PASS | `origin` = fork, `upstream` = original (push disabled), `feature/docker-deployment` |
| FCC-02 | Upstream sync verified | PASS | fork/upstream both `5ef29f5`, 0 ahead / 0 behind |
| FCC-03 | Host inventory | PASS | 01-environment-inventory |
| FCC-04 | Reproducible Docker deployment | PASS | digest-pinned bases, `uv.lock`, built three times from commits via `fcc.ps1 build` |
| FCC-05 | Application starts | PASS | `Application startup complete`, healthy |
| FCC-06 | Docker health checks | PASS | health via relay, every 30 s, all exit 0 |
| FCC-07 | Admin UI accessible | PASS | F03–F06; settings applied via Admin API persisted. Model selection with a live provider: BLOCKED (no key) |
| FCC-08 | API endpoints verified | PASS (availability, auth, errors) / **BLOCKED (inference, streaming)** | F09–F15; no provider key yet |
| FCC-09 | Authentication validated | PASS | F07, F08, F10–F13 |
| FCC-10 | Persistent configuration | PASS | fingerprints equal across restart, recreate, engine restart, image upgrade |
| FCC-11 | Container recreation | PASS | Test B |
| FCC-12 | Docker restart recovery | PASS | Test C (healthy after 28 s). Full Windows reboot: PENDING |
| FCC-13 | Security controls reviewed | PASS | 04-security; F16/F17; scans; open Python CVEs documented |
| FCC-14 | Backup and restore | PASS | backup + disposable restore test; live restore not executed by design |
| FCC-15 | Upstream monitoring | PASS | task registered, scheduled run result 0, update path simulated |
| FCC-16 | Update and rollback procedures | PASS | 06-updates; rollback and roll-forward executed |
| FCC-17 | Desktop compatibility analyzed | PASS | 08-desktop-integration |
| FCC-18 | No unrelated workloads modified | PASS | none existed; scripts touch only `source-dev-fcc*` |
| FCC-19 | Automated quality checks | PASS | ruff, pyrefly, 11,752 tests pass; Playwright not run |
| FCC-20 | Final report delivered | PASS | this document |

## Changes introduced (fork, branch `feature/docker-deployment`)

* `deploy/docker/` — Dockerfile (runtime + quality targets), `.dockerignore`, `compose.yaml`,
  container entrypoint with loopback relay, state backup/restore helper, quality runner.
* `deploy/windows/` — `fcc.ps1` (operations), `fcc-acceptance.ps1`, `fcc-upstream-check.ps1`,
  `register-upstream-check.ps1`.
* `docs/deployment/01–10`.
* `.gitattributes` — LF endings for `deploy/docker/**`.

No upstream application code, dependency or lockfile was changed.

## Desktop readiness

**READY FOR FCC DESKTOP INTEGRATION** (hybrid: Docker server + native FCC client components),
with the conditions in 08-desktop-integration. Docker-only desktop integration is not possible
by FCC's design.

## Outstanding items

1. Provide an NVIDIA NIM key in the Admin UI, then run the BLOCKED inference/streaming tests
   (09).
2. Verify Test D after the next normal Windows restart (two commands in 09).
3. Decide on the upstream-locked Python CVEs (certifi CRITICAL, starlette, urllib3, …): report
   upstream or carry a reviewed lockfile patch in the fork.
4. Review and merge the deployment branch into `main` (owner approval required). Until then the
   scheduled task runs the script from the deployment branch's working tree; keep that branch
   checked out in this directory.
