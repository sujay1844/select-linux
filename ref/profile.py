"""Top functions in an emu -p profile, by instructions executed."""
import bisect, struct, sys
hits = struct.unpack(f"<{(n := len(d := open(sys.argv[1], 'rb').read())) // 4}I", d)
syms = sorted((int(a, 16), s) for a, t, s in (l.split() for l in open(sys.argv[2])) if t in "tT")
addrs = [a for a, _ in syms]
total, per = sum(hits), {}
for i, h in enumerate(hits):
    if h:
        va = 0xC0000000 + i * 4
        k = syms[bisect.bisect_right(addrs, va) - 1][1] if va < 0xC0000000 + int(sys.argv[3]) else "(user)"
        per[k] = per.get(k, 0) + h
print(f"{total} instructions, {sum(1 for h in hits if h)} distinct")
hot, acc = sorted(hits, reverse=True), 0
for i, h in enumerate(hot):
    acc += h
    for f in (50, 80, 90, 95, 99):
        if (acc - h) * 100 < total * f <= acc * 100: print(f"  {f}% of execution in {i + 1} instructions")
for k, v in sorted(per.items(), key=lambda t: -t[1])[:22]: print(f"{100 * v / total:5.1f}%  {v:>10}  {k}")
