-- Everything below takes a machine's name, and uses the machine called 'linux' if you leave it out.

CREATE OR REPLACE FUNCTION linux.id(name text) RETURNS int LANGUAGE plpgsql STABLE AS $$
DECLARE found_id int;
BEGIN
  SELECT m.id INTO found_id FROM linux.machine m WHERE m.name = id.name;
  IF NOT FOUND THEN RAISE 'there is no machine called "%"', name USING HINT = format('SELECT linux.boot(%L);', name); END IF;
  RETURN found_id;
END $$;

-- Read and write physical memory. RAM starts at address 0 here.
CREATE OR REPLACE FUNCTION linux.peek(m int, address int8, length int) RETURNS bytea LANGUAGE sql STABLE AS $$
  SELECT substring(string_agg(COALESCE(p.bytes, decode(repeat('00', 4096), 'hex')), '' ORDER BY g.page) FROM (address & 4095)::int + 1 FOR length)
  FROM generate_series((address >> 12)::int, ((address + length - 1) >> 12)::int) g(page)
  LEFT JOIN LATERAL (
    SELECT string_agg(substring(int8send(((w & 255) << 24) | ((w & 65280) << 8) | ((w >> 8) & 65280) | (w >> 24)) FROM 5), '' ORDER BY i) AS bytes
    FROM linux.ram r, unnest(r.data) WITH ORDINALITY d(w, i) WHERE r.machine = m AND r.page = g.page
  ) p ON true
$$;

CREATE OR REPLACE FUNCTION linux.poke(m int, address int8, bytes bytea) RETURNS void LANGUAGE sql AS $$
  WITH piece AS MATERIALIZED (
    SELECT g AS page, overlay(linux.peek(m, g * 4096::int8, 4096) PLACING
             substring(bytes FROM greatest(g * 4096::int8 - address, 0)::int + 1 FOR (4096 - greatest(address - g * 4096::int8, 0))::int)
             FROM greatest(address - g * 4096::int8, 0)::int + 1) AS b
    FROM generate_series((address >> 12)::int, ((address + length(bytes) - 1) >> 12)::int) g
  )
  INSERT INTO linux.ram SELECT m, p.page, ARRAY(
      SELECT get_byte(b, i) + (get_byte(b, i + 1) << 8) + (get_byte(b, i + 2) << 16) + (get_byte(b, i + 3)::int8 << 24) FROM generate_series(0, 4092, 4) i) FROM piece p
    ON CONFLICT ON CONSTRAINT ram_pkey DO UPDATE SET data = excluded.data
$$;

-- A new machine, switched on but not yet running. The clock is set through the kernel command line.
CREATE OR REPLACE FUNCTION linux.create(name text DEFAULT 'linux', clock timestamptz DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $$
DECLARE m int;
BEGIN
  INSERT INTO linux.machine (name, status) VALUES (name, 'on') RETURNING id INTO m;
  UPDATE linux.machine SET x[11] = 2147483648 + 8176 * 4096::int8 WHERE id = m;      -- where the device tree is
  INSERT INTO linux.ram SELECT m, page, data FROM linux.firmware;
  IF clock IS NOT NULL THEN
    PERFORM linux.poke(m, 8176 * 4096 + position('epoch='::bytea IN linux.peek(m, 8176 * 4096, 4096)) + 5,
                       lpad(extract(epoch FROM clock)::int8::text, 10, '0')::bytea);
  END IF;
  RETURN m;
END $$;

-- Boot Linux, showing the console as it goes. Boots again from scratch if the machine exists.
CREATE OR REPLACE FUNCTION linux.boot(name text DEFAULT 'linux', quiet bool DEFAULT false) RETURNS text LANGUAGE plpgsql AS $$
DECLARE began timestamptz := clock_timestamp(); m int;
BEGIN
  DELETE FROM linux.machine t WHERE t.name = boot.name;
  m := linux.create(name, now());
  PERFORM linux.cpu(m, 1000000000, ' # ', NOT quiet, 40000000000);
  RETURN (SELECT format('%s is up: %s instructions in %s s', t.name, to_char(t.n, 'FM999,999,999,999'),
                        round(extract(epoch FROM clock_timestamp() - began), 1)) FROM linux.machine t WHERE t.id = m);
END $$;

-- Press keys, run until the prompt is back or nothing has happened for `patience` seconds of the machine's time,
-- and return what appeared on the screen.
CREATE OR REPLACE FUNCTION linux.type(keys text, name text DEFAULT 'linux', patience int DEFAULT 3) RETURNS text LANGUAGE plpgsql AS $$
DECLARE m int := linux.id(name);
BEGIN
  IF keys ~ '[\r\n]' THEN PERFORM linux.remember(m, keys); END IF;
  UPDATE linux.machine SET input = input || linux.to_bytes(keys) WHERE id = m;
  RETURN linux.cpu(m, 100000000000, ' # ', false, patience * 10000000::int8);
END $$;

-- Run a shell command and return its output, one row per line.
CREATE OR REPLACE FUNCTION linux.sh(command text, name text DEFAULT 'linux') RETURNS SETOF text LANGUAGE plpgsql AS $$
DECLARE
  m int := linux.id(name);
  before text := (SELECT substring(o.output FROM '[^\n]*$') FROM linux.console o WHERE o.machine = m ORDER BY o.seq DESC LIMIT 1);
  screen text := replace(linux.type(command || E'\n', name, 4000), E'\r', ''); at int := 1; c text;
BEGIN
  -- The screen starts with the command being typed, wrapped at its right edge.
  FOREACH c IN ARRAY string_to_array(command, NULL) LOOP
    IF c = E'\n' THEN at := at + CASE substr(screen, at, 3) WHEN E'\n> ' THEN 3 ELSE 1 END;
    ELSE at := at + (substr(screen, at, 1) = E'\n')::int + 1; END IF;
  END LOOP;
  at := at + 1 + (strpos(command, E'\n') = 0 AND (length(before) + length(command)) % 80 = 0 AND substr(screen, at, 2) = E'\n\n')::int;
  -- It ends with the next prompt, right after the output if that did not end its last line.
  screen := regexp_replace(substr(screen, at), '(~|/)[^\s~]* # $', '');
  RETURN QUERY SELECT l FROM string_to_table(regexp_replace(screen, E'\n$', ''), E'\n') l WHERE screen <> '';
END $$;

-- Copy a machine, running programs and all, as it is now or as it was just before a moment in linux.history.
CREATE OR REPLACE FUNCTION linux.clone(source text, name text, moment int DEFAULT NULL) RETURNS int LANGUAGE plpgsql AS $$
DECLARE r linux.machine; original int := linux.id(source);
BEGIN
  SELECT * INTO r FROM linux.machine WHERE id = original;
  r.id := nextval(pg_get_serial_sequence('linux.machine', 'id'));
  r.name := name;
  r.moment := 0;
  INSERT INTO linux.machine VALUES (r.*);
  INSERT INTO linux.ram SELECT r.id, page, data FROM linux.ram WHERE machine = original;
  INSERT INTO linux.console (machine, n, output) SELECT r.id, n, output FROM linux.console WHERE machine = original ORDER BY seq;
  INSERT INTO linux.interrupt SELECT r.id, n FROM linux.interrupt WHERE machine = original;
  INSERT INTO linux.moment SELECT r.id, t.moment, t.at, t.keys, t.cpu FROM linux.moment t WHERE t.machine = original;
  INSERT INTO linux.past SELECT r.id, p.moment, p.page, p.data FROM linux.past p WHERE p.machine = original;
  UPDATE linux.machine t SET moment = (SELECT o.moment FROM linux.machine o WHERE o.id = original) WHERE t.id = r.id;
  IF moment IS NOT NULL THEN PERFORM linux.rewind(moment, name); END IF;
  RETURN r.id;
END $$;
