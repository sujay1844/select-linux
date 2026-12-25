-- Power on a new machine.
CREATE FUNCTION linux.create(name text) RETURNS int LANGUAGE plpgsql AS $$
DECLARE m int;
BEGIN
  INSERT INTO linux.machine (name, status) VALUES (name, 'on') RETURNING id INTO m;
  UPDATE linux.machine SET x[11] = 2147483648 + 8176 * 4096 WHERE id = m;      -- where the device tree is
  INSERT INTO linux.ram SELECT m, page, data FROM linux.firmware;
  RETURN m;
END $$;

-- Copy a machine, running programs and all.
CREATE FUNCTION linux.clone(source text, name text) RETURNS int LANGUAGE plpgsql AS $$
DECLARE r linux.machine; original int;
BEGIN
  SELECT * INTO STRICT r FROM linux.machine t WHERE t.name = source;
  original := r.id;
  r.id := nextval(pg_get_serial_sequence('linux.machine', 'id'));
  r.name := clone.name;
  INSERT INTO linux.machine VALUES (r.*);
  INSERT INTO linux.ram SELECT r.id, page, data FROM linux.ram WHERE machine = original;
  INSERT INTO linux.console (machine, n, output) SELECT r.id, n, output FROM linux.console WHERE machine = original ORDER BY seq;
  INSERT INTO linux.interrupt SELECT r.id, n FROM linux.interrupt WHERE machine = original;
  RETURN r.id;
END $$;
