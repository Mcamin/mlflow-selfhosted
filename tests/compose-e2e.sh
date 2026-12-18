#!/usr/bin/env bash
# ok/ko always return 0, so `test && ok || ko` is safe in this file.
# shellcheck disable=SC2015
# End-to-end test of docker-compose.yml with a given MLflow image: PostgreSQL + RustFS + bucket job + MLflow.
#
#   tests/compose-e2e.sh <image-ref>
#
# Run from anywhere; it uses the compose files of this repo. Random secrets, project "mlflowe2e",
# MLflow on 127.0.0.1:${E2E_PORT:-15000}, console on ${E2E_CONSOLE_PORT:-19001}. Removes everything at the end.
set -uo pipefail

IMG=${1:?usage: tests/compose-e2e.sh <image-ref>}
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
P=mlflowe2e
PORT=${E2E_PORT:-15000}
CPORT=${E2E_CONSOLE_PORT:-19001}
S=$(mktemp -d)
pass=0
fail=0
ok() { echo "PASS  $*"; pass=$((pass + 1)); }
ko() { echo "FAIL  $*"; fail=$((fail + 1)); }
cd "$REPO" || exit 2

DC() { docker compose -p "$P" --env-file "$S/env" "$@"; }
DCC() { DC -f docker-compose.yml -f docker-compose.console.yml "$@"; }
cleanup() {
  [ -f "$S/env" ] && DCC down -v --remove-orphans >/dev/null 2>&1
  docker image rm mlflow-e2e:test >/dev/null 2>&1
  rm -rf "$S"
}
trap cleanup EXIT

# The image under test, under a local name the compose file can use without pulling.
docker tag "$IMG" mlflow-e2e:test || exit 2

hex() { python3 -c "import secrets; print(secrets.token_hex($1))"; }
ADMINPW=$(hex 16)
{
  grep -v -E '^(MLFLOW_IMAGE|MLFLOW_IMAGE_TAG|MLFLOW_ADMIN_PASSWORD|MLFLOW_FLASK_SERVER_SECRET_KEY|POSTGRES_PASSWORD|S3_ACCESS_KEY|S3_SECRET_KEY|MLFLOW_PORT|RUSTFS_CONSOLE_PORT)=' .env.example
  echo "MLFLOW_IMAGE=mlflow-e2e"
  echo "MLFLOW_IMAGE_TAG=test"
  echo "MLFLOW_ADMIN_PASSWORD=$ADMINPW"
  echo "MLFLOW_FLASK_SERVER_SECRET_KEY=$(hex 32)"
  echo "POSTGRES_PASSWORD=$(hex 24)"
  echo "S3_ACCESS_KEY=$(hex 10)"
  echo "S3_SECRET_KEY=$(hex 24)"
  echo "MLFLOW_PORT=$PORT"
  echo "RUSTFS_CONSOLE_PORT=$CPORT"
} >"$S/env"
chmod 600 "$S/env"

wait_healthy() {
  for _ in $(seq 1 60); do
    [ "$(docker inspect -f '{{.State.Health.Status}}' "${P}-mlflow-1" 2>/dev/null)" = healthy ] && return 0
    sleep 3
  done
  return 1
}

echo "== config"
DC config -q && ok "compose config valid" || ko "compose config"
docker compose -p "$P" --env-file .env.example config -q >/dev/null 2>&1 && ko "unfilled .env.example accepted" \
  || ok "unfilled .env.example refused"

echo "== up"
if DC up -d --no-build >"$S/up.log" 2>&1; then ok "docker compose up -d"; else ko "up"; tail -20 "$S/up.log"; fi
wait_healthy && ok "mlflow healthy" || { ko "mlflow not healthy"; DC logs --tail 40; }
ex=$(docker inspect -f '{{.State.ExitCode}}' "${P}-create-bucket-1" 2>/dev/null)
DC logs create-bucket 2>&1 | grep -q "bucket 'mlflow' created" && [ "$ex" = 0 ] && ok "bucket job created the bucket" \
  || { ko "bucket job (exit $ex)"; DC logs create-bucket 2>&1 | tail -5; }

echo "== exposure"
pubs=$(docker ps --filter "label=com.docker.compose.project=$P" --format '{{.Names}} {{.Ports}}')
n=$(printf '%s\n' "$pubs" | grep -c -- '->' || true)
[ "$n" = 1 ] && printf '%s\n' "$pubs" | grep -q "${P}-mlflow-1 127.0.0.1:${PORT}->5000/tcp" \
  && ok "only MLflow is published, on 127.0.0.1" || { ko "published ports"; printf '%s\n' "$pubs"; }
[ "$(docker network inspect -f '{{.Internal}}' "${P}_backend")" = true ] && ok "backend network is internal" || ko "backend not internal"
for c in mlflow storage postgres; do
  docker top "${P}-$c-1" -eo pid,uid | awk 'NR>1{print $2}' | grep -qx 0 && ko "$c has a root process" || ok "$c: no root process"
done

echo "== login"
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
API="http://127.0.0.1:$PORT/api/2.0/mlflow/experiments/search?max_results=1"
c=$(code "http://127.0.0.1:$PORT/health"); [ "$c" = 200 ] && ok "/health -> 200" || ko "/health -> $c"
c=$(code "http://127.0.0.1:$PORT/"); [ "$c" = 401 ] && ok "UI without login -> 401" || ko "UI -> $c"
c=$(code "$API"); [ "$c" = 401 ] && ok "API without login -> 401" || ko "API -> $c"
c=$(code -u "admin:$ADMINPW" "$API"); [ "$c" = 200 ] && ok "API with login -> 200" || ko "API with login -> $c"

echo "== client: run + artifact into RustFS"
out=$(docker run --rm --network host -e MLFLOW_TRACKING_URI="http://127.0.0.1:$PORT" -e MLFLOW_TRACKING_USERNAME=admin \
  -e MLFLOW_TRACKING_PASSWORD="$ADMINPW" -e HOME=/tmp --entrypoint python mlflow-e2e:test -c '
import os, tempfile
import mlflow
mlflow.set_experiment("e2e")
with mlflow.start_run() as r:
    mlflow.log_param("alpha", 0.42)
    p = os.path.join(tempfile.mkdtemp(), "model.txt")
    open(p, "w").write("artifact-in-rustfs")
    mlflow.log_artifact(p)
d = mlflow.artifacts.download_artifacts(run_id=r.info.run_id, artifact_path="model.txt", dst_path=tempfile.mkdtemp())
print("RESULT", r.info.run_id, open(d).read())
' 2>&1)
rid=$(printf '%s\n' "$out" | awk '/^RESULT/{print $2}')
printf '%s\n' "$out" | grep -q "^RESULT .* artifact-in-rustfs" && ok "run + artifact logged and read back" || { ko "client"; printf '%s\n' "$out" | tail -8; }
(
  set -a
  # shellcheck source=/dev/null
  . "$S/env"
  set +a
  docker run --rm --network "${P}_backend" -e AWS_ACCESS_KEY_ID="$S3_ACCESS_KEY" -e AWS_SECRET_ACCESS_KEY="$S3_SECRET_KEY" \
    --entrypoint python mlflow-e2e:test -c '
import boto3
from botocore.config import Config
s3 = boto3.client("s3", endpoint_url="http://storage:9000", region_name="us-east-1", config=Config(s3={"addressing_style": "path"}))
print("\n".join(o["Key"] for o in s3.list_objects_v2(Bucket="mlflow").get("Contents", [])))'
) >"$S/objects" 2>&1
[ -n "$rid" ] && grep -q "$rid/artifacts/model.txt" "$S/objects" && ok "artifact object is in the RustFS bucket" || { ko "artifact not in bucket"; tail -5 "$S/objects"; }

echo "== restart keeps data and login"
DC down >/dev/null 2>&1
DC up -d --no-build >/dev/null 2>&1
wait_healthy || ko "not healthy after restart"
DC logs create-bucket 2>&1 | grep -q "already exists" && ok "bucket job is idempotent" || ko "bucket job second run"
v=$(curl -s -u "admin:$ADMINPW" "http://127.0.0.1:$PORT/api/2.0/mlflow/runs/get?run_id=$rid" \
  | python3 -c 'import json, sys; print(json.load(sys.stdin)["run"]["data"]["params"][0]["value"])' 2>/dev/null)
[ "$v" = 0.42 ] && ok "run survived the restart" || ko "run after restart: '$v'"

echo "== console override"
DCC up -d --no-build storage >/dev/null 2>&1
c=000
for _ in $(seq 1 20); do c=$(code "http://127.0.0.1:$CPORT/rustfs/console/"); [ "$c" = 200 ] && break; sleep 2; done
[ "$c" = 200 ] && ok "console on 127.0.0.1:$CPORT/rustfs/console/" || ko "console -> $c"
docker ps --filter "name=${P}-storage-1" --format '{{.Ports}}' | grep -q "127.0.0.1:${CPORT}->9001" \
  && ok "console bound to 127.0.0.1 only" || ko "console binding"

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
