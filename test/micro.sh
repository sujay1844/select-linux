#!/bin/bash
# Host instructions that one PL/pgSQL statement costs, by running it a million times.
cd "$(dirname "$0")/.." && export LC_ALL=C
D=${SL_PG:-/tmp/select-linux-pg} BIN=${PGBIN:-/opt/homebrew/opt/postgresql@17/bin}
./pg.sh stop; trap './pg.sh start' EXIT
base=0
while IFS= read -r s; do
  c=$(printf '%s\n' "DO \$\$ DECLARE mem int8[] := array_fill(77::int8, ARRAY[2000000], ARRAY[0]); ur int4[] := array_fill(5::int4, ARRAY[1048576], ARRAY[0]); e int4[] := array_fill(5::int4, ARRAY[4000], ARRAY[0]); rd bool[] := array_fill(true, ARRAY[4000], ARRAY[0]); a int8 NOT NULL := 4000; b int8 NOT NULL := 8000; c int8 NOT NULL := 1; v int8; w int4; t int4 := 9; n int8 NOT NULL := 0; dl int8 := 900000000000; ok bool; BEGIN mem[1] := 1; ur[1] := 1; e[1] := 1; rd[1] := true; <<run>> LOOP n := n + 1; EXIT WHEN n > 300000; $s END LOOP; END \$\$;" |
    /usr/bin/time -l "$BIN/postgres" --single -D "$D" -c shared_buffers=128MB postgres 2>&1 >/dev/null | awk '/ERROR/ {print > "/dev/stderr"} /instructions retired/ {print $1}')
  [ $base = 0 ] && base=$c
  printf '%6d  %s\n' $(((c - base) / 300000)) "$s"
done
