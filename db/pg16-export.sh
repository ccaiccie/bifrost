#!/bin/sh
# Bifrost. © Roger Jorgensen (rogerj@gmail.com). Last modified: v2.6.3
# SPDX-License-Identifier: AGPL-3.0-or-later
# Entrypoint of the pg16export service, which runs to its end before the db service starts.
#   An installation that ran PostgreSQL 16 has its data in the old volume (tsdata). This reads that
#   database out with PostgreSQL 16 and leaves a dump and a list of counts in the new volume (pgdata),
#   where db/pg16-import.sh loads them into PostgreSQL 18. The old volume is the way back and is never
#   emptied. A new installation, and one that has been moved, pass straight through.
#   Everything here must work with nothing but `docker compose up -d --build` available: a failure
#   leaves the old volume as it was, stops db from starting, and the next start tries again.
set -eu

OLD=/var/lib/postgresql/data
NEW=/pgnew
MARKER="$NEW/.bifrost-moved-from-pg16"
WORKING="$NEW/.bifrost-pg-move"
DUMP="$NEW/.bifrost-pg16.dump"
BEFORE="$NEW/.bifrost-pg16.before"
say() { echo "pg16export: $*"; }
die() { echo "pg16export: ERROR: $*" >&2; exit 1; }

if [ ! -s "$OLD/PG_VERSION" ]; then
  say "no PostgreSQL 16 data in the old volume, nothing to move"
  exit 0
fi

LSNFILE="$NEW/.bifrost-pg16.lsn"
# Where the PostgreSQL 16 database stood when it was last shut down. It changes only when PostgreSQL 16
# runs on the volume, so it tells whether the old volume has been in use since the move.
old_position() { gosu postgres pg_controldata "$OLD" | sed -n 's/^Latest checkpoint location: *//p'; }

# A PostgreSQL 18 database that is not in the middle of a move is in use.
in_use=0
for f in "$NEW"/*/docker/PG_VERSION; do
  [ -s "$f" ] && in_use=1
done
if [ "$in_use" = "1" ] && [ ! -e "$WORKING" ]; then
  [ -e "$MARKER" ] || exit 0          # not the result of a move from this volume: leave it alone
  moved_at="$(sed -n 's/^pg16-checkpoint=//p' "$MARKER")"
  now_at="$(old_position)"
  if [ -z "$moved_at" ]; then
    echo "pg16-checkpoint=$now_at" >> "$MARKER"     # moved before this was recorded: record it now
    exit 0
  fi
  [ "$moved_at" != "$now_at" ] || exit 0
  # The earlier version has been started on the old volume after the move, so the old volume holds
  # the newest data and is moved again. The PostgreSQL 18 database it replaces is set aside, not deleted.
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  for f in "$NEW"/*/docker/PG_VERSION; do
    [ -s "$f" ] || continue
    dir="$(dirname "$(dirname "$f")")"
    mv "$dir" "$NEW/.replaced-$(basename "$dir")-$stamp"
    say "the old volume has been in use after the move; the PostgreSQL 18 database is set aside as .replaced-$(basename "$dir")-$stamp"
  done
  rm -f "$MARKER"
fi

# The move writes a dump and a second copy of the database, and PostgreSQL 16 cannot even start on a
# full disk. Say so in plain words instead of failing somewhere further down.
free_kb() { df -Pk "$1" | awk 'NR==2 { print $4 }'; }
disk() {
  for v in "old volume (tsdata):$OLD" "new volume (pgdata):$NEW"; do
    df -Ph "${v#*:}" | awk -v name="${v%%:*}" 'NR==2 { printf "  %s: %s free of %s (%s used)\n", name, $4, $2, $5 }' >&2
  done
}
need_kb="$(du -sk "$OLD" | cut -f1)"
if [ "$(free_kb "$NEW")" -lt "$need_kb" ] || [ "$(free_kb "$OLD")" -lt 65536 ]; then
  disk
  die "not enough free disk to move the database: about $((need_kb / 1024)) MB is needed for the new copy.
  Free some space and start Bifrost again. Nothing has been changed."
fi

say "moving the database to PostgreSQL 18: reading the PostgreSQL 16 volume"
rm -f "$DUMP" "$DUMP.partial" "$BEFORE" "$LSNFILE"
# PostgreSQL 18 writes the result of the move here as the postgres user.
chown postgres:postgres "$NEW"

# PostgreSQL 16 on the Unix socket only: nothing else can reach it while it is read.
stop16() { gosu postgres pg_ctl -D "$OLD" -m fast -w -t 600 stop >/dev/null 2>&1 || true; }
# The memory settings are the ones the db service gives PostgreSQL in docker-compose.yml. Without
# them the server takes what postgresql.conf in the old volume says, which on an installation made
# before those settings existed is sized for the whole host and does not fit in this container.
PGLOG="$NEW/.bifrost-pg16-server.log"
rm -f "$PGLOG"
if ! gosu postgres pg_ctl -D "$OLD" -w -t 600 -l "$PGLOG" \
  -o "-c listen_addresses='' -c shared_preload_libraries=timescaledb -c shared_buffers=128MB -c effective_cache_size=384MB -c maintenance_work_mem=64MB -c work_mem=8MB -c max_connections=30 -c max_wal_size=512MB -c max_worker_processes=16 -c timescaledb.max_background_workers=8" \
  start >/dev/null; then
  echo "pg16export: PostgreSQL 16 said:" >&2
  cat "$PGLOG" >&2 || true
  disk
  die "PostgreSQL 16 did not start on the old volume."
fi
trap stop16 EXIT

DBUSER="${POSTGRES_USER:-bifrost}"
DBNAME="${POSTGRES_DB:-bifrost}"
export PGPASSWORD="${POSTGRES_PASSWORD:-}"
q() { gosu postgres psql -X -v ON_ERROR_STOP=1 -U "$DBUSER" -d "$DBNAME" -At "$@"; }

# TimescaleDB must be the same version on both sides, and the PostgreSQL 16 image here carries the
# same TimescaleDB as the PostgreSQL 18 image. An installation that has not run the version before
# this one still has an older extension in its database; it is updated here, the same way and with
# the same result as that version does it at start.
ext() { q -c "SELECT extversion FROM pg_extension WHERE extname='timescaledb'"; }
img_ext="$(q -c "SELECT default_version FROM pg_available_extensions WHERE name='timescaledb'")"
old_ext="$(ext)"
[ -n "$old_ext" ] || die "the old database has no TimescaleDB extension."
if [ "$old_ext" != "$img_ext" ]; then
  say "updating TimescaleDB in the old database: $old_ext -> $img_ext"
  q -c "ALTER EXTENSION timescaledb UPDATE" >/dev/null || die "TimescaleDB could not be updated from $old_ext."
  old_ext="$(ext)"
  [ "$old_ext" = "$img_ext" ] || die "the old database has TimescaleDB $old_ext, and $img_ext is needed."
fi

q -f /pg-move-fingerprint.sql > "$BEFORE"
# pg_dump warns about circular foreign keys in TimescaleDB's own catalog; that is expected.
if ! gosu postgres pg_dump -U "$DBUSER" -Fc "$DBNAME" > "$DUMP.partial" 2> "$NEW/.bifrost-pg16.log"; then
  cat "$NEW/.bifrost-pg16.log" >&2
  die "pg_dump failed."
fi
gosu postgres pg_restore -l "$DUMP.partial" >/dev/null || die "the dump could not be read back."
mv "$DUMP.partial" "$DUMP"
rm -f "$NEW/.bifrost-pg16.log"
readings="$(grep '^public.if_sample=' "$BEFORE" | cut -d= -f2)"

trap - EXIT
gosu postgres pg_ctl -D "$OLD" -m fast -w -t 600 stop >/dev/null || die "PostgreSQL 16 did not stop cleanly."
old_position > "$LSNFILE"
rm -f "$PGLOG"
chown postgres:postgres "$DUMP" "$BEFORE" "$LSNFILE"
say "read $readings readings (TimescaleDB $old_ext), dump $(du -h "$DUMP" | cut -f1)"
