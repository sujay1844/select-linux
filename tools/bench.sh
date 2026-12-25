#!/bin/bash
# Cost of SQL statements in CPU instructions and cycles, which hold still when the computer is busy.
# Each argument is run in its own fresh session, on the development database (stopped meanwhile), and rolled back.
cd "$(dirname "$0")/.." && export LC_ALL=C
D=${SL_PG:-/tmp/select-linux-pg} BIN=${PGBIN:-/opt/homebrew/opt/postgresql@17/bin}
./pg.sh stop; trap './pg.sh start' EXIT
for q in "$@"; do
  printf 'BEGIN;\n%s\nROLLBACK;\n' "$q" | /usr/bin/time -l "$BIN/postgres" --single -D "$D" -c shared_buffers=256MB -c fsync=off "${SL_DB:-postgres}" 2>&1 >/tmp/select-linux-bench |
    awk -v q="$q" '/ERROR/ {print} /instructions retired/ {i=$1} /cycles elapsed/ {c=$1} / real / {t=$1} END {printf "%7.2f G instructions %6.2f G cycles %6.2f s  %s\n", i/1e9, c/1e9, t, substr(q,1,90)}'
done
