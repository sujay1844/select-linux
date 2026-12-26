"""Boot the same kernel and disk in QEMU: whatever fails here is the guest's fault, not the SQL's.

    test/qemu.py [QEMU arguments]
"""
import os, select, subprocess, sys, time
from pathlib import Path

out = Path(__file__).parent.parent / "guest/out"
p = subprocess.Popen(["qemu-system-riscv32", "-M", "virt", "-m", "64", "-nographic", "-kernel", out / "kernel", "-initrd", out / "initrd", "-append", "console=hvc0", *sys.argv[1:]],
                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
seen, start, lines = b"", time.time(), [b"exit\n", b"uname -a; echo done $((6*7))\n"]
while time.time() - start < 30 and b"done 42" not in seen:
    if select.select([p.stdout], [], [], 0.3)[0]: seen += os.read(p.stdout.fileno(), 65536)
    elif seen.endswith(b"~ # ") and lines:
        p.stdin.write(lines.pop(0)); p.stdin.flush()
p.kill()
print(seen[-250:].decode(errors="replace"))
sys.exit(b"done 42" not in seen)
