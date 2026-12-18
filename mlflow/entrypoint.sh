#!/bin/sh
# mlflow-entrypoint: start the MLflow tracking server with the basic-auth login on by default.
#
#   (no arguments) or options only  -> mlflow server, with the options appended
#   anything else                   -> run that command instead (e.g. "mlflow db upgrade ...")
#
# Environment (each secret can also come from <NAME>_FILE, for Docker / Swarm secrets):
#   MLFLOW_BACKEND_STORE_URI        tracking database (default: SQLite in /mlflow/mlflow.db)
#   MLFLOW_ARTIFACTS_DESTINATION    where artifacts are stored (default: /mlflow/artifacts)
#   MLFLOW_AUTH                     on (default) | off
#   MLFLOW_FLASK_SERVER_SECRET_KEY  required with the login: random, 32+ characters (openssl rand -hex 32)
#   MLFLOW_AUTH_ADMIN_USERNAME      admin user created on the first start (default: admin)
#   MLFLOW_AUTH_ADMIN_PASSWORD      its password, 12+ characters; needed on the first start only
#   MLFLOW_AUTH_DATABASE_URI        user database (default: the tracking database; own tables)
#   MLFLOW_AUTH_DEFAULT_PERMISSION  what logged-in users may do without a grant:
#                                   READ (default) | EDIT | MANAGE | NO_PERMISSIONS
#   MLFLOW_AUTH_CONFIG_PATH         your own basic_auth.ini; replaces the generated one
#   MLFLOW_SERVER_ALLOWED_HOSTS     MLflow's DNS-rebinding guard: hostnames clients use (default: localhost + private IPs)
# Secrets are passed to MLflow through the environment, never on the command line (visible in ps).
set -eu

die() { echo "mlflow-entrypoint: ERROR: $*" >&2; exit 64; }
warn() { echo "mlflow-entrypoint: WARNING: $*" >&2; }

# file_env NAME: if NAME_FILE is set, read NAME from that file. Setting both is an error.
file_env() {
  _name=$1
  eval "_val=\${${_name}:-}"
  eval "_file=\${${_name}_FILE:-}"
  if [ -n "$_file" ]; then
    [ -z "$_val" ] || die "set either $_name or ${_name}_FILE, not both"
    [ -r "$_file" ] || die "${_name}_FILE is not a readable file"
    _val=$(cat "$_file")
    export "$_name=$_val"
  fi
  unset "${_name}_FILE" _val _file
}

case "${1:-}" in
  ""|-*) ;;            # server mode
  server) shift ;;     # "server" is accepted as an alias
  *) exec "$@" ;;      # any other command
esac

for n in MLFLOW_BACKEND_STORE_URI MLFLOW_FLASK_SERVER_SECRET_KEY MLFLOW_AUTH_ADMIN_PASSWORD \
         MLFLOW_AUTH_DATABASE_URI AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY; do
  file_env "$n"
done

: "${MLFLOW_BACKEND_STORE_URI:=sqlite:////mlflow/mlflow.db}"
: "${MLFLOW_ARTIFACTS_DESTINATION:=/mlflow/artifacts}"
export MLFLOW_BACKEND_STORE_URI MLFLOW_ARTIFACTS_DESTINATION
case "$MLFLOW_ARTIFACTS_DESTINATION" in
  /*) mkdir -p "$MLFLOW_ARTIFACTS_DESTINATION" || die "cannot create $MLFLOW_ARTIFACTS_DESTINATION" ;;
esac

case "$(printf '%s' "${MLFLOW_AUTH:-on}" | tr '[:upper:]' '[:lower:]')" in
  on|true|yes|1)
    secret=${MLFLOW_FLASK_SERVER_SECRET_KEY:-}
    [ -n "$secret" ] || die "MLFLOW_FLASK_SERVER_SECRET_KEY is required for the login (generate one: openssl rand -hex 32)"
    [ "${#secret}" -ge 32 ] || die "MLFLOW_FLASK_SERVER_SECRET_KEY must be at least 32 characters"
    unset secret

    if [ -n "${MLFLOW_AUTH_ADMIN_PASSWORD:-}" ]; then
      pw=$MLFLOW_AUTH_ADMIN_PASSWORD
      [ "${#pw}" -ge 12 ] || die "MLFLOW_AUTH_ADMIN_PASSWORD must be at least 12 characters"
      case "$(printf '%s' "$pw" | tr '[:upper:]' '[:lower:]')" in
        password*|admin*|changeme*|mlflow*|123456*|qwerty*|letmein*|your*password*|change*me*)
          die "MLFLOW_AUTH_ADMIN_PASSWORD is a placeholder or a well-known weak password; set a real one" ;;
      esac
      unset pw
    else
      echo "mlflow-entrypoint: MLFLOW_AUTH_ADMIN_PASSWORD not set: fine once the admin user exists; the first start needs it" >&2
    fi

    perm=${MLFLOW_AUTH_DEFAULT_PERMISSION:-READ}
    case "$perm" in
      READ|EDIT|MANAGE|NO_PERMISSIONS) ;;
      *) die "MLFLOW_AUTH_DEFAULT_PERMISSION must be READ, EDIT, MANAGE or NO_PERMISSIONS" ;;
    esac

    if [ -z "${MLFLOW_AUTH_CONFIG_PATH:-}" ]; then
      # Generated auth config. It can contain the database password, so it goes to a private
      # temp dir (works with a read-only root filesystem when /tmp is a tmpfs).
      cfgdir=$(mktemp -d "${TMPDIR:-/tmp}/mlflow-auth.XXXXXX") || die "cannot create a temp dir for the auth config"
      chmod 0700 "$cfgdir"
      auth_db=${MLFLOW_AUTH_DATABASE_URI:-$MLFLOW_BACKEND_STORE_URI}
      # configparser treats % as interpolation: URL-encoded passwords need %%.
      auth_db_ini=$(printf '%s' "$auth_db" | sed 's/%/%%/g')
      umask 077
      cat > "$cfgdir/basic_auth.ini" <<EOF
[mlflow]
default_permission = $perm
database_uri = $auth_db_ini
admin_username = ${MLFLOW_AUTH_ADMIN_USERNAME:-admin}
authorization_function = mlflow.server.auth:authenticate_request_basic_auth
grant_default_workspace_access = false
EOF
      umask 022
      export MLFLOW_AUTH_CONFIG_PATH="$cfgdir/basic_auth.ini"
      unset auth_db auth_db_ini cfgdir
    fi
    unset perm
    set -- --app-name basic-auth "$@"
    echo "mlflow-entrypoint: login ON (basic-auth)" >&2
    ;;
  off|false|no|0)
    warn "login is OFF (MLFLOW_AUTH=${MLFLOW_AUTH}): anyone who can reach port ${MLFLOW_PORT:-5000} can read, change and delete every experiment and model"
    ;;
  *) die "MLFLOW_AUTH must be on or off" ;;
esac

if [ -z "${MLFLOW_SERVER_ALLOWED_HOSTS:-}" ]; then
  echo "mlflow-entrypoint: MLFLOW_SERVER_ALLOWED_HOSTS not set: only localhost and private IP addresses are accepted" \
       "as Host; requests to a hostname get 403. Set it to the name(s) clients use, e.g. mlflow.example.com" >&2
fi

echo "mlflow-entrypoint: starting mlflow server as $(id -un) (uid $(id -u)) on ${MLFLOW_HOST:-0.0.0.0}:${MLFLOW_PORT:-5000}" >&2
exec mlflow server --host "${MLFLOW_HOST:-0.0.0.0}" --port "${MLFLOW_PORT:-5000}" "$@"
