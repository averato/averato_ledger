#!/bin/sh
# Wait for postgres, apply un-applied migrations (tracked in a
# schema_migrations ledger, each at most once), then run the release in the
# foreground.
set -eu
: "${DB_HOST:=postgres}" "${DB_NAME:?}" "${DB_USER:?}" "${DB_PASSWORD:?}" "${RELEASE:?}"
export PGPASSWORD="$DB_PASSWORD"
PSQL="psql -h $DB_HOST -U $DB_USER -d $DB_NAME"

echo "[entrypoint] waiting for postgres at $DB_HOST ..."
until pg_isready -h "$DB_HOST" -U "$DB_USER" -d "$DB_NAME" >/dev/null 2>&1; do sleep 1; done

# A service added after the postgres volume was created has no database yet
# (postgres-init.sql only runs on an empty volume): create it.
if [ "$(psql -h "$DB_HOST" -U "$DB_USER" -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname = '$DB_NAME'")" != "1" ]; then
    echo "[entrypoint] creating database $DB_NAME"
    psql -h "$DB_HOST" -U "$DB_USER" -d postgres -v ON_ERROR_STOP=1 -q -c "CREATE DATABASE \"$DB_NAME\""
fi

$PSQL -v ON_ERROR_STOP=1 -q -c \
  "CREATE TABLE IF NOT EXISTS schema_migrations (filename TEXT PRIMARY KEY, applied_at TIMESTAMPTZ NOT NULL DEFAULT now());"
echo "[entrypoint] applying migrations ..."
for f in /app/db/migrations/*.sql; do
    base=$(basename "$f")
    [ "$($PSQL -tAc "SELECT 1 FROM schema_migrations WHERE filename = '$base'")" = "1" ] && continue
    echo "  -> $base"
    $PSQL -v ON_ERROR_STOP=1 -q -f "$f"
    $PSQL -v ON_ERROR_STOP=1 -q -c "INSERT INTO schema_migrations (filename) VALUES ('$base');"
done
echo "[entrypoint] migrations up to date; starting $RELEASE"
exec "/app/rel/bin/$RELEASE" foreground
