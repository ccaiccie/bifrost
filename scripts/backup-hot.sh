#!/usr/bin/env bash
# Bifrost. © Roger Jorgensen (rogerj@gmail.com). Last modified: v2.6.4
# SPDX-License-Identifier: AGPL-3.0-or-later
# Bifrost - VARM backup (ingen nedetid).
#   Hele databasen (trafikkdata + config) via pg_dump (-Fc, komprimert).
#
#   Bruk:   ./scripts/backup-hot.sh
#   Env:    BACKUP_DIR (def ./backup)   RETENTION_COUNT (def 10)
#           BACKUP_PASSPHRASE (passord for kryptering; ellers prompt) — se _backup-crypto.sh
#           BACKUP_PLAINTEXT=1 (eksplisitt ukryptert; frarådes)
#   Tomt passord i prompten gir ukryptert backup etter bekreftelse (j/N).
#   G-369: backup krypteres nå med et passord (samme passord kreves ved restore).
#   NB for cron: sett BACKUP_PASSPHRASE (ikke-interaktiv kjøring uten passord FEILER).
set -euo pipefail
# Backupene inneholder secrets (.env: DB_PASSWORD/SECRET_KEY/ADMIN_PASSWORD) og hele
# databasen (Argon2id-hasher, SNMP-communities) - nye filer skal aldri vaere lesbare
# for andre lokale brukere (review 2026-08-09).
umask 077
cd "$(dirname "$0")/.."
. "$(dirname "$0")/_backup-crypto.sh"

BACKUP_DIR="${BACKUP_DIR:-./backup}"
RETENTION_COUNT="${RETENTION_COUNT:-10}"
mkdir -p "$BACKUP_DIR"; chmod 700 "$BACKUP_DIR" 2>/dev/null || true
BACKUP_DIR="$(cd "$BACKUP_DIR" && pwd)"
# One backup at a time, hot or cold: both scripts take the same lock and hold it until they end.
# A second run stops here instead of writing into the files of the first.
LOCK="$BACKUP_DIR/.backup.lock"
command -v flock >/dev/null 2>&1 || { echo "FEIL: finner ikke 'flock' (util-linux), som backupen bruker som lås." >&2; exit 1; }
exec 9>"$LOCK"
flock -n 9 || { echo "FEIL: en annen backup kjører allerede (låsen $LOCK er opptatt). Ingen backup er tatt." >&2; exit 1; }
STAMP="$(date +%F_%H%M)"

resolve_passphrase backup
sfx=""; encrypting && sfx=".enc"
# A backup never replaces an existing one. The name holds the minute, so a second run in the same
# minute stops here, before any work is done.
out="$BACKUP_DIR/tsdb-$STAMP.dump$sfx"
[ ! -e "$out" ] || { echo "FEIL: $out finnes allerede (en backup er tatt i dette minuttet). Ingen ny backup er tatt." >&2; exit 1; }

echo "==> Database     -> tsdb-$STAMP.dump$sfx (pg_dump$( encrypting && echo ' + kryptert'))"
tmp="$BACKUP_DIR/tsdb-$STAMP.dump$sfx.partial"
# Pipe rett gjennom openssl → ingen klartekst-dump på disk når kryptert.
if encrypting; then
  docker compose exec -T db pg_dump -U bifrost -Fc bifrost | enc_stream > "$tmp"
else
  docker compose exec -T db pg_dump -U bifrost -Fc bifrost > "$tmp"
fi
mv "$tmp" "$out"

if [ -f .env ]; then
  cp .env "$BACKUP_DIR/env-$STAMP.bak"
  encrypting && enc_file "$BACKUP_DIR/env-$STAMP.bak"
fi

# Tomt mønster (f.eks. ingen ukrypterte filer) er ikke en feil — `|| true` hindrer at
# ls sin exit 2 stopper skriptet via pipefail.
# G-317: behold de nyeste RETENTION_COUNT; fjern forlatte .partial (feilede dumps hopet seg opp).
for p in 'tsdb-*.dump' 'tsdb-*.dump.enc' 'env-*.bak' 'env-*.bak.enc'; do
  { ls -1t "$BACKUP_DIR"/$p 2>/dev/null || true; } | tail -n +$((RETENTION_COUNT + 1)) | while read -r f; do rm -f "$f"; done
done
rm -f "$BACKUP_DIR"/tsdb-*.dump*.partial 2>/dev/null || true

echo "==> Ferdig: $BACKUP_DIR/tsdb-$STAMP.dump$sfx"
