# Bifrost. © Roger Jorgensen (rogerj@gmail.com). Last modified: v2.6.3
# SPDX-License-Identifier: AGPL-3.0-or-later
# The database image: TimescaleDB on PostgreSQL 18, with Bifrost's start scripts and a small
# PostgreSQL 16 beside it. The scripts and both servers are part of the image, so everything the
# database needs at start is there wherever `docker compose` is run from.
#
# PostgreSQL 16 is there for an installation whose data is still in the PostgreSQL 16 volume: to read
# the database out when it is moved, and to run Bifrost on that volume if the move cannot be completed.

FROM timescale/timescaledb:2.32.3-pg16 AS pg16
# Only what PostgreSQL 16 needs with the TimescaleDB version of this image: the libraries of the
# other TimescaleDB versions are left out, and of the update scripts only the ones that lead to this version.
RUN set -eu; \
    V="$(sed -n "s/^default_version *= *'\(.*\)'.*/\1/p" /usr/local/share/postgresql/extension/timescaledb.control)"; \
    test -n "$V"; \
    mkdir -p /opt/pg16/lib/postgresql /opt/pg16/share/postgresql/extension; \
    cp -a /usr/local/bin /opt/pg16/bin; \
    rm -f /opt/pg16/bin/timescaledb-* /opt/pg16/bin/gosu /opt/pg16/bin/su-exec /opt/pg16/bin/docker-*; \
    find /usr/local/lib -maxdepth 1 -name '*.so*' -exec cp -a {} /opt/pg16/lib/ \; ; \
    find /usr/local/lib/postgresql -mindepth 1 -maxdepth 1 ! -name 'timescaledb*' -exec cp -a {} /opt/pg16/lib/postgresql/ \; ; \
    cp -a /usr/local/lib/postgresql/timescaledb.so "/usr/local/lib/postgresql/timescaledb-$V.so" \
          "/usr/local/lib/postgresql/timescaledb-tsl-$V.so" /opt/pg16/lib/postgresql/; \
    find /usr/local/share/postgresql -mindepth 1 -maxdepth 1 ! -name extension -exec cp -a {} /opt/pg16/share/postgresql/ \; ; \
    find /usr/local/share/postgresql/extension -mindepth 1 -maxdepth 1 ! -name 'timescaledb--*' -exec cp -a {} /opt/pg16/share/postgresql/extension/ \; ; \
    cp -a "/usr/local/share/postgresql/extension/timescaledb--$V.sql" /usr/local/share/postgresql/extension/timescaledb--*--"$V".sql \
          /opt/pg16/share/postgresql/extension/

FROM timescale/timescaledb:2.32.3-pg18
COPY --from=pg16 /opt/pg16 /opt/pg16
COPY pg-guard.sh /usr/local/bin/bifrost-pg-guard.sh
COPY pg16-export.sh /usr/local/bin/bifrost-pg16-export.sh
COPY pg16-import.sh /docker-entrypoint-initdb.d/02-pg16-import.sh
COPY pg-move-fingerprint.sql /pg-move-fingerprint.sql
RUN chmod 755 /usr/local/bin/bifrost-pg-guard.sh /usr/local/bin/bifrost-pg16-export.sh \
              /docker-entrypoint-initdb.d/02-pg16-import.sh \
 && chmod 644 /pg-move-fingerprint.sql
ENTRYPOINT ["/bin/sh", "/usr/local/bin/bifrost-pg-guard.sh"]
CMD ["postgres"]
