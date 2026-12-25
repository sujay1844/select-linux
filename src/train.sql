-- What the compiler learns from: a boot, then everyday commands. Each round profiles whatever is still interpreted.
\set ON_ERROR_STOP on
\pset tuples_only on
CREATE OR REPLACE PROCEDURE linux.train(rounds int, threshold int DEFAULT 200) LANGUAGE plpgsql AS $$
DECLARE m int; command text; r record; began timestamptz;
BEGIN
  FOR round IN 1 .. rounds LOOP
    began := clock_timestamp();
    DELETE FROM linux.machine WHERE name = 'train';
    m := linux.create('train');
    PERFORM linux.cpu(m, 1000000000, ' # ', false, 1000000000, true);
    FOREACH command IN ARRAY ARRAY[
      'ls', 'ls -la /bin /dev /etc', 'ps', 'cat /proc/cpuinfo /proc/meminfo', 'uname -a; date; uptime; free; df',
      'for i in 1 2 3 4 5 6 7 8 9 10; do echo $i; done | sort -rn | head -3',
      'i=0; while [ $i -lt 200 ]; do i=$((i+1)); done; echo $i',
      'seq 1 500 > /tmp/n; wc /tmp/n; grep 7 /tmp/n | wc -l; tail -2 /tmp/n; sed s/1/x/g /tmp/n | md5sum',
      'awk ''{s+=$1; a[$1%7]++} END {print s, length(a)}'' /tmp/n', 'find / -name "*o*" -maxdepth 2 | grep -v proc | sort | uniq',
      'mkdir -p /tmp/d/e; cp /etc/motd /tmp/d; mv /tmp/d/motd /tmp/d/m; cat /tmp/d/m; rm -r /tmp/d; ls /tmp',
      'f() { [ $1 -lt 2 ] && echo $1 || echo $(( $(f $(($1-1))) + $(f $(($1-2))) )); }; f 5',
      'top -b -n 1 | head -5', 'gzip -c /tmp/n | gunzip | cmp - /tmp/n && echo same', 'dd if=/dev/zero of=/tmp/z bs=4k count=16; rm /tmp/*',
      'echo "obase=16; 255*3" | bc; expr 6 \* 7; printf "%05d\n" 42; test -f /init && echo yes', 'sleep 1; kill 99999; id; env | cut -d= -f1'
    ] LOOP
      UPDATE linux.machine SET input = command || E'\n' WHERE id = m;
      PERFORM linux.cpu(m, 1000000000, ' # ', false, 1000000000, true);
    END LOOP;
    SELECT * INTO r FROM linux.machine WHERE id = m;
    RAISE INFO 'round %: % instructions in % s', round, r.n, round(extract(epoch FROM clock_timestamp() - began), 1);
    SELECT * INTO r FROM linux.compile(threshold, busy => 'infinity');
    RAISE INFO '  % traces, % instructions, % MB of SQL', r.traces, r.instructions, round(r.bytes / 1e6, 1);
    COMMIT;
  END LOOP;
END $$;
