#!/bin/sh
# Bifrost. © Roger Jorgensen (rogerj@gmail.com). Last modified: v2.6.3
# SPDX-License-Identifier: AGPL-3.0-or-later
# Entrypoint for the db service.
#   An installation that ran PostgreSQL 16 has its data in the old volume, mounted read-only at /pg16.
#   Starting PostgreSQL 18 on the new, empty volume would give an empty Bifrost beside the real data, so
#   the start is refused until the data has been moved with scripts/upgrade-postgres.sh (which puts
#   the file .bifrost-pg-move in the new volume while it works). A new installation has an empty old
#   volume and starts as usual.
set -eu

if [ -s /pg16/PG_VERSION ] && [ ! -s "$PGDATA/PG_VERSION" ] && [ ! -e /var/lib/postgresql/.bifrost-pg-move ]; then
  cat >&2 <<'MSG'

Bifrost: the database has not been moved to PostgreSQL 18 yet.

  This installation has its data in the PostgreSQL 16 volume (tsdata). This version of Bifrost
  runs PostgreSQL 18 on a new volume (pgdata), and the data has to be moved there first.
  Nothing has been changed, and the old data is untouched.

  Run this from the repository root:

      ./scripts/upgrade-postgres.sh

MSG
  exit 1
fi

exec docker-entrypoint.sh "$@"
