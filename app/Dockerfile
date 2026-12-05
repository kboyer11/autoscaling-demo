# Multi-stage build: compile/install in "builder", copy only the venv into a
# clean slim runtime. Smaller image = faster `kind load` and faster pod start.

# Base image written out in both FROM lines (not via ARG) so Dependabot can update it.

# ---- builder: install dependencies into a virtualenv ----
FROM python:3.12.16-slim-trixie AS builder
ENV PIP_NO_CACHE_DIR=1 PIP_DISABLE_PIP_VERSION_CHECK=1
RUN python -m venv /opt/venv
ENV PATH=/opt/venv/bin:$PATH
WORKDIR /build
COPY requirements.txt .
RUN pip install -r requirements.txt

# ---- runtime: what actually ships ----
FROM python:3.12.16-slim-trixie AS runtime
ENV PATH=/opt/venv/bin:$PATH \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1
# Apply Debian security updates published after the base image was built
# (make scan fails on fixable HIGH/CRITICAL CVEs). A no-op once upstream rebuilds.
RUN apt-get update \
 && apt-get upgrade -y --no-install-recommends \
 && rm -rf /var/lib/apt/lists/*
# Fixed numeric UID so Kubernetes `runAsNonRoot` can verify it.
RUN useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin surge
COPY --from=builder /opt/venv /opt/venv
WORKDIR /app
COPY --chown=10001:10001 *.py ./
USER 10001
EXPOSE 8000
# Exec form so uvicorn is PID 1 and receives SIGTERM directly.
# One worker per pod: Kubernetes scales by adding pods (see ADR 0001).
# --timeout-graceful-shutdown: on SIGTERM, stop accepting, then give
# in-flight requests up to 20s to finish (below k8s' 30s grace period).
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000", \
     "--workers", "1", "--timeout-graceful-shutdown", "20", "--no-access-log"]

# ---- test: runtime + pytest + ruff, used by `make test` / `make lint` only (never deployed) ----
FROM runtime AS test
# Root (UID 0) only to install test dependencies, then back to the app user.
USER 0
COPY requirements.txt requirements-dev.txt /tmp/
RUN PIP_DISABLE_PIP_VERSION_CHECK=1 pip install --no-cache-dir -r /tmp/requirements-dev.txt
COPY --chown=10001:10001 ruff.toml ./
COPY --chown=10001:10001 tests ./tests
USER 10001
CMD ["pytest", "-q", "-p", "no:cacheprovider", "tests"]
