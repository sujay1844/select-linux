"""Generates linux.cpu(), the RISC-V machine in PL/pgSQL. Repeated code is written once here and inlined,
because a PL/pgSQL call would have to copy the machine's memory."""

M, S = 4294967295, 2147483648
RAM_PAGES = 8192
USER = 1048576                       # user-mode half of the address translation arrays
NEVER = 4611686018427387904


def signed(e):
    return f"(({e} # {S}) - {S})"


MULHU = f"((((a >> 16) * b) + (((a & 65535) * b) >> 16)) >> 16)"


def load_page(page):
    """Bring a physical page into memory from the table, unless it is already there."""
    return f"""
        IF mem[({page}) << 10] IS NULL THEN
          i := ({page}) << 10;
          SELECT r.data INTO words FROM linux.ram r WHERE r.machine = m AND r.page = ({page});
          IF FOUND THEN
            FOREACH v IN ARRAY words LOOP mem[i] := v; i := i + 1; END LOOP;
          ELSE
            FOR j IN i .. i + 1023 LOOP mem[j] := 0; END LOOP;
          END IF;
        END IF;"""


def mark_dirty(page):
    return f"IF dirty[{page}] IS NULL THEN dirty[{page}] := true; dirty_list := dirty_list || ({page}); END IF;"


FLUSH = """
        FOREACH i IN ARRAY filled LOOP tr[i] := NULL; tw[i] := NULL; END LOOP;
        filled := ARRAY[]::int4[]; code_page := -1;"""

# Why the fast loop stopped.
MISS, TRAP, SBI, WFI, SFENCE, SATP, CSR_BAD = 1, 2, 3, 4, 5, 6, 7


def csr_instruction():
    return f"""
        IF f3 = 0 THEN
          IF ir = 115 THEN
            IF prv = 0 THEN why := {TRAP}; cause := 8; tval := 0; EXIT run; END IF;
            why := {SBI}; EXIT run;
          ELSIF ir = 1048691 THEN why := {TRAP}; cause := 3; tval := pc; EXIT run;
          ELSIF prv = 0 THEN why := {TRAP}; cause := 2; tval := ir; EXIT run;
          ELSIF ir = 270532723 THEN
            pc := sepc;
            prv := ((sstatus >> 8) & 1)::int4;
            sstatus := (sstatus & ~290::int8) | ((sstatus >> 4) & 2) | 32;
            side := CASE prv WHEN 0 THEN {USER} ELSE 0 END;
            code_page := -1;
            deadline := timer_deadline;
            EXIT;
          ELSIF ir = 273678451 THEN why := {WFI}; EXIT run;
          ELSIF ir >> 25 = 9 THEN why := {SFENCE}; EXIT run;
          ELSE why := {TRAP}; cause := 2; tval := ir; EXIT run; END IF;
        END IF;
        csr := (ir >> 20)::int4;
        IF prv = 0 AND csr & 768 <> 0 THEN why := {TRAP}; cause := 2; tval := ir; EXIT run; END IF;
        i := ((ir >> 15) & 31)::int4;
        b := CASE WHEN f3 >= 4 THEN i ELSE a END;
        IF csr = 256 THEN v := sstatus;
        ELSIF csr = 320 THEN v := sscratch;
        ELSIF csr = 321 THEN v := sepc;
        ELSIF csr = 322 THEN v := scause;
        ELSIF csr = 323 THEN v := stval;
        ELSIF csr = 3073 OR csr = 3072 OR csr = 3074 THEN v := (n - 1 + skew) & {M};
        ELSIF csr = 3201 OR csr = 3200 OR csr = 3202 THEN v := (n - 1 + skew) >> 32;
        ELSIF csr = 384 THEN v := satp;
        ELSIF csr = 260 THEN v := sie;
        ELSIF csr = 261 THEN v := stvec;
        ELSIF csr = 262 THEN v := scounteren;
        ELSIF csr = 324 THEN v := sip | CASE WHEN n - 1 + skew >= timecmp THEN 32 ELSE 0 END;
        ELSE why := {TRAP}; cause := 2; tval := ir; EXIT run; END IF;
        IF f3 & 3 = 1 OR i <> 0 THEN
          IF f3 & 3 = 2 THEN b := v | b; ELSIF f3 & 3 = 3 THEN b := v & ~b; END IF;
          IF csr = 256 THEN
            sstatus := (sstatus & ~786722::int8) | (b & 786722);
            IF sstatus & 2 <> 0 THEN deadline := timer_deadline; END IF;
            IF (v # b) & 786432 <> 0 THEN
              IF rd <> 0 THEN x[rd] := v; END IF;
              pc := pc + 4; why := {SATP}; EXIT run;
            END IF;
          ELSIF csr = 320 THEN sscratch := b;
          ELSIF csr = 321 THEN sepc := b & ~3::int8;
          ELSIF csr = 322 THEN scause := b;
          ELSIF csr = 323 THEN stval := b;
          ELSIF csr = 384 THEN
            satp := b & 2151677951;
            IF rd <> 0 THEN x[rd] := v; END IF;
            pc := pc + 4; why := {SATP}; EXIT run;
          ELSIF csr = 260 THEN
            sie := b & 546;
            timer_deadline := CASE WHEN sie & 32 <> 0 THEN least(stop, timecmp - skew) ELSE stop END;
            deadline := timer_deadline;
          ELSIF csr = 261 THEN stvec := b;
          ELSIF csr = 262 THEN scounteren := b;
          ELSIF csr = 324 THEN sip := b & 2;
          ELSE why := {TRAP}; cause := 2; tval := ir; EXIT run; END IF;
        END IF;"""


def interpreter():
    """Run instructions one at a time until a jump, a branch or something slow."""
    return f"""
      LOOP
        IF pc >> 12 <> code_page THEN
          why := {MISS}; kind := 2; va := pc;
          EXIT run;
        END IF;
        ir := mem[((pc >> 2) + code_delta)::int4];
        n := n + 1;
        op := (ir & 127)::int4;
        f3 := ((ir >> 12) & 7)::int4;
        rd := ((ir >> 7) & 31)::int4;
        a := x[((ir >> 15) & 31)::int4];
        IF op = 19 THEN
          b := (((ir >> 20) # 2048) - 2048) & {M};
          IF f3 = 0 THEN v := (a + b) & {M};
          ELSIF f3 = 7 THEN v := a & b;
          ELSIF f3 = 1 THEN v := (a << (b & 31)::int4) & {M};
          ELSIF f3 = 5 THEN
            IF ir & 1073741824 = 0 THEN v := a >> (b & 31)::int4;
            ELSE v := ({signed('a')} >> (b & 31)::int4) & {M}; END IF;
          ELSIF f3 = 4 THEN v := a # b;
          ELSIF f3 = 6 THEN v := a | b;
          ELSIF f3 = 3 THEN v := (a < b)::int4;
          ELSE v := ((a # {S}) < (b # {S}))::int4; END IF;
        ELSIF op = 3 THEN
          va := (a + ((ir >> 20) # 2048) - 2048) & {M};
          v := mem[((va >> 2) + tr[(va >> 12)::int4 + side])::int4];
          IF v IS NULL THEN why := {MISS}; kind := 0; n := n - 1; EXIT run; END IF;
          IF f3 <> 2 THEN
            v := v >> ((va & 3) << 3)::int4;
            IF f3 = 4 THEN v := v & 255;
            ELSIF f3 = 5 THEN v := v & 65535;
            ELSIF f3 = 0 THEN v := (((v & 255) # 128) - 128) & {M};
            ELSIF f3 = 1 THEN v := (((v & 65535) # 32768) - 32768) & {M};
            ELSE why := {TRAP}; cause := 2; tval := ir; EXIT run; END IF;
          END IF;
        ELSIF op = 35 THEN
          va := (a + ((((ir >> 25) << 5) | rd) # 2048) - 2048) & {M};
          i := ((va >> 2) + tw[(va >> 12)::int4 + side])::int4;
          IF i IS NULL THEN why := {MISS}; kind := 1; n := n - 1; EXIT run; END IF;
          b := x[((ir >> 20) & 31)::int4];
          IF f3 = 2 THEN mem[i] := b;
          ELSIF f3 = 0 THEN
            sh := ((va & 3) << 3)::int4;
            mem[i] := (mem[i] & ~(255::int8 << sh)) | ((b & 255) << sh);
          ELSIF f3 = 1 THEN
            sh := ((va & 3) << 3)::int4;
            mem[i] := (mem[i] & ~(65535::int8 << sh)) | ((b & 65535) << sh);
          ELSE why := {TRAP}; cause := 2; tval := ir; EXIT run; END IF;
          pc := pc + 4;
          CONTINUE;
        ELSIF op = 99 THEN
          b := x[((ir >> 20) & 31)::int4];
          IF f3 = 0 THEN taken := a = b;
          ELSIF f3 = 1 THEN taken := a <> b;
          ELSIF f3 = 6 THEN taken := a < b;
          ELSIF f3 = 7 THEN taken := a >= b;
          ELSIF f3 = 4 THEN taken := (a # {S}) < (b # {S});
          ELSIF f3 = 5 THEN taken := (a # {S}) >= (b # {S});
          ELSE why := {TRAP}; cause := 2; tval := ir; EXIT run; END IF;
          IF taken THEN
            pc := (pc + ((((ir >> 31) << 12) | ((ir & 128) << 4) | ((ir >> 20) & 2016) | ((ir >> 7) & 30)) # 4096) - 4096) & {M};
          ELSE pc := pc + 4; END IF;
          EXIT;
        ELSIF op = 51 THEN
          b := x[((ir >> 20) & 31)::int4];
          i := (ir >> 25)::int4;
          IF i = 0 THEN
            IF f3 = 0 THEN v := (a + b) & {M};
            ELSIF f3 = 7 THEN v := a & b;
            ELSIF f3 = 6 THEN v := a | b;
            ELSIF f3 = 4 THEN v := a # b;
            ELSIF f3 = 1 THEN v := (a << (b & 31)::int4) & {M};
            ELSIF f3 = 5 THEN v := a >> (b & 31)::int4;
            ELSIF f3 = 3 THEN v := (a < b)::int4;
            ELSE v := ((a # {S}) < (b # {S}))::int4; END IF;
          ELSIF i = 32 AND f3 = 0 THEN v := (a - b) & {M};
          ELSIF i = 32 AND f3 = 5 THEN v := ({signed('a')} >> (b & 31)::int4) & {M};
          ELSIF i = 1 THEN
            IF f3 = 0 THEN v := ((a * (b & 65535)) + (((a * (b >> 16)) & 65535) << 16)) & {M};
            ELSIF f3 = 3 THEN v := {MULHU};
            ELSIF f3 = 1 THEN v := ({MULHU} - CASE WHEN a >= {S} THEN b ELSE 0 END - CASE WHEN b >= {S} THEN a ELSE 0 END) & {M};
            ELSIF f3 = 2 THEN v := ({MULHU} - CASE WHEN a >= {S} THEN b ELSE 0 END) & {M};
            ELSIF b = 0 THEN v := CASE WHEN f3 < 6 THEN {M} ELSE a END;
            ELSIF f3 = 5 THEN v := a / b;
            ELSIF f3 = 7 THEN v := a % b;
            ELSIF f3 = 4 THEN v := ({signed('a')} / {signed('b')}) & {M};
            ELSE v := ({signed('a')} % {signed('b')}) & {M}; END IF;
          ELSE why := {TRAP}; cause := 2; tval := ir; EXIT run; END IF;
        ELSIF op = 111 THEN
          IF rd <> 0 THEN x[rd] := pc + 4; END IF;
          pc := (pc + ((((ir >> 31) << 20) | (ir & 1044480) | ((ir >> 9) & 2048) | ((ir >> 20) & 2046)) # 1048576) - 1048576) & {M};
          EXIT;
        ELSIF op = 103 THEN
          v := pc + 4;
          pc := (a + ((ir >> 20) # 2048) - 2048) & 4294967294;
          IF rd <> 0 THEN x[rd] := v; END IF;
          EXIT;
        ELSIF op = 55 THEN v := ir & 4294963200;
        ELSIF op = 23 THEN v := (pc + (ir & 4294963200)) & {M};
        ELSIF op = 115 THEN {csr_instruction()}
        ELSIF op = 47 THEN
          op := (ir >> 27)::int4;
          i := ((a >> 2) + CASE op WHEN 2 THEN tr[(a >> 12)::int4 + side] ELSE tw[(a >> 12)::int4 + side] END)::int4;
          IF i IS NULL THEN
            why := {MISS}; kind := CASE op WHEN 2 THEN 0 ELSE 1 END; va := a; n := n - 1;
            EXIT run;
          END IF;
          b := x[((ir >> 20) & 31)::int4];
          v := mem[i];
          IF op = 2 THEN resv := i;
          ELSIF op = 3 THEN
            IF resv = i THEN mem[i] := b; v := 0; ELSE v := 1; END IF;
            resv := -1;
          ELSE
            mem[i] := CASE op
              WHEN 0 THEN (v + b) & {M} WHEN 1 THEN b WHEN 4 THEN v # b WHEN 12 THEN v & b WHEN 8 THEN v | b
              WHEN 16 THEN CASE WHEN (v # {S}) < (b # {S}) THEN v ELSE b END
              WHEN 20 THEN CASE WHEN (v # {S}) > (b # {S}) THEN v ELSE b END
              WHEN 24 THEN least(v, b) ELSE greatest(v, b) END;
          END IF;
        ELSIF op = 15 THEN pc := pc + 4; CONTINUE;
        ELSE why := {TRAP}; cause := 2; tval := ir; EXIT run; END IF;
        IF rd <> 0 THEN x[rd] := v; END IF;
        pc := pc + 4;
      END LOOP;"""


def walk():
    """Translate va through the page tables, then either fill the translation arrays or trap."""
    return f"""
      IF satp < {S} THEN pa := va; pte := 199; level := 0;
      ELSE
        pa := NULL;
        page := ((satp & 4194303) - {S >> 12})::int4;
        FOR level IN REVERSE 1 .. 0 LOOP
          EXIT WHEN page < 0 OR page >= {RAM_PAGES};
          {load_page('page')}
          i := (page << 10) + CASE level WHEN 1 THEN va >> 22 ELSE (va >> 12) & 1023 END::int4;
          pte := mem[i];
          EXIT WHEN pte & 1 = 0 OR pte & 6 = 4;
          IF pte & 14 = 0 THEN page := ((pte >> 10) - {S >> 12})::int4; CONTINUE; END IF;
          EXIT WHEN CASE WHEN prv = 0 THEN pte & 16 = 0 ELSE pte & 16 <> 0 AND (kind = 2 OR sstatus & 262144 = 0) END;
          EXIT WHEN CASE kind WHEN 2 THEN pte & 8 = 0 WHEN 1 THEN pte & 4 = 0 ELSE pte & 2 = 0 AND (sstatus & 524288 = 0 OR pte & 8 = 0) END;
          EXIT WHEN level = 1 AND (pte >> 10) & 1023 <> 0;
          v := pte | CASE kind WHEN 1 THEN 192 ELSE 64 END;
          IF v <> pte THEN mem[i] := v; {mark_dirty('page')} END IF;
          pa := CASE level WHEN 1 THEN ((pte >> 20) << 22) | (va & 4194303) ELSE ((pte >> 10) << 12) | (va & 4095) END;
          EXIT;
        END LOOP;
      END IF;
      IF pa IS NULL THEN
        why := {TRAP}; cause := CASE kind WHEN 2 THEN 12 WHEN 1 THEN 15 ELSE 13 END; tval := va; n := n + 1;
      ELSIF pa < {S} OR pa >= {S + RAM_PAGES * 4096} THEN
        why := {TRAP}; cause := CASE kind WHEN 2 THEN 1 WHEN 1 THEN 7 ELSE 5 END; tval := va; n := n + 1;
      ELSE
        page := ((pa - {S}) >> 12)::int4;
        {load_page('page')}
        IF kind = 2 THEN
          code_page := va >> 12;
          code_delta := ((page - code_page) << 10);
        ELSE
          i := (va >> 12)::int4 + side;
          IF kind = 0 THEN tr[i] := (page - (va >> 12)) << 10;
          ELSE tw[i] := (page - (va >> 12)) << 10; tr[i] := tw[i]; {mark_dirty('page')} END IF;
          -- Linux never moves its direct map of RAM, so those entries can outlive a flush.
          IF va < 3221225472 OR va >= {3221225472 + RAM_PAGES * 4096} OR prv = 0 OR satp < {S} THEN filled := filled || i; END IF;
        END IF;
      END IF;"""


def firmware():
    """The SBI calls Linux makes: clock, console and power."""
    return f"""
      pc := pc + 4;
      a := 0; b := 0;
      IF x[17] = {0x54494D45} THEN                                       -- set timer
        timecmp := CASE WHEN x[11] >= 1073741824 THEN {NEVER} ELSE x[10] | (x[11] << 32) END;
      ELSIF x[17] = {0x4442434E} THEN                                   -- console
        va := x[11] - {S};
        IF x[16] = 2 THEN printed := chr((x[10] & 255)::int4);
        ELSIF va < 0 OR va + x[10] > {RAM_PAGES * 4096} THEN a := {M - 2};
        ELSIF x[16] = 0 THEN
          printed := '';
          FOR k IN va .. va + x[10] - 1 LOOP
            page := (k >> 12)::int4;
            {load_page('page')}
            printed := printed || chr(greatest(1, (mem[(k >> 2)::int4] >> ((k & 3) << 3)::int4) & 255)::int4);
          END LOOP;
          b := x[10];
        ELSIF input <> '' THEN
          b := least(x[10], length(input));
          FOR k IN va .. va + b - 1 LOOP
            page := (k >> 12)::int4;
            {load_page('page')}
            {mark_dirty('page')}
            i := (k >> 2)::int4; sh := ((k & 3) << 3)::int4;
            mem[i] := (mem[i] & ~(255::int8 << sh)) | (ascii(substr(input, (k - va)::int4 + 1, 1))::int8 << sh);
          END LOOP;
          input := substr(input, b::int4 + 1);
          quiet_since := n + skew;
        END IF;
        IF printed <> '' THEN
          output := output || printed;
          quiet_since := n + skew;
          line := line || printed;
          IF until <> '' AND input = '' AND right(output, length(until)) = until THEN stop := n; END IF;
          IF echo AND strpos(line, E'\\n') > 0 THEN
            RAISE INFO '%', rtrim(replace(line, E'\\r', ''), E'\\n');
            line := '';
          END IF;
          printed := '';
        END IF;
      ELSIF x[17] = {0x53525354} THEN status := 'off'; stop := n;          -- power
      ELSIF x[17] = 16 THEN
        b := CASE x[16] WHEN 0 THEN 33554432 WHEN 1 THEN 20816
          WHEN 3 THEN (x[10] IN (16, {0x54494D45}, {0x53525354}, {0x4442434E}))::int4 ELSE 0 END;
      ELSE a := {M - 1}; END IF;
      x[10] := a; x[11] := b;"""


def cpu(compiled="", declare=""):
    return f"""
CREATE FUNCTION linux.cpu(m int, budget int8, until text, echo bool, idle_limit int8) RETURNS text LANGUAGE plpgsql
SET plan_cache_mode = force_generic_plan AS $cpu$
#variable_conflict use_variable
<<cpu>>
DECLARE
  -- Machine state, loaded from and saved to the machine table.
  pc int8; x int8[]; prv int4; sstatus int8; sie int8; sip int8; stvec int8; sscratch int8; sepc int8; scause int8;
  stval int8; scounteren int8; satp int8; resv int8; n int8; skew int8; timecmp int8; input text; status text;
  -- RAM in words, NULL where a page has not been loaded from the table yet.
  mem int8[] := array_fill(NULL::int8, ARRAY[{RAM_PAGES * 1024}], ARRAY[0]);
  -- Virtual page to (physical word - virtual word), NULL where unknown: readable and writable. Second half is user mode.
  tr int8[] := array_fill(NULL::int8, ARRAY[{2 * USER}], ARRAY[0]);
  tw int8[] := array_fill(NULL::int8, ARRAY[{2 * USER}], ARRAY[0]);
  filled int4[] := ARRAY[]::int4[];
  dirty bool[] := array_fill(NULL::bool, ARRAY[{RAM_PAGES}], ARRAY[0]); dirty_list int4[] := ARRAY[]::int4[];
  side int4; code_page int8 := -1; code_delta int8;
  -- The current instruction.
  ir int8; op int4; f3 int4; rd int4; a int8; b int8; v int8; va int8; pa int8; pte int8; csr int4; taken bool;
  i int4; sh int4; page int4; kind int4; level int4; words int8[];
  why int4 := 0; cause int8; tval int8;
  stop int8; deadline int8; timer_deadline int8; quiet_since int8; interrupts int8[] := ARRAY[]::int8[];
  output text := ''; line text := ''; printed text := '';
  {declare}
BEGIN
  SELECT t.pc, t.x, t.prv, t.sstatus, t.sie, t.sip, t.stvec, t.sscratch, t.sepc, t.scause, t.stval, t.scounteren,
         t.satp, t.resv, t.n, t.skew, t.timecmp, t.input, t.status
    INTO STRICT pc, x, prv, sstatus, sie, sip, stvec, sscratch, sepc, scause, stval, scounteren,
         satp, resv, n, skew, timecmp, input, status
    FROM linux.machine t WHERE t.id = m FOR UPDATE;
  IF status = 'off' THEN RAISE 'machine % is off', m; END IF;
  side := CASE prv WHEN 0 THEN {USER} ELSE 0 END;
  stop := n + budget;
  quiet_since := n + skew;
  LOOP
    -- Slow path: whatever stopped the fast loop below.
    IF why = {MISS} THEN {walk()}
    ELSIF why = {SBI} THEN {firmware()}
    ELSIF why = {WFI} THEN
      pc := pc + 4;
      IF timecmp = {NEVER} OR n + skew - quiet_since > idle_limit THEN stop := n;
      ELSIF n - 1 + skew < timecmp THEN skew := timecmp - n + 1; END IF;
    ELSIF why = {SFENCE} THEN
      pc := pc + 4;
      IF (ir >> 15) & 31 = 0 THEN {FLUSH}
      ELSE
        i := (a >> 12)::int4;
        tr[i] := NULL; tw[i] := NULL; tr[i + {USER}] := NULL; tw[i + {USER}] := NULL;
        IF code_page = i THEN code_page := -1; END IF;
      END IF;
    ELSIF why = {SATP} THEN {FLUSH}
    END IF;
    IF why = {TRAP} THEN
      sepc := pc; scause := cause; stval := tval;
      sstatus := (sstatus & ~290::int8) | ((sstatus & 2) << 4) | (prv << 8);
      prv := 1; side := 0; code_page := -1;
      pc := stvec & ~3::int8;
    END IF;
    why := 0;
    EXIT WHEN n >= stop;
    timer_deadline := CASE WHEN sie & 32 <> 0 THEN least(stop, timecmp - skew) ELSE stop END;
    IF prv = 0 OR sstatus & 2 <> 0 THEN
      deadline := timer_deadline;
      IF n >= deadline THEN
        interrupts := interrupts || n;
        why := {TRAP}; cause := {S + 5}; tval := 0;
        CONTINUE;
      END IF;
    ELSE deadline := stop; END IF;

    <<run>>
    LOOP
      EXIT WHEN n >= deadline;
{compiled}
{interpreter()}
    END LOOP;
  END LOOP;

  UPDATE linux.machine t SET pc = cpu.pc, x = cpu.x, prv = cpu.prv, sstatus = cpu.sstatus, sie = cpu.sie, sip = cpu.sip,
    stvec = cpu.stvec, sscratch = cpu.sscratch, sepc = cpu.sepc, scause = cpu.scause, stval = cpu.stval,
    scounteren = cpu.scounteren, satp = cpu.satp, resv = cpu.resv, n = cpu.n, skew = cpu.skew, timecmp = cpu.timecmp,
    input = cpu.input, status = cpu.status WHERE t.id = m;
  INSERT INTO linux.ram
    SELECT m, p, array_agg(mem[(p << 10) + w] ORDER BY w) FROM unnest(dirty_list) p, generate_series(0, 1023) w GROUP BY p
    ON CONFLICT ON CONSTRAINT ram_pkey DO UPDATE SET data = excluded.data;
  INSERT INTO linux.interrupt SELECT m, u FROM unnest(interrupts) u;
  IF output <> '' THEN INSERT INTO linux.console (machine, n, output) VALUES (m, cpu.n, cpu.output); END IF;
  IF echo AND line <> '' THEN RAISE INFO '%', replace(line, E'\\r', ''); END IF;
  RETURN output;
END $cpu$;
"""
