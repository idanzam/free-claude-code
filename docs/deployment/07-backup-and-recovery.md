# 07 — Backup and Recovery

## What is backed up

Everything in FCC's state directory (`/home/fcc/.fcc`, volume `source-dev-fcc-data`) except
transient files: `logs/`, `tmp/`, `*.lock`, and SQLite `-wal`/`-shm`/`-journal` files. SQLite
databases (`fcc.db`) are copied with the SQLite online backup API, so a backup taken while FCC
is running is consistent. Each archive contains a manifest with format version, FCC version,
git revision and a SHA-256 per file.

**Backups contain provider keys, OAuth credentials and the proxy token.** They are written to
`%USERPROFILE%\.fcc-docker\backups\` whose ACL grants only the owner and SYSTEM (inheritance
removed). Copy them elsewhere only to encrypted storage.

## Commands

| Task | Command | Touches live data? |
| --- | --- | --- |
| Back up now | `.\deploy\windows\fcc.ps1 backup` | No (volume mounted read-only) |
| Prove a backup restores | `.\deploy\windows\fcc.ps1 restore-test [-Archive <file>]` | No |
| Restore into live FCC | `.\deploy\windows\fcc.ps1 restore -Archive <file> -Force` | **Yes** |

The helper (`deploy/docker/fcc_state_archive.py`, baked into the image) runs in a one-shot
container from the same image with `--network none`, read-only rootfs, no capabilities and
UID 10001.

### `restore-test` (disposable environment)

1. Verifies the archive's `.sha256` sidecar.
2. Creates a new volume `source-dev-fcc-restoretest-<timestamp>` and restores into it
   (refuses non-empty targets, rejects unsafe paths, verifies every file hash).
3. Boots a separate container from the current image on `127.0.0.1:18183`.
4. Checks: container healthy, configuration fingerprint (key names + value hashes, no values)
   equal to the live one, and proxy authentication enforced.
5. Deletes only the two disposable resources it created, by exact name.

### `restore -Force` (live)

Takes a safety backup first, stops FCC, restores into a staging volume (all hashes verified),
then replaces the contents of `source-dev-fcc-data` with the staging copy, removes the staging
volume and starts FCC. This path was **not executed** against live data during acceptance
(by instruction); its building blocks (archive restore, verification, start) are exercised by
`restore-test`.

## Evidence (2026-12-12)

* `backup` → `fcc-state-20261212-130050.tar.gz`, 3 files, SHA-256 `A5A9F504…F34AF2`.
* `restore-test` → `{"restored": true, "healthy": true, "config_matches_live": true,
  "auth_enforced": true}`; afterwards `docker ps -a` / `docker volume ls` showed no leftover
  restore-test resources.

## Disaster scenarios

| Scenario | Recovery |
| --- | --- |
| FCC process crash | Docker restarts it (`unless-stopped`); state is in the volume |
| Container deleted / recreated | `fcc.ps1 up` (Test B: no reconfiguration needed) |
| Docker Desktop / engine restart | Automatic (Test C, healthy after 28 s) |
| Unexpected Windows shutdown | Docker Desktop starts at sign-in, container auto-starts; SQLite WAL recovers on open. Full reboot test pending (see 09) |
| Bad upgrade | `fcc.ps1 rollback`, plus `restore` of the pre-update backup if state was migrated |
| Volume lost or corrupted | `fcc.ps1 up` (creates an empty volume), then `fcc.ps1 restore -Archive <latest> -Force` |
| Host lost | New host: follow 03-installation, copy a backup into `%USERPROFILE%\.fcc-docker\backups`, run `restore -Force`, copy the token file (or `rotate-token`) |

## Schedule

No automatic backup job is installed. Run `fcc.ps1 backup` before every update, after changing
provider keys, and periodically. If wanted, a per-user scheduled task can call
`fcc.ps1 backup` the same way the upstream check is scheduled.
