#!/bin/bash
# Profile a boot and compile it, a few rounds. Usage: test/train.sh [rounds] [instructions]
cd "$(dirname "$0")/.."
for i in $(seq "${1:-3}"); do
./pg.sh psql -qAt -v ON_ERROR_STOP=1 <<SQL
delete from linux.machine where name='train';
select linux.create('train') as m \gset
select clock_timestamp() as t0 \gset
select length(linux.cpu(:m, ${2:-100000000}, '~ # ', false, 100000000, true)) > 0 as ok \gset
select format('round $i: %s instructions in %s s', n, round(extract(epoch from clock_timestamp() - :'t0'), 1)) from linux.machine where id=:m;
select * from linux.compile(${3:-100});
SQL
done
