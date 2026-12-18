#!/bin/sh
# Bifrost. © Roger Jorgensen (rogerj@gmail.com). Last modified: v2.6.3
# SPDX-License-Identifier: AGPL-3.0-or-later
# Second half of the move from PostgreSQL 16 to PostgreSQL 18. Runs once, while PostgreSQL 18 creates
# its database on an empty volume (docker-entrypoint-initdb.d), and only when db/pg-guard.sh has
# started a move.
#   Loads the dump that db/pg16-export.sh left in the volume, compares the counts with the ones taken
#   from PostgreSQL 16, and marks the move as done only when they are the same. On a failure it ends
#   with an error; pg-guard.sh then clears the unfinished database before anything is started.
set -eu

ROOT=/var/lib/postgresql
WORKING="$ROOT/.bifrost-pg-move"
[ -e "$WORKING" ] || exit 0           # no move in progress: a new installation

MARKER="$ROOT/.bifrost-moved-from-pg16"
DUMP="$ROOT/.bifrost-pg16.dump"
BEFORE="$ROOT/.bifrost-pg16.before"
AFTER="$ROOT/.bifrost-pg18.after"
say() { echo "pg16import: $*"; }
die() { echo "pg16import: ERROR: $*" >&2; exit 1; }

[ -s "$DUMP" ] && [ -s "$BEFORE" ] || die "a move has started, but there is no dump to load."

p() { psql -X -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" "$@"; }
say "loading the PostgreSQL 16 database into PostgreSQL 18"
p -d postgres -c "DROP DATABASE IF EXISTS \"$POSTGRES_DB\" WITH (FORCE);" >/dev/null
p -d postgres -c "CREATE DATABASE \"$POSTGRES_DB\" OWNER \"$POSTGRES_USER\";" >/dev/null
p -d "$POSTGRES_DB" -c "SET client_min_messages = warning; CREATE EXTENSION IF NOT EXISTS timescaledb;" >/dev/null
p -d "$POSTGRES_DB" -c "SELECT timescaledb_pre_restore();" >/dev/null
pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --no-owner "$DUMP" || die "pg_restore reported errors."

# The counts are taken before the background jobs are let loose again (timescaledb_post_restore), so
# compression, retention or a refresh cannot change them between the load and the comparison. The
# database is still in restore mode; this session alone turns it off to read the tables as usual.
PGOPTIONS="-c timescaledb.restoring=off" p -d "$POSTGRES_DB" -At -f /pg-move-fingerprint.sql > "$AFTER"
if ! diff "$BEFORE" "$AFTER" >/dev/null; then
  echo "pg16import: the two databases differ (< PostgreSQL 16, > PostgreSQL 18):" >&2
  diff "$BEFORE" "$AFTER" >&2 || true
  die "the data in PostgreSQL 18 is not the same as in PostgreSQL 16."
fi
p -d "$POSTGRES_DB" -c "SELECT timescaledb_post_restore();" >/dev/null

readings="$(grep '^public.if_sample=' "$AFTER" | cut -d= -f2)"
# Everything on disk before the move counts as done.
p -d "$POSTGRES_DB" -c "CHECKPOINT;" >/dev/null
{ date -u +%FT%TZ; echo "pg16-checkpoint=$(cat "$ROOT/.bifrost-pg16.lsn" 2>/dev/null || true)"; } > "$MARKER"
rm -f "$DUMP" "$BEFORE" "$AFTER" "$ROOT/.bifrost-pg16.lsn" "$WORKING"
say "moved and verified: $readings readings. The old volume (tsdata) is kept."
