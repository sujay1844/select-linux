-- SELECT * FROM linux;

-- The console's text as a terminal would show it, booting the machine if there isn't one yet.
CREATE OR REPLACE FUNCTION linux.screen(name text DEFAULT 'linux') RETURNS SETOF text LANGUAGE plpgsql AS $$
DECLARE m int; t text;
BEGIN
  IF NOT EXISTS (SELECT FROM linux.machine m WHERE m.name = screen.name) THEN PERFORM linux.boot(name, true); END IF;
  m := linux.id(name);                -- in the query below, the planner would look for it as of before the boot
  SELECT string_agg(c.output, '' ORDER BY c.seq) INTO t FROM linux.console c WHERE c.machine = m;
  RETURN QUERY SELECT l FROM string_to_table(regexp_replace(t, E'\r|\x1b\\[[0-9;?]*[A-Za-z]|\x1b.', '', 'g'), E'\n') l;
END $$;

-- INSERT runs what it is given in the shell, and RETURNING gives the output.
CREATE OR REPLACE FUNCTION linux.insert_command() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NOT EXISTS (SELECT FROM linux.machine m WHERE m.name = 'linux') THEN PERFORM linux.boot(quiet => true); END IF;
  NEW.linux := (SELECT string_agg(l, E'\n') FROM linux.sh(NEW.linux) l);
  RETURN NEW;
END $$;

-- The view goes in the public schema, so that it needs no prefix, if we may create things there.
DO $do$ BEGIN
  IF has_schema_privilege('public', 'CREATE') THEN
    CREATE OR REPLACE VIEW public.linux AS SELECT s AS linux FROM linux.screen() s;
    CREATE OR REPLACE TRIGGER run INSTEAD OF INSERT ON public.linux FOR EACH ROW EXECUTE FUNCTION linux.insert_command();
  END IF;
END $do$;
