#!/bin/bash
# Train a few rounds and check a whole boot against the reference CPU after each one.
cd "$(dirname "$0")/.." && python3 src/build.py && ./pg.sh psql -q -v ON_ERROR_STOP=1 -f dist/linux.sql 2>&1 | grep -v NOTICE | grep -A6 ERROR && exit 1
for r in $(seq "${1:-3}"); do test/train.sh 1; python3 -I test/compare.py 26000000 2000000; done 2>&1 | cut -c1-400
