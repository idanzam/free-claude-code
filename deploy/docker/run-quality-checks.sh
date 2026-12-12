#!/bin/sh
# Runs the repository's CI quality gates inside the `quality` image (Linux, locked deps).
# Usage (see deploy/windows/fcc.ps1 quality):
#   docker run --rm --network none -v <repo>:/repo:ro --entrypoint sh \
#     source-dev-fcc/fcc-quality:current /repo/deploy/docker/run-quality-checks.sh [pytest args]
set -u
status=0

# Test a pristine Linux checkout of the committed HEAD (LF line endings, .github,
# tags), not the Windows working tree. The host repository is mounted read-only.
if [ -d /repo/.git ]; then
    git config --global --add safe.directory '*'
    rm -rf /work && git clone --quiet --no-hardlinks /repo /work || exit 2
    git -C /work fetch --quiet --tags /repo || exit 2
    cd /work || exit 2
    printf 'Testing commit %s (%s)\n' "$(git rev-parse HEAD)" "$(git describe --tags)"
fi

run() {
    name=$1; shift
    printf '\n== %s\n' "$name"
    "$@"
    rc=$?
    printf -- '-- %s exit=%s\n' "$name" "$rc"
    [ "$rc" -eq 0 ] || status=1
}

ban_suppressions() {
    if grep -rEn '# type: ignore|# ty: ignore|#[[:space:]]*pyrefly:[[:space:]]*ignore|from __future__ import annotations' \
        --include='*.py' --include='*.pyi' . ; then
        return 1
    fi
    return 0
}

run suppressions ban_suppressions
run ruff-format ruff format --check --no-cache .
run ruff-check ruff check --no-cache .
run pyrefly pyrefly check
# Playwright browser tests need a browser download and are run by upstream CI; skip here.
run pytest pytest -p no:cacheprovider -q --tb=short "$@"

printf '\n== overall exit=%s\n' "$status"
exit "$status"
