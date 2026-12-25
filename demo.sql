\pset tuples_only on
\echo '== delete everything, then change your mind'
BEGIN;
SELECT * FROM linux.sh('rm -rf /bin /etc /root; ls /', :'m');
SELECT * FROM linux.sh('cat /etc/motd', :'m');
ROLLBACK;
SELECT * FROM linux.sh('cat /etc/motd', :'m');
\echo '== kill a process with DELETE'
SELECT pid, state, command FROM linux.processes WHERE command LIKE 'sleep%' AND machine = :'m';
DELETE FROM linux.processes WHERE command LIKE 'sleep%' AND machine = :'m';
SELECT count(*) || ' sleeping' FROM linux.processes WHERE command LIKE 'sleep%' AND machine = :'m';
\echo '== edit a file with UPDATE, read it from inside'
UPDATE linux.files SET content = 'edited by SQL, the kernel has no idea' WHERE path = '/tmp/note' AND machine = :'m';
SELECT * FROM linux.sh('cat /tmp/note; echo; ls -l /tmp', :'m');
\echo '== clone a running computer'
SELECT linux.sh('x=42; echo set in the original', :'m');
SELECT linux.clone(:'m', :'m' || '-twin') > 0;
SELECT linux.sh('x=99; echo original has $x', :'m');
SELECT linux.sh('echo twin still has $x', :'m' || '-twin');
