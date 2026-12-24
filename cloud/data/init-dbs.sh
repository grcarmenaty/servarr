#!/usr/bin/env bash
# Create the role and database of each app that uses the shared Postgres, and
# load Guacamole's tables. bootstrap.sh runs this on every deploy: what exists
# is kept, and each password is set to the one in .env.
#
# New app: add its password to .env.example and bootstrap.sh and a line below.

cd "$(dirname "$0")" || exit 1
source ./guest-lib.sh

# Inside the container the superuser connects over the local socket.
sql() { docker compose exec -T db psql -v ON_ERROR_STOP=1 -qtA -U postgres "$@"; }

app_db() { # app_db <name> <key of the password in .env>
    local pw; pw="$(env_get "$2")"
    [[ -n "$pw" ]] || die "$2 is empty in .env"
    sql >/dev/null <<SQL
SELECT 'CREATE ROLE $1' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '$1') \gexec
ALTER ROLE $1 LOGIN PASSWORD '${pw//\'/\'\'}';
SELECT 'CREATE DATABASE $1 OWNER $1' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '$1') \gexec
REVOKE ALL ON DATABASE $1 FROM PUBLIC;
SQL
    log "Database $1 is ready"
}

app_db nextcloud POSTGRES_PASSWORD
app_db firefly   FIREFLY_DB_PASSWORD
app_db paperless PAPERLESS_DB_PASSWORD
app_db guacamole GUACAMOLE_DB_PASSWORD

if [[ -z "$(sql -d guacamole -c "SELECT to_regclass('guacamole_user')" </dev/null)" ]]; then
    log "Loading Guacamole's tables"
    # Through a file, so that a failed dump never loads half a schema.
    schema="$(mktemp)"
    docker compose run --rm --no-deps -T guacamole /opt/guacamole/bin/initdb.sh --postgresql </dev/null >"$schema"
    { echo 'SET ROLE guacamole;'; cat "$schema"; } | sql -d guacamole --single-transaction >/dev/null
    rm -f "$schema"
fi
