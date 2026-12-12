# 09 — Acceptance Tests

Executed 2026-12-12 on `IDANZAMIR`. Raw evidence (JSON/text) is in
`%USERPROFILE%\.fcc-docker\reports\`. Re-run with `deploy\windows\fcc-acceptance.ps1`.

## Functional suite (`-Suite functional`) — 17/17 PASS

Final run against image `6.19.73+fork.3.g103a5040` (`acceptance-functional-20261212-130256.json`).

| ID | Test | Result | Evidence |
| --- | --- | --- | --- |
| F01 | HTTP connectivity `/health` | PASS | 200 `{"status":"healthy"}` |
| F02 | Loopback-only exposure | PASS | listener `127.0.0.1:8082` only; 169.254.125.80, 172.28.240.1, 172.24.176.1, 192.168.1.100 refused |
| F03 | Admin UI loads | PASS | 200, 15,695 bytes HTML |
| F04 | Admin status API | PASS | `status=running port=8082` |
| F05 | Admin rejects foreign Host | PASS | 403 `Admin UI is local-only` |
| F06 | Admin rejects foreign Origin | PASS | 403 |
| F07 | API without token | PASS | 401 `Missing proxy authentication token` |
| F08 | API with wrong token | PASS | 401 |
| F09 | Model discovery with token | PASS | 200, 1 model advertised (no provider configured) |
| F10 | `POST /v1/messages` | PASS | unauth 401; auth 503 structured Anthropic error `NVIDIA_NIM_API_KEY is not set` |
| F11 | `POST /v1/chat/completions` | PASS | unauth 401; auth 503 structured OpenAI error |
| F12 | `POST /v1/responses` | PASS | unauth 401; auth 503 structured OpenAI error |
| F13 | Anthropic `x-api-key` auth | PASS | 503 (passed auth, stopped at provider) |
| F14 | Token counting (local) | PASS | 200 `{"input_tokens":6}` |
| F15 | Streaming request, provider unavailable | PASS | 503 structured `"type":"error"` (no partial stream) |
| F16 | Container hardening | PASS | `10001:10001`, read-only, not privileged, `CapDrop=[ALL]`, `no-new-privileges`, only volume mount, port `127.0.0.1`, `unless-stopped` |
| F17 | Process privileges | PASS | FCC PID: `Uid 10001`, `CapEff 0`, `CapBnd 0`, `NoNewPrivs 1` |

Observed behaviour worth knowing: an unknown model id (`nosuchprovider/nosuchmodel`) is not
rejected; FCC routes it to the default `MODEL` (Claude-Code-style tier mapping), so the reply was
the same provider error.

## Lifecycle and recovery

| Test | Result | Evidence |
| --- | --- | --- |
| A — service restart | PASS | config fingerprint identical; new FCC instance id; auth still enforced (401) |
| B — container recreation | PASS | new container id; fingerprint identical; token accepted (200); 1 container in project |
| C — Docker Engine restart (`docker desktop restart`) | PASS | healthy 28 s after restart with no manual action; fingerprint identical; 1 running instance; token accepted |
| D — Windows start-up readiness | PARTIAL / **PENDING reboot** | Docker Desktop `AutoStart=true` (starts at sign-in); restart policy `unless-stopped`; Test C exercises the same engine start path. A real reboot was not performed (not authorized). |
| Graceful stop | PASS | `docker stop` completed in 0.6 s, uvicorn "Shutting down … Finished server process" |
| Persistence across image upgrade | PASS | after rebuilding to `fork.3` and recreating, the stored token still authenticated (F09) |
| Rollback | PASS | `fcc.ps1 rollback` to previous image healthy, token 200 / unauth 401; roll-forward healthy |
| Backup | PASS | 3 files, SHA-256 sidecar |
| Disposable restore | PASS | restored, healthy, config matches live, auth enforced; disposable resources removed |
| Live restore (`restore -Force`) | NOT TESTED | by instruction (must not replace live data) |

### Pending reboot verification (Test D)

When convenient, after a normal Windows restart and sign-in:

```powershell
.\deploy\windows\fcc.ps1 status        # expect running / healthy, RestartCount unchanged, new StartedAt
.\deploy\windows\fcc-acceptance.ps1 -Suite functional
```

## Inference, streaming and provider tests

Run on 2026-12-12 after the owner supplied an NVIDIA NIM key. The key was read from the owner's
local file and applied through the Admin API (`NVIDIA_NIM_API_KEY`, ordered key list); it was never
printed, logged by the scripts or committed. Provider `nvidia_nim` = `configured`, default model
`nvidia_nim/nvidia/nemotron-3-ultra-550b-a55b`. Evidence:
`%USERPROFILE%\.fcc-docker\reports\inference-20261212-131655.json` and `…-131714.json`.

| Test | Result | Evidence |
| --- | --- | --- |
| I01 `POST /v1/messages` inference | PASS | 200, `end_turn`, text `FCC OK`, 8.7 s (thinking + text blocks) |
| I02 `/v1/messages` streaming | PASS | `text/event-stream`; message_start, 2×content_block_start, 8 deltas, message_delta `end_turn`, message_stop; first delta 0.6 s; text `1 2 3 4 5` |
| I03 `POST /v1/chat/completions` | PASS | 200, `finish_reason=stop`, `FCC OK`, 3.5 s |
| I04 chat completions streaming | PASS | 7 SSE chunks, first 0.5 s, `[DONE]` received, `1 2 3 4 5` |
| I05 `POST /v1/responses` streaming | PASS | 18 events incl. `response.output_text.delta`, `response.completed`; `1 2 3 4 5` |
| I06 `/v1/responses` non-streaming | PASS (by design) | 400 `FCC /v1/responses supports streaming only` (FCC behaviour, not a deployment issue) |
| I07 Client disconnect / cancellation | PASS | stream aborted after 5 events; log `Inference request cancelled`; health OK; next request 200 |
| I08 Invalid provider key | PASS | wrong key → 403 structured Anthropic `permission_error` "Upstream provider NIM returned HTTP 403"; real key restored → 200 |
| I09 Network interruption | PASS (recovery) | container detached from its network: FCC logged `APITimeoutError`, retries with backoff (5 attempts), client gave up at 120 s and the request was cancelled cleanly; after reconnect the port mapping returned (`127.0.0.1:8082`) and the next request was 200. No fast structured error during the outage: FCC retries first |
| I10 Unknown model id | Observed | routed to the default `MODEL` (see note above) |
| Timeouts | lower the request timeout in Admin → Runtime and repeat |
| Model selection in Admin | choose a model, Apply, `fcc.ps1 restart`, confirm it persisted |

## Quality gates (upstream CI equivalents)

`fcc.ps1 quality` on a clean Linux clone of commit `f9bdf4f` (`quality-20261212-125855.txt`):

| Check | Result |
| --- | --- |
| Suppression / legacy-annotation ban | PASS |
| `ruff format --check` | PASS |
| `ruff check` | PASS |
| `pyrefly check` (strict) | PASS |
| `pytest` (`tests/`) | PASS — 11,752 passed, 59 skipped, 0 failed (150 s) |
| Playwright Admin browser tests (`e2e/`) | NOT RUN (needs browser download; covered by upstream CI) |
| `docker compose config` | PASS |

An earlier run against the Windows working tree failed 149 tests only because that copy had
CRLF line endings and no `.github`/git metadata; the runner was changed to clone the committed
HEAD inside Linux, which is what upstream CI does.

## Security scans

See [04 — Security](04-security.md): SBOM (198 components), Trivy vulnerability scan (no
fixable OS findings left; 1 CRITICAL + 18 HIGH in upstream-locked Python packages), secret scan
0 findings.

## Unrelated workloads

No unrelated containers, volumes or networks existed before the deployment and none were
touched. Images pulled for this work: the pinned Python and uv bases, the BuildKit
`docker/dockerfile:1.7` frontend, and `aquasec/trivy` (pinned). Extra volume:
`source-dev-fcc-trivy-cache` (scanner database cache, safe to delete). Docker Desktop was
restarted once for Test C, with no other containers present (the script refuses otherwise).
