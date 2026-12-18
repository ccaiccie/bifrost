# Bifrost. © Roger Jorgensen (rogerj@gmail.com). Last modified: v2.6.3
# SPDX-License-Identifier: AGPL-3.0-or-later
# The two database images: TimescaleDB with Bifrost's start scripts built in. The scripts are part of
# the image, not mounted from the repository, so the database starts the same way wherever
# `docker compose` is run from.

# The db service: PostgreSQL 18.
FROM timescale/timescaledb:2.32.3-pg18 AS db
COPY pg-guard.sh /usr/local/bin/bifrost-pg-guard.sh
COPY pg16-import.sh /docker-entrypoint-initdb.d/02-pg16-import.sh
COPY pg-move-fingerprint.sql /pg-move-fingerprint.sql
RUN chmod 755 /usr/local/bin/bifrost-pg-guard.sh /docker-entrypoint-initdb.d/02-pg16-import.sh \
 && chmod 644 /pg-move-fingerprint.sql
ENTRYPOINT ["/bin/sh", "/usr/local/bin/bifrost-pg-guard.sh"]
CMD ["postgres"]

# The pg16export service: PostgreSQL 16, to read the database out of the volume from before the move.
FROM timescale/timescaledb:2.32.3-pg16 AS pg16export
COPY pg16-export.sh /usr/local/bin/bifrost-pg16-export.sh
COPY pg-move-fingerprint.sql /pg-move-fingerprint.sql
RUN chmod 755 /usr/local/bin/bifrost-pg16-export.sh && chmod 644 /pg-move-fingerprint.sql
ENTRYPOINT ["/bin/sh", "/usr/local/bin/bifrost-pg16-export.sh"]
