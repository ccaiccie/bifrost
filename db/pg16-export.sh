#!/bin/sh
# Bifrost. © Roger Jorgensen (rogerj@gmail.com). Last modified: v2.6.3
# SPDX-License-Identifier: AGPL-3.0-or-later
# First half of the move from PostgreSQL 16 to PostgreSQL 18, run by db/pg-guard.sh.
#   Starts PostgreSQL 16 on the old volume (/pg16), reads the database out, and leaves a dump and a
#   list of counts in the new volume, where db/pg16-import.sh loads them into PostgreSQL 18.
#   It ends with 0 only when the dump is complete. On any failure it ends with 1 and PostgreSQL 16
#   is stopped again; pg-guard.sh then runs Bifrost on the old volume instead.
set -eu

OLD=/pg16
NEW=/var/lib/postgresql
DUMP="$NEW/.bifrost-pg16.dump"
BEFORE="$NEW/.bifrost-pg16.before"
LSNFILE="$NEW/.bifrost-pg16.lsn"
PGLOG="$NEW/.bifrost-pg16-server.log"
export LD_LIBRARY_PATH=/opt/pg16/lib
BIN=/opt/pg16/bin
DBUSER="${POSTGRES_USER:-bifrost}"
DBNAME="${POSTGRES_DB:-bifrost}"

say() { echo "pg16export: $*"; }
die() { echo "pg16export: ERROR: $*" >&2; exit 1; }

# Free space, in plain words, wherever disk can be the reason for a failure.
free_kb() { df -Pk "$1" | awk 'NR==2 { print $4 }'; }
disk() {
  for v in "old volume (tsdata):$OLD" "new volume (pgdata):$NEW"; do
    df -Ph "${v#*:}" | awk -v name="${v%%:*}" 'NR==2 { printf "  %s: %s free of %s (%s used)\n", name, $4, $2, $5 }' >&2
  done
}

say "moving the database to PostgreSQL 18: reading the PostgreSQL 16 volume"
rm -f "$DUMP" "$DUMP.partial" "$BEFORE" "$LSNFILE" "$PGLOG"
# PostgreSQL writes here as the postgres user, now and when PostgreSQL 18 loads the data.
chown postgres:postgres "$NEW"

# PostgreSQL 16 on the Unix socket only: nothing else can reach it while it is read.
# The memory settings are the ones docker-compose.yml gives the server. Without them it takes what
# postgresql.conf in the old volume says, which on an installation made before those settings
# existed is sized for the whole host and does not fit in this container.
stop16() { gosu postgres "$BIN/pg_ctl" -D "$OLD" -m fast -w -t 600 stop >/dev/null 2>&1 || true; }
if ! gosu postgres "$BIN/pg_ctl" -D "$OLD" -w -t 600 -l "$PGLOG" \
  -o "-c listen_addresses='' -c shared_preload_libraries=timescaledb -c shared_buffers=128MB -c effective_cache_size=384MB -c maintenance_work_mem=64MB -c work_mem=8MB -c max_connections=30 -c max_wal_size=512MB -c max_worker_processes=16 -c timescaledb.max_background_workers=8" \
  start >/dev/null; then
  echo "pg16export: PostgreSQL 16 said:" >&2
  cat "$PGLOG" >&2 || true
  disk
  die "PostgreSQL 16 did not start on the old volume."
fi
trap stop16 EXIT

q() { gosu postgres "$BIN/psql" -X -v ON_ERROR_STOP=1 -U "$DBUSER" -d "$DBNAME" -At "$@"; }

# TimescaleDB must be the same version on both sides. An installation that has not run the version
# of Bifrost that updates it still has an older extension in its database, and this image does not
# carry the libraries of older versions. So the update is the first statement of its own session,
# before anything else touches the database, and it comes before every check that can stop the move:
# if Bifrost has to go on running on this volume, the extension must be one this image can load.
# It does nothing when the extension is current.
PGOPTIONS="-c client_min_messages=warning" q -c "ALTER EXTENSION timescaledb UPDATE" >/dev/null \
  || { disk; die "TimescaleDB in the old database could not be updated."; }
old_ext="$(q -c "SELECT extversion FROM pg_extension WHERE extname='timescaledb'")"
img_ext="$(q -c "SELECT default_version FROM pg_available_extensions WHERE name='timescaledb'")"
[ -n "$old_ext" ] || die "the old database has no TimescaleDB extension."
[ "$old_ext" = "$img_ext" ] || die "the old database has TimescaleDB $old_ext, and $img_ext is needed."

# The move writes a dump and a second copy of the database.
need_kb="$(du -sk "$OLD" | cut -f1)"
if [ "$(free_kb "$NEW")" -lt "$need_kb" ] || [ "$(free_kb "$OLD")" -lt 65536 ]; then
  disk
  die "not enough free disk to move the database: about $((need_kb / 1024)) MB is needed for the new copy."
fi

# No background jobs (compression, retention, refresh of the summaries) while the counts and the dump
# are taken: the two must describe the same database.
q -c "SELECT _timescaledb_functions.stop_background_workers()" >/dev/null

q -f /pg-move-fingerprint.sql > "$BEFORE"
# pg_dump warns about circular foreign keys in TimescaleDB's own catalog; that is expected.
if ! gosu postgres "$BIN/pg_dump" -U "$DBUSER" -Fc "$DBNAME" > "$DUMP.partial" 2> "$PGLOG.dump"; then
  cat "$PGLOG.dump" >&2
  rm -f "$PGLOG.dump"
  disk
  die "pg_dump failed."
fi
rm -f "$PGLOG.dump"
gosu postgres "$BIN/pg_restore" -l "$DUMP.partial" >/dev/null || die "the dump could not be read back."
readings="$(grep '^public.if_sample=' "$BEFORE" | cut -d= -f2)"

trap - EXIT
gosu postgres "$BIN/pg_ctl" -D "$OLD" -m fast -w -t 600 stop >/dev/null || die "PostgreSQL 16 did not stop cleanly."
# Where the old database stands now. It changes only when PostgreSQL 16 runs on the volume again.
gosu postgres "$BIN/pg_controldata" "$OLD" | sed -n 's/^Latest checkpoint location: *//p' > "$LSNFILE"
mv "$DUMP.partial" "$DUMP"
rm -f "$PGLOG"
chown postgres:postgres "$DUMP" "$BEFORE" "$LSNFILE"
say "read $readings readings (TimescaleDB $old_ext), dump $(du -h "$DUMP" | cut -f1)"
