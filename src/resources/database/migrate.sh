#!/bin/bash
# shellcheck shell=bash
#--------------------------------------
# Script Name:  migrate.sh
# Purpose:      Migrates the database volume from an older PostgreSQL major version to ${PG_MAJOR} and offers rollback
#               and cleanup. Sourced by entrypoint.sh, which runs as root. The image holds the server binaries of every
#               version in ${PG_LEGACY_MAJORS}; the version of the volume is read from its PG_VERSION file, so a volume
#               that skipped releases is migrated directly to ${PG_MAJOR}.
#               Images before PostgreSQL 18 keep the cluster at the root of the volume, images since PostgreSQL 18 keep
#               it in <major>/docker. The migration moves an old cluster from the volume root into <major>/docker, where
#               it stays untouched for a rollback, and streams pg_dumpall into a new cluster. The new cluster is built in
#               ${PG_MAJOR}/docker.migrating and only renamed to ${PG_MAJOR}/docker when everything succeeded, so an
#               interrupted migration starts over on the next start.
#--------------------------------------

readonly PG_ROOT=/var/lib/postgresql
# First major version whose images keep the cluster in <major>/docker instead of the volume root
readonly PG_VERSIONED_LAYOUT_SINCE=18
readonly PG_NEW_BIN="/usr/lib/postgresql/${PG_MAJOR}/bin"
readonly PG_NEW_DATA="${PG_ROOT}/${PG_MAJOR}/docker"
readonly PG_NEW_STAGING="${PG_NEW_DATA}.migrating"
readonly PG_OLD_STAGING_NAME=".pg-legacy-staging"
readonly PG_OLD_STAGING="${PG_ROOT}/${PG_OLD_STAGING_NAME}"
readonly PG_MIGRATION_LOGS="${PG_ROOT}/${PG_MAJOR}/migration-logs"
readonly PG_OLD_SOCKET=/tmp/pg-migrate-old
readonly PG_NEW_SOCKET=/tmp/pg-migrate-new
readonly PG_OLD_PORT=5433
readonly PG_NEW_PORT=5432
readonly PG_UPGRADE_SOCKET=/tmp/pg-upgrade

# Set by use_legacy_version once the version of the old cluster is known
PG_OLD_MAJOR=""
PG_OLD_BIN=""
PG_OLD_DATA=""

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

# Prints the major versions of the clusters in <major>/docker, newest first
versioned_clusters() {
  local file major
  for file in "${PG_ROOT}"/*/docker/PG_VERSION; do
    major="${file#"${PG_ROOT}/"}"
    major="${major%%/*}"
    if [[ "${major}" =~ ^[0-9]+$ ]] && [ -s "${file}" ]; then
      echo "${major}"
    fi
  done | sort -rn
}

# Prints the newest major version below ${PG_MAJOR} that has a cluster in <major>/docker
newest_older_versioned_cluster() {
  local major
  for major in $(versioned_clusters); do
    if [ "${major}" -lt "${PG_MAJOR}" ]; then
      echo "${major}"
      return 0
    fi
  done
}

# Finds the cluster the previous image ran: the cluster at the volume root (images before PostgreSQL 18), or else the
# newest cluster in <major>/docker below ${PG_MAJOR}. Sets PG_OLD_MAJOR and PG_OLD_DATA, both stay empty for a new volume.
find_legacy_cluster() {
  PG_OLD_MAJOR=""
  PG_OLD_DATA=""
  if [ -s "${PG_ROOT}/PG_VERSION" ]; then
    PG_OLD_MAJOR="$(tr -d '[:space:]' <"${PG_ROOT}/PG_VERSION")"
    PG_OLD_DATA="${PG_ROOT}"
  else
    PG_OLD_MAJOR="$(newest_older_versioned_cluster)"
    if [ -n "${PG_OLD_MAJOR}" ]; then
      PG_OLD_DATA="${PG_ROOT}/${PG_OLD_MAJOR}/docker"
    fi
  fi
}

# Fails if this image has no server binaries for the old cluster
require_legacy_binaries() {
  if [[ " ${PG_LEGACY_MAJORS} " != *" ${PG_OLD_MAJOR} "* ]] || [ ! -x "/usr/lib/postgresql/${PG_OLD_MAJOR}/bin/pg_ctl" ]; then
    mig_fail "the volume holds a PostgreSQL ${PG_OLD_MAJOR} cluster. This image upgrades only from PostgreSQL" \
      "$(echo "${PG_LEGACY_MAJORS}" | xargs | sed 's/ /, /g') to ${PG_MAJOR}. Nothing was changed."
  fi
  PG_OLD_BIN="/usr/lib/postgresql/${PG_OLD_MAJOR}/bin"
}

# Prints the major version of the cluster the previous image ran, or nothing for a new volume. That is the cluster at
# the volume root (images before PostgreSQL 18, also halfway moved into the staging folder) or else the newest cluster
# in <major>/docker below ${PG_MAJOR}.
legacy_version() {
  local file
  for file in "${PG_ROOT}/PG_VERSION" "${PG_OLD_STAGING}/PG_VERSION"; do
    if [ -s "${file}" ]; then
      tr -d '[:space:]' <"${file}"
      return 0
    fi
  done
  newest_older_versioned_cluster
}

# Points PG_OLD_* to the cluster of the given major version. Fails if this image has no server binaries for it.
use_legacy_version() {
  local major="$1"
  if [[ " ${PG_LEGACY_MAJORS} " != *" ${major} "* ]] || [ ! -x "/usr/lib/postgresql/${major}/bin/pg_ctl" ]; then
    mig_fail "the volume holds a PostgreSQL ${major} cluster. This image migrates only from PostgreSQL" \
      "$(echo "${PG_LEGACY_MAJORS}" | xargs | sed 's/ /, /g') to ${PG_MAJOR}. Nothing was changed."
  fi
  PG_OLD_MAJOR="${major}"
  PG_OLD_BIN="/usr/lib/postgresql/${major}/bin"
  PG_OLD_DATA="${PG_ROOT}/${major}/docker"
}

# Lists the entries of the volume root that belong to a cluster at the root: everything but the <major> folders
root_cluster_entries() {
  find "${PG_ROOT}" -mindepth 1 -maxdepth 1 -regextype posix-extended ! -regex '.*/[0-9]+' ! -name lost+found "$@"
}

# Size in KiB of the old cluster, wherever it is at the moment
legacy_size_kb() {
  {
    root_cluster_entries -exec du -sk {} +
    if [ -d "${PG_OLD_DATA}" ]; then
      du -sk "${PG_OLD_DATA}"
    fi
  } | awk '{ sum += $1 } END { print sum + 0 }'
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

# Moves an old cluster from the volume root into <major>/docker. Only renames, so it is fast and can be repeated after
# an interruption. Clusters of images since PostgreSQL 18 are in <major>/docker already.
move_legacy_cluster_aside() {
  if [ ! -s "${PG_ROOT}/PG_VERSION" ] && [ ! -d "${PG_OLD_STAGING}" ]; then
    return 0
  fi
  if [ -e "${PG_OLD_DATA}" ]; then
    mig_fail "found a PostgreSQL cluster at the volume root and another one in ${PG_OLD_DATA}. Resolve this by hand."
  fi
  mig_log "Moving the PostgreSQL ${PG_OLD_MAJOR} cluster to ${PG_OLD_DATA}"
  mkdir -p "${PG_OLD_STAGING}"
  chown postgres:postgres "${PG_OLD_STAGING}"
  chmod 700 "${PG_OLD_STAGING}"
  root_cluster_entries ! -name "${PG_OLD_STAGING_NAME}" -exec mv -t "${PG_OLD_STAGING}" -- {} +
  mkdir -p "${PG_ROOT}/${PG_OLD_MAJOR}"
  chown postgres:postgres "${PG_ROOT}/${PG_OLD_MAJOR}"
  mv "${PG_OLD_STAGING}" "${PG_OLD_DATA}"
}

# pg_upgrade --link renames global/pg_control of the old cluster to pg_control.old before it links the data files
link_started() {
  [ ! -e "${PG_OLD_DATA}/global/pg_control" ] && [ -e "${PG_OLD_DATA}/global/pg_control.old" ]
}

fail_interrupted_link() {
  mig_fail "an earlier upgrade stopped while pg_upgrade linked the data files. pg_upgrade disabled the PostgreSQL" \
    "${PG_OLD_MAJOR} cluster in ${PG_OLD_DATA} by renaming global/pg_control to global/pg_control.old. This needs a" \
    "manual decision, see 'Reverting to old cluster' in the pg_upgrade documentation, or restore the volume from the" \
    "backup. The logs are in ${PG_MIGRATION_LOGS}."
}

# Moves an old cluster from the volume root into <major>/docker. Only renames, so it is fast and can be repeated after
# an interruption. Clusters of images since PostgreSQL 18 are in <major>/docker already.
move_legacy_cluster_aside() {
  if [ ! -s "${PG_ROOT}/PG_VERSION" ] && [ ! -d "${PG_OLD_STAGING}" ]; then
    return 0
  fi
  if [ -e "${PG_OLD_DATA}" ]; then
    mig_fail "found a PostgreSQL cluster at the volume root and another one in ${PG_OLD_DATA}. Resolve this by hand."
  fi
  mig_log "Moving the PostgreSQL ${PG_OLD_MAJOR} cluster to ${PG_OLD_DATA}"
  mkdir -p "${PG_OLD_STAGING}"
  chown postgres:postgres "${PG_OLD_STAGING}"
  chmod 700 "${PG_OLD_STAGING}"
  root_cluster_entries ! -name "${PG_OLD_STAGING_NAME}" -exec mv -t "${PG_OLD_STAGING}" -- {} +
  mkdir -p "${PG_ROOT}/${PG_OLD_MAJOR}"
  chown postgres:postgres "${PG_ROOT}/${PG_OLD_MAJOR}"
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

  mig_log "Starting PostgreSQL ${PG_OLD_MAJOR}"
  start_server "${PG_OLD_BIN}" "${PG_OLD_DATA}" "${PG_OLD_SOCKET}" "${PG_OLD_PORT}" "${PG_MIGRATION_LOGS}/postgresql-${PG_OLD_MAJOR}.log"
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

  mig_log "Migration from PostgreSQL ${PG_OLD_MAJOR} to ${PG_MAJOR} finished in $(( SECONDS - started )) seconds."
  mig_log "The old cluster stays in ${PG_OLD_DATA}. Roll back with: docker compose down &&" \
    "docker compose run --rm database rollback-legacy"
  mig_log "Once everything works, free its disk space with: docker compose run --rm database remove-legacy"
)

# Runs pg_upgrade in the log folder, where it writes its scripts. The logs of pg_upgrade are kept in the log folder too.
run_pg_upgrade() {
  local status=0
  (cd "${PG_MIGRATION_LOGS}" && as_postgres "${PG_NEW_BIN}/pg_upgrade" \
    --old-bindir="${PG_OLD_BIN}" --new-bindir="${PG_NEW_BIN}" \
    --old-datadir="${PG_OLD_DATA}" --new-datadir="${PG_NEW_STAGING}" \
    --username=postgres --socketdir="${PG_UPGRADE_SOCKET}" --jobs="$(nproc)" --link --retain "$@") \
    >>"${PG_MIGRATION_LOGS}/pg_upgrade.log" 2>&1 || status=$?
  if [ -d "${PG_NEW_STAGING}/pg_upgrade_output.d" ]; then
    cp -r "${PG_NEW_STAGING}/pg_upgrade_output.d/." "${PG_MIGRATION_LOGS}/"
    rm -rf "${PG_NEW_STAGING}/pg_upgrade_output.d"
  fi
  return "${status}"
}

# Deletes the old cluster. With link mode its data files are shared with the new cluster, deleting them only removes
# the second name of each file. PG_VERSION goes last, so an interrupted deletion is found and finished on the next start.
delete_legacy_cluster() {
  mig_log "Deleting the PostgreSQL ${PG_OLD_MAJOR} cluster in ${PG_OLD_DATA}"
  if [ "${PG_OLD_DATA}" = "${PG_ROOT}" ]; then
    root_cluster_entries ! -name PG_VERSION -exec rm -rf {} +
    rm -f "${PG_ROOT}/PG_VERSION"
  else
    find "${PG_OLD_DATA}" -mindepth 1 -maxdepth 1 ! -name PG_VERSION -exec rm -rf {} +
    rm -rf "${PG_ROOT:?}/${PG_OLD_MAJOR}"
  fi
}

# Called by entrypoint.sh before every start outside of DEV_MODE
migrate_if_needed() {
  local major version
  if [ -s "${PG_ROOT}/data/PG_VERSION" ]; then
    mig_fail "found a database in ${PG_ROOT}/data. Since PostgreSQL ${PG_VERSIONED_LAYOUT_SINCE} the volume is mounted at" \
      "${PG_ROOT}. Use the compose.yml of this release, it mounts the same volume at the new path and migrates it."
  fi
  for major in $(versioned_clusters); do
    if [ "${major}" -gt "${PG_MAJOR}" ]; then
      mig_fail "the volume holds a PostgreSQL ${major} cluster, which is newer than PostgreSQL ${PG_MAJOR} of this image." \
        "Use the database image of the release that created it."
    fi
  done
  if [ -s "${PG_NEW_DATA}/PG_VERSION" ]; then
    return 0
  fi
  version="$(legacy_version)"
  if [ -z "${version}" ]; then
    return 0
  fi
  use_legacy_version "${version}"

  mig_log "Found a PostgreSQL ${PG_OLD_MAJOR} cluster, migrating it to PostgreSQL ${PG_MAJOR}"
  rm -rf "${PG_NEW_STAGING}"
  check_free_space
  move_legacy_cluster_aside
  migrate_legacy_cluster
}

# docker compose run --rm database rollback-legacy
# Goes back to the newest older cluster in <major>/docker. A cluster of an image before PostgreSQL 18 is put back to
# the volume root, where these images expect it. The new cluster is renamed, not deleted.
rollback_to_legacy() {
  local major old_data target
  if [ -s "${PG_ROOT}/PG_VERSION" ]; then
    mig_fail "there is already a cluster at the volume root, the rollback was done before."
  fi
  major="$(newest_older_versioned_cluster)"
  if [ -z "${major}" ]; then
    mig_fail "there is no PostgreSQL cluster older than ${PG_MAJOR} in the volume, nothing to roll back to."
  fi
  old_data="${PG_ROOT}/${major}/docker"
  if [ -e "${PG_NEW_DATA}/postmaster.pid" ] && [ "${PG_ROLLBACK_FORCE:-false}" != "true" ]; then
    mig_fail "PostgreSQL ${PG_MAJOR} seems to be running. Stop it with 'docker compose down' first. If it is stopped" \
      "and crashed before, run the rollback with '-e PG_ROLLBACK_FORCE=true'."
  fi

  if [ -d "${PG_NEW_DATA}" ]; then
    target="${PG_NEW_DATA}.rolled-back"
    if [ -e "${target}" ]; then
      target="${target}-$(date +%Y%m%d%H%M%S)"
    fi
    mv "${PG_NEW_DATA}" "${target}"
    mig_log "Moved the PostgreSQL ${PG_MAJOR} cluster to ${target}"
  fi
  rm -rf "${PG_NEW_STAGING}"

  if [ "${major}" -lt "${PG_VERSIONED_LAYOUT_SINCE}" ]; then
    find "${old_data}" -mindepth 1 -maxdepth 1 -exec mv -t "${PG_ROOT}" -- {} +
    rmdir "${old_data}"
    rmdir "${PG_ROOT}/${major}" 2>/dev/null || true
    chown postgres:postgres "${PG_ROOT}"
    chmod 700 "${PG_ROOT}"
    mig_log "Rollback done, the PostgreSQL ${major} cluster is back at the volume root."
    mig_log "Start it with the compose.yml of a release with PostgreSQL ${major} (volume mounted at ${PG_ROOT}/data)."
  else
    mig_log "Rollback done, the PostgreSQL ${major} cluster stays in ${old_data}."
    mig_log "Start it with the compose.yml of a release with PostgreSQL ${major}."
  fi
  mig_log "Data written since the migration is only in the renamed PostgreSQL ${PG_MAJOR} cluster."
}

# docker compose run --rm database remove-legacy
# Deletes every cluster older than ${PG_MAJOR} and the clusters renamed by a rollback
remove_legacy() {
  local dir major removed=""
  if [ ! -s "${PG_NEW_DATA}/PG_VERSION" ]; then
    mig_fail "there is no PostgreSQL ${PG_MAJOR} cluster in ${PG_NEW_DATA}, refusing to delete the old clusters."
  fi
  for dir in "${PG_ROOT}"/*/; do
    major="$(basename "${dir}")"
    if [[ "${major}" =~ ^[0-9]+$ ]] && [ "${major}" -lt "${PG_MAJOR}" ]; then
      rm -rf "${PG_ROOT:?}/${major}"
      removed="${removed} ${major}"
    fi
  done
  rm -rf "${PG_NEW_DATA}".rolled-back*
  if [ -n "${removed}" ]; then
    mig_log "Removed the clusters of PostgreSQL${removed}."
  else
    mig_log "There is no PostgreSQL cluster older than ${PG_MAJOR} in the volume."
  fi
}
