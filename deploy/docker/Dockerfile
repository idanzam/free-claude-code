# syntax=docker/dockerfile:1.7
#
# Free Claude Code (FCC) container image for the owner's local Docker deployment.
# Build context: repository root. See docs/deployment/03-installation.md.
#
# Targets:
#   runtime  (default) - minimal non-root image that runs fcc-server
#   quality            - adds the locked dev dependency group for ruff/pyrefly/pytest
#
# Base images are pinned by digest. Update the digests deliberately (see
# docs/deployment/06-updates.md), never by floating tags.

ARG PYTHON_IMAGE=python:3.14.10-slim-trixie@sha256:f57c4c23b985d95deea5bc5249e2f9c8a512b4cc9d5d3fd31900cbd2f5f0a604
ARG UV_IMAGE=ghcr.io/astral-sh/uv:0.13.15@sha256:9e1afff0fa28872489c48436636abdb8b81f1a7cb4ad2052e73cb28b834f0027

FROM ${UV_IMAGE} AS uv

# ---------------------------------------------------------------------------
FROM ${PYTHON_IMAGE} AS builder

COPY --from=uv /uv /usr/local/bin/uv

# Use the interpreter from the pinned base image; never download another one.
ENV UV_PYTHON_DOWNLOADS=never \
    UV_PYTHON=/usr/local/bin/python3.14 \
    UV_PROJECT_ENVIRONMENT=/opt/venv \
    UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy \
    UV_NO_PROGRESS=1

WORKDIR /src

# 1) Third-party dependencies only, from the lockfile (cached layer).
COPY pyproject.toml uv.lock ./
RUN --mount=type=cache,target=/root/.cache/uv \
    uv sync --locked --no-dev --no-install-project

# 2) The project itself. hatch-vcs needs a version; .git is not in the context,
#    so the build script passes the exact `git describe` result.
ARG FCC_VERSION
RUN test -n "${FCC_VERSION}" || (echo "FCC_VERSION build arg is required" >&2; exit 1)
COPY README.md LICENSE ./
COPY scripts/update ./scripts/update
COPY src ./src
RUN --mount=type=cache,target=/root/.cache/uv \
    SETUPTOOLS_SCM_PRETEND_VERSION="${FCC_VERSION}" \
    uv sync --locked --no-dev --no-editable

# ---------------------------------------------------------------------------
FROM builder AS quality

# git: the upstream test suite inspects tags, history and workflow files.
RUN apt-get update \
 && apt-get install -y --no-install-recommends git \
 && rm -rf /var/lib/apt/lists/*
RUN --mount=type=cache,target=/root/.cache/uv \
    SETUPTOOLS_SCM_PRETEND_VERSION="${FCC_VERSION}" \
    uv sync --locked --all-groups --no-editable
COPY tests ./tests
COPY e2e ./e2e
COPY smoke ./smoke
COPY scripts ./scripts
ENV PATH=/opt/venv/bin:$PATH \
    UV_FROZEN=1 \
    SETUPTOOLS_SCM_PRETEND_VERSION=${FCC_VERSION}

# ---------------------------------------------------------------------------
FROM ${PYTHON_IMAGE} AS runtime

ARG FCC_VERSION
ARG FCC_GIT_SHA=unknown
LABEL org.opencontainers.image.title="free-claude-code" \
      org.opencontainers.image.description="Free Claude Code local proxy (owner deployment)" \
      org.opencontainers.image.licenses="AGPL-3.0-only" \
      org.opencontainers.image.source="https://github.com/idanzam/free-claude-code" \
      org.opencontainers.image.version="${FCC_VERSION}" \
      org.opencontainers.image.revision="${FCC_GIT_SHA}"

# Apply pending Debian security updates on top of the pinned base (the base digest
# lags Debian's fixes; see docs/deployment/04-security.md). Set to 0 for a build that
# depends only on the pinned base. Exact package versions are recorded in the SBOM.
ARG DEBIAN_SECURITY_UPGRADE=1
RUN if [ "${DEBIAN_SECURITY_UPGRADE}" = "1" ]; then \
        apt-get update \
     && apt-get -y --no-install-recommends upgrade \
     && rm -rf /var/lib/apt/lists/*; \
    fi \
 # pip is not used at runtime (the app runs from /opt/venv); drop it and its
 # vendored libraries from the attack surface.
 && python -m pip uninstall -y --root-user-action=ignore pip \
 && rm -rf /root/.cache

# Dedicated unprivileged account. UID/GID are fixed so volume ownership is stable.
RUN groupadd --system --gid 10001 fcc \
 && useradd --system --uid 10001 --gid fcc --home-dir /home/fcc --create-home \
        --shell /usr/sbin/nologin fcc \
 && install -d -o fcc -g fcc -m 0700 /home/fcc/.fcc \
 && install -d -o root -g root -m 0755 /opt/fcc

COPY --from=builder /opt/venv /opt/venv
COPY --chmod=0444 deploy/docker/fcc_container_entrypoint.py deploy/docker/fcc_state_archive.py /opt/fcc/
COPY --chmod=0444 LICENSE /opt/fcc/LICENSE

ENV PATH=/opt/venv/bin:$PATH \
    HOME=/home/fcc \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    HOST=127.0.0.1 \
    PORT=8082 \
    FCC_RELAY_PORT=18082 \
    FCC_OPEN_BROWSER=false \
    FCC_IMAGE_VERSION=${FCC_VERSION} \
    FCC_IMAGE_REVISION=${FCC_GIT_SHA}

USER 10001:10001
WORKDIR /home/fcc
EXPOSE 18082
STOPSIGNAL SIGTERM

# Probes through the relay, so a healthy result proves both the published path
# and the FCC HTTP application are serving.
HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --start-interval=2s --retries=3 \
    CMD ["python", "-c", "import os,sys,urllib.request as u; r=u.urlopen('http://127.0.0.1:%s/health' % os.environ.get('FCC_RELAY_PORT','18082'), timeout=4); sys.exit(0 if r.status==200 and b'healthy' in r.read() else 1)"]

ENTRYPOINT ["python", "/opt/fcc/fcc_container_entrypoint.py"]
