#!/bin/sh
# Bifrost. © Roger Jorgensen (rogerj@gmail.com). Last modified: v2.6.3
# SPDX-License-Identifier: AGPL-3.0-or-later
# Entrypoint of the db service, in front of the image's own.
#
#   Bifrost ran PostgreSQL 16 with its data in the volume now mounted at /pg16 (tsdata). It runs
#   PostgreSQL 18 with its data in /var/lib/postgresql (pgdata). This decides, at every start, what
#   the database container does, and it must always end with a database that Bifrost can use: the
#   only command there may be on an installation is `docker compose up -d --build`.
#
#     no data in the old volume            -> PostgreSQL 18 (a new installation)
#     a PostgreSQL 18 database in use      -> PostgreSQL 18
#     data in the old volume only          -> move it (pg16-export.sh, then pg16-import.sh while
#                                             PostgreSQL 18 creates its database), then PostgreSQL 18
#     the move cannot be completed         -> PostgreSQL 16 on the old volume, as before the move;
#                                             the move is tried again at the next start
#
#   The old volume is never emptied. An unfinished PostgreSQL 18 database is always cleared before it
#   could be started.
set -eu

ROOT=/var/lib/postgresql
OLD=/pg16
MARKER="$ROOT/.bifrost-moved-from-pg16"     # the move is done and verified
WORKING="$ROOT/.bifrost-pg-move"            # a move has started and is not verified yet
MAX_TRIES=2                                 # attempts at the move before PostgreSQL 16 is used instead

say()  { echo "pg-guard: $*"; }
warn() { echo "pg-guard: $*" >&2; }
old_position() { LD_LIBRARY_PATH=/opt/pg16/lib gosu postgres /opt/pg16/bin/pg_controldata "$OLD" | sed -n 's/^Latest checkpoint location: *//p'; }

clear_unfinished() {
  # A failed load can leave the temporary PostgreSQL 18 server running.
  if [ -s "$PGDATA/postmaster.pid" ]; then
    gosu postgres pg_ctl -D "$PGDATA" -m immediate -w -t 60 stop >/dev/null 2>&1 || true
  fi
  rm -rf "$PGDATA" "$ROOT/.bifrost-pg16.dump" "$ROOT/.bifrost-pg16.dump.partial" "$ROOT/.bifrost-pg16.before" \
         "$ROOT/.bifrost-pg18.after" "$ROOT/.bifrost-pg16.lsn" "$ROOT/.bifrost-pg16-server.log" "$WORKING"
}

# Run Bifrost on PostgreSQL 16 and the old volume, with the settings docker-compose.yml gives the server.
serve_old() {
  warn ""
  warn "THE DATABASE HAS NOT BEEN MOVED TO POSTGRESQL 18: $1"
  warn "Bifrost runs on PostgreSQL 16 and the old volume (tsdata), as before. Nothing is lost."
  warn "The move is tried again the next time the database is started."
  warn ""
  clear_unfinished
  shift                                   # the reason
  if [ "${1:-}" = "postgres" ]; then shift; fi
  export LD_LIBRARY_PATH=/opt/pg16/lib
  exec gosu postgres /opt/pg16/bin/postgres -D "$OLD" "$@"
}

# --- no PostgreSQL 16 data: nothing to move ---
if [ ! -s "$OLD/PG_VERSION" ]; then
  exec docker-entrypoint.sh "$@"
fi

# --- an earlier move was started and never verified: what it left is not a database to start ---
if [ -e "$WORKING" ]; then
  warn "an earlier move to PostgreSQL 18 was interrupted; clearing what it left"
  clear_unfinished
fi

# --- a PostgreSQL 18 database in use ---
if [ -s "$PGDATA/PG_VERSION" ]; then
  if [ ! -e "$MARKER" ]; then
    exec docker-entrypoint.sh "$@"        # not the result of a move from this volume: leave it alone
  fi
  moved_at="$(sed -n 's/^pg16-checkpoint=//p' "$MARKER")"
  now_at="$(old_position)"
  if [ -z "$moved_at" ]; then
    echo "pg16-checkpoint=$now_at" >> "$MARKER"     # moved before this was recorded: record it now
    exec docker-entrypoint.sh "$@"
  fi
  if [ "$moved_at" = "$now_at" ]; then
    exec docker-entrypoint.sh "$@"
  fi
  # PostgreSQL 16 has run on the old volume after the move (an earlier version of Bifrost was
  # started, or the move could not be completed at a later start). The old volume then holds the
  # newest data and is moved again. The PostgreSQL 18 database it replaces is set aside, not deleted.
  aside="$ROOT/.replaced-$(basename "$(dirname "$PGDATA")")-$(date -u +%Y%m%dT%H%M%SZ)"
  mv "$(dirname "$PGDATA")" "$aside"
  rm -f "$MARKER"
  warn "the old volume has been in use after the move; the PostgreSQL 18 database is set aside as $(basename "$aside")"
fi

# --- data in the old volume only: move it ---
# Everything happens in this one run of the container, so `docker compose up` sees a database that
# comes up, with PostgreSQL 18 when the move succeeds and with PostgreSQL 16 when it does not.
attempt=1
while :; do
  if ! /bin/sh /usr/local/bin/bifrost-pg16-export.sh; then
    serve_old "the old database could not be read out (see the lines above in this log)" "$@"
  fi
  # From here until pg16-import.sh has verified the move, the file says "unfinished".
  touch "$WORKING"
  chown postgres:postgres "$WORKING"
  # Creates the PostgreSQL 18 database and runs pg16-import.sh in it, then stops again.
  if docker-ensure-initdb.sh "$@" && [ -e "$MARKER" ] && [ ! -e "$WORKING" ]; then
    break
  fi
  warn "loading the data into PostgreSQL 18 failed (attempt $attempt of $MAX_TRIES); clearing what it left"
  clear_unfinished
  if [ "$attempt" -ge "$MAX_TRIES" ]; then
    serve_old "loading the data into PostgreSQL 18 failed $attempt times (see the lines above in this log)" "$@"
  fi
  attempt=$((attempt + 1))
done

exec docker-entrypoint.sh "$@"
