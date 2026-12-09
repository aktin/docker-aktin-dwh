# --------------------------------------
# PostgreSQL Database Container for i2b2/AKTIN
# Authors: akombeiz@ukaachen.de, shuening@ukaachen.de, skurka@ukaachen.de
# Purpose: This container extends the official PostgreSQL image to provide a pre-configured database environment for i2b2 and AKTIN.
# It includes schema initialization, metadata setup, and required updates for the emergency department system.
# --------------------------------------

FROM postgres:__POSTGRESQL_VERSION__

ARG BUILD_TIME

LABEL org.opencontainers.image.created=${BUILD_TIME} \
    org.opencontainers.image.authors="akombeiz@ukaachen.de, shuening@ukaachen.de, skurka@ukaachen.de" \
    org.opencontainers.image.source="https://github.com/aktin/docker-aktin-dwh" \
    org.opencontainers.image.version="__DWH_GITHUB_TAG__" \
    org.opencontainers.image.revision="__DATABASE_CONTAINER_REVISION__" \
    org.opencontainers.image.vendor="AKTIN" \
    org.opencontainers.image.title="AKTIN PostgreSQL" \
    org.opencontainers.image.description="PostgreSQL database with i2b2/AKTIN schema" \
    org.opencontainers.image.base.digest="__BASE_DIGEST__"

# The servers of older PostgreSQL versions are only installed to migrate volumes of older releases (see migrate.sh).
# A version can be removed from POSTGRESQL_LEGACY_VERSIONS once no installation runs it anymore.
ENV PG_LEGACY_MAJORS="__POSTGRESQL_LEGACY_VERSIONS__"
# hadolint ignore=SC2086
RUN set -eu; \
    packages=""; \
    for major in ${PG_LEGACY_MAJORS}; do packages="${packages} postgresql-${major}"; done; \
    if [ -n "${packages}" ]; then \
        apt-get update; \
        apt-get install -y --no-install-recommends ${packages}; \
        rm -rf /var/lib/apt/lists/*; \
    fi

COPY ./sql/init.sql /docker-entrypoint-initdb.d/init.sql
COPY ./sql/update[0-9]*.sql /updates/
COPY ./migrate.sh /usr/local/lib/aktin/migrate.sh
COPY ./entrypoint.sh /entrypoint.sh
COPY ./sql/i2b2_test_fixture.sql /usr/local/share/aktin/i2b2_test_fixture.sql
# zz- prefix: initdb.d scripts run in alphabetical order, the fixture needs the i2b2 schema from init.sql first.
# Must stay executable: docker-entrypoint.sh sources non-executable .sh files, so the exit 0 in the guard would kill the whole init.
COPY ./init-test-database.sh /docker-entrypoint-initdb.d/zz-init-test-database.sh
RUN chmod +x /entrypoint.sh /docker-entrypoint-initdb.d/zz-init-test-database.sh

ENTRYPOINT ["/entrypoint.sh"]
CMD ["postgres"]
