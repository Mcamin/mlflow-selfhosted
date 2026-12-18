#!/usr/bin/env bash
# ok/ko always return 0, so `test && ok || ko` is safe in this file.
# shellcheck disable=SC2015
# Smoke test of the MLflow image on its own: non-root, fail-closed login, Postgres backend, client round trip.
#
#   tests/smoke.sh <image-ref>
#
# Needs Docker. Creates a throwaway network, a Postgres container and random secrets, removes all of it at the end.
# Exit 0 = every check passed.
set -uo pipefail

IMG=${1:?usage: tests/smoke.sh <image-ref>}
PG_IMAGE=${PG_IMAGE:-postgres:18.6-alpine@sha256:9ba53c7d41ea093baf5c1ba635ba5434c4f979880527d49bb7d9237d3193085b}
P=mlflowsmoke$$
NET=${P}-net
S=$(mktemp -d)
pass=0
fail=0
ok() { echo "PASS  $*"; pass=$((pass + 1)); }
ko() { echo "FAIL  $*"; fail=$((fail + 1)); }

cleanup() {
  docker rm -f "${P}-pg" "${P}-srv" "${P}-t4" "${P}-off" >/dev/null 2>&1
  docker network rm "$NET" >/dev/null 2>&1
  docker volume rm "${P}-pgdata" "${P}-data" >/dev/null 2>&1
  rm -rf "$S"
}
trap cleanup EXIT

rnd() { python3 -c 'import secrets; print(secrets.token_hex(16))'; }
rnd >"$S/pgpw"
python3 -c 'import secrets; print(secrets.token_hex(32))' >"$S/key"
rnd >"$S/adminpw"
printf 'postgresql://mlflow:%s@%s-pg:5432/mlflow' "$(cat "$S/pgpw")" "$P" >"$S/dburi"
# Readable by uid 10001 inside the container; the folder is a throwaway mktemp dir.
chmod 755 "$S"
chmod 644 "$S"/*

docker network create "$NET" >/dev/null
docker volume create "${P}-pgdata" >/dev/null
docker volume create "${P}-data" >/dev/null
docker run -d --name "${P}-pg" --network "$NET" -e POSTGRES_USER=mlflow -e POSTGRES_DB=mlflow \
  -e POSTGRES_PASSWORD_FILE=/run/s/pgpw -v "$S/pgpw:/run/s/pgpw:ro" -v "${P}-pgdata:/var/lib/postgresql" \
  "$PG_IMAGE" >/dev/null
for _ in $(seq 1 30); do docker exec "${P}-pg" pg_isready -U mlflow -d mlflow >/dev/null 2>&1 && break; sleep 1; done

run1() { docker run --rm --network "$NET" "$@" 2>&1; }

echo "== user"
u=$(run1 --entrypoint id "$IMG" -u)
[ "$u" = 10001 ] && ok "runs as uid 10001" || ko "uid=$u"

echo "== Python packages"
# The Dockerfile overrides azureml-core's pyOpenSSL<=26.0.0 pin (cryptography 50+). Nothing else may conflict.
out=$(run1 --entrypoint python "$IMG" -m pip check)
rest=$(echo "$out" | grep -v -E '^No broken requirements found|^azureml-core [^ ]+ has requirement pyopenssl[^ ]*, but you have pyopenssl [0-9.]+\.$')
[ -z "$rest" ] && ok "pip check: only the known azureml-core pin" || ko "pip check: $rest"
# The one azureml-core code path that uses pyOpenSSL: service-principal certificates (thumbprint, invalid PEM).
out=$(run1 --entrypoint python "$IMG" -c '
import datetime, os, tempfile
import cryptography
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID
from azureml._vendor.azure_cli_core.auth.identity import ServicePrincipalAuth
from azureml._vendor.azure_cli_core.auth.msal_authentication import _CERTIFICATE, _CLIENT_ID, _TENANT
from azureml.exceptions import AzureMLException
assert int(cryptography.__version__.split(".")[0]) >= 50, cryptography.__version__
key = ec.generate_private_key(ec.SECP256R1())
name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "smoke")])
now = datetime.datetime.now(datetime.timezone.utc)
cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
        .serial_number(x509.random_serial_number()).not_valid_before(now)
        .not_valid_after(now + datetime.timedelta(days=1)).sign(key, hashes.SHA256()))
d = tempfile.mkdtemp()
good, bad = os.path.join(d, "good.pem"), os.path.join(d, "bad.pem")
with open(good, "wb") as f:
    f.write(cert.public_bytes(serialization.Encoding.PEM) + key.private_bytes(
        serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
with open(bad, "w") as f:
    f.write("not a certificate")
entry = {_TENANT: "tenant", _CLIENT_ID: "client"}
sp = ServicePrincipalAuth(dict(entry, **{_CERTIFICATE: good}))
assert sp.thumbprint == cert.fingerprint(hashes.SHA1()).hex().upper(), sp.thumbprint
try:
    ServicePrincipalAuth(dict(entry, **{_CERTIFICATE: bad}))
    raise SystemExit("invalid PEM accepted")
except AzureMLException:
    pass
print("RESULT ok", cryptography.__version__)
')
echo "$out" | grep -q "^RESULT ok" && ok "cryptography 50+, azureml-core certificates work (${out##* })" \
  || { ko "cryptography/azureml-core"; echo "$out" | tail -5; }

echo "== fail-closed start"
out=$(run1 -e MLFLOW_AUTH_ADMIN_PASSWORD="$(cat "$S/adminpw")" "$IMG")
rc=$?
[ $rc -eq 64 ] && echo "$out" | grep -q "MLFLOW_FLASK_SERVER_SECRET_KEY is required" \
  && ok "no secret key -> refuses to start" || ko "without a secret key: rc=$rc"
for w in password1234 changeme12345 short; do
  run1 -e MLFLOW_FLASK_SERVER_SECRET_KEY="$(cat "$S/key")" -e MLFLOW_AUTH_ADMIN_PASSWORD="$w" "$IMG" >/dev/null
  [ $? -eq 64 ] && ok "admin password '$w' refused" || ko "admin password '$w' accepted"
done
out=$(timeout 120 docker run --rm --name "${P}-t4" --network "$NET" -e MLFLOW_FLASK_SERVER_SECRET_KEY="$(cat "$S/key")" "$IMG" 2>&1)
rc=$?
[ $rc -ne 0 ] && echo "$out" | grep -qi "admin" && ok "first start without admin password fails (MLflow)" || ko "first start without admin password: rc=$rc"

echo "== server: Postgres, *_FILE secrets, read-only, no capabilities"
start_server() {
  docker run -d --name "${P}-srv" --network "$NET" --read-only --tmpfs /tmp:rw,noexec,nosuid,size=64m \
    --cap-drop ALL --security-opt no-new-privileges:true --init \
    -v "$S:/run/secrets:ro" -v "${P}-data:/mlflow" \
    -e MLFLOW_BACKEND_STORE_URI_FILE=/run/secrets/dburi \
    -e MLFLOW_FLASK_SERVER_SECRET_KEY_FILE=/run/secrets/key \
    -e MLFLOW_SERVER_ALLOWED_HOSTS="${P}-srv:5000,${P}-srv" \
    "$@" "$IMG" >/dev/null
  st=""
  for _ in $(seq 1 60); do
    st=$(docker inspect -f '{{.State.Health.Status}}' "${P}-srv" 2>/dev/null)
    [ "$st" = healthy ] && return 0
    [ "$(docker inspect -f '{{.State.Running}}' "${P}-srv")" = false ] && break
    sleep 3
  done
  docker logs "${P}-srv" 2>&1 | tail -30
  return 1
}
start_server -e MLFLOW_AUTH_ADMIN_PASSWORD_FILE=/run/secrets/adminpw && ok "server healthy" || ko "server not healthy"

TOP=$(docker top "${P}-srv" -eo pid,uid,args) || TOP=""
nproc=$(printf '%s\n' "$TOP" | awk 'NR>1' | wc -l)
if [ "$nproc" -gt 0 ] && ! printf '%s\n' "$TOP" | awk 'NR>1{print $2}' | grep -qx 0; then
  ok "no process runs as root ($nproc processes)"
else
  ko "root process, or no process list"
fi
if [ "$nproc" -gt 0 ] && ! printf '%s\n' "$TOP" | grep -q -e "postgresql://" -e "$(cat "$S/pgpw")" -e "$(cat "$S/adminpw")" -e "$(cat "$S/key")"; then
  ok "no secret on any command line"
else
  ko "secret visible in the process list"
fi

URL="http://${P}-srv:5000"
code() { # path [user:password] [host header]
  docker run --rm --network "$NET" --entrypoint python "$IMG" -c '
import base64, sys, urllib.error, urllib.request
r = urllib.request.Request(sys.argv[1])
if sys.argv[2]:
    r.add_header("Authorization", "Basic " + base64.b64encode(sys.argv[2].encode()).decode())
if sys.argv[3]:
    r.add_header("Host", sys.argv[3])
try:
    print(urllib.request.urlopen(r, timeout=10).status)
except urllib.error.HTTPError as e:
    print(e.code)' "$URL$1" "${2:-}" "${3:-}" 2>&1
}
ADMIN="admin:$(cat "$S/adminpw")"
API='/api/2.0/mlflow/experiments/search?max_results=5'

echo "== login"
c=$(code /health); [ "$c" = 200 ] && ok "/health without login -> 200" || ko "/health -> $c"
c=$(code /); [ "$c" = 401 ] && ok "UI without login -> 401" || ko "UI -> $c"
c=$(code "$API"); [ "$c" = 401 ] && ok "API without login -> 401" || ko "API -> $c"
c=$(code "$API" "admin:wrong-password-123"); [ "$c" = 401 ] && ok "wrong password -> 401" || ko "wrong password -> $c"
c=$(code "$API" "$ADMIN"); [ "$c" = 200 ] && ok "admin login -> 200" || ko "admin login -> $c"
c=$(code "/ajax-api/2.0/mlflow/artifacts/list?run_id=x"); [ "$c" = 401 ] && ok "artifacts without login -> 401" || ko "artifacts -> $c"
c=$(code "$API" "$ADMIN" evil.example.com); [ "$c" = 403 ] && ok "foreign Host header -> 403" || ko "foreign Host -> $c"

echo "== client round trip"
out=$(docker run --rm --network "$NET" -e MLFLOW_TRACKING_URI="$URL" -e MLFLOW_TRACKING_USERNAME=admin \
  -e MLFLOW_TRACKING_PASSWORD="$(cat "$S/adminpw")" -e HOME=/tmp --entrypoint python "$IMG" -c '
import os, tempfile
import mlflow
mlflow.set_experiment("smoke")
with mlflow.start_run() as r:
    mlflow.log_param("alpha", 0.42)
    mlflow.log_metric("rmse", 0.123)
    p = os.path.join(tempfile.mkdtemp(), "hello.txt")
    open(p, "w").write("artifact-ok")
    mlflow.log_artifact(p)
run = mlflow.get_run(r.info.run_id)
d = mlflow.artifacts.download_artifacts(run_id=r.info.run_id, artifact_path="hello.txt", dst_path=tempfile.mkdtemp())
print("RESULT", run.data.params["alpha"], run.data.metrics["rmse"], open(d).read())
' 2>&1)
echo "$out" | grep -q "^RESULT 0.42 0.123 artifact-ok" && ok "run, metric and artifact logged and read back" || { ko "client round trip"; echo "$out" | tail -10; }

echo "== restart without the admin password (admin exists)"
docker rm -f "${P}-srv" >/dev/null
start_server && c=$(code "$API" "$ADMIN") || c=down
[ "$c" = 200 ] && ok "login works after restart" || ko "after restart -> $c"

echo "== other modes"
out=$(timeout 30 docker run --rm --name "${P}-off" --network "$NET" -e MLFLOW_AUTH=off "$IMG" 2>&1 | head -3)
docker rm -f "${P}-off" >/dev/null 2>&1
echo "$out" | grep -q "login is OFF" && ok "MLFLOW_AUTH=off prints a warning" || ko "auth off: $out"
v=$(run1 "$IMG" mlflow --version)
echo "$v" | grep -q "mlflow, version" && ok "other commands pass through ($v)" || ko "passthrough: $v"

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
