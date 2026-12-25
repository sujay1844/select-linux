"""Drive terminal.py the way a person would, and check the screen for what should be there."""
import fcntl, os, pty, re, select, struct, sys, termios, time

pid, fd = pty.fork()
if pid == 0:
    time.sleep(0.2)
    os.execv("./terminal.py", ["./terminal.py", "tty-test", *sys.argv[1:]])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))


def until(pattern, limit=25):
    seen, start = "", time.time()
    while not re.search(pattern, seen):
        if time.time() - start > limit: sys.exit(f"FAIL: no {pattern!r} in {seen[-1500:]!r}")
        if select.select([fd], [], [], 0.2)[0]: seen += os.read(fd, 65536).decode(errors="replace")
    print(f"ok   {pattern!r} after {time.time() - start:.2f} s")
    return seen


until(r"~ # $")
for keys, wanted in [("e", "e"), ("cho $((6*7))", r"7\)\)"), ("\n", r"42\r\n~ # $"), ("vi /tmp/x\n", r"/tmp/x"), ("ihello\nworld", "world"), ("\x1b:wq\n", r"~ # $"),
                     ("cat /tmp/x\n", r"hello\r\nworld\r\n~ # $"), ("top\n", r"Load average"), ("", "Load average"), ("q", r"~ # $"), ("sleep 5000\n", "sleep 5000"), ("\x03", r"~ # $")]:
    if keys: os.write(fd, keys.encode())
    until(wanted)
os.write(fd, b"\x1d")
os.waitpid(pid, 0)
