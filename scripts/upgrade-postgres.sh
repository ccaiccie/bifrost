#!/usr/bin/env bash
# Bifrost. © Roger Jorgensen (rogerj@gmail.com). Last modified: v2.6.3
# SPDX-License-Identifier: AGPL-3.0-or-later
# Bifrost - move the database from PostgreSQL 16 to PostgreSQL 18.
#
#   ./scripts/upgrade-postgres.sh
#
#   Run once, from the repository root, after `git pull` to the version that runs PostgreSQL 18.
#   It reads the data out of the old volume (tsdata) with PostgreSQL 16, loads it into a new volume
#   (pgdata) with PostgreSQL 18, and compares the two before Bifrost is started again.
#
#   The old volume is only read. If anything fails, Bifrost stays stopped and the old data is as
#   it was: check out the previous version and run `docker compose up -d --build` to go back.
#
#   Env:  BACKUP_DIR (default ./backup)  where the dump, the two comparison files and the log are written
#         FORCE=1                         skip the confirmation
set -euo pipefail
# The dump holds the whole database (password hashes, SNMP communities): never readable by others.
umask 077
cd "$(dirname "$0")/.."

BACKUP_DIR="${BACKUP_DIR:-./backup}"
FORCE="${FORCE:-0}"
mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR" 2>/dev/null || true
BACKUP_DIR="$(cd "$BACKUP_DIR" && pwd)"
STAMP="$(date +%F_%H%M)"
DUMP="$BACKUP_DIR/pg16-to-pg18-$STAMP.dump"
BEFORE="$BACKUP_DIR/pg16-to-pg18-$STAMP.before.txt"
AFTER="$BACKUP_DIR/pg16-to-pg18-$STAMP.after.txt"
LOG="$BACKUP_DIR/pg16-to-pg18-$STAMP.log"

dc16() { docker compose --profile pg16 "$@"; }
say()  { echo "==> $*"; }
confirm() { [ "$FORCE" = "1" ] && return 0; read -r -p "$1 [type YES]: " a; [ "$a" = "YES" ]; }

# Written inside the new volume when the move has been verified. With it in place the script does
# nothing, so a second run can never replace a PostgreSQL 18 database that is in use.
MARKER=/var/lib/postgresql/.bifrost-moved-from-pg16
# In the new volume while the script works: db/pg-guard.sh lets PostgreSQL 18 start on the empty volume
# only when this file is there. It becomes the marker above when the move has been verified.
WORKING=/var/lib/postgresql/.bifrost-pg-move
MOVED=0

STARTED16=0
finish() {
  rc=$?
  # The PostgreSQL 16 container is only a tool for this script: stop it and remove it. Its volume stays.
  [ "$STARTED16" = "1" ] && dc16 rm -sf db16 >/dev/null 2>&1 || true
  if [ "$rc" -ne 0 ] && [ "$MOVED" = "1" ]; then
    cat >&2 <<MSG

The data has been moved to PostgreSQL 18 and verified, but Bifrost did not start.
  Look at the database with:  docker compose logs --tail 30 db
  Start Bifrost with:         docker compose up -d
MSG
  elif [ "$rc" -ne 0 ]; then
    # Without the file a later plain start is refused again, instead of coming up on a half-made database.
    docker compose run --rm --no-deps -T --entrypoint sh db -c "rm -f $WORKING" >/dev/null 2>&1 || true
    cat >&2 <<MSG

The move to PostgreSQL 18 did NOT complete. Bifrost is stopped.
  The PostgreSQL 16 data in the old volume (tsdata) has only been read and is as it was.
  To run Bifrost as before: check out the previous version and run
      docker compose up -d --build
  To try again: run this script once more.
MSG
  fi
  exit "$rc"
}
trap finish EXIT

die() { echo "ERROR: $*" >&2; exit 1; }

# Ready means answering on TCP. While a new volume is initialized, the image runs a temporary server
# that answers on the Unix socket only and is stopped again before the real one starts.
wait_ready() {   # $1 = a function that runs `docker compose` for the service, $2 = service
  for _ in $(seq 1 180); do
    "$1" exec -T "$2" pg_isready -h 127.0.0.1 -U bifrost >/dev/null 2>&1 && return 0
    sleep 1
  done
  return 1
}
dcnew() { docker compose "$@"; }

# What must be the same before and after: the row count of every table, the totals of the readings,
# the rows in each summary, and the number of chunks, compressed chunks and policies.
FINGERPRINT="
SELECT format('%s.%s=%s', schemaname, tablename,
       (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', schemaname, tablename), false, true, '')))[1]::text)
  FROM pg_tables
 WHERE schemaname NOT IN ('pg_catalog', 'information_schema') AND schemaname NOT LIKE '\_timescaledb%'
 ORDER BY 1;
SELECT format('summary %s.%s=%s', view_schema, view_name,
       (xpath('/row/c/text()', query_to_xml(format('select count(*) as c from %I.%I', view_schema, view_name), false, true, '')))[1]::text)
  FROM timescaledb_information.continuous_aggregates ORDER BY 1;
SELECT format('if_sample in=%s out=%s first=%s last=%s', coalesce(sum(in_octets::numeric), 0), coalesce(sum(out_octets::numeric), 0),
       extract(epoch from min(time)), extract(epoch from max(time))) FROM if_sample;
SELECT format('chunks=%s compressed=%s', count(*), count(*) FILTER (WHERE is_compressed)) FROM timescaledb_information.chunks;
SELECT format('policies=%s', count(*)) FROM timescaledb_information.jobs WHERE job_id >= 1000;
SELECT format('timescaledb=%s', extversion) FROM pg_extension WHERE extname = 'timescaledb';
"

# --- What is there? Both checks only look for a file; no database is started. ---
if ! dc16 run --rm --no-deps -T --entrypoint sh db16 -c 'test -s /var/lib/postgresql/data/PG_VERSION' >/dev/null 2>&1; then
  echo "There is no PostgreSQL 16 data in the old volume (tsdata), so there is nothing to move."
  trap - EXIT; exit 0
fi
if docker compose run --rm --no-deps -T --entrypoint sh db -c "test -e $MARKER" >/dev/null 2>&1; then
  echo "The database has already been moved to PostgreSQL 18, so there is nothing to do."
  trap - EXIT; exit 0
fi
# A PostgreSQL 18 database without the marker is what an earlier run that did not complete left behind.
NEW_EXISTS=0
if docker compose run --rm --no-deps -T --entrypoint sh db -c 'test -s "$PGDATA/PG_VERSION"' >/dev/null 2>&1; then
  NEW_EXISTS=1
fi

echo "This moves the Bifrost database from PostgreSQL 16 (volume tsdata) to PostgreSQL 18 (volume pgdata)."
echo "Bifrost is stopped while it runs. The old volume is only read."
if [ "$NEW_EXISTS" = "1" ]; then
  echo "An earlier run left an unfinished PostgreSQL 18 database in pgdata. It will be replaced."
fi
confirm "Move the database now?" || { echo "cancelled"; trap - EXIT; exit 1; }

say "Stopping Bifrost"
docker compose stop webapp poller db >/dev/null 2>&1 || true
dc16 stop db16 >/dev/null 2>&1 || true

say "Starting PostgreSQL 16 on the old volume"
STARTED16=1
dc16 up -d db16 >/dev/null
wait_ready dc16 db16 || die "PostgreSQL 16 did not become ready."
q16() { dc16 exec -T db16 psql -X -U bifrost -d bifrost -At -v ON_ERROR_STOP=1 "$@"; }

# TimescaleDB must be the same version on both sides. This version of Bifrost has the same
# TimescaleDB in the PostgreSQL 16 image as in the PostgreSQL 18 image; an installation that has not
# run the version before this one still has an older extension in its database.
OLD_EXT="$(q16 -c "SELECT extversion FROM pg_extension WHERE extname='timescaledb'")"
IMG_EXT="$(q16 -c "SELECT default_version FROM pg_available_extensions WHERE name='timescaledb'")"
[ -n "$OLD_EXT" ] || die "The old database has no TimescaleDB extension."
[ "$OLD_EXT" = "$IMG_EXT" ] || die "The old database has TimescaleDB $OLD_EXT, and $IMG_EXT is needed. Run the Bifrost version before this one first; it updates the extension."

say "Reading the old database (TimescaleDB $OLD_EXT)"
q16 -c "$FINGERPRINT" > "$BEFORE"
# pg_dump warns about circular foreign keys in TimescaleDB's own catalog; that is expected. Its
# messages go to the log, and are shown if the dump fails.
if ! dc16 exec -T db16 pg_dump -U bifrost -Fc bifrost > "$DUMP.partial" 2>> "$LOG"; then
  cat "$LOG" >&2
  die "pg_dump failed."
fi
mv "$DUMP.partial" "$DUMP"
dc16 exec -T db16 pg_restore -f /dev/null < "$DUMP" >/dev/null 2>&1 || die "The dump could not be read back."
echo "    dump: $DUMP ($(du -h "$DUMP" | cut -f1))"

say "Stopping PostgreSQL 16"
dc16 rm -sf db16 >/dev/null
STARTED16=0

say "Starting PostgreSQL 18 on the new volume"
docker compose run --rm --no-deps -T --entrypoint sh db -c "touch $WORKING" >/dev/null
docker compose up -d db >/dev/null
wait_ready dcnew db || die "PostgreSQL 18 did not become ready."
psql18() { docker compose exec -T db psql -X -U bifrost -v ON_ERROR_STOP=1 "$@"; }
NEW_EXT="$(psql18 -d postgres -At -c "SELECT default_version FROM pg_available_extensions WHERE name='timescaledb'")"
[ "$NEW_EXT" = "$OLD_EXT" ] || die "PostgreSQL 18 has TimescaleDB $NEW_EXT, the old database has $OLD_EXT."

say "Loading the data into PostgreSQL 18"
psql18 -d postgres -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='bifrost' AND pid<>pg_backend_pid();" >/dev/null
psql18 -d postgres -c "DROP DATABASE IF EXISTS bifrost;" >/dev/null
psql18 -d postgres -c "CREATE DATABASE bifrost OWNER bifrost;" >/dev/null
psql18 -d bifrost  -c "SET client_min_messages = warning; CREATE EXTENSION IF NOT EXISTS timescaledb;" >/dev/null
psql18 -d bifrost  -c "SELECT timescaledb_pre_restore();" >/dev/null
rc=0
docker compose exec -T db pg_restore -U bifrost -d bifrost --no-owner < "$DUMP" >> "$LOG" 2>&1 || rc=$?
# Always leave restore mode, also when pg_restore reported an error, so the database is usable for inspection.
psql18 -d bifrost  -c "SELECT timescaledb_post_restore();" >/dev/null
if [ "$rc" -ne 0 ]; then
  tail -n 40 "$LOG" >&2
  die "pg_restore reported errors (code $rc); the full messages are in $LOG"
fi

say "Comparing PostgreSQL 16 and PostgreSQL 18"
psql18 -d bifrost -At -c "$FINGERPRINT" > "$AFTER"
if ! diff "$BEFORE" "$AFTER" >/dev/null; then
  echo "The two databases differ (< PostgreSQL 16, > PostgreSQL 18):" >&2
  diff "$BEFORE" "$AFTER" >&2 || true
  die "The data in PostgreSQL 18 is not the same as in PostgreSQL 16."
fi
echo "    the same in both: $(grep -c '' "$AFTER") counts ($(grep '^public.if_sample=' "$AFTER" | cut -d= -f2) readings)"

# Write everything to disk now, so the database starts quickly the next time it is restarted.
psql18 -d bifrost -c "CHECKPOINT;" >/dev/null
docker compose exec -T db sh -c "date -u +%FT%TZ > $MARKER && rm -f $WORKING"
MOVED=1

say "Starting Bifrost"
docker compose up -d >/dev/null

cat <<MSG

Done. Bifrost runs on PostgreSQL 18.
  The old PostgreSQL 16 volume (tsdata) is untouched, and so is the dump:
      $DUMP
  Keep both until you are sure. To go back, check out the previous version and run
      docker compose up -d --build
MSG
