#!/bin/bash
# shellcheck shell=bash
#--------------------------------------
# Script Name:  migrate.sh
# Purpose:      Upgrades the database volume from an older PostgreSQL major version to ${PG_MAJOR} with pg_upgrade --link.
#               Sourced by entrypoint.sh, which runs as root. The image holds the server binaries of every version in
#               ${PG_LEGACY_MAJORS}; the version of the volume is read from its PG_VERSION file, so a volume that skipped
#               releases is upgraded directly to ${PG_MAJOR}.
#               Images before PostgreSQL 18 keep the cluster at the root of the volume, images since PostgreSQL 18 keep
#               it in <major>/docker. The new cluster is created in ${PG_MAJOR}/docker.migrating, checked with
#               pg_upgrade --check, upgraded with pg_upgrade --link and only then renamed to ${PG_MAJOR}/docker. Link mode
#               shares the data files between both clusters, so the old cluster cannot be used afterwards and is deleted.
#--------------------------------------

readonly PG_ROOT=/var/lib/postgresql
# First major version whose images keep the cluster in <major>/docker instead of the volume root
readonly PG_VERSIONED_LAYOUT_SINCE=18
readonly PG_NEW_BIN="/usr/lib/postgresql/${PG_MAJOR}/bin"
readonly PG_NEW_DATA="${PG_ROOT}/${PG_MAJOR}/docker"
readonly PG_NEW_STAGING="${PG_NEW_DATA}.migrating"
readonly PG_MIGRATION_LOGS="${PG_ROOT}/${PG_MAJOR}/migration-logs"
readonly PG_UPGRADE_SOCKET=/tmp/pg-upgrade
readonly PG_MIGRATE_PORT=5433

# Set by find_legacy_cluster: the major version and data directory of the old cluster, empty if there is none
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

# Lists the entries of the volume root that belong to a cluster at the root: everything but the <major> folders
root_cluster_entries() {
  find "${PG_ROOT}" -mindepth 1 -maxdepth 1 -regextype posix-extended ! -regex '.*/[0-9]+' ! -name lost+found "$@"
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

start_server() {
  local bin="$1" data="$2" log="$3"
  mkdir -p "${PG_UPGRADE_SOCKET}"
  chown postgres:postgres "${PG_UPGRADE_SOCKET}"
  as_postgres "${bin}/pg_ctl" -D "${data}" -l "${log}" -w -t 3600 \
    -o "-c listen_addresses='' -c unix_socket_directories=${PG_UPGRADE_SOCKET} -p ${PG_MIGRATE_PORT}" start >/dev/null
}

stop_server() {
  local bin="$1" data="$2"
  if as_postgres "${bin}/pg_ctl" -D "${data}" status >/dev/null 2>&1; then
    as_postgres "${bin}/pg_ctl" -D "${data}" -w -t 3600 -m fast stop >/dev/null
  fi
}

# Runs a query with the client of the new version against the server started by start_server
query() {
  local db="$1" sql="$2"
  as_postgres "${PG_NEW_BIN}/psql" -X -A -t -v ON_ERROR_STOP=1 -h "${PG_UPGRADE_SOCKET}" -p "${PG_MIGRATE_PORT}" \
    -U postgres -d "${db}" -c "${sql}"
}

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

cleanup_upgrade() {
  stop_server "${PG_OLD_BIN}" "${PG_OLD_DATA}" || true
  if [ -d "${PG_NEW_STAGING}" ]; then
    stop_server "${PG_NEW_BIN}" "${PG_NEW_STAGING}" || true
    # Once linking started the new cluster shares the data files and is the only way forward, keep it for a manual decision
    if ! link_started; then
      rm -rf "${PG_NEW_STAGING}"
    fi
  fi
}

# Creates the new cluster and upgrades the old cluster into it. Runs in a subshell, so the trap stops the servers and
# removes the unfinished new cluster when anything fails.
upgrade_legacy_cluster() (
  set -euo pipefail
  trap cleanup_upgrade EXIT

  local locale encoding collate ctype checksums checksum_option
  mkdir -p "${PG_ROOT}/${PG_MAJOR}" "${PG_MIGRATION_LOGS}"
  chown postgres:postgres "${PG_ROOT}/${PG_MAJOR}" "${PG_MIGRATION_LOGS}" "${PG_OLD_DATA}"
  chmod 700 "${PG_OLD_DATA}"

  # Starting and stopping the old server also finishes a crash recovery, pg_upgrade needs a cleanly stopped cluster
  mig_log "Reading the settings of the PostgreSQL ${PG_OLD_MAJOR} cluster"
  start_server "${PG_OLD_BIN}" "${PG_OLD_DATA}" "${PG_MIGRATION_LOGS}/postgresql-${PG_OLD_MAJOR}.log"
  locale="$(query postgres \
    "SELECT pg_encoding_to_char(encoding), datcollate, datctype FROM pg_database WHERE datname = 'template1'")"
  IFS='|' read -r encoding collate ctype <<<"${locale}"
  stop_server "${PG_OLD_BIN}" "${PG_OLD_DATA}"
  checksums="$(LC_ALL=C as_postgres "${PG_OLD_BIN}/pg_controldata" "${PG_OLD_DATA}" \
    | awk -F: '/^Data page checksum version/ { gsub(/[[:space:]]/, "", $2); print $2 }')"
  if [ "${checksums}" = "0" ]; then
    checksum_option=--no-data-checksums
  else
    checksum_option=--data-checksums
  fi

  mig_log "Creating the PostgreSQL ${PG_MAJOR} cluster (encoding ${encoding}, locale ${collate}, ${checksum_option#--})"
  # pg_upgrade needs trust for the new cluster, pg_hba.conf is replaced by the one of the old cluster after the upgrade
  as_postgres "${PG_NEW_BIN}/initdb" -D "${PG_NEW_STAGING}" --username=postgres --auth=trust \
    --encoding="${encoding}" --lc-collate="${collate}" --lc-ctype="${ctype}" "${checksum_option}" \
    >"${PG_MIGRATION_LOGS}/initdb.log"

  mig_log "Checking the clusters with pg_upgrade --check"
  if ! run_pg_upgrade --check; then
    tail -30 "${PG_MIGRATION_LOGS}/pg_upgrade.log" >&2
    mig_fail "pg_upgrade --check failed, see ${PG_MIGRATION_LOGS} in the volume. Nothing was changed, the" \
      "PostgreSQL ${PG_OLD_MAJOR} cluster is intact."
  fi

  mig_log "Upgrading with pg_upgrade --link"
  if ! run_pg_upgrade; then
    tail -30 "${PG_MIGRATION_LOGS}/pg_upgrade.log" >&2
    if link_started; then
      fail_interrupted_link
    fi
    mig_fail "pg_upgrade failed before it linked the data files, see ${PG_MIGRATION_LOGS} in the volume." \
      "The PostgreSQL ${PG_OLD_MAJOR} cluster is intact."
  fi

  # Keep the access rules of the old cluster, admins may have changed them
  cp "${PG_OLD_DATA}/pg_hba.conf" "${PG_OLD_DATA}/pg_ident.conf" "${PG_NEW_STAGING}/"
  if ! grep -q "^listen_addresses" "${PG_NEW_STAGING}/postgresql.conf"; then
    echo "listen_addresses = '*'" >>"${PG_NEW_STAGING}/postgresql.conf"
  fi
  if grep -qv '^[[:space:]]*\(#\|$\)' "${PG_OLD_DATA}/postgresql.auto.conf" 2>/dev/null; then
    mig_log "WARNING: the old cluster has settings from ALTER SYSTEM in postgresql.auto.conf, they are not carried over:"
    grep -v '^[[:space:]]*\(#\|$\)' "${PG_OLD_DATA}/postgresql.auto.conf"
  fi
  mv "${PG_NEW_STAGING}" "${PG_NEW_DATA}"
  chmod 700 "${PG_NEW_DATA}"
)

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

# Updates extensions as pg_upgrade asks for and collects the planner statistics pg_upgrade did not carry over. Not
# needed for a working database, so a failure is only reported. Returns non-zero if any step failed.
finish_upgrade() {
  local failed=0
  start_server "${PG_NEW_BIN}" "${PG_NEW_DATA}" "${PG_MIGRATION_LOGS}/postgresql-${PG_MAJOR}.log" || return 1
  if [ -s "${PG_MIGRATION_LOGS}/update_extensions.sql" ]; then
    mig_log "Updating extensions"
    as_postgres "${PG_NEW_BIN}/psql" -X -q -v ON_ERROR_STOP=1 -h "${PG_UPGRADE_SOCKET}" -p "${PG_MIGRATE_PORT}" \
      -U postgres -d postgres -f "${PG_MIGRATION_LOGS}/update_extensions.sql" || failed=1
  fi
  mig_log "Collecting missing planner statistics"
  as_postgres "${PG_NEW_BIN}/vacuumdb" -h "${PG_UPGRADE_SOCKET}" -p "${PG_MIGRATE_PORT}" -U postgres \
    --all --analyze-in-stages --missing-stats-only >>"${PG_MIGRATION_LOGS}/vacuumdb.log" 2>&1 || failed=1
  stop_server "${PG_NEW_BIN}" "${PG_NEW_DATA}"
  return "${failed}"
}

# Called by entrypoint.sh before every start outside of DEV_MODE
migrate_if_needed() {
  local major started="${SECONDS}"
  if [ -s "${PG_ROOT}/data/PG_VERSION" ]; then
    mig_fail "found a database in ${PG_ROOT}/data. Since PostgreSQL ${PG_VERSIONED_LAYOUT_SINCE} the volume is mounted at" \
      "${PG_ROOT}. Use the compose.yml of this release, it mounts the same volume at the new path and upgrades it."
  fi
  for major in $(versioned_clusters); do
    if [ "${major}" -gt "${PG_MAJOR}" ]; then
      mig_fail "the volume holds a PostgreSQL ${major} cluster, which is newer than PostgreSQL ${PG_MAJOR} of this image." \
        "Use the database image of the release that created it."
    fi
  done

  find_legacy_cluster
  if [ -s "${PG_NEW_DATA}/PG_VERSION" ]; then
    if [ -n "${PG_OLD_MAJOR}" ]; then
      mig_log "Found the PostgreSQL ${PG_OLD_MAJOR} cluster of an interrupted upgrade, finishing its deletion"
      delete_legacy_cluster
    fi
    return 0
  fi
  if [ -z "${PG_OLD_MAJOR}" ]; then
    return 0
  fi
  require_legacy_binaries
  if link_started; then
    fail_interrupted_link
  fi

  mig_log "Found a PostgreSQL ${PG_OLD_MAJOR} cluster, upgrading it to PostgreSQL ${PG_MAJOR}"
  rm -rf "${PG_NEW_STAGING}"
  upgrade_legacy_cluster
  delete_legacy_cluster
  if ! finish_upgrade; then
    mig_log "WARNING: updating extensions or collecting statistics failed, see ${PG_MIGRATION_LOGS}. The database" \
      "works, autovacuum collects the statistics later."
  fi
  mig_log "Upgrade from PostgreSQL ${PG_OLD_MAJOR} to ${PG_MAJOR} finished in $(( SECONDS - started )) seconds." \
    "The logs are in ${PG_MIGRATION_LOGS}."
}
