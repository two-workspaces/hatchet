#!/bin/sh
# Railway entrypoint for Hatchet. HATCHET_SERVICE=dashboard runs the API and the web UI on
# port 80 (the public domain); HATCHET_SERVICE=engine runs the gRPC engine on 7070 (the TCP
# proxy) with its health server on 8733.
#
# Both roles: wait for Postgres, take the encryption keysets and cookie secrets from a
# small table in it (generated once by whichever service gets there first, so both always
# share them), and run the migrations (hatchet-migrate holds a Postgres lock, so the two
# never run them at once). The dashboard also creates the first admin and tenant from
# variables on a fresh database. Any problem shows a notice page instead of a crash loop.
set -u
cd /hatchet
ROLE="${HATCHET_SERVICE:-dashboard}"
case "$ROLE" in
  dashboard) PORT=80 ;;
  engine) PORT="${SERVER_HEALTHCHECK_PORT:-8733}" ;;
  *) ROLE=dashboard PORT=80 ;;
esac

notice() {
  echo "railway: Hatchet ($ROLE) did not start: $1" >&2
  mkdir -p /tmp/notice
  msg="$(printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g')"
  cat > /tmp/notice/index.html <<HTML
<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Hatchet needs one fix</title>
<body style="font:16px/1.5 system-ui,sans-serif;max-width:40rem;margin:4rem auto;padding:0 1rem;color:#222">
<h1 style="font-size:1.4rem">Hatchet did not start</h1>
<p>$msg</p>
<p>Fix it in the Railway dashboard: open the Hatchet $ROLE service, then Variables. The
service redeploys after you save, and this page goes away once Hatchet starts.</p></body>
HTML
  # Every path answers with this page, so Railway's healthcheck passes and the service
  # stays up showing it rather than restarting over and over.
  exec /hatchet/hatchet-staticfileserver -port "$PORT" -static-asset-dir /tmp/notice
}

[ -n "${DATABASE_URL:-}" ] || notice "DATABASE_URL is empty. It should point at the Postgres service."

export PGOPTIONS="-c client_min_messages=warning"
q() { psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -qAtX "$@"; }

# Postgres may still be starting (a fresh deploy starts every service at once). Wait for
# it, but stop at errors that waiting can't fix.
n=0
until err="$(q -c 'select 1' 2>&1 >/dev/null)"; do
  case "$err" in
    *"password authentication failed"*|*"does not exist"*|*"no pg_hba.conf entry"*|*"invalid "*)
      notice "Postgres refused the connection: $(printf '%s' "$err" | head -c 300). Check DATABASE_URL." ;;
  esac
  n=$((n + 1))
  [ $((n % 6)) -eq 1 ] && echo "railway: waiting for Postgres: $(printf '%s' "$err" | head -c 200)"
  sleep 5
done

# --- generated secrets, shared by both services through Postgres ---------------------
q -c 'create table if not exists railway_hatchet_secrets (name text primary key, value text not null, created_at timestamptz not null default now())' \
  || notice "Could not create the secrets table in Postgres; the deploy logs show why."
if [ "$(q -c "select count(*) from railway_hatchet_secrets where name in ('master_keyset','jwt_private_keyset','jwt_public_keyset','cookie_secrets')")" != 4 ]; then
  echo "railway: generating Hatchet's encryption keysets and cookie secrets"
  kd="$(mktemp -d)"
  /hatchet/hatchet-admin keyset create-local-keys --key-dir "$kd" >/dev/null \
    || notice "Generating the encryption keysets failed; the deploy logs show why."
  rnd() { head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32; }
  # ON CONFLICT DO NOTHING: if the other service wrote them a moment earlier, theirs win
  # and both read the same values back below.
  q -v master="$(cat "$kd/master.key")" -v priv="$(cat "$kd/private_ec256.key")" \
    -v pub="$(cat "$kd/public_ec256.key")" -v cookie="$(rnd) $(rnd)" <<'SQL' \
    || notice "Could not save the generated secrets in Postgres; the deploy logs show why."
insert into railway_hatchet_secrets (name, value) values
  ('master_keyset', :'master'), ('jwt_private_keyset', :'priv'),
  ('jwt_public_keyset', :'pub'), ('cookie_secrets', :'cookie')
on conflict (name) do nothing;
SQL
  rm -rf "$kd"
fi
get() { q -c "select value from railway_hatchet_secrets where name = '$1'"; }
# A value set as a Railway variable wins over the stored one.
: "${SERVER_ENCRYPTION_MASTER_KEYSET:=$(get master_keyset)}"
: "${SERVER_ENCRYPTION_JWT_PRIVATE_KEYSET:=$(get jwt_private_keyset)}"
: "${SERVER_ENCRYPTION_JWT_PUBLIC_KEYSET:=$(get jwt_public_keyset)}"
: "${SERVER_AUTH_COOKIE_SECRETS:=$(get cookie_secrets)}"
export SERVER_ENCRYPTION_MASTER_KEYSET SERVER_ENCRYPTION_JWT_PRIVATE_KEYSET \
  SERVER_ENCRYPTION_JWT_PUBLIC_KEYSET SERVER_AUTH_COOKIE_SECRETS

# --- settings shared by both roles ------------------------------------------------------
case "${SERVER_URL:-}" in
  https://?*|http://?*) SERVER_URL="${SERVER_URL%/}" ;;
  *) notice "SERVER_URL must be the address people open the Hatchet dashboard at, starting with https://. It is \"${SERVER_URL:-}\". If the dashboard service has no public domain, generate one under Settings > Networking." ;;
esac
host="${SERVER_URL#*://}"; host="${host%%/*}"
export SERVER_URL
export SERVER_AUTH_COOKIE_DOMAIN="${SERVER_AUTH_COOKIE_DOMAIN:-${host%%:*}}"
export SERVER_AUTH_COOKIE_INSECURE="${SERVER_AUTH_COOKIE_INSECURE:-false}"
export SERVER_AUTH_BASIC_AUTH_ENABLED="${SERVER_AUTH_BASIC_AUTH_ENABLED:-true}"
export SERVER_ALLOW_SIGNUP="${SERVER_ALLOW_SIGNUP:-false}"
export SERVER_MSGQUEUE_KIND="${SERVER_MSGQUEUE_KIND:-postgres}"
export SERVER_GRPC_PORT="${SERVER_GRPC_PORT:-7070}"
export SERVER_GRPC_BIND_ADDRESS="${SERVER_GRPC_BIND_ADDRESS:-[::]}"
export SERVER_GRPC_INSECURE="${SERVER_GRPC_INSECURE:-true}"
export SERVER_PORT=8080
export SERVER_LOGGER_FORMAT="${SERVER_LOGGER_FORMAT:-console}" DATABASE_LOGGER_FORMAT="${DATABASE_LOGGER_FORMAT:-console}"
export DATABASE_LOGGER_LEVEL="${DATABASE_LOGGER_LEVEL:-warn}"
if [ -z "${SERVER_GRPC_BROADCAST_ADDRESS:-}" ] || [ "${SERVER_GRPC_BROADCAST_ADDRESS#:}" != "$SERVER_GRPC_BROADCAST_ADDRESS" ]; then
  # No TCP proxy on the engine: workers outside Railway can't reach it, but workers in the
  # same project can over the private network.
  echo "railway: the engine has no TCP proxy; only workers inside this Railway project can connect" >&2
  export SERVER_GRPC_BROADCAST_ADDRESS="${ENGINE_PRIVATE_ADDRESS:-localhost:7070}"
fi

# --- migrations ---------------------------------------------------------------------------
echo "railway: running Hatchet's database migrations"
/hatchet/hatchet-migrate 2>/tmp/migrate.log || {
  tail -n 40 /tmp/migrate.log >&2
  notice "Hatchet's database migration failed; the deploy logs show why. Nothing else was started."
}

if [ "$ROLE" = engine ]; then
  echo "railway: starting the Hatchet engine (gRPC on $SERVER_GRPC_PORT, health on $PORT, workers use $SERVER_GRPC_BROADCAST_ADDRESS)"
  export SERVER_HEALTHCHECK_PORT="$PORT"
  exec /hatchet/hatchet-engine
fi

# --- dashboard: first admin and tenant on a fresh database ----------------------------------
# Hatchet's migrations create an internal tenant of their own, so "fresh" means no users.
users="$(q -c 'select count(*) from "User"')" || notice "Could not read the users table; the deploy logs show why."
if [ "$users" = 0 ]; then
  ADMIN_EMAIL="$(printf '%s' "${ADMIN_EMAIL:-}" | tr -d '[:space:]')"
  echo "$ADMIN_EMAIL" | grep -Eq '^[^@]+@[^@]+\.[^@]+$' \
    || notice "ADMIN_EMAIL must be an email address; it is \"$ADMIN_EMAIL\". The first admin signs in with it, and is created once it is fixed."
  pw="${ADMIN_PASSWORD:-}"
  if [ "${#pw}" -lt 8 ] || [ "${#pw}" -gt 64 ] || ! printf '%s' "$pw" | grep -q '[A-Z]' \
     || ! printf '%s' "$pw" | grep -q '[a-z]' || ! printf '%s' "$pw" | grep -q '[0-9]'; then
    notice "ADMIN_PASSWORD must be 8 to 64 characters with an uppercase letter, a lowercase letter and a number."
  fi
  echo "railway: fresh database, creating the admin $ADMIN_EMAIL and the first tenant"
  ADMIN_EMAIL="$ADMIN_EMAIL" ADMIN_PASSWORD="$pw" ADMIN_NAME="${ADMIN_NAME:-Admin}" \
    DEFAULT_TENANT_NAME="${TENANT_NAME:-Default}" DEFAULT_TENANT_SLUG=default \
    /hatchet/hatchet-admin seed 2>/tmp/seed.log || {
      tail -n 20 /tmp/seed.log >&2
      notice "Creating the first admin failed; the deploy logs show why."
    }
fi
# The seed values are only for the first boot; keep them out of the API's environment.
unset ADMIN_PASSWORD

echo "railway: starting the Hatchet API and dashboard on port 80 (sign-up ${SERVER_ALLOW_SIGNUP})"
exec /hatchet/entrypoint.sh
