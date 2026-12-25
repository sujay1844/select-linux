#!/bin/bash
# Load a new build into the development database, keeping what the compiler has learned.
cd "$(dirname "$0")/.." && python3 src/build.py
./pg.sh psql -qAt -c "drop table if exists public.keep_heat, public.keep_code" -c "create table public.keep_heat as table linux.heat" -c "create table public.keep_code as table linux.code" 2>&1 | grep -v NOTICE
./pg.sh psql -q -v ON_ERROR_STOP=1 -f dist/linux.sql 2>&1 | grep -v NOTICE | grep -A6 ERROR && exit 1
./pg.sh psql -qAt -v ON_ERROR_STOP=1 -c "insert into linux.heat select * from keep_heat; insert into linux.code select * from keep_code" -c "select 'compiled: ' || linux.compile()" 2>&1 | cut -c1-600
