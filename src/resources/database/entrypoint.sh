#!/bin/bash
set -e

# shellcheck source=migrate.sh
. /usr/local/lib/aktin/migrate.sh

if [ "${DEV_MODE:-false}" = "true" ]; then
    # Outside of the volume at /var/lib/postgresql, so the test cluster stays inside the container
    export PGDATA=/var/lib/postgresql-test
    echo "PostgreSQL test mode: using separate cluster in ${PGDATA}"
else
    migrate_if_needed
fi

if [ -f "$PGDATA/PG_VERSION" ]; then
    for script in /updates/update[0-9]*.sql; do
        [ -f "$script" ] || continue
        echo "Running: $(basename "$script")"
        output="$(gosu postgres postgres --single -j i2b2 < "$script" 2>&1)"
        echo "$output"
        # postgres --single exits 0 even on SQL errors
        if grep -q "ERROR:" <<< "$output"; then
            echo "Update failed: $(basename "$script")" >&2
            exit 1
        fi
    done
fi

exec docker-entrypoint.sh "$@"
