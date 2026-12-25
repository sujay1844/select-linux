-- Everything below takes a machine's name, and uses the machine called 'linux' if you leave it out.

CREATE OR REPLACE FUNCTION linux.id(name text) RETURNS int LANGUAGE plpgsql STABLE AS $$
DECLARE found_id int;
BEGIN
  SELECT m.id INTO found_id FROM linux.machine m WHERE m.name = id.name;
  IF NOT FOUND THEN RAISE 'there is no machine called "%"', name USING HINT = format('SELECT linux.boot(%L);', name); END IF;
  RETURN found_id;
END $$;

-- A new machine, switched on but not yet running.
CREATE OR REPLACE FUNCTION linux.create(name text DEFAULT 'linux') RETURNS int LANGUAGE plpgsql AS $$
DECLARE m int;
BEGIN
  INSERT INTO linux.machine (name, status) VALUES (name, 'on') RETURNING id INTO m;
  UPDATE linux.machine SET x[11] = 2147483648 + 8176 * 4096::int8 WHERE id = m;      -- where the device tree is
  INSERT INTO linux.ram SELECT m, page, data FROM linux.firmware;
  RETURN m;
END $$;

-- Boot Linux, showing the console as it goes. Boots again from scratch if the machine exists.
CREATE OR REPLACE FUNCTION linux.boot(name text DEFAULT 'linux', quiet bool DEFAULT false) RETURNS text LANGUAGE plpgsql AS $$
DECLARE began timestamptz := clock_timestamp(); m int;
BEGIN
  DELETE FROM linux.machine t WHERE t.name = boot.name;
  m := linux.create(name);
  PERFORM linux.cpu(m, 1000000000, ' # ', NOT quiet, 50000000);
  RETURN (SELECT format('%s is up: %s instructions in %s s', t.name, to_char(t.n, 'FM999,999,999,999'),
                        round(extract(epoch FROM clock_timestamp() - began), 1)) FROM linux.machine t WHERE t.id = m);
END $$;

-- Press keys, run until the machine has nothing left to do, and return what appeared on the screen.
CREATE OR REPLACE FUNCTION linux.type(keys text, name text DEFAULT 'linux', max_instructions int8 DEFAULT 10000000000) RETURNS text LANGUAGE plpgsql AS $$
DECLARE m int := linux.id(name);
BEGIN
  UPDATE linux.machine SET input = input || linux.to_bytes(keys) WHERE id = m;
  RETURN linux.cpu(m, max_instructions, ' # ', false, 50000000);
END $$;

-- Run a shell command and return its output, one row per line.
CREATE OR REPLACE FUNCTION linux.sh(command text, name text DEFAULT 'linux') RETURNS SETOF text LANGUAGE plpgsql AS $$
DECLARE lines text[] := string_to_array(replace(linux.type(command || E'\n', name), E'\r', ''), E'\n');
BEGIN
  -- The first line is the command being typed, and the last is the next prompt.
  RETURN QUERY SELECT l FROM unnest(lines[2 + regexp_count(command, E'\n') : cardinality(lines) - 1]) l;
END $$;

-- Copy a machine, running programs and all.
CREATE OR REPLACE FUNCTION linux.clone(source text, name text) RETURNS int LANGUAGE plpgsql AS $$
DECLARE r linux.machine; original int := linux.id(source);
BEGIN
  SELECT * INTO r FROM linux.machine WHERE id = original;
  r.id := nextval(pg_get_serial_sequence('linux.machine', 'id'));
  r.name := name;
  INSERT INTO linux.machine VALUES (r.*);
  INSERT INTO linux.ram SELECT r.id, page, data FROM linux.ram WHERE machine = original;
  INSERT INTO linux.console (machine, n, output) SELECT r.id, n, output FROM linux.console WHERE machine = original ORDER BY seq;
  INSERT INTO linux.interrupt SELECT r.id, n FROM linux.interrupt WHERE machine = original;
  RETURN r.id;
END $$;
