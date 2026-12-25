#!/bin/bash
# Throwaway PostgreSQL 17 for development. ./pg.sh start|stop|psql [args]
set -euo pipefail
export LC_ALL=C
BIN=${PGBIN:-/opt/homebrew/opt/postgresql@17/bin}
D=${SL_PG:-/tmp/select-linux-pg}
case ${1:-psql} in
  start)
    [ -d "$D" ] || "$BIN/initdb" -D "$D" -U postgres -A trust --locale=C -E UTF8 >/dev/null
    "$BIN/pg_ctl" -D "$D" -l "$D/log" -w -o "-c listen_addresses='' -k $D -c shared_buffers=256MB -c fsync=off -c max_wal_size=2GB" start >/dev/null ;;
  stop) "$BIN/pg_ctl" -D "$D" -m fast stop >/dev/null ;;
  psql) shift || true; exec "$BIN/psql" -X -d "${SL_DB:-postgres}" -h "$D" -U postgres "$@" ;;
esac
