-- Looking inside a machine, running or not, by following the kernel's own data structures through the ram table.

CREATE OR REPLACE FUNCTION linux.at(name text) RETURNS int8 LANGUAGE sql STABLE AS $$ SELECT l.value FROM linux.layout l WHERE l.name = at.name $$;

-- A 32-bit word at a kernel address. The kernel sees physical memory at 0xC0000000.
CREATE OR REPLACE FUNCTION linux.word(m int, address int8) RETURNS int8 LANGUAGE sql STABLE AS $$
  SELECT COALESCE((SELECT data[((address & 4095) >> 2)::int + 1] FROM linux.ram WHERE machine = m AND page = ((address - 3221225472) >> 12)::int), 0)
$$;
CREATE OR REPLACE FUNCTION linux.long(m int, address int8) RETURNS int8 LANGUAGE sql STABLE AS $$
  SELECT linux.word(m, address) | (linux.word(m, address + 4) << 32)
$$;

-- Text that ends with a zero byte, at a kernel address.
CREATE OR REPLACE FUNCTION linux.string(m int, address int8, longest int DEFAULT 256) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT linux.from_bytes(convert_from(substring(b FROM 1 FOR CASE position('\x00'::bytea IN b) WHEN 0 THEN longest ELSE position('\x00'::bytea IN b) - 1 END), 'LATIN1'))
  FROM linux.peek(m, address - 3221225472, longest) b
$$;

-- A process's memory, through its page tables. Bytes that are not in RAM come back as zeros.
CREATE OR REPLACE FUNCTION linux.peek_process(m int, mm int8, address int8, length int) RETURNS bytea LANGUAGE plpgsql STABLE AS $$
DECLARE result bytea := ''; pte int8; n int;
BEGIN
  WHILE length > 0 LOOP
    n := least(length, 4096 - (address & 4095)::int);
    pte := linux.word(m, linux.word(m, mm + linux.at('mm_pgd')) + (address >> 22) * 4);
    IF pte & 1 = 1 THEN pte := linux.word(m, ((pte >> 10) << 12) + 1073741824 + ((address >> 12) & 1023) * 4); END IF;
    result := result || CASE WHEN pte & 1 = 1 THEN linux.peek(m, ((pte >> 10) << 12) - 2147483648 + (address & 4095), n) ELSE decode(repeat('00', n), 'hex') END;
    address := address + n; length := length - n;
  END LOOP;
  RETURN result;
END $$;

CREATE OR REPLACE FUNCTION linux.tasks(m int) RETURNS SETOF int8 LANGUAGE plpgsql STABLE AS $$
DECLARE first int8 := linux.at('init_task'); task int8 := first; tasks int8 := linux.at('task_tasks');
BEGIN
  LOOP
    task := linux.word(m, task + tasks) - tasks;
    EXIT WHEN task = first OR task < 3221225472;
    RETURN NEXT task;
  END LOOP;
END $$;

CREATE OR REPLACE FUNCTION linux.command_line(m int, task int8) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT CASE WHEN mm = 0 THEN format('[%s]', linux.string(m, task + linux.at('task_comm'), 16))
    ELSE rtrim(replace(convert_from(replace(encode(linux.peek_process(m, mm, first, least(last - first, 4096)::int), 'escape'), '\000', ' ')::bytea, 'LATIN1'), E'\n', ' ')) END
  FROM (SELECT mm, linux.word(m, mm + linux.at('mm_arg_start')) AS first, linux.word(m, mm + linux.at('mm_arg_end')) AS last
        FROM linux.word(m, task + linux.at('task_mm')) mm) q
$$;

CREATE OR REPLACE VIEW linux.processes AS
  SELECT m.name AS machine,
         linux.word(m.id, t + linux.at('task_tgid'))::int AS pid,
         linux.word(m.id, linux.word(m.id, t + linux.at('task_parent')) + linux.at('task_tgid'))::int AS parent,
         linux.word(m.id, linux.word(m.id, t + linux.at('task_cred')) + linux.at('cred_uid'))::int AS uid,
         CASE WHEN state = 0 THEN 'running' WHEN state & 1026 = 1026 THEN 'idle' WHEN state & 1 = 1 THEN 'sleeping' WHEN state & 2 = 2 THEN 'waiting' ELSE 'stopped' END AS state,
         linux.long(m.id, t + linux.at('task_utime')) / 1000000 * interval '1 ms' AS user_time,
         linux.long(m.id, t + linux.at('task_stime')) / 1000000 * interval '1 ms' AS system_time,
         CASE WHEN linux.word(m.id, t + linux.at('task_mm')) <> 0
              THEN linux.word(m.id, linux.word(m.id, t + linux.at('task_mm')) + linux.at('mm_total_vm')) * 4096 END AS memory,
         linux.command_line(m.id, t) AS command
  FROM linux.machine m, linux.tasks(m.id) t, LATERAL (SELECT linux.word(m.id, t + linux.at('task_state')) AS state) q;

-- Every file in the file tree. The disk is in memory, so this is the whole disk.
CREATE OR REPLACE FUNCTION linux.walk(m int) RETURNS TABLE (path text, inode int8, filesystem text) LANGUAGE plpgsql STABLE AS $$
DECLARE
  o_child constant int8 := linux.at('mount_child'); o_sib constant int8 := linux.at('dentry_sib');
  ns int8 := linux.word(m, linux.word(m, linux.at('init_task') + linux.at('task_nsproxy')) + linux.at('nsproxy_mnt_ns'));
  mounts int8[] := ARRAY[linux.word(m, ns + linux.at('mnt_ns_root'))]; points int8[]; roots int8[]; types text[];
  dentries int8[]; paths text[]; kinds text[]; node int8; dentry int8; i int := 1; j int; at_ int8;
BEGIN
  IF mounts[1] < 3221225472 THEN RETURN; END IF;                    -- not booted that far
  WHILE i <= cardinality(mounts) LOOP                               -- the mount tree
    points[i] := linux.word(m, mounts[i] + linux.at('mount_mountpoint'));
    roots[i] := linux.word(m, mounts[i] + linux.at('mount_root'));
    types[i] := linux.string(m, linux.word(m, linux.word(m, linux.word(m, mounts[i] + linux.at('mount_sb')) + linux.at('sb_type')) + linux.at('fstype_name')), 16);
    at_ := mounts[i] + linux.at('mount_mounts');
    node := linux.word(m, at_);
    WHILE node <> at_ LOOP mounts := mounts || (node - o_child); node := linux.word(m, node); END LOOP;
    i := i + 1;
  END LOOP;
  dentries := roots[1:1]; paths := ARRAY['']; kinds := types[1:1]; i := 1;
  WHILE i <= cardinality(dentries) LOOP                             -- the directory tree
    dentry := dentries[i]; filesystem := kinds[i];
    IF i > 1 THEN
      j := array_position(points, dentry);
      IF j IS NOT NULL THEN dentry := roots[j]; filesystem := types[j]; END IF;
    END IF;
    inode := linux.word(m, dentry + linux.at('dentry_inode'));
    IF inode <> 0 THEN
      path := COALESCE(NULLIF(paths[i], ''), '/');
      RETURN NEXT;
      node := CASE WHEN filesystem = 'proc' THEN 0 ELSE linux.word(m, dentry + linux.at('dentry_children')) END;
      WHILE node <> 0 LOOP
        dentries := dentries || (node - o_sib); kinds := kinds || filesystem;
        paths := paths || (paths[i] || '/' || linux.string(m, linux.word(m, node - o_sib + linux.at('dentry_name')), linux.word(m, node - o_sib + linux.at('dentry_len'))::int));
        node := linux.word(m, node);
      END LOOP;
    END IF;
    i := i + 1;
  END LOOP;
END $$;

-- The RAM pages that hold a file's contents, from the kernel's page cache.
CREATE OR REPLACE FUNCTION linux.file_pages(m int, inode int8) RETURNS TABLE (index int, page int) LANGUAGE plpgsql STABLE AS $$
DECLARE
  entries int8[] := ARRAY[linux.word(m, inode + linux.at('inode_pages'))]; starts int[] := ARRAY[0]; i int := 1; e int8; shift int;
  first_page int8 := linux.word(m, linux.at('mem_map'));
BEGIN
  WHILE i <= cardinality(entries) LOOP
    e := entries[i];
    IF e & 3 = 2 AND e > 4096 THEN                                   -- a tree node with 64 slots
      shift := linux.word(m, e - 2 + linux.at('xa_node_shift')) & 255;
      FOR slot IN 0 .. 63 LOOP
        entries := entries || linux.word(m, e - 2 + linux.at('xa_node_slots') + slot * 4); starts := starts || (starts[i] + (slot << shift));
      END LOOP;
    ELSIF e & 3 = 0 AND e <> 0 THEN
      index := starts[i]; page := (e - first_page) / linux.at('page_size');
      RETURN NEXT;
    END IF;
    i := i + 1;
  END LOOP;
END $$;

CREATE OR REPLACE FUNCTION linux.content(m int, inode int8) RETURNS bytea LANGUAGE sql STABLE AS $$
  SELECT CASE linux.word(m, inode + linux.at('inode_mode')) & 61440
    WHEN 32768 THEN COALESCE((
      SELECT substring(string_agg(COALESCE(linux.peek(m, p.page * 4096::int8, 4096), decode(repeat('00', 4096), 'hex')), '' ORDER BY g) FROM 1 FOR size::int)
      FROM generate_series(0, ((size - 1) / 4096)::int) g LEFT JOIN linux.file_pages(m, inode) p ON p.index = g), '')
    WHEN 40960 THEN convert_to(linux.string(m, linux.word(m, inode + linux.at('inode_link'))), 'UTF8')
  END
  FROM linux.long(m, inode + linux.at('inode_size')) size
$$;

CREATE OR REPLACE VIEW linux.files AS
  SELECT m.name AS machine, f.path,
         CASE mode & 61440 WHEN 32768 THEN 'file' WHEN 16384 THEN 'directory' WHEN 40960 THEN 'link' WHEN 8192 THEN 'device' WHEN 24576 THEN 'disk' ELSE 'other' END AS type,
         to_char(((mode >> 6) & 7) * 100 + ((mode >> 3) & 7) * 10 + (mode & 7), 'FM000') AS permissions,
         linux.word(m.id, f.inode + linux.at('inode_uid'))::int AS uid,
         CASE WHEN mode & 61440 = 32768 THEN linux.long(m.id, f.inode + linux.at('inode_size')) END AS size,
         to_timestamp(linux.long(m.id, f.inode + linux.at('inode_mtime'))) AS modified,
         f.filesystem,
         linux.content(m.id, f.inode) AS content
  FROM linux.machine m, linux.walk(m.id) f, LATERAL (SELECT linux.word(m.id, f.inode + linux.at('inode_mode')) & 65535 AS mode) q;

-- Changes through the views.
CREATE OR REPLACE FUNCTION linux.change_view() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_TABLE_NAME = 'processes' THEN
    PERFORM linux.sh('kill -9 ' || OLD.pid, OLD.machine);
    RETURN OLD;
  END IF;
  IF TG_OP = 'DELETE' THEN
    PERFORM linux.sh('rm -rf ' || linux.quote(OLD.path), OLD.machine);
    RETURN OLD;
  END IF;
  IF TG_OP = 'INSERT' THEN
    NEW.machine := COALESCE(NEW.machine, 'linux');
    PERFORM linux.write_file(NEW.path, COALESCE(NEW.content, ''), NEW.machine);
    IF NEW.permissions IS NOT NULL THEN PERFORM linux.sh(format('chmod %s %s', linux.quote(NEW.permissions), linux.quote(NEW.path)), NEW.machine); END IF;
    RETURN NEW;
  END IF;
  IF NEW.path <> OLD.path THEN PERFORM linux.sh(format('mv %s %s', linux.quote(OLD.path), linux.quote(NEW.path)), OLD.machine); END IF;
  IF NEW.content IS DISTINCT FROM OLD.content THEN PERFORM linux.write_file(NEW.path, NEW.content, OLD.machine); END IF;
  IF NEW.permissions <> OLD.permissions THEN PERFORM linux.sh(format('chmod %s %s', linux.quote(NEW.permissions), linux.quote(NEW.path)), OLD.machine); END IF;
  RETURN NEW;
END $$;
CREATE OR REPLACE FUNCTION linux.quote(t text) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT '''' || replace(t, '''', '''\''''') || '''' $$;

-- Write a file. The shell makes it the right size, unless it is already, and then its pages change under the kernel's nose.
CREATE OR REPLACE FUNCTION linux.write_file(path text, content bytea, name text DEFAULT 'linux') RETURNS void LANGUAGE plpgsql AS $$
DECLARE m int := linux.id(name); size int := length(content); inode int8; answer text;
BEGIN
  SELECT f.inode INTO inode FROM linux.walk(m) f WHERE f.path = write_file.path;
  IF NOT FOUND OR size <> linux.long(m, inode + linux.at('inode_size')) OR (size + 4095) / 4096 <> (SELECT count(*) FROM linux.file_pages(m, inode)) THEN
    SELECT string_agg(l, E'\n') INTO answer FROM linux.sh(format('dd if=/dev/zero of=%2$s bs=%1$s count=%3$s 2>&-', greatest(size, 1), linux.quote(path), least(size, 1)), name) l;
    IF answer <> '' THEN RAISE '%', answer; END IF;
    SELECT f.inode INTO STRICT inode FROM linux.walk(m) f WHERE f.path = write_file.path;
  END IF;
  PERFORM linux.poke(m, p.page * 4096::int8, substring(content FROM p.index * 4096 + 1 FOR 4096)) FROM linux.file_pages(m, inode) p WHERE p.index * 4096 < size;
END $$;

CREATE OR REPLACE TRIGGER change INSTEAD OF DELETE ON linux.processes FOR EACH ROW EXECUTE FUNCTION linux.change_view();
CREATE OR REPLACE TRIGGER change INSTEAD OF INSERT OR UPDATE OR DELETE ON linux.files FOR EACH ROW EXECUTE FUNCTION linux.change_view();
