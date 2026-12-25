"""Boot the SQL computer in steps and check every register and all of memory against the reference CPU.

    test/compare.py [instructions] [step] [typed input]
"""
import os, subprocess, sys, tempfile
from pathlib import Path

root = Path(__file__).parent.parent
total, step = int(sys.argv[1]) if len(sys.argv) > 1 else 5_000_000, int(sys.argv[2]) if len(sys.argv) > 2 else 500_000
typed = sys.argv[3].encode().decode("unicode_escape") if len(sys.argv) > 3 else ""
STATE = "n, pc, prv, sstatus, sie, stvec, sscratch, sepc, scause, stval, satp"
ME = f"compare{os.getpid()}"  # so that several can run at once
NAMES = STATE.split(", ")[1:] + [f"x{i}" for i in range(1, 32)]


def sql(text):
    r = subprocess.run([root / "pg.sh", "psql", "-qAtv", "ON_ERROR_STOP=1"], input="SET statement_timeout = 40000;\n" + text, capture_output=True, text=True)
    if r.returncode: sys.exit(r.stderr)
    return r.stdout.split("\n")


def run(m, to, every):
    """Run machine m to instruction `to` in slices, returning {n: [registers]} and leaving memory in the table."""
    lines = sql(f"SELECT n FROM linux.machine WHERE id = {m};")
    n, script = int(lines[0]), "SET client_min_messages = warning;\n"
    while n < to:
        script += f"SELECT length(linux.cpu({m}, least({every}, {to} - (SELECT n FROM linux.machine WHERE id = {m})), '', false, 9223372036854775807)) WHERE (SELECT n FROM linux.machine WHERE id = {m}) < {to};\n"
        script += f"SELECT '@', {STATE}, array_to_string(x[1:31], '|') FROM linux.machine WHERE id = {m};\n"
        n += every
    return {int(f[1]): list(map(int, f[2:])) for f in (l.split("|") for l in sql(script)) if f[0] == "@"}


def memory_hash(m):
    h, pages = 1469598103934665603, {}
    for l in sql(f"SELECT page, array_to_string(data, ',') FROM linux.ram WHERE machine = {m};"):
        if l:
            p, d = l.split("|"); pages[int(p)] = d.split(",")
    prime, mask, zero = 1099511628211, 2**64 - 1, pow(1099511628211, 1024, 2**64)
    for p in range(8192):
        if p not in pages: h = h * zero & mask; continue
        for w in pages[p]: h = (h ^ int(w)) * prime & mask
    return f"{h:016x}"


def reference(m, at):
    log = "\n".join(l for l in sql(f"SELECT n FROM linux.interrupt WHERE machine = {m} ORDER BY n;") if l)
    out = {}
    with tempfile.TemporaryDirectory() as d:
        subprocess.run(["cc", "-O2", "-o", f"{d}/emu", root / "ref/emu.c"], check=True)
        Path(f"{d}/irq").write_text(log)
        g = root / "guest/out"
        r = subprocess.run([f"{d}/emu", "-k", g / "kernel", "-d", g / "machine.dtb", "-r", g / "initrd", "-i", f"{d}/irq", "-n", str(max(at)),
                            "-c", ",".join(map(str, sorted(at))), "-t", typed], capture_output=True)
    for l in r.stdout.decode("latin1").split("\n"):
        if l.startswith("@"):
            f = l[1:].split(); out[int(f[0])] = (list(map(int, f[1:-1])), f[-1])
    if not out: sys.exit(f"reference CPU gave nothing: {r.stderr.decode()[-500:]}")
    return out, len(log.split())


def differences(mine, ref):
    return [f"{k}: sql {a:#x}, reference {b:#x}" for k, a, b in zip(NAMES, mine, ref) if a != b]


def remove():
    sql(f"DELETE FROM linux.machine WHERE name = '{ME}' OR name LIKE '{ME}-%';")


def boot():
    quoted = typed.replace("'", "''")
    remove()
    m = int(sql(f"SELECT linux.create('{ME}');")[0])
    sql(f"UPDATE linux.machine SET input = '{quoted}' WHERE id = {m};")
    return m


def narrow(good, bad):
    """Find the single slice, as short as the CPU allows, after which the two machines differ."""
    m, name = boot(), ME
    if good: run(m, good, step)
    lo, hi, attempt = good, bad, 0
    while True:
        attempt += 1
        copy = int(sql(f"SELECT linux.clone('{name}', '{ME}-{attempt}');")[0])
        got = run(copy, lo + max(1, (hi - lo) // 2), hi)
        at = max(got)
        wrong = differences(got[at], reference(copy, [at])[0][at][0])
        if wrong and (hi - lo <= 1 or at >= hi): break
        if wrong: hi = at
        else: lo, name = at, f"{ME}-{attempt}"
    where = sql(f"SELECT to_hex(pc), prv, status FROM linux.machine WHERE name = '{name}';")[0]
    print(f"FIRST DIFFERENCE after n={lo} (pc|prv|status {where}), seen at n={at}:")
    print("\n".join(wrong))


m = boot()
mine = run(m, total, step)
ref, interrupts = reference(m, list(mine))
good = 0
for n in sorted(mine):
    if n not in ref or differences(mine[n], ref[n][0]):
        narrow(good, n)
        remove()
        sys.exit(1)
    good = n
memory = memory_hash(m) == ref[good][1]
print(f"{typed[:40]!r}: {len(mine)} checkpoints up to instruction {good} match, {interrupts} timer interrupts, memory {'matches' if memory else 'DIFFERS'}")
remove()
sys.exit(not memory)
