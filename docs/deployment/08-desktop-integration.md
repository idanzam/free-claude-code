# 08 — Desktop Integration (preparation only)

Nothing native was installed or connected in this phase. This analysis is based on the source
of v6.19.73 and on probes of the running Docker instance.

## What "the FCC Windows desktop application" is

The Windows installer (`scripts/install.ps1`) installs FCC natively with uv and creates the
**Free Claude Code** shortcut, which runs `fcc-desktop`
(`src/free_claude_code/cli/desktop_entrypoint.py`, `cli/desktop.py`, `cli/desktop_tray.py`):
a tray icon (pystray) that **starts its own in-process FCC server** from the native
`%USERPROFILE%\.fcc` configuration, opens the Admin UI, and offers Open Admin / Restart / Quit.
The same install provides the launchers (`fcc-claude`, `fcc-codex`, …) and `fcc-update`.

## Key findings from the source

1. **Server reuse.** If the port is already served by an FCC instance, `fcc-desktop` does not
   start a second server: on `EADDRINUSE` it calls `/admin/api/status`, accepts the payload if it
   is an FCC instance reporting the same `port`, opens that Admin page and exits
   (`ServerSupervisor.run(existing_server=…)`, `open_admin_when_ready`). The Docker instance
   reports `port=8082` and answers `/admin/api/status` to loopback clients (test F04), so the
   tray app would open the Docker Admin UI and quit. Its tray Restart/Quit would **not** control
   the container.
2. **Launchers reuse a healthy server.** `fcc-claude`, `fcc-codex`, … probe `/health` and only
   spawn a native server if nothing healthy answers (`cli/launchers/common.py:
   ensure_proxy_available`). With Docker running they use it.
3. **Launchers take the proxy token from the native config.** e.g. Codex is configured with
   `auth.command = fcc-codex --print-proxy-auth-token`. The native `%USERPROFILE%\.fcc\.env` must
   therefore contain the same `PROXY_AUTH_ENABLED=true` and `ANTHROPIC_AUTH_TOKEN` as the Docker
   instance, and the same `PORT` (8082).
4. **Integrations write files on the server's machine.** Admin → Integrations → Connect is
   implemented server-side and writes to `Path.home()` of the server process. Probed from
   Docker, every integration targets container paths, e.g. Claude Desktop
   `/home/fcc/.config/Claude-3p/…`, VS Code `/home/fcc/.config/Code/User/settings.json`, Codex
   `/home/fcc/.codex/config.toml`, JetBrains `/home/fcc/.jetbrains/acp.json`, Claude onboarding
   `/home/fcc/.claude.json`. On Windows they would be `%LOCALAPPDATA%\Claude-3p`,
   `%APPDATA%\Code\User`, `%USERPROFILE%\.codex`, etc. **Connect must not be used from the
   Docker Admin UI** (it would write into the read-only/ephemeral container and report success
   for the wrong machine).
5. **Browser Code sessions** run the Codex/Claude CLIs inside the server environment and on its
   filesystem. In Docker: `"available": false, "Codex is not installed"`; even if installed, they
   would see the container filesystem, not Windows repositories.
6. **OAuth providers.** ChatGPT supports `browser` and `device` login modes; device mode needs
   no local callback and is expected to work in Docker (not exercised: requires the owner's
   account). Browser mode expects the callback on the server host — not published here.
   GitHub Copilot requires the native `copilot` CLI on the server's PATH (`providers/github_copilot/
   native_cli.py`) — not available in the container.
7. **Local providers** on Windows (LM Studio, Ollama, llama.cpp) must be configured as
   `http://host.docker.internal:<port>` in the Docker instance.

## Compatibility matrix

| Feature | Docker (this deployment) | Needs native Windows component |
| --- | --- | --- |
| Anthropic / OpenAI Chat / Responses / Gemini APIs | **Yes** (verified endpoints, auth, errors) | — |
| Admin UI from the workstation browser | **Yes** (verified) | — |
| Proxy authentication | **Yes** (verified) | Native config must hold the same token for launchers |
| API-key providers | **Yes** (configured in Admin) | — |
| ChatGPT OAuth, device mode | Expected yes (not exercised) | — |
| ChatGPT OAuth, browser mode | No (callback not published) | or use device mode |
| GitHub Copilot | No | `copilot` CLI → native FCC |
| Local providers on Windows | Yes via `host.docker.internal` | — |
| `fcc-claude`, `fcc-codex`, other launchers | Server side yes | Native launchers (uv install) |
| Integrations → Connect (Claude Desktop, VS Code, Codex, JetBrains, DeepSeek Desktop, onboarding) | **No** (writes container paths) | Native FCC must perform Connect |
| Browser Code sessions | No | Native FCC |
| Discord/Telegram with `ALLOWED_DIR` coding | No (no agent CLIs, no Windows FS) | Native FCC |
| Tray icon, Open Admin | Opens Docker Admin and exits (by design) | `fcc-desktop` |
| Tray Restart / Quit | Does not control Docker | Use `fcc.ps1 restart/stop` |
| Native folder picker | No | Native FCC |
| `fcc-update` | Not applicable | Docker uses 06-updates |

## Recommended hybrid architecture for the next phase

**Docker-managed FCC server + minimal native Windows client components.**

1. Docker serves FCC on `127.0.0.1:8082` (as now). It is the only server and the only holder of
   provider keys.
2. Install FCC natively **for its client components only** (launchers, integration writers,
   tray shortcut) using the official installer, after reviewing `scripts/install.ps1`.
3. Make the native config point at the same endpoint and token: `PORT=8082`,
   `PROXY_AUTH_ENABLED=true`, `ANTHROPIC_AUTH_TOKEN=<same token>`. Do not put provider keys in
   the native config.
4. To run an Integrations → Connect for a Windows app: `fcc.ps1 stop`, start native FCC once
   (it binds 8082), click Connect in its Admin UI (it writes Windows paths pointing at
   `127.0.0.1:8082` and the shared token), quit native FCC, `fcc.ps1 up`. The written client
   configuration keeps working against the Docker server. Repeat only when connecting or
   disconnecting an app.
5. Do not auto-start the native tray app at sign-in, so it never races Docker for port 8082.

Two things in this plan must be verified in the next phase, with the owner's approval, before
relying on it: that each integration's written config contains only the URL and token (no
dependency on native-only state), and that native FCC with an empty provider list does not
rewrite shared client config on quit.

## Readiness decision

**READY FOR FCC DESKTOP INTEGRATION** — for the hybrid architecture above. Evidence: the Docker
server is healthy and recovers automatically (Tests A–C), the API and Admin are reachable from
Windows on `127.0.0.1:8082` with Host/Origin protections intact (F01–F06), the status payload
that native launchers and `fcc-desktop` use to detect an existing server is served (F04), and
authentication works with both bearer and `x-api-key` (F07–F13).

Not ready for a *Docker-only* desktop integration: the items marked "No" above require native
components, by FCC's design ("Run FCC on the same computer and in the same user environment as
the client you are configuring").
