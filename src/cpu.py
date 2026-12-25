"""Generates linux.cpu(), the RISC-V machine in PL/pgSQL. Repeated code is written once here and inlined,
because a PL/pgSQL call would have to copy the machine's memory."""

M, S = 4294967295, 2147483648
RAM_PAGES = 8192
KERNEL_KEY = 1048576 - (0xC0000000 >> 2)   # code is indexed by pc >> 2: programs first, then the kernel
WARM_UP = 60   # more is slower, but uses less memory: a boot takes 820 MB at 10, 540 MB at 60 and 400 MB at 150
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
        FOREACH i IN ARRAY kfilled LOOP kr[i] := NULL; kw[i] := NULL; xr[i] := NULL; END LOOP;
        FOREACH i IN ARRAY ufilled LOOP ur[i] := NULL; uw[i] := NULL; xr[i] := NULL; END LOOP;
        FOREACH i IN ARRAY entered LOOP entry[i] := NULL; END LOOP;
        kfilled := ARRAY[]::int4[]; ufilled := ARRAY[]::int4[]; entered := ARRAY[]::int4[]; code_page := -1;"""

# Why the fast loop stopped.
MISS, TRAP, SBI, WFI, SFENCE, SATP, CSR_BAD = 1, 2, 3, 4, 5, 6, 7


def csr_instruction():
    return f"""
        IF f3 = 0 THEN
          IF ir = 115 THEN
            IF prv = 0 THEN why := {TRAP}; cause := 8; tval := 0; EXIT interpreter; END IF;
            why := {SBI}; EXIT interpreter;
          ELSIF ir = 1048691 THEN why := {TRAP}; cause := 3; tval := pc; EXIT interpreter;
          ELSIF prv = 0 THEN why := {TRAP}; cause := 2; tval := ir; EXIT interpreter;
          ELSIF ir = 270532723 THEN
            pc := sepc;
            prv := ((sstatus >> 8) & 1)::int4;
            sstatus := (sstatus & ~290::int8) | ((sstatus >> 4) & 2) | 32;
            key_base := CASE prv WHEN 1 THEN {KERNEL_KEY} ELSE 0 END;
            code_page := -1;
            deadline := timer_deadline;
            EXIT;
          ELSIF ir = 273678451 THEN why := {WFI}; EXIT interpreter;
          ELSIF ir >> 25 = 9 THEN why := {SFENCE}; EXIT interpreter;
          ELSE why := {TRAP}; cause := 2; tval := ir; EXIT interpreter; END IF;
        END IF;
        csr := (ir >> 20)::int4;
        IF prv = 0 AND csr & 768 <> 0 THEN why := {TRAP}; cause := 2; tval := ir; EXIT interpreter; END IF;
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
        ELSE why := {TRAP}; cause := 2; tval := ir; EXIT interpreter; END IF;
        IF f3 & 3 = 1 OR i <> 0 THEN
          IF f3 & 3 = 2 THEN b := v | b; ELSIF f3 & 3 = 3 THEN b := v & ~b; END IF;
          IF csr = 256 THEN
            sstatus := (sstatus & ~786722::int8) | (b & 786722);
            IF sstatus & 2 <> 0 THEN deadline := timer_deadline; END IF;
          ELSIF csr = 320 THEN sscratch := b;
          ELSIF csr = 321 THEN sepc := b & ~3::int8;
          ELSIF csr = 322 THEN scause := b;
          ELSIF csr = 323 THEN stval := b;
          ELSIF csr = 384 THEN
            satp := b & 2151677951;
            IF rd <> 1 THEN x[rd] := v; END IF;
            pc := pc + 4; why := {SATP}; EXIT interpreter;
          ELSIF csr = 260 THEN
            sie := b & 546;
            timer_deadline := CASE WHEN sie & 32 <> 0 THEN least(stop, timecmp - skew) ELSE stop END;
            deadline := timer_deadline;
          ELSIF csr = 261 THEN stvec := b;
          ELSIF csr = 262 THEN scounteren := b;
          ELSIF csr = 324 THEN sip := b & 2;
          ELSE why := {TRAP}; cause := 2; tval := ir; EXIT interpreter; END IF;
        END IF;"""


def interpreter():
    """Run instructions one at a time until a jump, a branch or something slow.

    A statement costs far more than an operator, so each kind of instruction is one big expression where it can be.
    For the same reason instructions are counted from the distance covered since `from_pc`, at every exit."""
    count = "n := n + ((pc - from_pc) >> 2)"
    r1, r2, rd = "x[((ir >> 15) & 31)::int4 + 1]", "x[((ir >> 20) & 31)::int4 + 1]", "x[COALESCE(NULLIF((ir >> 7) & 31, 0), 32)::int4 + 1]"
    imm = f"(((ir >> 20) # 2048) - 2048)"
    shift, sh = "(ir >> 20 & 31)::int4", "((va & 3) << 3)::int4"
    return f"""
      from_pc := pc;
      LOOP
        IF pc >> 12 <> code_page THEN
          code_page := (pc >> 12)::int4;
          code_delta := CASE WHEN prv = (code_page >= 786432)::int4 THEN xr[code_page] END;
          IF code_delta IS NULL THEN
            why := {MISS}; kind := 2; va := pc; {count};
            EXIT interpreter;
          END IF;
        END IF;
        ir := mem[((pc >> 2) + code_delta)::int4];
        IF ir & 127 = 19 THEN
          {rd} := CASE (ir >> 12) & 7
            WHEN 0 THEN ({r1} + {imm}) & {M}
            WHEN 7 THEN {r1} & ({imm} & {M})
            WHEN 1 THEN ({r1} << {shift}) & {M}
            WHEN 5 THEN CASE WHEN ir & 1073741824 = 0 THEN {r1} >> {shift} ELSE ({signed(r1)} >> {shift}) & {M} END
            WHEN 4 THEN {r1} # ({imm} & {M})
            WHEN 6 THEN {r1} | ({imm} & {M})
            WHEN 3 THEN ({r1} < ({imm} & {M}))::int4
            ELSE ({signed(r1)} < {imm})::int4 END;
          pc := pc + 4;
          CONTINUE;
        ELSIF ir & 127 = 3 AND (ir >> 12) & 7 NOT IN (3, 6, 7) THEN
          va := ({r1} + {imm}) & {M};
          v := mem[(va >> 2)::int4 + CASE prv WHEN 1 THEN kr[(va >> 12)::int4] ELSE ur[(va >> 12)::int4] END];
          IF v IS NULL THEN why := {MISS}; kind := 0; {count}; EXIT interpreter; END IF;
          {rd} := CASE (ir >> 12) & 7
            WHEN 2 THEN v
            WHEN 4 THEN (v >> {sh}) & 255
            WHEN 5 THEN (v >> {sh}) & 65535
            WHEN 0 THEN ((((v >> {sh}) & 255) # 128) - 128) & {M}
            ELSE ((((v >> {sh}) & 65535) # 32768) - 32768) & {M} END;
          pc := pc + 4;
          CONTINUE;
        ELSIF ir & 127 = 35 AND (ir >> 12) & 7 < 3 THEN
          va := ({r1} + ((((ir >> 25) << 5) | ((ir >> 7) & 31)) # 2048) - 2048) & {M};
          i := (va >> 2)::int4 + CASE prv WHEN 1 THEN kw[(va >> 12)::int4] ELSE uw[(va >> 12)::int4] END;
          IF i IS NULL THEN why := {MISS}; kind := 1; {count}; EXIT interpreter; END IF;
          mem[i] := CASE (ir >> 12) & 7
            WHEN 2 THEN {r2}
            WHEN 0 THEN (mem[i] & ~(255::int8 << {sh})) | (({r2} & 255) << {sh})
            ELSE (mem[i] & ~(65535::int8 << {sh})) | (({r2} & 65535) << {sh}) END;
          pc := pc + 4;
          CONTINUE;
        ELSIF ir & 127 = 99 AND (ir >> 12) & 7 NOT IN (2, 3) THEN
          {count} + 1;
          pc := CASE WHEN CASE (ir >> 12) & 7
              WHEN 0 THEN {r1} = {r2}
              WHEN 1 THEN {r1} <> {r2}
              WHEN 6 THEN {r1} < {r2}
              WHEN 7 THEN {r1} >= {r2}
              WHEN 4 THEN {r1} # {S} < {r2} # {S}
              ELSE {r1} # {S} >= {r2} # {S} END
            THEN (pc + ((((ir >> 31) << 12) | ((ir & 128) << 4) | ((ir >> 20) & 2016) | ((ir >> 7) & 30)) # 4096) - 4096) & {M}
            ELSE pc + 4 END;
          EXIT;
        ELSIF ir & 127 = 51 AND ir >> 25 IN (0, 32) THEN
          {rd} := CASE (ir >> 12) & 7
            WHEN 0 THEN CASE WHEN ir >> 25 = 0 THEN {r1} + {r2} ELSE {r1} - {r2} END & {M}
            WHEN 7 THEN {r1} & {r2}
            WHEN 6 THEN {r1} | {r2}
            WHEN 4 THEN {r1} # {r2}
            WHEN 1 THEN ({r1} << ({r2} & 31)::int4) & {M}
            WHEN 5 THEN CASE WHEN ir >> 25 = 0 THEN {r1} ELSE {signed(r1)} END >> ({r2} & 31)::int4 & {M}
            WHEN 3 THEN ({r1} < {r2})::int4
            ELSE ({r1} # {S} < {r2} # {S})::int4 END;
          pc := pc + 4;
          CONTINUE;
        ELSIF ir & 95 = 23 THEN
          {rd} := CASE WHEN ir & 32 = 0 THEN pc + (ir & 4294963200) ELSE ir & 4294963200 END & {M};
          pc := pc + 4;
          CONTINUE;
        ELSIF ir & 127 = 111 THEN
          {count} + 1;
          IF ir & 3968 <> 0 THEN {rd} := pc + 4; END IF;
          pc := (pc + ((((ir >> 31) << 20) | (ir & 1044480) | ((ir >> 9) & 2048) | ((ir >> 20) & 2046)) # 1048576) - 1048576) & {M};
          EXIT;
        ELSIF ir & 127 = 103 THEN
          {count} + 1;
          v := pc + 4;
          pc := ({r1} + {imm}) & 4294967294;
          IF ir & 3968 <> 0 THEN {rd} := v; END IF;
          EXIT;
        END IF;

        {count} + 1;
        from_pc := pc + 4;
        op := (ir & 127)::int4;
        f3 := ((ir >> 12) & 7)::int4;
        rd := ((ir >> 7) & 31)::int4 + 1;
        a := {r1};
        IF op = 51 AND ir >> 25 = 1 THEN
          b := {r2};
          IF f3 = 0 THEN v := ((a * (b & 65535)) + (((a * (b >> 16)) & 65535) << 16)) & {M};
          ELSIF f3 = 3 THEN v := {MULHU};
          ELSIF f3 = 1 THEN v := ({MULHU} - CASE WHEN a >= {S} THEN b ELSE 0 END - CASE WHEN b >= {S} THEN a ELSE 0 END) & {M};
          ELSIF f3 = 2 THEN v := ({MULHU} - CASE WHEN a >= {S} THEN b ELSE 0 END) & {M};
          ELSIF b = 0 THEN v := CASE WHEN f3 < 6 THEN {M} ELSE a END;
          ELSIF f3 = 5 THEN v := a / b;
          ELSIF f3 = 7 THEN v := a % b;
          ELSIF f3 = 4 THEN v := ({signed('a')} / {signed('b')}) & {M};
          ELSE v := ({signed('a')} % {signed('b')}) & {M}; END IF;
        ELSIF op = 115 THEN {csr_instruction()}
        ELSIF op = 47 THEN
          op := (ir >> 27)::int4;
          page := (a >> 12)::int4;
          i := (a >> 2)::int4 + CASE WHEN prv = 1 THEN CASE op WHEN 2 THEN kr[page] ELSE kw[page] END ELSE CASE op WHEN 2 THEN ur[page] ELSE uw[page] END END;
          IF i IS NULL THEN
            why := {MISS}; kind := CASE op WHEN 2 THEN 0 ELSE 1 END; va := a; n := n - 1;
            EXIT interpreter;
          END IF;
          b := x[((ir >> 20) & 31)::int4 + 1];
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
        ELSE why := {TRAP}; cause := 2; tval := ir; EXIT interpreter; END IF;
        IF rd <> 1 THEN x[rd] := v; END IF;
        pc := pc + 4;
      END LOOP;"""


# A program's page may run as compiled code only while its contents are what the compiler saw.
ENTER_PAGE = f"""
            IF verified[page] IS DISTINCT FROM vpage THEN
              verified[page] := CASE WHEN EXISTS (SELECT FROM linux.code c WHERE c.page = vpage AND c.data =
                ARRAY(SELECT mem[g] FROM generate_series(page << 10, (page << 10) + 1023) g)) THEN vpage ELSE -1 END;
              {FLUSH}
              kw[786432 + page] := NULL;
              code_page := vpage;
            END IF;
            IF verified[page] = vpage AND page_first[vpage] IS NOT NULL THEN
              FOR j IN page_first[vpage] .. page_last[vpage] LOOP
                entry[user_key[j]] := user_id[j];
                entered := entered || user_key[j];
              END LOOP;
            END IF;
            seen[vpage] := page;"""


# Linux never moves its direct map of RAM, so those translations can outlive a flush.
REMEMBER_KERNEL = f"ELSIF satp < {S} OR vpage < 786432 OR vpage >= {786432 + RAM_PAGES} THEN kfilled := kfilled || vpage; END IF;"


def walk():
    """Translate va through the page tables, then either fill the translation arrays or trap."""
    return f"""
      IF satp < {S} THEN pa := va;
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
          EXIT WHEN CASE WHEN prv = 0 THEN pte & 16 = 0 ELSE pte & 16 <> 0 AND kind = 2 END;
          EXIT WHEN CASE kind WHEN 2 THEN pte & 8 = 0 WHEN 1 THEN pte & 4 = 0 ELSE pte & 2 = 0 END;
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
        vpage := (va >> 12)::int4;
        IF kind = 2 THEN
          code_page := vpage;
          code_delta := (page - vpage) << 10;
          IF prv = 0 AND vpage < 1024 THEN
            {ENTER_PAGE}
          END IF;
          xr[vpage] := code_delta;
          IF prv = 0 THEN ufilled := ufilled || vpage; {REMEMBER_KERNEL}
        ELSE
          i := (page - vpage) << 10;
          IF kind = 1 THEN
            {mark_dirty('page')}
            IF verified[page] IS NOT NULL THEN                -- compiled code is being overwritten
              verified[page] := NULL;
              FOREACH j IN ARRAY entered LOOP entry[j] := NULL; END LOOP;
              FOREACH j IN ARRAY ufilled LOOP xr[j] := NULL; END LOOP;
              entered := ARRAY[]::int4[];
              code_page := -1;
            END IF;
          END IF;
          IF prv = 0 THEN
            ur[vpage] := i; IF kind = 1 THEN uw[vpage] := i; END IF;
            ufilled := ufilled || vpage;
          ELSE
            kr[vpage] := i; IF kind = 1 THEN kw[vpage] := i; END IF;
            {REMEMBER_KERNEL.replace("ELSIF", "IF", 1)}
          END IF;
        END IF;
      END IF;"""


def firmware():
    """The SBI calls Linux makes: clock, console and power."""
    return f"""
      pc := pc + 4;
      a := 0; b := 0;
      IF x17 = {0x54494D45} THEN                                       -- set timer
        timecmp := CASE WHEN x11 >= 1073741824 THEN {NEVER} ELSE x10 | (x11 << 32) END;
      ELSIF x17 = {0x4442434E} THEN                                   -- console
        va := x11 - {S};
        IF x16 = 2 THEN printed := chr((x10 & 255)::int4);
        ELSIF va < 0 OR va + x10 > {RAM_PAGES * 4096} THEN a := {M - 2};
        ELSIF x16 = 0 THEN
          printed := '';
          FOR k IN va .. va + x10 - 1 LOOP
            page := (k >> 12)::int4;
            {load_page('page')}
            printed := printed || chr(greatest(1, (mem[(k >> 2)::int4] >> ((k & 3) << 3)::int4) & 255)::int4);
          END LOOP;
          b := x10;
        ELSIF input <> '' THEN
          b := least(x10, length(input));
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
          IF echo AND strpos(line, E'\\n') > 0 THEN
            RAISE INFO '%', rtrim(replace(linux.from_bytes(line), E'\\r', ''), E'\\n');
            line := '';
          END IF;
          printed := '';
        END IF;
      ELSIF x17 = {0x53525354} THEN status := 'off'; stop := n;          -- power
      ELSIF x17 = 16 THEN
        b := CASE x16 WHEN 0 THEN 33554432 WHEN 1 THEN 20816
          WHEN 3 THEN (x10 IN (16, {0x54494D45}, {0x53525354}, {0x4442434E}))::int4 ELSE 0 END;
      ELSE a := {M - 1}; END IF;
      x10 := a; x11 := b;"""


def cpu():
    """The function's source, with holes the compiler fills: @DISPATCH@ @COLD@ @HEADS@ @USER_KEYS@ @USER_IDS@."""
    regs = [f"x{r}" for r in range(1, 32)]
    interpret = f"""
      x := ARRAY[0::int8, {', '.join(regs)}, 0];  -- the last one takes what is written to x0
      <<interpreter>>
      LOOP
        IF profiling THEN i := (pc >> 2)::int4 + key_base; IF i BETWEEN 0 AND 2097151 THEN heat[i] := COALESCE(heat[i], 0) + 1; END IF; END IF;
{interpreter()}
        t := COALESCE(entry[(pc >> 2)::int4 + key_base], @COLD@);
        IF ready[t] IS NULL AND NOT profiling THEN
          uses[t] := uses[t] + 1;
          IF uses[t] < {WARM_UP} THEN t := @COLD@; ELSE ready[t] := true; END IF;
        END IF;
        EXIT WHEN t <> @COLD@ OR n >= deadline;
      END LOOP;
      {' '.join(f'x{r} := x[{r + 1}];' for r in range(1, 32))}
      EXIT run WHEN why <> 0;"""
    source = f"""
CREATE OR REPLACE FUNCTION linux.cpu(m int, budget int8, until text, echo bool, idle_limit int8, profiling bool DEFAULT false) RETURNS text
LANGUAGE plpgsql SET plan_cache_mode = force_generic_plan AS $cpu$
#variable_conflict use_variable
<<cpu>>
DECLARE
  -- Scratch variables of compiled code. The most used names come last, where PL/pgSQL looks first.
  {' '.join(f'a{r} int8 NOT NULL := 0;' for r in range(1, 101))}
  {' '.join(f'b{r} int4 NOT NULL := 0;' for r in range(1, 101))}
  -- Machine state, loaded from and saved to the machine table.
  pc int8; prv int4; sstatus int8; sie int8; sip int8; stvec int8; sscratch int8; sepc int8; scause int8;
  stval int8; scounteren int8; satp int8; resv int8; n int8; skew int8; timecmp int8; input text; status text;
  -- RAM in words, NULL where a page has not been loaded from the table yet.
  mem int8[] := array_fill(NULL::int8, ARRAY[{RAM_PAGES * 1024}], ARRAY[0]);
  -- Virtual page to (physical word - virtual word), NULL where unknown: kernel and user, reads and writes, and code.
  kr int4[] := array_fill(NULL::int4, ARRAY[1048576], ARRAY[0]); kw int4[] := kr; xr int4[] := kr;
  ur int4[] := array_fill(NULL::int4, ARRAY[786432], ARRAY[0]);  uw int4[] := ur;
  kfilled int4[] := ARRAY[]::int4[]; ufilled int4[] := ARRAY[]::int4[];
  dirty bool[] := array_fill(NULL::bool, ARRAY[{RAM_PAGES}], ARRAY[0]); dirty_list int4[] := ARRAY[]::int4[];
  code_page int4 := -1; code_delta int4;
  -- Compiled code: t is the trace to run next, entry maps an address to its trace.
  t int4 := @COLD@; key_base int4;
  head_key int4[] := @HEADS@;
  user_key int4[] := @USER_KEYS@; user_id int4[] := @USER_IDS@;
  page_first int4[] := array_fill(NULL::int4, ARRAY[1024], ARRAY[0]); page_last int4[] := page_first;
  entry int4[] := array_fill(NULL::int4, ARRAY[2097152], ARRAY[0]); entered int4[] := ARRAY[]::int4[];
  -- PostgreSQL plans a statement the first time a session runs it, which costs memory and time.
  -- So a session interprets each trace at first, and remembers which ones it has started to run compiled.
  uses int4[] := array_fill(0, ARRAY[cardinality(head_key)]); ready bool[] := array_fill(NULL::bool, ARRAY[cardinality(head_key)]);
  verified int4[] := array_fill(NULL::int4, ARRAY[{RAM_PAGES}], ARRAY[0]);
  heat int4[]; seen int4[] := array_fill(NULL::int4, ARRAY[1024], ARRAY[0]);
  -- The current instruction.
  x int8[]; ir int8; op int4; f3 int4; rd int4; a int8; b int8; v int8; va int8; pa int8; pte int8; csr int4; from_pc int8;
  i int4; j int4; sh int4; page int4; vpage int4; kind int4; words int8[];
  why int4 := 0; cause int8; tval int8;
  stop int8; deadline int8; timer_deadline int8; quiet_since int8; interrupts int8[] := ARRAY[]::int8[];
  output text := ''; line text := ''; printed text := '';
  {' '.join(f'{r} int8 NOT NULL := 0;' for r in regs)}
BEGIN
  SELECT t.pc, t.prv, t.sstatus, t.sie, t.sip, t.stvec, t.sscratch, t.sepc, t.scause, t.stval, t.scounteren,
         t.satp, t.resv, t.n, t.skew, t.timecmp, t.input, t.status, {', '.join(f't.x[{r}]' for r in range(1, 32))}
    INTO STRICT pc, prv, sstatus, sie, sip, stvec, sscratch, sepc, scause, stval, scounteren,
         satp, resv, n, skew, timecmp, input, status, {', '.join(regs)}
    FROM linux.machine t WHERE t.id = m FOR UPDATE;
  IF status = 'off' THEN RAISE 'machine % is off', m; END IF;
  IF profiling THEN heat := array_fill(NULL::int4, ARRAY[2097152], ARRAY[0]); END IF;
  FOR i IN 1 .. cardinality(head_key) LOOP
    IF head_key[i] >= 1048576 THEN entry[head_key[i]] := i; END IF;
  END LOOP;
  FOR i IN 1 .. cardinality(user_key) LOOP
    page := user_key[i] >> 10;
    page_first[page] := COALESCE(page_first[page], i); page_last[page] := i;
  END LOOP;
  IF split_part(current_setting('linux.ready', true), ':', 1) = '@VERSION@' THEN
    FOREACH i IN ARRAY split_part(current_setting('linux.ready', true), ':', 2)::int4[] LOOP ready[i] := true; END LOOP;
  END IF;
  IF profiling THEN ready := array_fill(NULL::bool, ARRAY[cardinality(head_key)]); END IF;
  ready[@COLD@] := true;
  key_base := CASE prv WHEN 1 THEN {KERNEL_KEY} ELSE 0 END;
  stop := n + budget;
  quiet_since := n + skew;
  LOOP
    -- Slow path: whatever stopped the fast loop below.
    IF why = {MISS} THEN {walk()}
    ELSIF why = {SBI} THEN {firmware()}
    ELSIF why = {WFI} THEN
      pc := pc + 4;
      IF timecmp = {NEVER} OR n + skew - quiet_since > idle_limit OR (until <> '' AND input = '' AND right(output, length(until)) = until) THEN stop := n;
      ELSIF n - 1 + skew < timecmp THEN skew := timecmp - n + 1; END IF;
    ELSIF why = {SFENCE} THEN
      pc := pc + 4;
      IF (ir >> 15) & 31 = 0 THEN {FLUSH}
      ELSE
        i := (a >> 12)::int4;
        kr[i] := NULL; kw[i] := NULL; xr[i] := NULL;
        IF i < 786432 THEN ur[i] := NULL; uw[i] := NULL; END IF;
        IF code_page = i THEN code_page := -1; END IF;
      END IF;
    ELSIF why = {SATP} THEN {FLUSH}
    END IF;
    IF why = {TRAP} THEN
      sepc := pc; scause := cause; stval := tval;
      sstatus := (sstatus & ~290::int8) | ((sstatus & 2) << 4) | (prv << 8);
      prv := 1; key_base := {KERNEL_KEY}; code_page := -1;
      pc := stvec & ~3::int8;
    END IF;
    IF why > {MISS} THEN t := COALESCE(entry[(pc >> 2)::int4 + key_base], @COLD@); END IF;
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

    BEGIN
      <<run>>
      LOOP
        IF n >= deadline OR ready[t] IS NULL THEN
          EXIT WHEN n >= deadline;
          uses[t] := uses[t] + 1;
          IF profiling THEN NULL;
          ELSIF uses[t] < {WARM_UP} THEN
            i := head_key[t]; pc := (CASE WHEN i >= 1048576 THEN i - {KERNEL_KEY} ELSE i END)::int8 << 2;
            t := @COLD@;
          ELSE ready[t] := true; END IF;
        END IF;
@DISPATCH@
      END LOOP;
      IF t <> @COLD@ THEN
        i := head_key[t]; pc := (CASE WHEN i >= 1048576 THEN i - {KERNEL_KEY} ELSE i END)::int8 << 2;
      END IF;
    EXCEPTION WHEN null_value_not_allowed THEN
      -- Compiled code touched an address with no known translation. The interpreter takes over at that instruction.
            SELECT s.resume INTO v FROM linux.site s WHERE s.version = @VERSION@ AND s.trace = t AND s.variable = substring(SQLERRM FROM '[abx]\\d+');
      IF NOT FOUND THEN RAISE; END IF;
      n := n + (v >> 32); pc := v & {M}; t := @COLD@;
    END;
  END LOOP;

  UPDATE linux.machine t SET pc = cpu.pc, prv = cpu.prv, sstatus = cpu.sstatus, sie = cpu.sie, sip = cpu.sip,
    stvec = cpu.stvec, sscratch = cpu.sscratch, sepc = cpu.sepc, scause = cpu.scause, stval = cpu.stval,
    scounteren = cpu.scounteren, satp = cpu.satp, resv = cpu.resv, n = cpu.n, skew = cpu.skew, timecmp = cpu.timecmp,
    input = cpu.input, status = cpu.status, x[0:31] = ARRAY[0::int8, {', '.join(regs)}] WHERE t.id = m;
  INSERT INTO linux.ram
    SELECT m, q.saved, ARRAY(SELECT mem[g] FROM generate_series(q.saved << 10, (q.saved << 10) + 1023) g) FROM unnest(dirty_list) q(saved)
    ON CONFLICT ON CONSTRAINT ram_pkey DO UPDATE SET data = excluded.data;
  INSERT INTO linux.interrupt SELECT m, u FROM unnest(interrupts) u;
  output := linux.from_bytes(output);
  IF output <> '' THEN INSERT INTO linux.console (machine, n, output) VALUES (m, cpu.n, cpu.output); END IF;
  IF echo AND line <> '' THEN RAISE INFO '%', replace(line, E'\\r', ''); END IF;
  IF profiling THEN
    INSERT INTO linux.heat AS h (key, fresh) SELECT q.at, heat[q.at] FROM generate_series(0, 2097151) q(at) WHERE heat[q.at] IS NOT NULL
      ON CONFLICT ON CONSTRAINT heat_pkey DO UPDATE SET fresh = h.fresh + excluded.fresh;
    INSERT INTO linux.heat AS h (key, entries) SELECT t.key, uses[t.id] FROM linux.trace t WHERE t.key >= 0 AND uses[t.id] > 0
      ON CONFLICT ON CONSTRAINT heat_pkey DO UPDATE SET entries = h.entries + excluded.entries;
    INSERT INTO linux.code SELECT q.at, ARRAY(SELECT mem[g] FROM generate_series(seen[q.at] << 10, (seen[q.at] << 10) + 1023) g)
      FROM generate_series(0, 1023) q(at) WHERE seen[q.at] IS NOT NULL ON CONFLICT DO NOTHING;
  END IF;
  IF NOT profiling THEN PERFORM set_config('linux.ready', '@VERSION@:' || array_positions(ready, true)::text, false); END IF;
  RETURN output;
END $cpu$;
"""
    return source, interpret
