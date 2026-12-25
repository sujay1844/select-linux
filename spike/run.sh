#!/bin/bash
# Build the test program, run it natively and in a throwaway Postgres, and compare.
set -euo pipefail
cd "$(dirname "$0")"
PG=${PG:-/opt/homebrew/opt/postgresql@17/bin}
LLVM=${LLVM:-/opt/homebrew/opt/llvm/bin}
T=$(mktemp -d /tmp/sl.XXXXXX)
trap '"$PG/pg_ctl" -D "$T/db" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$T"' EXIT
cc -O2 -o "$T/native" prog.c && "$T/native" > "$T/expected"
"$LLVM/clang" -target riscv32-unknown-elf -march=rv32im -mabi=ilp32 -O2 -ffreestanding -fno-builtin -fno-jump-tables -nostdlib -c prog.c -o "$T/prog.o"
ld.lld --section-start=.init=0x80000000 -Ttext=0x80000100 --oformat binary "$T/prog.o" -o "$T/prog.bin"
python3 gen.py "$T/prog.bin" > "$T/spike.sql"
"$PG/initdb" -D "$T/db" -A trust -U spike --no-sync --locale=C -E UTF8 >/dev/null
"$PG/pg_ctl" -D "$T/db" -w -o "-c listen_addresses='' -k $T -c fsync=off" -l "$T/log" start >/dev/null
q() { "$PG/psql" -h "$T" -U spike -d postgres -v ON_ERROR_STOP=1 -qAt "$@"; }
q -f "$T/spike.sql"
echo "expected:"; cat "$T/expected"
for f in run_interpreter run_translated run_folded; do
  q -c "SET statement_timeout='45s'" -c "CREATE TABLE r_$f (console text, cycles int8, s float8)" \
    -c "DO \$\$ DECLARE t timestamptz := clock_timestamp(); r record; BEGIN
          SELECT * INTO r FROM $f((SELECT image FROM prog));
          INSERT INTO r_$f VALUES (r.console, r.cycles, extract(epoch FROM clock_timestamp() - t)); END \$\$" >/dev/null
  q -c "SELECT console FROM r_$f" | sed '/^$/d' > "$T/got"
  if cmp -s "$T/expected" "$T/got"; then ok=MATCH; else ok=WRONG; cat "$T/got"; fi
  echo "$f: $ok  $(q -c "SELECT cycles || ' instructions in ' || round(s::numeric, 2) || 's = ' || round((cycles / s / 1e6)::numeric, 2) || ' million/s' FROM r_$f")"
done
echo "64 MB RAM image: $(q -c "SET statement_timeout='45s'" -c "CREATE TABLE ram AS SELECT array_fill(7::int8, ARRAY[16777216]) AS m" -c '\timing on' -c "DO \$\$ DECLARE a int8[]; BEGIN SELECT m INTO a FROM ram; a[5] := 1; UPDATE ram SET m = a; END \$\$" | tr '\n' ' ')to load, change and save"
