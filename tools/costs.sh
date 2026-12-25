#!/bin/bash
# The benchmark set: cold sessions, then a warm one.
cd "$(dirname "$0")/.."
B="(select id from linux.machine where name='bench')"
L='i=0; while [ $i -lt 1000 ]; do i=$((i+1)); done; echo $i'
exec tools/bench.sh "select linux.cpu($B, 1, '', false, 1);" "select linux.boot('b', true);" "select count(*) from linux.sh('ls', 'bench');" "select count(*) from linux.sh('ps', 'bench');" "select count(*) from linux.sh('$L', 'bench');" "select count(*) from linux.sh('$L', 'bench'); select count(*) from linux.sh('$L', 'bench');"
