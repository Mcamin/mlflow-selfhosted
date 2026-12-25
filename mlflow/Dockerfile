# syntax=docker/dockerfile:1
#
# MLflow tracking server, hardened:
#   - based on the official "full" image (Postgres/MySQL drivers, S3/Azure/GCS, gateway, auth extras)
#   - runs as an unprivileged user (uid/gid 10001), never as root
#   - the basic-auth login is ON by default (see entrypoint.sh)
#   - Debian updates, current pip/setuptools/wheel and cryptography 50+ on top, so every rebuild picks up new
#     security fixes
#
# The MLflow version is the tag in the FROM line; CI reads it from there for the image tags.
# Dependabot bumps tag and digest together. By hand:
#   docker buildx imagetools inspect ghcr.io/mlflow/mlflow:v<version>-full
FROM ghcr.io/mlflow/mlflow:v3.19.0-full@sha256:12f5b73739987707dd1aad93c2d8b7d6cac0a12afd3562d183ecfc38ac4b216b

ARG MLFLOW_UID=10001
ARG MLFLOW_GID=10001

LABEL org.opencontainers.image.title="mlflow" \
      org.opencontainers.image.description="MLflow tracking server (official full image), non-root, login enabled by default" \
      org.opencontainers.image.source="https://github.com/Mcamin/mlflow-selfhosted" \
      org.opencontainers.image.licenses="MIT"

# Security fixes on top of the official image: Debian package updates, and current pip/setuptools/wheel
# (packaging tools that come with the Python base and carry their own CVEs). Not pinned on purpose: a rebuild
# gets the newest fixes, and the dated image tag pins one build.
#
# cryptography: the official image ships 46.x because azureml-core pins pyOpenSSL<=26.0.0, and pyOpenSSL 26.0
# needs cryptography<47. 46.x has three HIGH advisories, fixed in 50.0.0. azureml-core only calls
# OpenSSL.crypto.load_certificate, FILETYPE_PEM, Error and X509.digest (service-principal certificates), and
# pyOpenSSL 26.5 still has all of them, so this overrides the pin; tests/smoke.sh checks that code path.
# Naming the installed MLflow version keeps MLflow's own cryptography range in the resolve.
# hadolint ignore=DL3013
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y --no-install-recommends \
 && apt-get clean \
 && rm -rf /var/lib/apt/lists/* \
 && python -m pip install --no-cache-dir --root-user-action=ignore --upgrade pip setuptools wheel \
 && MLFLOW_VERSION="$(python -c "import importlib.metadata as m; print(m.version('mlflow'))")" \
 && python -m pip install --no-cache-dir --root-user-action=ignore --upgrade \
      "cryptography>=50.0.0" "pyopenssl>=26.5.1" "mlflow==${MLFLOW_VERSION}"

# Unprivileged user; /mlflow holds the SQLite store and local artifacts when no database / S3 is configured.
# --no-log-init: a high uid would otherwise blow up /var/log/lastlog (hadolint DL3046).
RUN groupadd --gid "${MLFLOW_GID}" mlflow \
 && useradd --no-log-init --uid "${MLFLOW_UID}" --gid mlflow --home-dir /home/mlflow --create-home \
      --shell /usr/sbin/nologin mlflow \
 && install -d -o mlflow -g mlflow -m 0750 /mlflow

# Copied into an existing folder on purpose: COPY --chmod also applies the mode to folders it creates.
COPY --chmod=0755 entrypoint.sh /usr/local/bin/mlflow-entrypoint
COPY --chmod=0755 create-bucket.py /usr/local/bin/mlflow-create-bucket

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    HOME=/home/mlflow \
    MLFLOW_HOST=0.0.0.0 \
    MLFLOW_PORT=5000

WORKDIR /mlflow
# Numeric, so orchestrators can verify runAsNonRoot without resolving the name.
USER 10001:10001
EXPOSE 5000

# /health answers without a login. Plain Python: the image has no curl.
HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
  CMD ["python", "-c", "import os,urllib.request; urllib.request.urlopen('http://127.0.0.1:%s/health' % os.environ.get('MLFLOW_PORT', '5000'), timeout=4)"]

ENTRYPOINT ["mlflow-entrypoint"]
