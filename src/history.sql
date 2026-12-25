-- Time travel. Memory changes are caught by triggers, so changes made by hand can be undone too.

CREATE OR REPLACE FUNCTION linux.remember_pages() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    INSERT INTO linux.past SELECT c.machine, m.moment, c.page, NULL FROM changed c JOIN linux.machine m ON m.id = c.machine WHERE m.moment > 0 ON CONFLICT DO NOTHING;
  ELSE
    INSERT INTO linux.past SELECT c.machine, m.moment, c.page, c.data FROM changed c JOIN linux.machine m ON m.id = c.machine WHERE m.moment > 0 ON CONFLICT DO NOTHING;
  END IF;
  RETURN NULL;
END $$;
CREATE OR REPLACE TRIGGER remember_new AFTER INSERT ON linux.ram REFERENCING NEW TABLE AS changed FOR EACH STATEMENT EXECUTE FUNCTION linux.remember_pages();
CREATE OR REPLACE TRIGGER remember_old AFTER UPDATE ON linux.ram REFERENCING OLD TABLE AS changed FOR EACH STATEMENT EXECUTE FUNCTION linux.remember_pages();

-- Start a new moment, and forget the ones more than linux.moments (100) ago.
CREATE OR REPLACE FUNCTION linux.remember(m int, keys text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE cpu linux.machine;
BEGIN
  UPDATE linux.machine t SET moment = t.moment + 1 WHERE t.id = m RETURNING t.* INTO cpu;
  INSERT INTO linux.moment (machine, moment, keys, cpu) VALUES (m, cpu.moment, keys, cpu);
  DELETE FROM linux.moment t WHERE t.machine = m AND t.moment <= cpu.moment - COALESCE(NULLIF(current_setting('linux.moments', true), ''), '100')::int;
END $$;

CREATE OR REPLACE VIEW linux.history AS
  SELECT m.name AS machine, t.moment, t.at, rtrim(t.keys, E'\n') AS command,
         (SELECT count(*) FROM linux.past p WHERE p.machine = t.machine AND p.moment = t.moment) * 4096 AS changed
  FROM linux.moment t JOIN linux.machine m ON m.id = t.machine ORDER BY m.name, t.moment;

-- Put a machine back to just before the command at `moment` in linux.history was typed.
CREATE OR REPLACE FUNCTION linux.rewind(moment int, name text DEFAULT 'linux') RETURNS text LANGUAGE plpgsql AS $$
DECLARE m int := linux.id(name); r linux.moment;
BEGIN
  SELECT * INTO r FROM linux.moment t WHERE t.machine = m AND t.moment = rewind.moment;
  IF NOT FOUND THEN RAISE 'machine "%" has no moment %', name, moment USING HINT = 'SELECT * FROM linux.history;'; END IF;
  UPDATE linux.machine SET moment = 0 WHERE id = m;             -- going back is not itself a change to remember
  DELETE FROM linux.ram t USING linux.past p WHERE t.machine = m AND p.machine = m AND p.moment >= r.moment AND t.page = p.page AND p.data IS NULL;
  INSERT INTO linux.ram SELECT * FROM (
    SELECT DISTINCT ON (p.page) m, p.page, p.data FROM linux.past p WHERE p.machine = m AND p.moment >= r.moment ORDER BY p.page, p.moment) q WHERE q.data IS NOT NULL
    ON CONFLICT ON CONSTRAINT ram_pkey DO UPDATE SET data = excluded.data;
  UPDATE linux.machine t SET (pc, x, prv, sstatus, sie, sip, stvec, sscratch, sepc, scause, stval, scounteren, satp, resv, n, skew, timecmp, input, status, moment) =
    (SELECT (r.cpu).pc, (r.cpu).x, (r.cpu).prv, (r.cpu).sstatus, (r.cpu).sie, (r.cpu).sip, (r.cpu).stvec, (r.cpu).sscratch, (r.cpu).sepc, (r.cpu).scause, (r.cpu).stval,
            (r.cpu).scounteren, (r.cpu).satp, (r.cpu).resv, (r.cpu).n, (r.cpu).skew, (r.cpu).timecmp, (r.cpu).input, (r.cpu).status, r.moment - 1) WHERE t.id = m;
  DELETE FROM linux.moment t WHERE t.machine = m AND t.moment >= r.moment;
  DELETE FROM linux.console t WHERE t.machine = m AND t.n > (r.cpu).n;
  DELETE FROM linux.interrupt t WHERE t.machine = m AND t.n > (r.cpu).n;
  RETURN format('%s is back to %s, before: %s', name, to_char(r.at, 'HH24:MI:SS'), rtrim(r.keys, E'\n'));
END $$;

CREATE OR REPLACE FUNCTION linux.undo(commands int DEFAULT 1, name text DEFAULT 'linux') RETURNS text LANGUAGE sql AS $$
  SELECT linux.rewind(t.moment - commands + 1, t.name) FROM linux.machine t WHERE t.id = linux.id(undo.name)
$$;
