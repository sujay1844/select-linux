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

CREATE OR REPLACE FUNCTION linux.poke(m int, address int8, bytes bytea) RETURNS void LANGUAGE plpgsql AS $$
DECLARE at int8; page_ int; word int; shift int; words int8[];
BEGIN
  FOR i IN 0 .. length(bytes) - 1 LOOP
    at := address + i;
    IF page_ IS DISTINCT FROM at >> 12 THEN
      IF page_ IS NOT NULL THEN UPDATE linux.ram SET data = words WHERE machine = m AND page = page_; END IF;
      page_ := at >> 12;
      INSERT INTO linux.ram VALUES (m, page_, array_fill(0::int8, ARRAY[1024])) ON CONFLICT DO NOTHING;
      SELECT data INTO words FROM linux.ram WHERE machine = m AND page = page_;
    END IF;
    word := (at & 4095) / 4 + 1; shift := (at & 3) * 8;
    words[word] := (words[word] & ~(255::int8 << shift)) | (get_byte(bytes, i)::int8 << shift);
  END LOOP;
  UPDATE linux.ram SET data = words WHERE machine = m AND page = page_;
END $$;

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
  PERFORM linux.remember(m, keys);
  UPDATE linux.machine SET input = input || linux.to_bytes(keys) WHERE id = m;
  RETURN linux.cpu(m, 100000000000, ' # ', false, patience * 10000000::int8);
END $$;

-- Run a shell command and return its output, one row per line.
CREATE OR REPLACE FUNCTION linux.sh(command text, name text DEFAULT 'linux') RETURNS SETOF text LANGUAGE plpgsql AS $$
DECLARE lines text[] := string_to_array(replace(linux.type(command || E'\n', name, 4000), E'\r', ''), E'\n');
BEGIN
  -- The first line is the command being typed, and the last is the next prompt.
  RETURN QUERY SELECT l FROM unnest(lines[2 + regexp_count(command, E'\n') : cardinality(lines) - 1]) l;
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
