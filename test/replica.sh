#!/bin/bash
# Boot on a primary, then look at the machine from a streaming replica.
set -euo pipefail
cd "$(dirname "$0")/.."; export LC_ALL=C PGBIN=${1:-/opt/homebrew/opt/postgresql@17/bin} SL_DB=postgres
T=$(mktemp -d /tmp/slr.XXXXXX); A=$T/a B=$T/b
trap 'SL_PG=$B ./pg.sh stop || true; SL_PG=$A ./pg.sh stop || true; rm -rf "$T"' EXIT
SL_PG=$A ./pg.sh start
SL_PG=$A ./pg.sh psql -q -v ON_ERROR_STOP=1 -f dist/linux.sql >/dev/null 2>&1
"$PGBIN/pg_basebackup" -h "$A" -U postgres -D "$B" -R -X stream -c fast
rm -f "$B"/.s.PGSQL.*  # copied from the primary
SL_PG=$B ./pg.sh start
SL_PG=$A ./pg.sh psql -qAt -c "SELECT linux.boot(quiet => true)" -c "SELECT * FROM linux.sh('echo written on the primary > /tmp/note; sleep 1000 &')"
sleep 1
SL_PG=$B ./pg.sh psql -qAt -c "SELECT 'replica: ' || pg_is_in_recovery()" -c "SELECT pid, command FROM linux.processes WHERE memory > 0" -c "SELECT convert_from(content, 'UTF8') FROM linux.files WHERE path = '/tmp/note'"
