"""Emit the SQL for the speed test: an interpreter, and the program translated block by block.
The real project would do this translation in SQL too; Python only stands in for the measurement."""
import struct, sys
from pathlib import Path

code = Path(sys.argv[1]).read_bytes()
code += b"\0" * (-len(code) % 4)
words = struct.unpack(f"<{len(code) // 4}I", code)
BASE, M, S = 0x80000000, "4294967295", "2147483648"
RAM_WORDS = 65536


def sx(v, bits):
    return v - (1 << bits) if v >> (bits - 1) & 1 else v


def signed(e):
    return f"(({e} # {S}) - {S})"


def alu(f3, alt, a, b, shift):
    return {
        0: f"(({a} {'-' if alt else '+'} {b}) & {M})", 1: f"(({a} << {shift}) & {M})",
        2: f"({signed(a)} < {signed(b)})::int4::int8", 3: f"({a} < {b})::int4::int8",
        4: f"({a} # {b})", 5: f"(({signed(a)} >> {shift}) & {M})" if alt else f"({a} >> {shift})",
        6: f"({a} | {b})", 7: f"({a} & {b})",
    }[f3]


def muldiv(f3, a, b):
    if f3 == 0:
        return f"((({a} * ({b} & 65535)) + ((({a} * ({b} >> 16)) & 65535) << 16)) & {M})"
    if f3 == 3:
        return f"div({a}::numeric * {b}, 4294967296)::int8"
    if f3 == 5:
        return f"(CASE WHEN {b} = 0 THEN {M} ELSE {a} / {b} END)"
    if f3 == 7:
        return f"(CASE WHEN {b} = 0 THEN {a} ELSE {a} % {b} END)"
    raise NotImplementedError(f3)


def load(f3, addr):
    word = f"mem[((({addr}) - {S}) >> 2)::int4 + 1]"
    if f3 == 2:
        return word
    bits = 8 if f3 & 3 == 0 else 16
    v = f"(({word} >> ((({addr}) & 3) << 3)::int4) & {(1 << bits) - 1})"
    return v if f3 & 4 else f"((({v} # {1 << bits - 1}) - {1 << bits - 1}) & {M})"


def store(f3, addr, v):
    slot = f"mem[((ea - {S}) >> 2)::int4 + 1]"
    if f3 == 2:
        write = [f"{slot} := {v};"]
    else:
        mask = 255 if f3 == 0 else 65535
        sh = "((ea & 3) << 3)::int4"
        write = [f"{slot} := ({slot} & ~({mask}::int8 << {sh})) | (({v} & {mask}) << {sh});"]
    return [f"ea := {addr};", f"IF ea >= {S} THEN", *write,
            f"ELSIF ea = 268435456 THEN console := console || chr(({v} & 255)::int4);",
            "ELSE cycles := n; RETURN; END IF;"]


CMP = {0: "=", 1: "<>", 4: "<", 5: ">=", 6: "<", 7: ">="}


def fields(w):
    return w & 127, w >> 7 & 31, w >> 12 & 7, w >> 15 & 31, w >> 20 & 31, w >> 25


def jimm(w):
    return sx((w >> 31) << 20 | (w >> 12 & 255) << 12 | (w >> 20 & 1) << 11 | (w >> 21 & 1023) << 1, 21)


def bimm(w):
    return sx((w >> 31) << 12 | (w >> 7 & 1) << 11 | (w >> 25 & 63) << 5 | (w >> 8 & 15) << 1, 13)


# Follow control flow from the entry point, so data is never translated.
leaders, seen, todo = {BASE}, set(), [BASE]
while todo:
    pc = todo.pop()
    while pc not in seen:
        seen.add(pc)
        w = words[(pc - BASE) // 4]
        op, rd, *_ = fields(w)
        targets = []
        if op == 0x6F:
            targets = [pc + jimm(w)] + ([pc + 4] if rd else [])
        elif op == 0x63:
            targets = [pc + bimm(w), pc + 4]
        elif op == 0x67:
            targets = [pc + 4] if rd else []
        if op in (0x6F, 0x63, 0x67):
            leaders.update(targets)
            todo += targets
            break
        pc += 4


def uses(w):
    op, _, _, rs1, rs2, _ = fields(w)
    return {0x33: {rs1, rs2}, 0x63: {rs1, rs2}, 0x23: {rs1, rs2}, 0x13: {rs1}, 0x03: {rs1}, 0x67: {rs1}}.get(op, set())


def translate(start, fold):
    """One basic block as PL/pgSQL. With fold, values used once and then overwritten are
    substituted into the expression that uses them instead of being assigned."""
    block, pc = [], start
    while True:
        w = words[(pc - BASE) // 4]
        block.append((pc, w))
        pc += 4
        if w & 127 in (0x6F, 0x63, 0x67) or pc in leaders:
            break
    out, pending = [], {}                       # pending: reg -> (expr, regs read, reads memory)

    def emit(r):
        expr, _, _ = pending.pop(r)
        for other in [o for o, p in pending.items() if r in p[1]]:
            if other in pending:
                emit(other)
        out.append(f"x{r} := {expr};")

    def dies(r, i):
        """r is not read again after instruction i before being overwritten in this block."""
        for _, w in block[i + 1:]:
            if r in uses(w):
                return False
            if fields(w)[0] not in (0x63, 0x23) and fields(w)[1] == r:
                return True
        return False

    def get(r, i, reads):
        if r == 0:
            return "0::int8"
        if r in pending:
            expr, regs, mem = pending[r]
            single = fields(block[i][1])[3:5].count(r) == 1 or fields(block[i][1])[0] in (0x13, 0x03, 0x67)
            if single and len(expr) < 400 and (dies(r, i) or fields(block[i][1])[1] == r and fields(block[i][1])[0] not in (0x63, 0x23)):
                reads[0] |= regs
                reads[1] |= mem
                del pending[r]
                return expr
            emit(r)
        reads[0].add(r)
        return f"x{r}"

    end, selfloop = [], False
    for i, (pc, w) in enumerate(block):
        op, rd, f3, rs1, rs2, f7 = fields(w)
        reads, value = [set(), False], None
        if op == 0x33:
            a = get(rs1, i, reads)
            b = get(rs2, i, reads)
            value = muldiv(f3, a, b) if f7 == 1 else alu(f3, f7 == 32, a, b, f"({b} & 31)::int4")
        elif op == 0x13:
            a, imm = get(rs1, i, reads), sx(w >> 20, 12)
            if f3 == 0:
                value = f"{imm & 0xFFFFFFFF}::int8" if rs1 == 0 else a if imm == 0 else f"(({a} {'-' if imm < 0 else '+'} {abs(imm)}) & {M})"
            else:
                value = alu(f3, f3 == 5 and f7 == 32, a, f"{imm & 0xFFFFFFFF}::int8", rs2)
        elif op == 0x37:
            value = f"{w & 0xFFFFF000}::int8"
        elif op == 0x17:
            value = f"{(pc + (w & 0xFFFFF000)) & 0xFFFFFFFF}::int8"
        elif op == 0x03:
            imm = sx(w >> 20, 12)
            a = get(rs1, i, reads)
            value = load(f3, f"({a} {'-' if imm < 0 else '+'} {abs(imm)}) & {M}")
            reads[1] = True
        elif op == 0x23:
            imm = sx(f7 << 5 | rd, 12)
            a, v = get(rs1, i, reads), get(rs2, i, reads)
            for r in [r for r, p in pending.items() if p[2]]:
                if r in pending:
                    emit(r)
            out += store(f3, f"({a} {'-' if imm < 0 else '+'} {abs(imm)}) & {M}", v)
            continue
        elif op == 0x63:
            a, b = get(rs1, i, reads), get(rs2, i, reads)
            if f3 in (4, 5):
                a, b = signed(a), signed(b)
            cond = f"{a} {CMP[f3]} {b}"
            if any(r in reads[0] for r in pending):       # keep the values the test needs
                out.append(f"taken := {cond};")
                cond = "taken"
            for r in list(pending):
                if r in pending:
                    emit(r)
            target = pc + bimm(w)
            selfloop = target == start
            end = [f"EXIT WHEN NOT ({cond});"] if selfloop else [f"IF {cond} THEN pc := {target}; ELSE pc := {pc + 4}; END IF;"]
            break
        elif op == 0x6F:
            end = [f"pc := {pc + jimm(w)};"]
            value = f"{pc + 4}::int8"
        elif op == 0x67:
            imm = sx(w >> 20, 12)
            out.append(f"pc := ({get(rs1, i, reads)} + {imm}) & 4294967294;")
            value = f"{pc + 4}::int8"
        else:
            raise NotImplementedError(hex(w))
        if rd:
            for r in [r for r, p in pending.items() if rd in p[1] and r != rd]:
                if r in pending:
                    emit(r)
            pending[rd] = (value, reads[0], reads[1])
            if not fold:
                emit(rd)
    else:
        if not end and block[-1][1] & 127 != 0x67:
            end = [f"pc := {block[-1][0] + 4};"]
    for r in list(pending):
        if r in pending:
            emit(r)
    body = [f"n := n + {len(block)};"] + out
    if selfloop:
        return ["LOOP", *body, *end, "END LOOP;", f"pc := {block[-1][0] + 4};"]
    return body + end


def tree(pcs, blocks):
    if len(pcs) == 1:
        return blocks[pcs[0]]
    mid = len(pcs) // 2
    return [f"IF pc < {pcs[mid]} THEN", *tree(pcs[:mid], blocks), "ELSE", *tree(pcs[mid:], blocks), "END IF;"]


INTERPRETER = f"""
CREATE FUNCTION run_interpreter(prog int8[], OUT console text, OUT cycles int8) LANGUAGE plpgsql AS $$
#variable_conflict use_variable
DECLARE
  mem int8[] := prog || array_fill(0::int8, ARRAY[{RAM_WORDS} - cardinality(prog)]);
  x int8[] := array_fill(0::int8, ARRAY[32]);
  pc int8 := {S}; n int8 := 0; ir int8; op int4; rd int4; f3 int4; a int8; b int8; v int8; ea int8; sh int4; alt bool;
BEGIN
  console := '';
  LOOP
    ir := mem[((pc - {S}) >> 2)::int4 + 1];
    n := n + 1;
    op := (ir & 127)::int4;
    rd := ((ir >> 7) & 31)::int4;
    f3 := ((ir >> 12) & 7)::int4;
    a := x[((ir >> 15) & 31)::int4 + 1];
    IF op = 19 OR op = 51 THEN
      IF op = 19 THEN
        b := (((ir >> 20) # 2048) - 2048) & {M};
        alt := f3 = 5 AND ir & 1073741824 <> 0;
      ELSE
        b := x[((ir >> 20) & 31)::int4 + 1];
        alt := ir & 1073741824 <> 0;
      END IF;
      IF op = 51 AND ir & 33554432 <> 0 THEN
        IF f3 = 0 THEN v := {muldiv(0, 'a', 'b')};
        ELSIF f3 = 3 THEN v := {muldiv(3, 'a', 'b')};
        ELSIF f3 = 5 THEN v := {muldiv(5, 'a', 'b')};
        ELSIF f3 = 7 THEN v := {muldiv(7, 'a', 'b')};
        ELSE RAISE 'muldiv %', f3; END IF;
      ELSIF f3 = 0 THEN IF alt THEN v := (a - b) & {M}; ELSE v := (a + b) & {M}; END IF;
      ELSIF f3 = 7 THEN v := a & b;
      ELSIF f3 = 1 THEN v := (a << (b & 31)::int4) & {M};
      ELSIF f3 = 5 THEN IF alt THEN v := {alu(5, True, 'a', 'b', '(b & 31)::int4')}; ELSE v := a >> (b & 31)::int4; END IF;
      ELSIF f3 = 4 THEN v := a # b;
      ELSIF f3 = 6 THEN v := a | b;
      ELSIF f3 = 3 THEN v := (a < b)::int4;
      ELSE v := {alu(2, False, 'a', 'b', '')}; END IF;
      pc := pc + 4;
    ELSIF op = 3 THEN
      ea := (a + ((ir >> 20) # 2048) - 2048) & {M};
      v := mem[((ea - {S}) >> 2)::int4 + 1];
      IF f3 <> 2 THEN
        v := v >> ((ea & 3) << 3)::int4;
        IF f3 = 4 THEN v := v & 255;
        ELSIF f3 = 0 THEN v := (((v & 255) # 128) - 128) & {M};
        ELSIF f3 = 5 THEN v := v & 65535;
        ELSE v := (((v & 65535) # 32768) - 32768) & {M}; END IF;
      END IF;
      pc := pc + 4;
    ELSIF op = 35 THEN
      b := x[((ir >> 20) & 31)::int4 + 1];
      ea := (a + ((((ir >> 25) << 5) | rd) # 2048) - 2048) & {M};
      IF ea >= {S} THEN
        IF f3 = 2 THEN mem[((ea - {S}) >> 2)::int4 + 1] := b;
        ELSE
          sh := ((ea & 3) << 3)::int4;
          v := CASE f3 WHEN 0 THEN 255 ELSE 65535 END;
          mem[((ea - {S}) >> 2)::int4 + 1] := (mem[((ea - {S}) >> 2)::int4 + 1] & ~(v << sh)) | ((b & v) << sh);
        END IF;
      ELSIF ea = 268435456 THEN console := console || chr((b & 255)::int4);
      ELSE cycles := n; RETURN; END IF;
      pc := pc + 4;
      CONTINUE;
    ELSIF op = 99 THEN
      b := x[((ir >> 20) & 31)::int4 + 1];
      IF (CASE f3 WHEN 0 THEN a = b WHEN 1 THEN a <> b WHEN 6 THEN a < b WHEN 7 THEN a >= b
           WHEN 4 THEN (a # {S}) < (b # {S}) ELSE (a # {S}) >= (b # {S}) END) THEN
        pc := pc + ((((ir >> 31) << 12) | (((ir >> 7) & 1) << 11) | (((ir >> 25) & 63) << 5) | (((ir >> 8) & 15) << 1)) # 4096) - 4096;
      ELSE pc := pc + 4; END IF;
      CONTINUE;
    ELSIF op = 111 THEN
      v := pc + 4;
      pc := pc + ((((ir >> 31) << 20) | (((ir >> 12) & 255) << 12) | (((ir >> 20) & 1) << 11) | (((ir >> 21) & 1023) << 1)) # 1048576) - 1048576;
    ELSIF op = 103 THEN
      v := pc + 4;
      pc := (a + ((ir >> 20) # 2048) - 2048) & 4294967294;
    ELSIF op = 55 THEN v := ir & 4294963200; pc := pc + 4;
    ELSIF op = 23 THEN v := (pc + (ir & 4294963200)) & {M}; pc := pc + 4;
    ELSE RAISE 'bad instruction % at %', to_hex(ir), to_hex(pc); END IF;
    IF rd <> 0 THEN x[rd + 1] := v; END IF;
  END LOOP;
END $$;
"""


def compiled(name, fold):
    pcs = sorted(p for p in leaders if p in seen)
    blocks = {p: translate(p, fold) for p in pcs}
    regs = " ".join(f"x{i} int8 := 0;" for i in range(1, 32))
    body = "\n".join(tree(pcs, blocks))
    return f"""
CREATE FUNCTION {name}(prog int8[], OUT console text, OUT cycles int8) LANGUAGE plpgsql AS $$
DECLARE
  mem int8[] := prog || array_fill(0::int8, ARRAY[{RAM_WORDS} - cardinality(prog)]);
  {regs}
  pc int8 := {S}; n int8 := 0; ea int8; taken bool;
BEGIN
  console := '';
  LOOP
{body}
  END LOOP;
END $$;
"""


print("CREATE TABLE prog AS SELECT '{" + ",".join(map(str, words)) + "}'::int8[] AS image;")
print(INTERPRETER, compiled("run_translated", False), compiled("run_folded", True))
