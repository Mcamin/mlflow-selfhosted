# MLflow self-hosted

A self-hosted [MLflow](https://mlflow.org/) tracking server with a login, PostgreSQL and an S3 artifact store,
run with Docker Compose.

- **MLflow 3.18.2**, built on the official `ghcr.io/mlflow/mlflow:v3.18.2-full` image (database drivers,
  S3/Azure/GCS, AI gateway, auth), pinned by digest.
- **Login on by default** (MLflow basic auth). The server refuses to start without a secret key, and the first start
  needs a strong admin password.
- **No root:** MLflow runs as uid 10001 with a read-only root filesystem, no Linux capabilities and
  `no-new-privileges`. RustFS runs as uid 10001 too; PostgreSQL drops to its own user after start-up.
- **Only MLflow is published**, on `127.0.0.1` by default. PostgreSQL and RustFS sit on an internal network with no
  published ports and no internet access. Clients never talk to S3: MLflow proxies all artifact up- and downloads.
- **[RustFS](https://github.com/rustfs/rustfs)** as the S3 store (Apache-2.0). It replaces MinIO, whose community
  edition is no longer published as a Docker image. MLflow's own self-hosting compose uses the same pair.
- **Prebuilt, signed image** for amd64 and arm64, built and tested by GitHub Actions:
  [`madevhq/mlflow`](https://hub.docker.com/r/madevhq/mlflow) on Docker Hub and `ghcr.io/mcamin/mlflow` on GitHub.

## Image

| Registry | Image |
| --- | --- |
| Docker Hub | `madevhq/mlflow` |
| GitHub Container Registry | `ghcr.io/mcamin/mlflow` |

Both registries carry the same image (same digest). Tags:

- `3.18.2`: the MLflow version. Moves when the image is rebuilt for that version (e.g. a fix in this repo).
- `3.18.2-YYYYMMDD`: one build, never moves. Pin this one (or the digest) for reproducible deployments.
- `latest`: the newest build.

Every build runs a smoke test of the image and an end-to-end test of the compose stack before it gets a tag,
then a Trivy scan (HIGH and CRITICAL findings that have a fix, reported to GitHub code scanning). On top of the
official image, the build installs the Debian package updates, current pip/setuptools/wheel and cryptography 50+
(the official image holds it at 46.x because of azureml-core's pyOpenSSL pin; the Dockerfile explains why
overriding it is safe), so a rebuild picks up new security fixes. Findings that don't apply are listed in
`.trivyignore.yaml`, each with a reason and an expiry date. Images carry an SBOM and build provenance and are
signed with cosign (keyless, GitHub OIDC):

```bash
cosign verify madevhq/mlflow:3.18.2 \
  --certificate-identity-regexp '^https://github\.com/Mcamin/mlflow-selfhosted/\.github/workflows/build\.yml@' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

## Architecture

```mermaid
flowchart LR
  user([Browser / MLflow client]) -- "HTTP + login :5000" --> mlflow
  subgraph frontend
    mlflow[MLflow tracking server<br/>uid 10001, read-only]
  end
  subgraph backend [backend: internal, no published ports]
    postgres[(PostgreSQL 18<br/>runs, models, users)]
    storage[(RustFS<br/>S3 bucket: artifacts)]
    bucket[create-bucket<br/>one-shot]
  end
  mlflow --> postgres
  mlflow -- "S3 (proxied artifacts)" --> storage
  bucket --> storage
```

## Setup

Requirements: Docker Engine with the Compose plugin.

```bash
git clone https://github.com/Mcamin/mlflow-selfhosted.git && cd mlflow-selfhosted
cp .env.example .env && chmod 600 .env
```

Fill in every empty value in `.env`. Compose refuses to start while one is missing. Random values:

```bash
openssl rand -hex 32   # MLFLOW_FLASK_SERVER_SECRET_KEY
openssl rand -hex 16   # MLFLOW_ADMIN_PASSWORD (12+ characters, not a well-known one)
openssl rand -hex 24   # POSTGRES_PASSWORD, S3_SECRET_KEY
openssl rand -hex 10   # S3_ACCESS_KEY
```

Use hex or letters and digits for `POSTGRES_PASSWORD`: it ends up inside the database URL.

```bash
docker compose up -d       # pulls madevhq/mlflow; use --build to build ./mlflow yourself instead
docker compose ps          # mlflow "healthy", create-bucket "exited (0)"
```

`MLFLOW_IMAGE` / `MLFLOW_IMAGE_TAG` in `.env` choose the image (e.g. `ghcr.io/mcamin/mlflow`, or a dated tag).

Open http://127.0.0.1:5000 and log in as `admin` with `MLFLOW_ADMIN_PASSWORD`.

## Using it from your code

```bash
export MLFLOW_TRACKING_URI=http://127.0.0.1:5000
export MLFLOW_TRACKING_USERNAME=admin
export MLFLOW_TRACKING_PASSWORD='<password>'
```

```python
import mlflow

mlflow.set_experiment("demo")
with mlflow.start_run():
    mlflow.log_param("alpha", 0.42)
    mlflow.log_metric("rmse", 0.123)
    mlflow.log_artifact("model.pkl")   # stored in RustFS, uploaded through MLflow
```

No S3 credentials or endpoint are needed on the client: artifacts go through the tracking server.

## Users and permissions

- The admin creates users on the page `http://127.0.0.1:5000/signup` or with the
  [auth REST API](https://mlflow.org/docs/latest/self-hosting/security/basic-http-auth/) (`users/create`), and grants
  permissions through the same API or the admin UI (RBAC, MLflow 3.13+).
- `MLFLOW_DEFAULT_PERMISSION` sets what a logged-in user may do with experiments and models nobody granted them:
  `READ` (default), `EDIT`, `MANAGE` or `NO_PERMISSIONS`.
- `MLFLOW_ADMIN_PASSWORD` is only used to create the admin on the very first start. Change it later with the
  `users/update-password` API; the value in `.env` is then ignored.

## Remote access

The default binding (`127.0.0.1`) only allows access from the Docker host. For other machines:

1. Put a reverse proxy with TLS in front (Caddy, Traefik, nginx). Basic auth sends the password with every request,
   so don't expose plain HTTP beyond a trusted network.
2. Tell MLflow the hostname, otherwise it answers `403 Invalid Host header` (its DNS-rebinding protection):

   ```dotenv
   MLFLOW_ALLOWED_HOSTS=mlflow.example.com
   MLFLOW_CORS_ALLOWED_ORIGINS=https://mlflow.example.com
   ```

   The second line lets the browser UI save changes when it is opened under that hostname.
3. If the proxy runs on another machine, set `MLFLOW_BIND_ADDRESS` to an address it can reach (or `0.0.0.0`).

Private IP addresses and `localhost` are always accepted as Host.

## RustFS console (optional)

```bash
docker compose -f docker-compose.yml -f docker-compose.console.yml up -d
```

The console is at http://127.0.0.1:9001/rustfs/console/ (port: `RUSTFS_CONSOLE_PORT`). Log in with
`S3_ACCESS_KEY` / `S3_SECRET_KEY`.

## Configuration reference

| Variable | Default | Purpose |
| --- | --- | --- |
| `MLFLOW_IMAGE` / `MLFLOW_IMAGE_TAG` | `madevhq/mlflow` / `3.18.2` | Image to run (or to tag a local `--build`) |
| `MLFLOW_ADMIN_USERNAME` | `admin` | Admin user created on the first start |
| `MLFLOW_ADMIN_PASSWORD` | required | Its initial password (12+ characters) |
| `MLFLOW_FLASK_SERVER_SECRET_KEY` | required | CSRF secret for the login, 32+ characters |
| `MLFLOW_DEFAULT_PERMISSION` | `READ` | Permission without an explicit grant |
| `MLFLOW_BIND_ADDRESS` / `MLFLOW_PORT` | `127.0.0.1` / `5000` | Where MLflow is published |
| `MLFLOW_ALLOWED_HOSTS` | empty | Extra hostnames accepted in the Host header |
| `MLFLOW_CORS_ALLOWED_ORIGINS` | empty | Browser origins allowed to make changes |
| `POSTGRES_DB` / `POSTGRES_USER` | `mlflow` | Database name and user |
| `POSTGRES_PASSWORD` | required | Database password |
| `S3_ACCESS_KEY` / `S3_SECRET_KEY` | required | RustFS root keys, also used by MLflow |
| `S3_BUCKET` / `S3_REGION` | `mlflow` / `us-east-1` | Artifact bucket |

### The image on its own

The image also works without this compose file, e.g. with SQLite and local artifacts in a volume:

```bash
docker run -d -p 127.0.0.1:5000:5000 -v mlflow-data:/mlflow \
  -e MLFLOW_FLASK_SERVER_SECRET_KEY="$(openssl rand -hex 32)" \
  -e MLFLOW_AUTH_ADMIN_PASSWORD='<12+ character password>' \
  madevhq/mlflow:3.18.2
```

It runs as uid/gid `10001` (numeric `USER`, so Kubernetes `runAsNonRoot` works). A bind mount on `/mlflow` must be
writable by that uid.

| Variable (image) | Default | Purpose |
| --- | --- | --- |
| `MLFLOW_BACKEND_STORE_URI` | `sqlite:////mlflow/mlflow.db` | Tracking database |
| `MLFLOW_ARTIFACTS_DESTINATION` | `/mlflow/artifacts` | Artifact location (path or `s3://bucket`) |
| `MLFLOW_AUTH` | `on` | `off` disables the login (the server then warns at every start) |
| `MLFLOW_AUTH_DATABASE_URI` | the tracking database | Where users and permissions are stored |
| `MLFLOW_AUTH_CONFIG_PATH` | generated | Your own `basic_auth.ini` instead of the generated one |

Every secret (`MLFLOW_BACKEND_STORE_URI`, `MLFLOW_FLASK_SERVER_SECRET_KEY`, `MLFLOW_AUTH_ADMIN_PASSWORD`,
`MLFLOW_AUTH_DATABASE_URI`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`) can also be read from a file:
set `<NAME>_FILE` instead (Docker / Swarm secrets). Secrets reach MLflow through the environment only, never the
command line. Arguments starting with `-` are passed to `mlflow server`; any other command runs instead of the server.

## Upgrading MLflow

Your deployment:

1. Back up first (next section).
2. Set the new `MLFLOW_IMAGE_TAG` in `.env`, then stop the server, migrate the database and start again:

   ```bash
   docker compose pull mlflow
   docker compose stop mlflow
   docker compose run --rm --no-deps mlflow sh -c 'mlflow db upgrade "$MLFLOW_BACKEND_STORE_URI"'
   docker compose up -d
   ```

This repository: Dependabot opens a pull request when MLflow publishes a new `-full` image (tag + digest in the
`FROM` line of `mlflow/Dockerfile`), and for new PostgreSQL / RustFS images and action versions. CI builds and tests
every pull request; merging to `master` publishes the image. With a new MLflow version, also update
`MLFLOW_IMAGE_TAG` in `docker-compose.yml` and `.env.example` (the build job warns while they differ).

## Upgrading PostgreSQL

Minor and patch updates (e.g. 18.6 → 18.7) only need a new image: `docker compose pull postgres && docker compose up -d`.
A new **major** version can't read the old data directory. Dump the database first, start the new major on an empty
volume, then restore the dump (see Backup). Dependabot doesn't propose PostgreSQL major updates for this reason.

## Backup

- Database: `docker compose exec -T postgres pg_dump -U mlflow -Fc mlflow > mlflow-$(date +%F).dump`
- Artifacts: the `rustfs_data` volume (stop `storage` for a consistent copy), or sync the bucket with any S3 tool.

## Migrating from the old version of this repo

The old version used MySQL, MinIO, a root image without login, and Windows bind-mount paths. There is no automatic
migration: start fresh, or move experiments and models with the old stack still running, e.g. with
[mlflow-export-import](https://github.com/mlflow/mlflow-export-import).

## License

MIT
