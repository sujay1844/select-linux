#!/bin/bash
# Install into a brand new PostgreSQL and run the smoke test: test/version.sh /path/to/bin
set -euo pipefail
cd "$(dirname "$0")/.."; export LC_ALL=C PGBIN=$1 SL_PG=$(mktemp -d /tmp/slv.XXXXXX)/pg SL_DB=postgres
trap './pg.sh stop; rm -rf "$(dirname "$SL_PG")"' EXIT
./pg.sh start; ./pg.sh psql -qAt -c "SELECT version()"
# As an ordinary user, like on a hosted database.
./pg.sh psql -q -c "CREATE ROLE app LOGIN" -c "CREATE DATABASE app OWNER app"; export SL_DB=app PGOPTIONS="-c role=app"
./pg.sh psql -q -v ON_ERROR_STOP=1 -f dist/linux.sql 2>&1 | grep -v NOTICE | grep -A6 ERROR && exit 1
./pg.sh psql -q -f test/smoke.sql 2>&1 | cut -c1-300 | awk '{ print } /^FAIL/ { bad = 1 } END { exit bad }'
