# 04 — Security

## Threat model

FCC is a privileged developer tool: it holds provider API keys and OAuth credentials, relays
coding-agent traffic (source code, prompts, tool output) to third parties, and its Admin UI
can change all of that.

| Threat | Control | Evidence |
| --- | --- | --- |
| LAN / internet clients reach the API or Admin | Host port bound to `127.0.0.1` only; no host networking, tunnel or proxy | F02: only `127.0.0.1:8082` listens; all 4 non-loopback host IPs refused |
| Local process or web page uses the API without consent | Proxy authentication (256-bit token), required on `/v1/*` | F07/F08 (401 without / with wrong token), F10–F13 |
| Malicious web page drives the Admin UI (CSRF, DNS rebinding) | FCC's own Host and Origin loopback checks, kept intact by the relay design | F05/F06: foreign `Host` / `Origin` → 403 |
| Container escape / privilege escalation | Non-root UID 10001, all capabilities dropped (`CapEff=0`, `CapBnd=0`), `no-new-privileges`, read-only rootfs, no Docker socket, no host bind mounts, PID/memory/CPU limits | F16/F17 |
| Credential leakage via image or Git | No secrets in image or repo; secrets live in the volume (`.env` mode 0600) and in an owner-only host file; Trivy secret scan of the image: 0 findings | `secrets-current.json` |
| Credential leakage via logs/reports | `diagnose` redacts the token and API-key patterns; verified the token does not appear in the report | diagnose run 2026-12-12 |
| Backup theft | Backups contain credentials: stored under `%USERPROFILE%\.fcc-docker\backups` with an ACL limited to the owner and SYSTEM, no inheritance; SHA-256 sidecar | `icacls` output |
| Supply chain | Digest-pinned base and uv images, `uv sync --locked`, no `curl \| sh` installers executed, SBOM, vulnerability scan | below |

### Residual risks (accepted, documented)

* **Any local process as the same Windows user can read the token file** (same as FCC's own
  native install, where the token sits in `~/.fcc/.env`). The Admin UI itself is not
  token-protected by FCC's design; it relies on loopback-only access. Any local process can
  therefore open the Admin UI and read or change settings. This is upstream behaviour.
* The relay makes every client of the published port look like loopback to FCC. This is
  equivalent to native FCC only because the port is published on `127.0.0.1` and the
  network `source-dev-fcc-net` has no other members. **Do not publish the port on another
  interface and do not attach other containers to `source-dev-fcc-net`.**
* Docker Desktop's own processes (`com.docker.backend`) own the listener; Windows Firewall was
  not changed.

## Authentication

* Feature: FCC "Proxy Authentication" (`PROXY_AUTH_ENABLED`, token in `ANTHROPIC_AUTH_TOKEN`).
  Default upstream state is **off** with a well-known default token `freecc`; this deployment
  turns it on with a random token.
* Accepted credentials (verified): `Authorization: Bearer <token>` on all `/v1/*` endpoints,
  `x-api-key: <token>` on the Anthropic Messages API. `/health` stays unauthenticated (used by
  the health check and by FCC launchers to detect a running server).
* Client configuration: Anthropic SDK / Claude Code → `ANTHROPIC_BASE_URL=http://127.0.0.1:8082`,
  `ANTHROPIC_AUTH_TOKEN=<token>`; OpenAI SDKs → `base_url=http://127.0.0.1:8082/v1`,
  `api_key=<token>`.
* Rotation: `fcc.ps1 rotate-token`, then update clients.

## Secrets handling

* Provider keys are entered in the Admin UI and stored only in FCC's managed `.env` inside the
  volume. Docker Compose environment variables carry **no** secrets (only host/port flags).
* No existing Claude, OpenAI, or other credentials on the workstation were read, copied or
  mounted. The container has no access to the Windows filesystem.
* Subscription OAuth (ChatGPT, GitHub Copilot) is only possible through FCC's supported login
  flows; no token extraction or bypass was implemented. A subscription does not imply API access.

## Supply chain and scan results (2026-12-12, image `6.19.73+fork.3.g103a5040`)

Scanner: Trivy 0.77.0 (`aquasec/trivy` pinned by digest), run against `docker save` output
(no Docker socket mounted into the scanner). Reports in `%USERPROFILE%\.fcc-docker\reports\`:
`sbom-current.cdx.json` (CycloneDX, 198 components), `vulns-current.json`,
`secrets-current.json`.

| Class | Before hardening | After (current image) | Fix available now |
| --- | --- | --- | --- |
| Debian OS packages | 56 HIGH, 87 MEDIUM, 89 LOW, 14 UNKNOWN | 47 HIGH, 59 MEDIUM, 68 LOW, 14 UNKNOWN | **none** (all fixable ones applied) |
| Python packages | 1 CRITICAL, 23 HIGH, 9 MEDIUM, 7 LOW | 1 CRITICAL, 18 HIGH, 7 MEDIUM, 6 LOW | yes, in newer upstream releases of those packages |
| Secrets in image | — | 0 | — |

Hardening applied: pending Debian security updates in the runtime stage (fixed glibc,
OpenSSL, zstd and others) and removal of pip (its vendored urllib3/msgpack/setuptools findings
disappeared).

Remaining Python findings come from the **upstream `uv.lock`** and were **not** changed here
(the project's dependency management is upstream's; blanket upgrades were out of scope):

| Severity | Package (installed → fixed) | Exposure in this deployment |
| --- | --- | --- |
| CRITICAL | certifi 2026.1.4 → 2026.10.18 (distrust of eMudhra intermediates) | Outbound TLS trust store; affects provider connections only |
| HIGH | starlette 0.52.1 → 1.3.1 (UNC-path SSRF on Windows hosts; form limits) | Runs on Linux; API is loopback + token protected |
| HIGH | python-multipart 0.0.22 → 0.0.30 (DoS) | Requires an authenticated or local client |
| HIGH | urllib3 2.6.3 → 2.8.0 (redirect info leak, DoS, proxy TLS) | Outbound requests to providers |
| HIGH | cryptography 48.0.1 → 50.0.0 | Upstream dependabot branch already bumps to 51.0.1 |
| HIGH | pyasn1 0.6.4 → 0.6.5, dnspython 2.8.0 → 2.9.2 (DoS) | Parsing of provider/DNS responses |
| HIGH | wheel 0.45.1, jaraco.context 5.3.0 (vendored inside setuptools in the venv) | Packaging-time only; not used at runtime |

Recommendation: raise these with upstream (the pending dependabot PR covers only
`cryptography`), and pick up the fixes through the normal update procedure. Do not hand-edit
`uv.lock` in the fork unless the owner decides to carry a security patch (see 06-updates).

## Licensing

FCC is AGPL-3.0-only. The image carries `LICENSE` at `/opt/fcc/LICENSE` and an OCI label
pointing to the source repository. The deployment is for the owner's own local use; if it is
ever offered to other users over a network, the corresponding source (this fork, including
`deploy/`) must be made available to them. Per upstream `CONTRIBUTING.md` ("Do not open
Docker integration pull requests"), these files stay in the owner's fork.
