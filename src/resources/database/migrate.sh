#!/bin/bash
# shellcheck shell=bash
#--------------------------------------
# Script Name:  migrate.sh
# Purpose:      Migrates the database volume from PostgreSQL ${PG_LEGACY_MAJOR} to ${PG_MAJOR} and offers rollback and cleanup.
#               Sourced by entrypoint.sh, which runs as root. Images before PostgreSQL 18 kept the cluster at the root of the
#               volume. PostgreSQL 18 images keep it in ${PG_MAJOR}/docker. The migration moves the old cluster into
#               ${PG_LEGACY_MAJOR}/docker, where it stays untouched for a rollback, and streams pg_dumpall into a new
#               cluster. The new cluster is built in ${PG_MAJOR}/docker.migrating and only renamed to ${PG_MAJOR}/docker
#               when everything succeeded, so an interrupted migration starts over on the next start.
#--------------------------------------

readonly PG_ROOT=/var/lib/postgresql
readonly PG_OLD_BIN="/usr/lib/postgresql/${PG_LEGACY_MAJOR}/bin"
readonly PG_NEW_BIN="/usr/lib/postgresql/${PG_MAJOR}/bin"
readonly PG_OLD_DATA="${PG_ROOT}/${PG_LEGACY_MAJOR}/docker"
readonly PG_NEW_DATA="${PG_ROOT}/${PG_MAJOR}/docker"
readonly PG_NEW_STAGING="${PG_NEW_DATA}.migrating"
readonly PG_OLD_STAGING_NAME=".pg${PG_LEGACY_MAJOR}-staging"
readonly PG_OLD_STAGING="${PG_ROOT}/${PG_OLD_STAGING_NAME}"
readonly PG_MIGRATION_LOGS="${PG_ROOT}/${PG_MAJOR}/migration-logs"
readonly PG_OLD_SOCKET=/tmp/pg-migrate-old
readonly PG_NEW_SOCKET=/tmp/pg-migrate-new
readonly PG_OLD_PORT=5433
readonly PG_NEW_PORT=5432

mig_log() {
  echo "[pg-migrate] $*"
}

mig_fail() {
  echo "[pg-migrate] ERROR: $*" >&2
  exit 1
}

# Runs a PostgreSQL command as the postgres user
as_postgres() {
  gosu postgres "$@"
}

# Prints the content of the PG_VERSION file of the old cluster, wherever the old cluster is at the moment
legacy_version() {
  local file
  for file in "${PG_ROOT}/PG_VERSION" "${PG_OLD_STAGING}/PG_VERSION" "${PG_OLD_DATA}/PG_VERSION"; do
    if [ -s "${file}" ]; then
      cat "${file}"
      return 0
    fi
  done
}

# Size in KiB of everything in the volume except the new cluster, which is the old cluster in any of its locations
legacy_size_kb() {
  find "${PG_ROOT}" -mindepth 1 -maxdepth 1 ! -name "${PG_MAJOR}" ! -name lost+found -exec du -sk {} + \
    | awk '{ sum += $1 } END { print sum + 0 }'
}

check_free_space() {
  local needed_kb free_kb
  needed_kb=$(( $(legacy_size_kb) * 11 / 10 ))
  free_kb="$(df -Pk "${PG_ROOT}" | awk 'NR == 2 { print $4 }')"
  mig_log "Old cluster needs about $(( needed_kb / 1024 )) MiB in the new version, $(( free_kb / 1024 )) MiB are free"
  if [ "${free_kb}" -lt "${needed_kb}" ]; then
    mig_fail "not enough free disk space for the migration. Free at least $(( (needed_kb - free_kb) / 1024 )) MiB more" \
      "on the disk that holds the Docker volumes, then start the container again. Nothing was changed."
  fi
}

# Moves the old cluster from the volume root into ${PG_LEGACY_MAJOR}/docker. Only renames, so it is fast and can be
# repeated after an interruption.
move_legacy_cluster_aside() {
  if [ ! -s "${PG_ROOT}/PG_VERSION" ] && [ ! -d "${PG_OLD_STAGING}" ]; then
    return 0
  fi
  if [ -e "${PG_OLD_DATA}" ]; then
    mig_fail "found a PostgreSQL cluster at the volume root and another one in ${PG_OLD_DATA}. Resolve this by hand."
  fi
  mig_log "Moving the PostgreSQL ${PG_LEGACY_MAJOR} cluster to ${PG_OLD_DATA}"
  mkdir -p "${PG_OLD_STAGING}"
  chown postgres:postgres "${PG_OLD_STAGING}"
  chmod 700 "${PG_OLD_STAGING}"
  find "${PG_ROOT}" -mindepth 1 -maxdepth 1 \
    ! -name "${PG_LEGACY_MAJOR}" ! -name "${PG_MAJOR}" ! -name lost+found ! -name "${PG_OLD_STAGING_NAME}" \
    -exec mv -t "${PG_OLD_STAGING}" -- {} +
  mkdir -p "${PG_ROOT}/${PG_LEGACY_MAJOR}"
  chown postgres:postgres "${PG_ROOT}/${PG_LEGACY_MAJOR}"
  mv "${PG_OLD_STAGING}" "${PG_OLD_DATA}"
}

start_server() {
  local bin="$1" data="$2" socket="$3" port="$4" log="$5"
  mkdir -p "${socket}"
  chown postgres:postgres "${socket}"
  as_postgres "${bin}/pg_ctl" -D "${data}" -l "${log}" -w -t 3600 \
    -o "-c listen_addresses='' -c unix_socket_directories=${socket} -p ${port}" start >/dev/null
}

stop_server() {
  local bin="$1" data="$2"
  if as_postgres "${bin}/pg_ctl" -D "${data}" status >/dev/null 2>&1; then
    as_postgres "${bin}/pg_ctl" -D "${data}" -w -t 3600 -m fast stop >/dev/null
  fi
}

# Runs a query with the client of the new version against the old (old) or the new (new) server
query() {
  local target="$1" db="$2" sql="$3" socket port
  if [ "${target}" = old ]; then
    socket="${PG_OLD_SOCKET}"
    port="${PG_OLD_PORT}"
  else
    socket="${PG_NEW_SOCKET}"
    port="${PG_NEW_PORT}"
  fi
  as_postgres "${PG_NEW_BIN}/psql" -X -A -t -v ON_ERROR_STOP=1 -h "${socket}" -p "${port}" -U postgres -d "${db}" -c "${sql}"
}

# Number of user tables in every database, one line per database
table_counts() {
  local target="$1" db
  for db in $(query "${target}" postgres "SELECT datname FROM pg_database WHERE datallowconn ORDER BY 1"); do
    echo "${db} $(query "${target}" "${db}" "SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE c.relkind IN ('r', 'p') AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg_toast%'")"
  done
}

cleanup_migration() {
  stop_server "${PG_OLD_BIN}" "${PG_OLD_DATA}" || true
  if [ -d "${PG_NEW_STAGING}" ]; then
    stop_server "${PG_NEW_BIN}" "${PG_NEW_STAGING}" || true
    rm -rf "${PG_NEW_STAGING}"
  fi
}

# Streams the old cluster into a new cluster. Runs in a subshell, so the trap stops both servers and removes the
# unfinished new cluster when anything fails.
migrate_legacy_cluster() (
  set -euo pipefail
  trap cleanup_migration EXIT

  local started="${SECONDS}" locale encoding collate ctype
  mkdir -p "${PG_ROOT}/${PG_MAJOR}" "${PG_MIGRATION_LOGS}"
  chown postgres:postgres "${PG_ROOT}/${PG_MAJOR}" "${PG_MIGRATION_LOGS}" "${PG_OLD_DATA}"
  chmod 700 "${PG_OLD_DATA}"

  mig_log "Starting PostgreSQL ${PG_LEGACY_MAJOR}"
  start_server "${PG_OLD_BIN}" "${PG_OLD_DATA}" "${PG_OLD_SOCKET}" "${PG_OLD_PORT}" "${PG_MIGRATION_LOGS}/postgresql-${PG_LEGACY_MAJOR}.log"
  locale="$(query old postgres \
    "SELECT pg_encoding_to_char(encoding), datcollate, datctype FROM pg_database WHERE datname = 'template1'")"
  IFS='|' read -r encoding collate ctype <<<"${locale}"

  mig_log "Creating the PostgreSQL ${PG_MAJOR} cluster (encoding ${encoding}, locale ${collate})"
  # --auth only silences the initdb warning, pg_hba.conf is replaced by the one of the old cluster below
  as_postgres "${PG_NEW_BIN}/initdb" -D "${PG_NEW_STAGING}" --username=postgres --auth=trust \
    --encoding="${encoding}" --lc-collate="${collate}" --lc-ctype="${ctype}" \
    >"${PG_MIGRATION_LOGS}/initdb.log"
  # Keep the access rules of the old cluster, admins may have changed them
  cp "${PG_OLD_DATA}/pg_hba.conf" "${PG_OLD_DATA}/pg_ident.conf" "${PG_NEW_STAGING}/"
  if ! grep -q "^listen_addresses" "${PG_NEW_STAGING}/postgresql.conf"; then
    echo "listen_addresses = '*'" >>"${PG_NEW_STAGING}/postgresql.conf"
  fi
  if grep -qv '^[[:space:]]*\(#\|$\)' "${PG_OLD_DATA}/postgresql.auto.conf" 2>/dev/null; then
    mig_log "WARNING: the old cluster has settings from ALTER SYSTEM in postgresql.auto.conf, they are not carried over:"
    grep -v '^[[:space:]]*\(#\|$\)' "${PG_OLD_DATA}/postgresql.auto.conf"
  fi

  mig_log "Starting PostgreSQL ${PG_MAJOR}"
  start_server "${PG_NEW_BIN}" "${PG_NEW_STAGING}" "${PG_NEW_SOCKET}" "${PG_NEW_PORT}" "${PG_MIGRATION_LOGS}/postgresql-${PG_MAJOR}.log"

  mig_log "Copying all databases, this can take a while"
  if ! as_postgres "${PG_NEW_BIN}/pg_dumpall" -h "${PG_OLD_SOCKET}" -p "${PG_OLD_PORT}" -U postgres \
    2>"${PG_MIGRATION_LOGS}/dump.log" \
    | as_postgres "${PG_NEW_BIN}/psql" -X -q -v ON_ERROR_STOP=0 -h "${PG_NEW_SOCKET}" -p "${PG_NEW_PORT}" -U postgres -d postgres \
      >/dev/null 2>"${PG_MIGRATION_LOGS}/restore.log"; then
    cat "${PG_MIGRATION_LOGS}/dump.log" >&2
    mig_fail "copying the databases failed, see ${PG_MIGRATION_LOGS} in the volume. The old cluster is untouched."
  fi
  # initdb already created the role postgres, every other error is a real one
  local restore_errors
  restore_errors="$(awk '/ERROR:/ && !/role "postgres" already exists/' "${PG_MIGRATION_LOGS}/restore.log")"
  if [ -n "${restore_errors}" ]; then
    head -20 <<<"${restore_errors}" >&2
    mig_fail "the restore into PostgreSQL ${PG_MAJOR} failed, see ${PG_MIGRATION_LOGS}/restore.log in the volume." \
      "The old cluster is untouched."
  fi

  mig_log "Checking databases and tables"
  if [ "$(table_counts old)" != "$(table_counts new)" ]; then
    echo "Old: $(table_counts old | tr '\n' ' ')" >&2
    echo "New: $(table_counts new | tr '\n' ' ')" >&2
    mig_fail "databases or tables differ between the old and the new cluster. The old cluster is untouched."
  fi
  if [ -n "$(query new postgres "SELECT rolname FROM pg_authid WHERE rolpassword LIKE 'md5%'")" ]; then
    mig_log "WARNING: these roles have MD5 passwords, which PostgreSQL ${PG_MAJOR} deprecates:" \
      "$(query new postgres "SELECT string_agg(rolname, ', ') FROM pg_authid WHERE rolpassword LIKE 'md5%'")"
  fi

  mig_log "Collecting planner statistics"
  as_postgres "${PG_NEW_BIN}/vacuumdb" -h "${PG_NEW_SOCKET}" -p "${PG_NEW_PORT}" -U postgres --all --analyze-only --quiet

  stop_server "${PG_NEW_BIN}" "${PG_NEW_STAGING}"
  stop_server "${PG_OLD_BIN}" "${PG_OLD_DATA}"
  mv "${PG_NEW_STAGING}" "${PG_NEW_DATA}"
  chmod 700 "${PG_NEW_DATA}"

  mig_log "Migration to PostgreSQL ${PG_MAJOR} finished in $(( SECONDS - started )) seconds."
  mig_log "The old cluster stays in ${PG_OLD_DATA}. Roll back with: docker compose down &&" \
    "docker compose run --rm database rollback-pg${PG_LEGACY_MAJOR}"
  mig_log "Once everything works, free its disk space with: docker compose run --rm database remove-pg${PG_LEGACY_MAJOR}"
)

# Called by entrypoint.sh before every start outside of DEV_MODE
migrate_if_needed() {
  if [ -s "${PG_ROOT}/data/PG_VERSION" ]; then
    mig_fail "found a database in ${PG_ROOT}/data. Since PostgreSQL ${PG_MAJOR} the volume is mounted at ${PG_ROOT}." \
      "Use the compose.yml of this release, it mounts the same volume at the new path and migrates it."
  fi
  if [ -s "${PG_NEW_DATA}/PG_VERSION" ]; then
    return 0
  fi
  local version
  version="$(legacy_version)"
  if [ -z "${version}" ]; then
    return 0
  fi
  if [ "${version}" != "${PG_LEGACY_MAJOR}" ]; then
    mig_fail "the volume holds a PostgreSQL ${version} cluster. This image migrates only from PostgreSQL ${PG_LEGACY_MAJOR}."
  fi

  mig_log "Found a PostgreSQL ${PG_LEGACY_MAJOR} cluster, migrating it to PostgreSQL ${PG_MAJOR}"
  rm -rf "${PG_NEW_STAGING}"
  check_free_space
  move_legacy_cluster_aside
  migrate_legacy_cluster
}

# docker compose run --rm database rollback-pg14
# Puts the old cluster back to the volume root, where images before PostgreSQL 18 expect it. The new cluster is
# renamed, not deleted.
rollback_to_legacy() {
  if [ ! -s "${PG_OLD_DATA}/PG_VERSION" ]; then
    mig_fail "there is no PostgreSQL ${PG_LEGACY_MAJOR} cluster in ${PG_OLD_DATA}, nothing to roll back to."
  fi
  if [ -s "${PG_ROOT}/PG_VERSION" ]; then
    mig_fail "there is already a cluster at the volume root, the rollback was done before."
  fi
  if [ -e "${PG_NEW_DATA}/postmaster.pid" ] && [ "${PG_ROLLBACK_FORCE:-false}" != "true" ]; then
    mig_fail "PostgreSQL ${PG_MAJOR} seems to be running. Stop it with 'docker compose down' first. If it is stopped" \
      "and crashed before, run the rollback with '-e PG_ROLLBACK_FORCE=true'."
  fi

  if [ -d "${PG_NEW_DATA}" ]; then
    local target="${PG_NEW_DATA}.rolled-back"
    if [ -e "${target}" ]; then
      target="${target}-$(date +%Y%m%d%H%M%S)"
    fi
    mv "${PG_NEW_DATA}" "${target}"
    mig_log "Moved the PostgreSQL ${PG_MAJOR} cluster to ${target}"
  fi
  rm -rf "${PG_NEW_STAGING}"
  find "${PG_OLD_DATA}" -mindepth 1 -maxdepth 1 -exec mv -t "${PG_ROOT}" -- {} +
  rmdir "${PG_OLD_DATA}"
  rmdir "${PG_ROOT}/${PG_LEGACY_MAJOR}" 2>/dev/null || true
  chown postgres:postgres "${PG_ROOT}"
  chmod 700 "${PG_ROOT}"

  mig_log "Rollback done, the PostgreSQL ${PG_LEGACY_MAJOR} cluster is back at the volume root."
  mig_log "Start it with the compose.yml of the previous release (volume mounted at ${PG_ROOT}/data) and its database image."
  mig_log "Data written since the migration is only in the renamed PostgreSQL ${PG_MAJOR} cluster."
}

# docker compose run --rm database remove-pg14
remove_legacy() {
  if [ ! -s "${PG_NEW_DATA}/PG_VERSION" ]; then
    mig_fail "there is no PostgreSQL ${PG_MAJOR} cluster in ${PG_NEW_DATA}, refusing to delete the old cluster."
  fi
  rm -rf "${PG_ROOT:?}/${PG_LEGACY_MAJOR}"
  rm -rf "${PG_NEW_DATA}".rolled-back*
  mig_log "Removed the PostgreSQL ${PG_LEGACY_MAJOR} cluster."
}
