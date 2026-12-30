#!/bin/sh
# Dumps the database (PG* environment variables) into DUMP_DIR and keeps the
# newest KEEP dumps. Old dumps are only removed once the new one is complete.
set -eu
umask 077

tmp="$DUMP_DIR/.nextcloud.dump.tmp"
out="$DUMP_DIR/nextcloud-$(date -u +%Y%m%dT%H%M%SZ).dump"

rm -f "$tmp"

# A new pod is refused until the network policy knows its address.
i=0
until pg_isready -q || [ "$i" -ge 30 ]; do i=$((i + 1)); sleep 2; done

pg_dump --format=custom --no-owner --no-privileges --file="$tmp"
pg_restore --list "$tmp" >/dev/null
# After a lost volume the database is empty until someone restores it. Its dump
# must not push the good ones out.
pg_restore --list "$tmp" | grep -q 'TABLE DATA' || {
  echo "no tables in $PGDATABASE, keeping the old dumps" >&2
  exit 1
}
sync
mv "$tmp" "$out"
echo "wrote $out ($(wc -c <"$out") bytes)"

# Names sort by date.
ls -1 "$DUMP_DIR"/nextcloud-*.dump | sort -r | tail -n "+$((KEEP + 1))" | xargs -r rm -f --
