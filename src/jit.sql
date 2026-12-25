-- A just-in-time compiler in SQL. It reads RISC-V machine code, follows the paths programs actually take,
-- and writes them as PL/pgSQL. Each path becomes a "trace": one entry, side exits, and no per-instruction dispatch.

-- SQL for a RISC-V branch condition (f3 as encoded in the instruction). Registers hold unsigned values.
CREATE FUNCTION linux.condition(f3 int, a text, b text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE f3
    WHEN 0 THEN format('%s = %s', a, b) WHEN 1 THEN format('%s <> %s', a, b)
    WHEN 6 THEN format('%s < %s', a, b) WHEN 7 THEN format('%s >= %s', a, b)
    WHEN 4 THEN CASE b WHEN '0::int8' THEN a || ' >= 2147483648' ELSE format('(%s # 2147483648) < (%s # 2147483648)', a, b) END
    WHEN 5 THEN CASE b WHEN '0::int8' THEN a || ' < 2147483648' ELSE format('(%s # 2147483648) >= (%s # 2147483648)', a, b) END
  END
$$;

-- Word index in RAM of a virtual address, NULL if its translation is unknown.
CREATE FUNCTION linux.locate(base text, off int8, pages text) RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
  IF off <> 0 THEN base := format('(%s %s %s)', base, CASE WHEN off > 0 THEN '+' ELSE '-' END, abs(off)); END IF;
  RETURN format('(%s >> 2)::int4 + %s[(%1$s >> 12)::int4]', base, pages);
END $$;

-- Binary decision tree over traces lo to hi, split so that busy ones are reached in fewer comparisons.
CREATE FUNCTION linux.tree(total float8[], lo int, hi int) RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE half float8; mid int;
BEGIN
  IF lo = hi THEN RETURN format('@%s@', lo); END IF;
  half := (COALESCE(total[lo - 1], 0) + total[hi]) / 2;
  mid := lo;
  WHILE mid < hi - 1 AND total[mid] < half LOOP mid := mid + 1; END LOOP;
  RETURN format('IF t <= %s THEN ', mid) || linux.tree(total, lo, mid) || 'ELSE ' || linux.tree(total, mid + 1, hi) || 'END IF; ';
END $$;

-- Store pending register values in their variables, newest first: a value may have been built from an older one,
-- and so read the variable that the older one is about to overwrite.
CREATE FUNCTION linux.spill(val text[], def int[], site text[], which int8) RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE result text := ''; newest int; r int;
BEGIN
  LOOP
    newest := 0;
    FOR i IN 1 .. 31 LOOP
      IF val[i] IS NOT NULL AND (which >> i) & 1 = 1 AND def[i] > newest THEN newest := def[i]; r := i; END IF;
    END LOOP;
    IF newest = 0 THEN RETURN result; END IF;
    result := result || format('x%s := %s;%s', r, val[r], COALESCE(site[r], ' '));
    which := which & ~(1::int8 << r);
  END LOOP;
END $$;

CREATE FUNCTION linux.address_of(key int) RETURNS int8 LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN key >= 1048576 THEN 3221225472 + (key - 1048576)::int8 * 4 ELSE key::int8 * 4 END
$$;

-- Memory accesses rely on two properties of PL/pgSQL. An unknown address translation is NULL, which makes the whole
-- expression NULL, and assigning NULL to a variable declared NOT NULL is an error that names the variable. So a page
-- fault costs nothing until it happens. Each statement that can fault assigns a variable no other such statement in
-- its trace does, and its line ends in a comment that says where to resume: an address, plus 2^32 times the number
-- of instructions of the path that come before it.

-- Translate one path. follow[i] is where the path goes after instruction i. finish is the key it leaves to,
-- 0 if it leaves through a register, or -1 if it goes back to its start. Exits are written @key@ for the caller to fill in.
CREATE FUNCTION linux.translate(keys int[], irs int8[], follow int[], finish int) RETURNS text LANGUAGE plpgsql IMMUTABLE AS $translate$
DECLARE
  len int := cardinality(keys);
  kernel bool := keys[1] >= 1048576;
  rmem text := CASE WHEN kernel THEN 'kr' ELSE 'ur' END;
  wmem text := CASE WHEN kernel THEN 'kw' ELSE 'uw' END;
  jump text := format(' t := COALESCE(entry[(pc >> 2)::int4%s], @COLD@);', CASE WHEN kernel THEN ' - 804257792' END);
  body text := ''; stmt text;
  -- Per instruction: registers read and written, and whether its result reached the register variable.
  reads int8[]; writes int[]; done bool[] := array_fill(false, ARRAY[len]);
  -- Per register: a value not stored in its variable yet. raw is right in its low 32 bits, val in all 64.
  raw text[] := array_fill(NULL::text, ARRAY[32], ARRAY[0]); val text[] := raw; test text[] := raw;
  con int8[] := array_fill(NULL::int8, ARRAY[32], ARRAY[0]);      -- value, if constant
  mag int[] := array_fill(32, ARRAY[32], ARRAY[0]);               -- raw fits in this many bits
  def int[] := array_fill(0, ARRAY[32], ARRAY[0]);                -- instruction that made the value
  first int[] := array_fill(0, ARRAY[32], ARRAY[0]);              -- earliest instruction folded into it
  dep int8[] := array_fill(0::int8, ARRAY[32], ARRAY[0]);         -- register variables it reads
  site text[] := raw;                                             -- end of line comment, if it can fault
  sited bool[] := array_fill(false, ARRAY[32], ARRAY[0]);         -- a statement that can fault already assigns it
  ram bool[] := array_fill(false, ARRAY[32], ARRAY[0]);           -- it includes a load
  -- Per base register: a word index into RAM, already checked, good for offsets low to high. One set each for loads and stores.
  near_load text[] := raw; load_low int[] := def; load_high int[] := def;
  near_store text[] := raw; store_low int[] := def; store_high int[] := def; nears int := 0; near text; low int; high int;
  -- The current instruction.
  ir int8; op int; f3 int; f7 int; rd int; rs1 int; rs2 int; imm int8; pc int8; prev int := 0;
  s1 text; r1 text; s2 text; r2 text; c1 int8; c2 int8; g1 int; g2 int; d1 int8; d2 int8; f int; temps int := 0;
  -- Its result.
  e text; wide bool; g int; c int8; cnd text; loaded bool; from_ram bool;
  pend int8; keep int8; seen int8; written int8; next_def int; uses int; safe bool; base text; off int8; at text; sh text; nv text; mark text; writing bool;
  i int; j int; k int; r int; n int;
BEGIN
  FOR i IN 1 .. len LOOP
    ir := irs[i]; op := ir & 127; f3 := (ir >> 12) & 7;
    reads[i] := (CASE WHEN op IN (19, 3, 35, 99, 51, 103, 47) OR op = 115 AND f3 < 4 THEN 1::int8 << ((ir >> 15) & 31)::int ELSE 0 END
              | CASE WHEN op IN (35, 99, 51, 47) THEN 1::int8 << ((ir >> 20) & 31)::int ELSE 0 END) & ~1::int8;
    writes[i] := CASE WHEN op IN (35, 99, 15) THEN 0 ELSE (ir >> 7) & 31 END;
  END LOOP;

  FOR i IN 1 .. len LOOP
    ir := irs[i]; op := ir & 127; f3 := (ir >> 12) & 7; f7 := ir >> 25;
    rd := writes[i]; rs1 := (ir >> 15) & 31; rs2 := (ir >> 20) & 31; pc := linux.address_of(keys[i]);
    imm := ((ir >> 20) # 2048) - 2048;
    IF op = 35 THEN imm := ((((ir >> 25) << 5) | ((ir >> 7) & 31)) # 2048) - 2048; END IF;
    CONTINUE WHEN op = 15 OR (op = 111 AND rd = 0);

    -- Decide what has to be stored before this instruction: values built on a register it overwrites, values read
    -- from RAM if it writes there, everything before atomics and control registers, and all but the operands before memory accesses that may fault.
    near := NULL;
    IF (op = 3 OR op = 35) AND f3 = 2 THEN
      IF op = 3 AND imm BETWEEN load_low[rs1] AND load_high[rs1] THEN near := near_load[rs1]; low := load_low[rs1];
      ELSIF op = 35 AND imm BETWEEN store_low[rs1] AND store_high[rs1] THEN near := near_store[rs1]; low := store_low[rs1]; END IF;
    END IF;
    pend := 0; keep := 0;
    FOR r IN 1 .. 31 LOOP
      IF val[r] IS NOT NULL THEN
        pend := pend | (1::int8 << r);
        IF (rd > 0 AND r <> rd AND (dep[r] >> rd) & 1 = 1) OR (op = 35 AND ram[r]) THEN keep := -1; END IF;
      END IF;
    END LOOP;
    IF pend <> 0 AND (keep = -1 OR op IN (47, 115) OR (op IN (3, 35) AND near IS NULL) OR (op = 103 AND site[rs1] IS NOT NULL)) THEN
      IF keep = -1 OR op NOT IN (3, 35) THEN keep := 0;
      ELSE
        keep := pend & reads[i];
        f := i;
        FOR r IN 1 .. 31 LOOP
          IF (keep >> r) & 1 = 1 THEN
            f := least(f, first[r]);
            IF dep[r] & pend & ~keep <> 0 THEN keep := 0; END IF;
          END IF;
        END LOOP;
        -- After a fault everything from instruction f on runs again. That is only safe if no register or memory
        -- it starts from has been changed since.
        IF keep <> 0 THEN
          seen := 0; written := 0;
          FOR j IN f .. i LOOP
            seen := seen | (reads[j] & ~written);
            written := written | (1::int8 << writes[j]);
            IF j < i AND irs[j] & 127 = 35 THEN keep := 0; END IF;
          END LOOP;
          FOR j IN f .. i - 1 LOOP
            r := writes[j];
            IF r > 0 AND (seen >> r) & 1 = 1 AND (done[j] OR (def[r] = j AND val[r] IS NOT NULL AND (keep >> r) & 1 = 0)) THEN keep := 0; END IF;
          END LOOP;
        END IF;
      END IF;
      IF pend & ~keep <> 0 THEN
        body := body || linux.spill(val, def, site, pend & ~keep) || E'\n';
        FOR r IN 1 .. 31 LOOP
          IF ((pend & ~keep) >> r) & 1 = 1 THEN sited[r] := sited[r] OR site[r] IS NOT NULL; val[r] := NULL; raw[r] := NULL; test[r] := NULL; site[r] := NULL; ram[r] := false; mag[r] := 32; done[def[r]] := true; END IF;
        END LOOP;
      END IF;
    END IF;

    -- Operands.
    c1 := CASE rs1 WHEN 0 THEN 0 ELSE con[rs1] END; c2 := CASE rs2 WHEN 0 THEN 0 ELSE con[rs2] END;
    s1 := COALESCE(c1 || '::int8', val[rs1], 'x' || rs1); s2 := COALESCE(c2 || '::int8', val[rs2], 'x' || rs2);
    r1 := COALESCE(c1 || '::int8', raw[rs1], 'x' || rs1); r2 := COALESCE(c2 || '::int8', raw[rs2], 'x' || rs2);
    g1 := CASE WHEN c1 IS NULL THEN mag[rs1] ELSE 32 END; g2 := CASE WHEN c2 IS NULL THEN mag[rs2] ELSE 32 END;
    d1 := CASE WHEN c1 IS NOT NULL THEN 0 WHEN val[rs1] IS NULL THEN 1::int8 << rs1 ELSE dep[rs1] END;
    d2 := CASE WHEN c2 IS NOT NULL THEN 0 WHEN val[rs2] IS NULL THEN 1::int8 << rs2 ELSE dep[rs2] END;
    f := i;
    IF reads[i] >> rs1 & 1 = 1 AND val[rs1] IS NOT NULL THEN f := least(f, first[rs1]); END IF;
    IF op IN (35, 51, 99, 47) AND val[rs2] IS NOT NULL THEN f := least(f, first[rs2]); END IF;
    IF op NOT IN (35, 51, 99, 47) THEN d2 := 0; END IF;
    from_ram := op = 3 OR (reads[i] >> rs1 & 1 = 1 AND ram[rs1]) OR (op IN (35, 51, 99, 47) AND ram[rs2]);
    e := NULL; wide := false; g := 32; c := NULL; cnd := NULL;
    mark := format(E' --%s\n', linux.address_of(keys[f]) | ((f - 1)::int8 << 32));
    loaded := (reads[i] >> rs1 & 1 = 1 AND site[rs1] IS NOT NULL) OR (op IN (35, 51, 99, 47) AND site[rs2] IS NOT NULL);

    IF op = 55 THEN c := ir & 4294963200;
    ELSIF op = 23 THEN c := (pc + (ir & 4294963200)) & 4294967295;
    ELSIF op = 111 THEN c := pc + 4;
    ELSIF op = 19 THEN
      n := imm & 31;
      IF f3 = 0 THEN
        IF c1 IS NOT NULL THEN c := (c1 + imm) & 4294967295;
        ELSIF imm = 0 THEN e := s1; cnd := test[rs1];
        ELSE e := format('(%s %s %s)', r1, CASE WHEN imm < 0 THEN '-' ELSE '+' END, abs(imm)); wide := true; g := greatest(g1, 12) + 1; END IF;
      ELSIF f3 = 1 THEN
        IF c1 IS NOT NULL THEN c := (c1 << n) & 4294967295;
        ELSIF g1 + n <= 60 THEN e := format('(%s << %s)', r1, n); wide := true; g := g1 + n;
        ELSE e := format('((%s << %s) & 4294967295)', s1, n); END IF;
      ELSIF f3 = 5 AND f7 = 0 THEN e := format('(%s >> %s)', s1, n);
      ELSIF f3 = 5 THEN e := format('(((%s # 2147483648) - 2147483648) >> %s)', s1, n); wide := true;
      ELSIF f3 = 7 THEN e := format('(%s & %s)', r1, imm & 4294967295);
      ELSIF f3 = 6 THEN e := format('(%s | %s)', s1, imm & 4294967295);
      ELSIF f3 = 4 THEN
        e := format('(%s # %s)', s1, imm & 4294967295);
        IF imm = 1 AND test[rs1] IS NOT NULL THEN cnd := format('NOT (%s)', test[rs1]); END IF;
      ELSE cnd := linux.condition(CASE f3 WHEN 2 THEN 4 ELSE 6 END, s1, format('%s::int8', imm & 4294967295)); END IF;
    ELSIF op = 51 AND f7 <> 1 THEN
      IF f3 = 0 THEN e := format('(%s %s %s)', r1, CASE f7 WHEN 0 THEN '+' ELSE '-' END, r2); wide := true; g := greatest(g1, g2) + 1;
      ELSIF f3 = 7 THEN e := format('(%s & %s)', CASE WHEN r2 = s2 THEN r1 ELSE s1 END, s2);
      ELSIF f3 = 6 THEN e := format('(%s | %s)', s1, s2);
      ELSIF f3 = 4 THEN e := format('(%s # %s)', s1, s2);
      ELSIF f3 = 1 THEN e := format('((%s << (%s & 31)::int4) & 4294967295)', s1, r2);
      ELSIF f3 = 5 AND f7 = 0 THEN e := format('(%s >> (%s & 31)::int4)', s1, r2);
      ELSIF f3 = 5 THEN e := format('(((%s # 2147483648) - 2147483648) >> (%s & 31)::int4)', s1, r2); wide := true;
      ELSE cnd := linux.condition(CASE f3 WHEN 2 THEN 4 ELSE 6 END, s1, s2); END IF;
    ELSIF op = 51 THEN
      IF f3 = 0 AND (c1 IS NOT NULL OR c2 IS NOT NULL) THEN                -- a product that cannot overflow
        IF c2 IS NOT NULL THEN e := format('((%s * %s) & 4294967295)', s1, (c2 # 2147483648) - 2147483648);
        ELSE e := format('((%s * %s) & 4294967295)', s2, (c1 # 2147483648) - 2147483648); END IF;
      ELSE
        IF s1 !~ '^x?\d+(::int8)?$' THEN temps := temps + 1; body := body || format('a%s := %s;%s', temps, s1, mark); s1 := 'a' || temps; d1 := 0; END IF;
        IF s2 !~ '^x?\d+(::int8)?$' THEN temps := temps + 1; body := body || format('a%s := %s;%s', temps, s2, mark); s2 := 'a' || temps; d2 := 0; END IF;
        nv := format('((((%s >> 16) * %s) + (((%1$s & 65535) * %2$s) >> 16)) >> 16)', s1, s2);
        e := CASE f3
          WHEN 0 THEN format('(((%s * (%s & 65535)) + (((%1$s * (%2$s >> 16)) & 65535) << 16)) & 4294967295)', s1, s2)
          WHEN 3 THEN nv
          WHEN 1 THEN format('((%s - CASE WHEN %s >= 2147483648 THEN %s ELSE 0 END - CASE WHEN %3$s >= 2147483648 THEN %2$s ELSE 0 END) & 4294967295)', nv, s1, s2)
          WHEN 2 THEN format('((%s - CASE WHEN %s >= 2147483648 THEN %s ELSE 0 END) & 4294967295)', nv, s1, s2)
          WHEN 5 THEN format('(CASE WHEN %s = 0 THEN 4294967295 ELSE %s / %1$s END)', s2, s1)
          WHEN 7 THEN format('(CASE WHEN %s = 0 THEN %s ELSE %2$s %% %1$s END)', s2, s1)
          WHEN 4 THEN format('(CASE WHEN %s = 0 THEN 4294967295 ELSE ((%s # 2147483648) - 2147483648) / ((%1$s # 2147483648) - 2147483648) END & 4294967295)', s2, s1)
          ELSE format('(CASE WHEN %s = 0 THEN %s ELSE ((%2$s # 2147483648) - 2147483648) %% ((%1$s # 2147483648) - 2147483648) END & 4294967295)', s2, s1) END;
      END IF;
    ELSIF op IN (3, 35, 47) THEN
      -- Where in memory: base + off, with the base in a variable so it can be used twice.
      off := CASE op WHEN 47 THEN 0 ELSE imm END;
      IF c1 IS NOT NULL THEN
        off := (c1 + off) & 4294967295; base := NULL;
        sh := (off & 3) * 8;
      ELSE
        base := 'x' || rs1;
        IF val[rs1] IS NOT NULL THEN
          temps := temps + 1; base := 'a' || temps;
          body := body || format('%s := %s;%s', base, CASE WHEN off = 0 THEN s1 ELSE format('(%s %s %s) & 4294967295', r1, CASE WHEN off < 0 THEN '-' ELSE '+' END, abs(off)) END, mark);
          off := 0;
        END IF;
        sh := CASE off & 3 WHEN 0 THEN format('((%s & 3) << 3)::int4', base) ELSE format('(((%s + %s) & 3) << 3)::int4', base, off & 3) END;
      END IF;
      j := (ir >> 27) & 31;
      nv := CASE WHEN op = 3 OR op = 47 AND j = 2 THEN rmem ELSE wmem END;
      at := CASE WHEN base IS NULL THEN format('%s + %s[%s]', off >> 2, nv, off >> 12) ELSE linux.locate(base, off, nv) END;
      -- Will this base be used again nearby? Then look the page up once, checking that all the uses are in that page,
      -- or in pages that are neighbours in RAM too, as the kernel's are. If not, that is a slow page fault, so programs
      -- only share within 16 bytes, which their pointers are nearly always aligned to.
      IF near IS NULL AND base = 'x' || rs1 AND op <> 47 AND f3 = 2 THEN
        low := imm; high := imm; uses := 1;
        FOR j IN i + 1 .. len LOOP
          IF irs[j] & 127 = op AND (irs[j] >> 12) & 7 = 2 AND (irs[j] >> 15) & 31 = rs1 THEN
            n := CASE op WHEN 3 THEN (irs[j] >> 20 # 2048) - 2048 ELSE ((((irs[j] >> 25) << 5) | ((irs[j] >> 7) & 31)) # 2048) - 2048 END;
            IF keys[1] >= 1048576 OR n >> 4 = imm >> 4 THEN uses := uses + 1; low := least(low, n); high := greatest(high, n); END IF;
          END IF;
          EXIT WHEN writes[j] = rs1;
        END LOOP;
        IF uses >= 3 - (op = 35)::int THEN
          nears := nears + 1; near := 'b' || nears;
          at := linux.locate(base, low, nv);
          IF low < high THEN at := format('CASE WHEN ((%1$s + %2$s) # (%1$s + %3$s)) < 4096 OR %5$s[((%1$s + %2$s) >> 12)::int4] = %5$s[((%1$s + %3$s) >> 12)::int4] THEN %4$s END', base, low, high, at, nv); END IF;
          body := body || format('%s := %s;%s', near, at, mark);
          IF op = 3 THEN near_load[rs1] := near; load_low[rs1] := low; load_high[rs1] := high;
          ELSE near_store[rs1] := near; store_low[rs1] := low; store_high[rs1] := high; END IF;
        END IF;
      END IF;
      IF near IS NOT NULL THEN
        at := CASE WHEN imm = low THEN near ELSE format('%s + %s', near, (imm - low) / 4) END;
        IF op = 35 THEN body := body || format(E'mem[%s] := %s;\n', at, s2); CONTINUE; END IF;
        e := format('mem[%s]', at);
      ELSIF op = 3 THEN
        e := format('mem[%s]', at);
        loaded := true;
        IF f3 = 4 THEN e := format('((%s >> %s) & 255)', e, sh);
        ELSIF f3 = 5 THEN e := format('((%s >> %s) & 65535)', e, sh);
        ELSIF f3 = 0 THEN e := format('((((%s >> %s) & 255) # 128) - 128)', e, sh); wide := true;
        ELSIF f3 = 1 THEN e := format('((((%s >> %s) & 65535) # 32768) - 32768)', e, sh); wide := true; END IF;
      ELSIF op = 35 THEN
        nears := nears + 1; near := 'b' || nears;
        IF f3 = 2 THEN body := body || format(E'%s := %s;%smem[%1$s] := %4$s;\n', near, at, mark, s2);
        ELSE
          n := CASE f3 WHEN 0 THEN 255 ELSE 65535 END;
          body := body || format('%s := %s;%s', near, at, mark);
          IF base IS NULL THEN
            body := body || format(E'mem[%s] := (mem[%1$s] & %2$s) | ((%3$s & %4$s) << %5$s);\n', near, 4294967295 & ~(n::int8 << sh::int), r2, n, sh);
          ELSE
            body := body || format(E'sh := %s; mem[%s] := (mem[%2$s] & ~(%3$s::int8 << sh)) | ((%4$s & %3$s) << sh);\n', sh, near, n, r2);
          END IF;
        END IF;
        CONTINUE;
      ELSE
        nears := nears + 1; near := 'b' || nears;
        stmt := '';
        IF j = 3 THEN
          stmt := format('IF resv = w THEN mem[w] := %s; v := 0; ELSE v := 1; END IF; resv := -1;', s2);
        ELSE
          stmt := 'v := mem[w];' || CASE j
            WHEN 2 THEN ' resv := w;'
            WHEN 0 THEN format(' mem[w] := (v + %s) & 4294967295;', s2) WHEN 1 THEN format(' mem[w] := %s;', s2)
            WHEN 4 THEN format(' mem[w] := v # %s;', s2) WHEN 12 THEN format(' mem[w] := v & %s;', s2) WHEN 8 THEN format(' mem[w] := v | %s;', s2)
            WHEN 16 THEN format(' mem[w] := CASE WHEN (v # 2147483648) < (%s # 2147483648) THEN v ELSE %1$s END;', s2)
            WHEN 20 THEN format(' mem[w] := CASE WHEN (v # 2147483648) > (%s # 2147483648) THEN v ELSE %1$s END;', s2)
            WHEN 24 THEN format(' mem[w] := least(v, %s);', s2) ELSE format(' mem[w] := greatest(v, %s);', s2) END;
        END IF;
        body := body || format('%s := %s;%s', near, at, mark) || regexp_replace(stmt, '\mw\M', near, 'g') || CASE WHEN rd > 0 THEN format(E' x%s := v;\n', rd) ELSE E'\n' END;
        IF rd > 0 THEN con[rd] := NULL; near_load[rd] := NULL; near_store[rd] := NULL; done[i] := true; END IF;
        CONTINUE;
      END IF;
    ELSIF op = 115 THEN
      n := ir >> 20;
      stmt := CASE n WHEN 256 THEN 'sstatus' WHEN 320 THEN 'sscratch' WHEN 321 THEN 'sepc' WHEN 322 THEN 'scause' WHEN 323 THEN 'stval'
        WHEN 3073 THEN format('((n + %s + skew) & 4294967295)', i - 1) ELSE format('((n + %s + skew) >> 32)', i - 1) END;
      writing := f3 & 3 = 1 OR rs1 <> 0;
      nv := CASE WHEN f3 >= 4 THEN rs1 || '::int8' ELSE s1 END;
      nv := CASE f3 & 3 WHEN 1 THEN nv WHEN 2 THEN format('%s | %s', stmt, nv) ELSE format('%s & ~%s', stmt, nv) END;
      IF rd > 0 AND writing THEN body := body || format('v := %s; ', stmt); END IF;
      IF writing THEN
        IF n = 256 THEN
          body := body || CASE WHEN f3 = 7 THEN format('sstatus := %s;', nv) WHEN f3 = 6 AND rs1 = 2 THEN 'sstatus := sstatus | 2; deadline := timer_deadline;'
            ELSE format('sstatus := (sstatus & ~786722::int8) | ((%s) & 786722); IF sstatus & 2 <> 0 THEN deadline := timer_deadline; END IF;', nv) END;
        ELSE body := body || format('%s := %s;', stmt, nv); END IF;
      END IF;
      body := body || CASE WHEN rd > 0 THEN format(E' x%s := %s;\n', rd, CASE WHEN writing THEN 'v' ELSE stmt END) ELSE E'\n' END;
      IF rd > 0 THEN con[rd] := NULL; near_load[rd] := NULL; near_store[rd] := NULL; done[i] := true; END IF;
      CONTINUE;
    ELSIF op = 99 THEN
      -- The path goes one way. Leave through the other.
      j := keys[i] + ((((((ir >> 31) << 12) | ((ir & 128) << 4) | ((ir >> 20) & 2016) | ((ir >> 7) & 30)) # 4096) - 4096) >> 2);
      n := f3 # (follow[i] = j)::int;
      cnd := CASE WHEN f3 < 2 AND rs2 = 0 AND test[rs1] IS NOT NULL THEN format(CASE n WHEN 1 THEN '%s' ELSE 'NOT (%s)' END, test[rs1])
             ELSE linux.condition(n, s1, s2) END;
      body := body || format(E'IF %s THEN %sn := n + %s; @%s@ CONTINUE run; END IF;\n', cnd, linux.spill(val, def, site, -1), i,
                             CASE WHEN follow[i] = j THEN keys[i] + 1 ELSE j END);
      CONTINUE;
    ELSIF op = 103 THEN
      nv := CASE WHEN c1 IS NOT NULL THEN format('%s::int8', (c1 + imm) & 4294967294) WHEN imm = 0 THEN s1 ELSE format('(%s + %s) & 4294967294', r1, imm) END;
      stmt := format('pc := %s; %s%sn := n + %s;%s', nv, linux.spill(val, def, site, CASE rd WHEN 0 THEN -1 ELSE ~(1::int8 << rd) END),
                     CASE WHEN rd > 0 THEN format('x%s := %s::int8; ', rd, pc + 4) END, i, jump);
      IF i = len AND finish = 0 THEN RETURN body || stmt || E'\n'; END IF;
      IF c1 IS NULL OR (c1 + imm) & 4294967294 <> linux.address_of(follow[i]) THEN
        body := body || format(E'IF (%s) <> %s THEN %s CONTINUE run; END IF;\n', nv, linux.address_of(follow[i]), stmt);
      END IF;
      c := pc + 4;
    END IF;

    -- Keep the result pending if it is overwritten soon and used at most once, so that it can be folded into its use.
    CONTINUE WHEN rd = 0;
    IF c IS NOT NULL THEN e := c || '::int8'; wide := false; cnd := NULL; g := 32; END IF;
    IF e IS NULL THEN e := format('(%s)::int4::int8', cnd); END IF;
    nv := CASE WHEN wide THEN format('(%s & 4294967295)', e) ELSE e END;
    IF g > 58 THEN e := nv; g := 32; END IF;
    uses := 0; next_def := 0;
    FOR j IN i + 1 .. len LOOP
      uses := uses + ((reads[j] >> rd) & 1)::int;
      IF writes[j] = rd THEN next_def := j; EXIT; END IF;
    END LOOP;
    near_load[rd] := NULL; near_store[rd] := NULL;
    con[rd] := c; def[rd] := i; first[rd] := f; mag[rd] := g; dep[rd] := d1 | d2;
    IF next_def > 0 AND (c IS NOT NULL OR (uses <= 1 AND length(e) < 400 AND NOT loaded) OR (loaded AND NOT sited[rd] AND f >= i - 1 AND uses = 1 AND next_def = i + 1 AND NOT (op = 3 AND f < i))) THEN
      raw[rd] := e; val[rd] := nv; test[rd] := cnd; site[rd] := CASE WHEN loaded THEN mark END; ram[rd] := from_ram;
    ELSE
      IF loaded AND sited[rd] THEN temps := temps + 1; body := body || format('a%s := %s;%s', temps, nv, mark); nv := 'a' || temps; loaded := false; END IF;
      body := body || format('x%s := %s;%s', rd, nv, CASE WHEN loaded THEN mark ELSE E'\n' END);
      sited[rd] := sited[rd] OR loaded;
      site[rd] := NULL; ram[rd] := false; raw[rd] := NULL; val[rd] := NULL; test[rd] := NULL; mag[rd] := 32; done[i] := true;
    END IF;
  END LOOP;

  body := body || linux.spill(val, def, site, -1);
  IF finish = -1 THEN RETURN format(E'LOOP\n%sn := n + %s; EXIT WHEN n >= deadline;\nEND LOOP; @%s@\n', body, len, keys[1]); END IF;
  RETURN body || format(E'n := n + %s; @%s@\n', len, finish);
END $translate$;

-- A trace's code with the traces it often jumps to grafted into the jumps, so that they need no dispatch.
-- `flow` is how often this copy should run, and `path` holds the traces it is already inside of.
CREATE FUNCTION linux.graft(source_ int, flow float8, busy float8, path int[]) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r record; self linux.trace; code text; grafts text[] := '{}'; n int := 0;
BEGIN
  SELECT * INTO self FROM linux.trace t WHERE t.key = source_;
  code := regexp_replace(self.body, '( --\d+)?\n', ' ', 'g') || ' CONTINUE run;';
  IF cardinality(path) >= 6 THEN RETURN code; END IF;
  FOR r IN SELECT t.id, t.key, sum(e.weight) * flow / self.weight AS flow FROM linux.edge e JOIN linux.trace t ON t.key = e.target
           WHERE e.source = source_ AND e.target <> ALL (path) AND e.target <> source_ GROUP BY t.id, t.key ORDER BY 3 DESC LOOP
    EXIT WHEN r.flow < busy;
    n := n + 1;
    code := regexp_replace(code, format('t := %s;\s+CONTINUE run;', r.id), format('t := %s; @%s@', r.id, n), 'g');
    grafts[n] := linux.graft(r.key, r.flow, busy, path || source_);
  END LOOP;
  FOR i IN 1 .. n LOOP code := replace(code, format('@%s@', i), grafts[i]); END LOOP;
  IF cardinality(path) > 0 OR code !~ format('t := %s;\s+CONTINUE run;', self.id) THEN RETURN code; END IF;
  RETURN '<<again>> LOOP ' || regexp_replace(code, format('t := %s;\s+CONTINUE run;', self.id), format('t := %s; CONTINUE again WHEN n < deadline; CONTINUE run;', self.id), 'g') || ' END LOOP;';
END $$;

-- Compile everything the interpreter reached at least `threshold` times in profiled runs, and install the new CPU.
CREATE FUNCTION linux.compile(threshold int DEFAULT 100, longest int DEFAULT 96, busy float8 DEFAULT 5000) RETURNS TABLE (traces int, instructions int, bytes int)
LANGUAGE plpgsql AS $compile$
#variable_conflict use_variable
DECLARE
  code int8[] := array_fill(NULL::int8, ARRAY[2097152], ARRAY[0]);       -- by key: programs, then from 1048576 the kernel
  heat int8[] := array_fill(NULL::int8, ARRAY[2097152], ARRAY[0]);
  compiled bool[] := array_fill(NULL::bool, ARRAY[2097152], ARRAY[0]);
  covered bool[] := array_fill(NULL::bool, ARRAY[2097152], ARRAY[0]);
  queue int[]; weights float8[]; needed bool[]; position_ int := 0; later bool;
  keys int[]; irs int8[]; follow int[]; finish int; returns int[]; head int; flow float8; p float8;
  k int; next int; other int; ir int8; op int; f3 int; n int; ok bool; r record; i int; v int8;
  cold int; body text; source text; total int := 0; version int := (random() * 2000000000)::int;
BEGIN
  later := EXISTS (SELECT FROM linux.heat h WHERE h.hot);
  UPDATE linux.heat h SET hits = h.hits + h.fresh, hot = later AND h.entries + h.fresh >= threshold WHERE h.fresh > 0 OR h.hot;
  FOR r IN SELECT 1048576 + f.page * 1024 AS base, f.data FROM linux.firmware f WHERE f.page < 1024
           UNION ALL SELECT c.page * 1024, c.data FROM linux.code c LOOP
    i := r.base;
    FOREACH v IN ARRAY r.data LOOP code[i] := v; i := i + 1; END LOOP;
  END LOOP;
  FOR r IN SELECT h.key, h.hits FROM linux.heat h LOOP heat[r.key] := r.hits; END LOOP;
  SELECT COALESCE(array_agg(q.key ORDER BY q.weight DESC, q.key), '{}'), COALESCE(array_agg(q.weight ORDER BY q.weight DESC, q.key), '{}'),
         COALESCE(array_agg(q.hot ORDER BY q.weight DESC, q.key), '{}')
    INTO queue, weights, needed FROM (SELECT h.key, h.hot, (CASE WHEN later THEN h.entries + h.fresh ELSE h.hits END)::float8 AS weight
                                      FROM linux.heat h WHERE h.hot OR (NOT later AND h.hits >= threshold)) q;

  DELETE FROM linux.trace;
  DELETE FROM linux.edge;
  WHILE position_ < cardinality(queue) LOOP
    position_ := position_ + 1;
    head := queue[position_];
    CONTINUE WHEN compiled[head] OR (covered[head] AND NOT needed[position_]);

    -- Follow the likeliest way through the code from here.
    keys := '{}'; irs := '{}'; follow := '{}'; returns := '{}'; k := head; flow := weights[position_]; n := 0;
    LOOP
      ir := code[k]; op := ir & 127; f3 := (ir >> 12) & 7; other := (ir >> 20) & 4095;
      ok := CASE op WHEN 115 THEN f3 <> 0 AND (other IN (3073, 3201) AND (ir >> 15) & 31 = 0
                                               OR head >= 1048576 AND other IN (256, 320, 321, 322, 323)) ELSE op IS NOT NULL END;
      IF NOT ok THEN finish := k; EXIT; END IF;
      n := n + 1; keys[n] := k; irs[n] := ir; next := k + 1;
      IF op = 99 THEN
        next := k + ((((((ir >> 31) << 12) | ((ir & 128) << 4) | ((ir >> 20) & 2016) | ((ir >> 7) & 30)) # 4096) - 4096) >> 2);
        other := k + 1;
        p := COALESCE(heat[next], 0) + 0.5;
        p := p / (p + COALESCE(heat[other], 0) + 0.5);
        IF p < 0.5 THEN i := next; next := other; other := i; p := 1 - p; END IF;
        IF flow * (1 - p) >= threshold THEN
          queue := queue || other; weights := weights || flow * (1 - p); needed := needed || true;
        END IF;
        INSERT INTO linux.edge VALUES (head, other, flow * (1 - p));
        flow := flow * p;
      ELSIF op = 111 THEN
        next := k + ((((((ir >> 31) << 20) | (ir & 1044480) | ((ir >> 9) & 2048) | ((ir >> 20) & 2046)) # 1048576) - 1048576) >> 2);
        IF (ir >> 7) & 31 = 1 THEN returns := returns || (k + 1); END IF;
      ELSIF op = 103 THEN
        IF ir = 32871 AND cardinality(returns) > 0 THEN
          next := returns[cardinality(returns)]; returns := returns[:cardinality(returns) - 1];
        ELSIF n > 1 AND irs[n - 1] & 127 = 23 AND (irs[n - 1] >> 7) & 31 = (ir >> 15) & 31 THEN
          next := k - 1 + ((((irs[n - 1] & 4294963200) # 2147483648) - 2147483648 + ((ir >> 20) # 2048) - 2048) >> 2);
          IF (ir >> 7) & 31 = 1 THEN returns := returns || (k + 1); END IF;
        ELSE follow[n] := 0; finish := 0; EXIT; END IF;
      END IF;
      follow[n] := next; finish := next;
      IF next = head THEN finish := -1; EXIT; END IF;
      EXIT WHEN n >= longest OR next = ANY (keys) OR flow < least(threshold, weights[position_] * 0.1) OR (head < 1048576 AND next >> 10 <> head >> 10)
             OR (op IN (99, 103, 111) AND COALESCE(heat[next], 0) < least(threshold, 20));
      k := next;
    END LOOP;
    CONTINUE WHEN n = 0;

    compiled[head] := true;
    FOREACH i IN ARRAY keys LOOP covered[i] := true; END LOOP;
    IF finish > 0 THEN INSERT INTO linux.edge VALUES (head, finish, flow);
    ELSIF finish = -1 THEN                                                 -- a loop: what enters it leaves it in the end
      UPDATE linux.edge e SET weight = e.weight * weights[position_] / greatest(weights[position_] - flow, 1) WHERE e.source = head;
    END IF;
    IF finish > 0 AND flow >= threshold THEN queue := queue || finish; weights := weights || flow; needed := needed || true; END IF;
    INSERT INTO linux.trace VALUES (NULL, head, weights[position_], n, linux.translate(keys, irs, follow, finish));
    total := total + n;
  END LOOP;

  -- Number the traces, busiest first, with the interpreter among them as if it ran 3% of the time.
  INSERT INTO linux.trace SELECT NULL, -1, 1 + 0.03 * COALESCE(sum(t.weight), 0), 0, s.body FROM linux.source s LEFT JOIN linux.trace t ON true WHERE s.name = 'interpreter' GROUP BY s.body;
  UPDATE linux.trace t SET id = q.id FROM (SELECT o.key, row_number() OVER (ORDER BY o.weight DESC, o.key) AS id FROM linux.trace o) q WHERE q.key = t.key;
  SELECT t.id INTO cold FROM linux.trace t WHERE t.key = -1;
  UPDATE linux.trace t SET body = (
    SELECT string_agg(CASE
        WHEN ord % 2 = 1 THEN piece WHEN piece = 'COLD' THEN cold::text
        WHEN o.id IS NOT NULL AND (o.key >= 1048576 OR o.key >> 10 = t.key >> 10) THEN format('t := %s;', o.id)
        WHEN piece::int >= 1048576 OR piece::int >> 10 = t.key >> 10 THEN format('pc := %s; t := %s;', linux.address_of(piece::int), cold)
        ELSE format('pc := %s; t := COALESCE(entry[%s], %s);', linux.address_of(piece::int), piece, cold) END, '' ORDER BY ord)
    FROM string_to_table(t.body, '@') WITH ORDINALITY s(piece, ord)
    LEFT JOIN linux.trace o ON ord % 2 = 0 AND piece <> 'COLD' AND o.key = CASE WHEN ord % 2 = 0 AND piece <> 'COLD' THEN piece::int END);
  -- All on one line: the PL/pgSQL parser rescans from the first line at the end of every multi-line IF.
  SELECT string_agg(CASE WHEN ord % 2 = 1 THEN piece WHEN t.key = -1 THEN t.body ELSE linux.graft(t.key, t.weight, busy, '{}') END, '' ORDER BY ord) INTO body
    FROM string_to_table(linux.tree((SELECT array_agg(c.total ORDER BY c.id) FROM (SELECT o.id, sum(o.weight) OVER (ORDER BY o.id) AS total FROM linux.trace o) c), 1,
                                    (SELECT count(*)::int FROM linux.trace)), '@') WITH ORDINALITY s(piece, ord)
    LEFT JOIN linux.trace t ON ord % 2 = 0 AND t.id = CASE WHEN ord % 2 = 0 THEN piece::int END;

  SELECT s.body INTO source FROM linux.source s WHERE s.name = 'cpu';
  source := replace(source, '@COLD@', cold::text);
  source := replace(source, '@HEADS@', (SELECT quote_literal(array_agg(t.key ORDER BY t.id)) FROM linux.trace t));
  source := replace(source, '@USER_KEYS@', (SELECT quote_literal(COALESCE(array_agg(t.key ORDER BY t.key), '{}')) FROM linux.trace t WHERE t.key BETWEEN 0 AND 1048575));
  source := replace(source, '@USER_IDS@', (SELECT quote_literal(COALESCE(array_agg(t.id ORDER BY t.key), '{}')) FROM linux.trace t WHERE t.key BETWEEN 0 AND 1048575));
  source := replace(source, '@DISPATCH@', body);
  source := replace(source, '@VERSION@', version::text);
  EXECUTE source;
  DELETE FROM linux.site;
  INSERT INTO linux.site SELECT version, t.id, f[1], f[2]::int8 FROM linux.trace t, regexp_matches(t.body, '(\w+) := [^;\n]*; --(\d+)\n', 'g') f WHERE t.key >= 0;
  UPDATE linux.heat h SET hot = false, fresh = 0, entries = 0;
  INSERT INTO linux.heat AS h (key, hot) SELECT t.key, true FROM linux.trace t WHERE t.key >= 0 ON CONFLICT ON CONSTRAINT heat_pkey DO UPDATE SET hot = true;
  RETURN QUERY SELECT cardinality(queue), total, length(source);
END $compile$;

SELECT linux.compile();
