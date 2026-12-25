-- Boots and tries everything once. Every line of output should say ok.
\set ON_ERROR_STOP on
\pset tuples_only on
\pset format unaligned
\set QUIET on
SET statement_timeout = '30s';
SELECT CASE count(*) FILTER (WHERE s LIKE '%Welcome to Linux%') WHEN 1 THEN 'ok   ' ELSE 'FAIL ' END || 'SELECT * FROM linux' FROM linux.screen('smoke select') s;
SELECT 'ok   boot: ' || linux.boot('smoke', true);
CREATE FUNCTION pg_temp.is(name text, got text, wanted text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN RETURN CASE WHEN got IS NOT DISTINCT FROM wanted THEN 'ok   ' || name ELSE format('FAIL %s: got %L, wanted %L', name, got, wanted) END; END $$;
CREATE FUNCTION pg_temp.sh(command text, m text DEFAULT 'smoke') RETURNS text LANGUAGE sql AS $$ SELECT string_agg(l, E'\n') FROM linux.sh(command, m) l $$;
SELECT pg_temp.is('sh', pg_temp.sh('echo hello; uname -m'), E'hello\nriscv32');
SELECT pg_temp.is('several lines', pg_temp.sh(E'for i in 1 2\ndo echo $i\ndone'), E'1\n2');
SELECT pg_temp.is('long command', pg_temp.sh('echo ' || repeat('0123456789 ', 20) || '| wc -w'), '20');
SELECT pg_temp.is('wraps at the edge', pg_temp.sh('echo ' || repeat('a', 71)), repeat('a', 71));
SELECT pg_temp.is('no output', (SELECT count(*) FROM linux.sh('true', 'smoke'))::text, '0');
SELECT pg_temp.is('here document', pg_temp.sh(E'cat <<END\na\n\nb\nEND'), E'a\n\nb');
SELECT pg_temp.is('blank line, no newline', pg_temp.sh('echo; echo; echo x; printf y'), E'\n\nx\ny');
SELECT pg_temp.is('unicode', pg_temp.sh('echo "naïve ☃ 🐘"'), 'naïve ☃ 🐘');
SELECT pg_temp.is('arithmetic', pg_temp.sh($$awk 'BEGIN {printf "%.6f %d\n", exp(1) * 100 / 7, 2^31 % 1000}'$$), '38.832598 648');
SELECT pg_temp.is('md5', pg_temp.sh('seq 1 1000 | md5sum'), md5((SELECT string_agg(g || E'\n', '' ORDER BY g) FROM generate_series(1, 1000) g)) || '  -');
SELECT pg_temp.is('clock', (abs(extract(epoch FROM now()) - pg_temp.sh('date +%s')::int) < 300)::text, 'true');
BEGIN;
SELECT pg_temp.is('rm -rf', pg_temp.sh('rm -rf /bin /etc; cat /etc/motd'), 'sh: cat: not found');
ROLLBACK;
SELECT pg_temp.is('rollback', pg_temp.sh('test -e /etc/motd && echo there'), 'there');
SELECT pg_temp.sh('x=before; echo one > /tmp/a') AS x \gset
SELECT pg_temp.sh('x=after; rm /tmp/a') AS x \gset
SELECT pg_temp.sh('x=later') AS x \gset
SELECT linux.undo(2, 'smoke') AS x \gset
SELECT pg_temp.is('undo', pg_temp.sh('echo $x; cat /tmp/a'), E'before\none');
SELECT linux.clone('smoke', 'smoke twin') AS x \gset
SELECT pg_temp.sh('x=original') AS x \gset
SELECT pg_temp.is('clone', pg_temp.sh('echo $x', 'smoke twin') || pg_temp.sh('echo $x'), 'beforeoriginal');
SELECT pg_temp.sh('sleep 1000 &') AS x \gset
SELECT pg_temp.is('processes', (SELECT string_agg(command, ',') FROM linux.processes WHERE machine = 'smoke' AND memory > 0 AND pid > 1), 'sh,sleep 1000');
DELETE FROM linux.processes WHERE machine = 'smoke' AND command = 'sleep 1000';
SELECT pg_temp.is('kill', (SELECT string_agg(command, ',') FROM linux.processes WHERE machine = 'smoke' AND memory > 0 AND pid > 1), 'sh');
INSERT INTO linux.files (machine, path, content) VALUES ('smoke', '/tmp/it''s', convert_to(repeat('new ', 2000), 'UTF8'));
SELECT pg_temp.is('insert file', pg_temp.sh('wc -c < "/tmp/it''s"'), '8000');
UPDATE linux.files SET content = 'changed' WHERE machine = 'smoke' AND path = '/tmp/it''s';
SELECT pg_temp.is('update file', pg_temp.sh('cat "/tmp/it''s"; echo'), 'changed');
SELECT pg_temp.sh('seq 1 5000 > /tmp/b; ln -s /tmp/b /tmp/c') AS x \gset
SELECT pg_temp.is('read file', (SELECT string_agg(md5(content), ' ' ORDER BY path) FROM linux.files WHERE machine = 'smoke' AND path IN ('/tmp/b', '/tmp/c')),
  md5((SELECT string_agg(g || E'\n', '' ORDER BY g) FROM generate_series(1, 5000) g)) || ' ' || md5('/tmp/b'));
DELETE FROM linux.files WHERE machine = 'smoke' AND path = '/tmp/it''s';
SELECT pg_temp.is('delete file', (SELECT count(*) FROM linux.files WHERE machine = 'smoke' AND path LIKE '/tmp/it%')::text, '0');
SELECT pg_temp.sh('poweroff -f') AS x \gset
SELECT pg_temp.is('power off', (SELECT status FROM linux.machine WHERE name = 'smoke'), 'off');
DELETE FROM linux.machine WHERE name LIKE 'smoke%';
