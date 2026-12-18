#!/bin/sh
# Bifrost. © Roger Jorgensen (rogerj@gmail.com). Last modified: v2.6.3
# SPDX-License-Identifier: AGPL-3.0-or-later
# Entrypoint of the db service, in front of the image's own.
#   The move from PostgreSQL 16 (db/pg16-export.sh, db/pg16-import.sh) loads the old database while
#   PostgreSQL 18 creates its new one. If that was interrupted, the new data directory holds an
#   unfinished database that PostgreSQL would start as if it were complete. It is cleared here, so
#   the move starts over from the old volume, which is never changed.
set -eu

ROOT=/var/lib/postgresql
WORKING="$ROOT/.bifrost-pg-move"

if [ -e "$WORKING" ]; then
  echo "pg-guard: an earlier move to PostgreSQL 18 did not complete; clearing it and starting over" >&2
  rm -rf "$PGDATA" "$ROOT/.bifrost-pg18.after"
fi

if [ -s /pg16/PG_VERSION ] && [ ! -s "$PGDATA/PG_VERSION" ]; then
  # PostgreSQL 16 data, no PostgreSQL 18 database and no dump to load: db was started without the
  # pg16export service. Starting now would give an empty Bifrost beside the real data.
  if [ ! -s "$ROOT/.bifrost-pg16.dump" ]; then
    cat >&2 <<'MSG'

Bifrost: the database has not been moved to PostgreSQL 18 yet.

  The data is in the PostgreSQL 16 volume (tsdata) and is untouched. The move happens by itself
  when Bifrost is started in the ordinary way:

      docker compose up -d --build

MSG
    exit 1
  fi
  # A move is about to start. The file is there from before the new database is created until the
  # move has been verified, so an interruption at any point in between is cleared at the next start.
  touch "$WORKING"
  chown postgres:postgres "$WORKING"
fi

exec docker-entrypoint.sh "$@"
