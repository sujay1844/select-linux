#!/bin/bash
# Rebuild, load into the development database, compare with the reference CPU.
cd "$(dirname "$0")/.." && python3 src/build.py && ./pg.sh psql -q -v ON_ERROR_STOP=1 -f dist/linux.sql 2>&1 | grep -v NOTICE | grep -A6 ERROR && exit 1
time python3 -I test/compare.py "$@"
