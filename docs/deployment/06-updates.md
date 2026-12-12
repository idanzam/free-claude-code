# 06 — Updates

Policy: **DETECT → REVIEW → TEST → APPROVE → DEPLOY → VERIFY**. Nothing is deployed
automatically, `main` is never force-pushed and upstream is never merged into `main` without
the owner's approval.

## Git layout

| Ref | Role |
| --- | --- |
| `origin` | `idanzam/free-claude-code` (owner's fork, authoritative) |
| `upstream` | `Alishahryar1/free-claude-code`, **fetch-only** (`pushurl = DISABLED`) |
| `main` | stable, owner-controlled |
| `feature/*` | implementation branches (this deployment: `feature/docker-deployment`) |

## Detect (automatic, daily, read-only)

`\FCC\FCC Upstream Check` (Task Scheduler, current user, only while signed in, 09:00, catches
up after a missed run) runs `deploy\windows\fcc-upstream-check.ps1 -Notify`, which:

1. `git fetch` of `upstream/main`, `origin/main` and tags (refs only; no checkout, merge or build).
2. Reads the deployed image's version and git revision labels.
3. Computes commits behind (installed vs upstream) and fork ahead/behind/diverged.
4. Lists the changelog and classifies changed files: dependencies, authentication,
   configuration, protocol handling, installation, desktop/harness integration.
5. Queries GitHub for the latest release and published repository security advisories, and
   flags commits whose subject mentions security terms.
6. Flags `major:` / "breaking" commits and recommends an action.
7. Writes `%USERPROFILE%\.fcc-docker\reports\upstream\latest.md` (+ timestamped `.md`/`.json`)
   and shows a Windows notification when there is something to act on.

Verified 2026-12-12: an "up-to-date" run, a simulated run as if `v6.19.60` were installed
(14 commits, areas classified, notification delivered to the Windows notification API), and a
run started through Task Scheduler (`LastTaskResult = 0`). Whether the toast was visibly shown
on screen was not observed. Email or chat delivery is not configured; the report file is the
record of truth.

## Review

Read `latest.md`. Look closely at the **authentication**, **dependencies** and **installation**
areas, and at any `major:` commit. Inspect diffs with:

```powershell
git log --oneline <installed>..upstream/main
git diff <installed>..upstream/main -- pyproject.toml uv.lock src/free_claude_code/config
```

## Test

```powershell
.\deploy\windows\fcc.ps1 backup                                   # 1. pre-update backup
git switch -c feature/update-v<X.Y.Z> feature/docker-deployment   # 2. isolated branch
git merge --no-ff v<X.Y.Z>                                        #    (a tag from upstream)
.\deploy\windows\fcc.ps1 quality                                  # 3. upstream CI gates
.\deploy\windows\fcc.ps1 build                                    # 4. :current -> :previous kept
```

`build` replaces the `:current` tag but does **not** restart the running container.

## Approve

The owner reviews the branch / PR into the fork. Merging into `main` happens only with the
owner's approval.

## Deploy and verify

```powershell
.\deploy\windows\fcc.ps1 recreate                                 # runs the new :current
.\deploy\windows\fcc-acceptance.ps1 -Suite functional
.\deploy\windows\fcc-acceptance.ps1 -Suite lifecycle
.\deploy\windows\fcc.ps1 restore-test                             # backup still restores
```

## Rollback

```powershell
.\deploy\windows\fcc.ps1 rollback
```

Re-tags `:previous` as `:current` (keeping the failed image as `:rolled-back`), recreates the
container and waits for health. Verified 2026-12-12: rollback to the earlier image came up
healthy with the same configuration (token accepted, unauthenticated request 401), and
roll-forward restored the newer image.

If the new version migrated FCC's state (`FCC_CONFIG_SCHEMA` or the database), also restore
the pre-update backup: `.\deploy\windows\fcc.ps1 restore -Archive <backup> -Force`.

## Base image and scanner updates

Base images are pinned by digest in `deploy/docker/Dockerfile`. To move to a newer
`python:3.14.10-slim-trixie` (or the next Python patch required by upstream), update the
digest deliberately in a feature branch, rebuild, re-scan (see 04-security) and run the
acceptance tests. The runtime stage already applies pending Debian security updates at build
time (`DEBIAN_SECURITY_UPGRADE=1`).
