# 01 — Environment Inventory

Verified on 2026-12-12 with read-only commands before any change was made. Re-run
`deploy/windows/fcc.ps1 diagnose` for a current snapshot.

## Host

| Item | Verified value |
| --- | --- |
| Computer | `IDANZAMIR` |
| OS | Windows 11 IoT Enterprise LTSC 2024, 10.0.26100 (build 26100) |
| CPU | Intel Core i5-8400, 6 logical processors, AMD64 |
| RAM | 31.9 GB total (about 16 GB free at inventory time) |
| Disk free | C: 781 GB, D: 610 GB, G: 31 GB, Z: 401 GB |
| WinHTTP proxy | Direct access (no proxy); no `HTTP(S)_PROXY` variables set |
| Git | 2.53.0.windows.2 (`core.autocrlf=true`) |
| Python (Windows) | 3.14 (`%LOCALAPPDATA%\Programs\Python\Python314`) and 3.13 (Store). Not used by the deployment. |
| uv (Windows) | Not installed. Not needed: uv runs only inside the image build. |
| GitHub CLI | Not installed |
| Native FCC | Not installed (`~\.fcc` absent, no `fcc-*` commands on PATH) |

## Docker

| Item | Verified value |
| --- | --- |
| Docker Desktop | 4.102.0 (247973), "Start Docker Desktop when you sign in" = on (`AutoStart=true`) |
| Docker Engine | 29.10.1 (API 1.57), Linux containers, kernel 6.6.114.1-microsoft-standard-WSL2 |
| containerd / runc | v2.4.2 / 1.5.3 |
| Docker Compose | v5.8.1 (Compose V2 plugin) |
| Context | `desktop-linux` (active), `default` |
| Engine resources | 6 CPUs, 15.6 GiB memory, `overlayfs` storage |
| WSL | WSL 2 default; distros `Ubuntu` (stopped) and `docker-desktop` (stopped at inventory time) |

## Pre-existing Docker resources (before deployment)

| Kind | Found |
| --- | --- |
| Containers | none |
| Images | none |
| Volumes | none |
| Networks | only the built-ins `bridge`, `host`, `none` |

There were no unrelated workloads, so no conflict had to be resolved. The deployment still
names every resource `source-dev-fcc*` and the scripts only touch those names.

## Ports

No listener on 8082, 8080, 8000, 3000, 11434 or 1234 before deployment. After deployment the
only new listener is `127.0.0.1:8082` (Docker Desktop backend), verified by
`Get-NetTCPConnection` and by probing every non-loopback IPv4 address of the host
(169.254.125.80, 172.28.240.1, 172.24.176.1, 192.168.1.100) — all refused.

## Repository state at start

| Ref | SHA |
| --- | --- |
| `origin/main` (idanzam/free-claude-code) | `5ef29f542c94bf5950ef5e5b10a781abed0309e5` |
| `upstream/main` (Alishahryar1/free-claude-code) | `5ef29f542c94bf5950ef5e5b10a781abed0309e5` |
| Latest upstream tag / release | `v6.19.73` (same commit), released 2026-12-11 |

The fork was verified synchronized (`git rev-list --left-right --count` = `0 0`), not assumed.
