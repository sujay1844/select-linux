"""Film a real terminal session with captions: tools/film.py out.json. Run it where linux.sql, sqlite.sql and terminal.py are, with PGHOST set."""
import fcntl, json, os, pty, re, select, struct, sys, termios, time

W, H = 104, 25
PG, SH, GUEST = r"\w+=[*]?>\S* $", r"\$\S* $", r"~ # $"
CLEAR = (r"\! clear", PG)
SCRIPT = [
    ("scene", "A stock PostgreSQL. No settings changed."), ("run", "psql", PG), ("run", r"\dx", PG), ("wait", 1.5),
    ("scene", "One SQL file, as an ordinary user."), ("run", r"\i linux.sql", PG), ("wait", 1),
    ("scene", "Now boot Linux."), ("run", "SELECT * FROM linux;", PG, "The CPU is a PL/pgSQL function. The RAM is a table."), ("wait", 3),
    ("scene", "It has transactions.", CLEAR), ("run", "BEGIN;", PG), ("run", "SELECT linux.sh('rm -rf /bin /etc');", PG), ("run", "SELECT linux.sh('cat /etc/motd');", PG), ("wait", 1.2),
    ("run", "ROLLBACK;", PG), ("run", "SELECT linux.sh('cat /etc/motd');", PG), ("wait", 2),
    ("scene", "Copy a running computer. The twin keeps its own memory.", CLEAR), ("run", "SELECT linux.sh('x=42');", PG), ("run", "SELECT linux.clone('linux', 'twin');", PG),
    ("run", "SELECT linux.sh('x=99; echo $x');", PG), ("run", "SELECT linux.sh('echo $x', 'twin');", PG), ("wait", 2),
    ("scene", "Processes are rows. DELETE is kill -9.", CLEAR), ("run", "SELECT linux.sh('sleep 1000 &');", PG),
    ("run", "SELECT pid, state, command FROM linux.processes WHERE machine = 'linux' AND memory > 0;", PG), ("wait", 1),
    ("run", "DELETE FROM linux.processes WHERE command = 'sleep 1000';", PG),
    ("run", "SELECT pid, state, command FROM linux.processes WHERE machine = 'linux' AND memory > 0;", PG), ("wait", 1.5),
    ("scene", "Hot machine code is compiled to SQL, by a compiler written in SQL.", CLEAR), ("run", "SELECT body FROM linux.trace WHERE key = 17371;", PG), ("wait", 4),
    ("scene", "Install SQLite in it, with an INSERT.", CLEAR), ("run", r"\i sqlite.sql", PG),
    ("run", "SELECT linux.sh($$sqlite3 :memory: \"SELECT 'a database, on Linux, in a database'\"$$);", PG), ("wait", 2.5),
    ("scene", "Or log in. This is vi, on Linux, in PostgreSQL.", (r"\q", SH), ("clear", SH)), ("run", "./terminal.py", GUEST), ("run", "vi hello.sh", r"hello.sh.*"), ("wait", 0.6),
    ("keys", "i"), ("keys", "echo \"Hello from $(uname -sm)\""), ("wait", 0.6), ("keys", "\x1b"), ("run", ":wq", GUEST), ("run", "sh hello.sh", GUEST), ("wait", 1),
    ("scene", "And this is top.", ("clear", GUEST)), ("run", "top", r"Load average[\s\S]*Load average"), ("wait", 1.5), ("keys", "q"), ("wait", 1.5),
]
pid, fd = pty.fork()
if pid == 0:
    os.environ.update(TERM="xterm-256color", PS1="\x1b[1;32m$\x1b[0m ", LC_ALL="en_US.UTF-8")
    time.sleep(0.3)
    os.execvp("sh", ["sh"])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", H, W, 0, 0))
events, start = [], time.time()


def watch(seconds, stop=None):
    end, seen = time.time() + seconds, ""
    while (left := end - time.time()) > 0:
        if select.select([fd], [], [], left)[0]:
            text = os.read(fd, 65536).decode(errors="replace"); events.append((time.time() - start, "out", text)); seen += text
            if stop and re.search(stop, re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", seen)): return
    if stop: sys.exit(f"never saw {stop!r} in {seen[-800:]!r}")


def mark(kind, text=""): events.append((time.time() - start, kind, text))


def run(command, stop, note=None):
    for c in command: os.write(fd, c.encode()); watch(0.03 if stop != GUEST else 0.08)
    if note: mark("note", note)
    watch(0.25); os.write(fd, b"\r"); watch(40, stop); watch(0.4)


watch(5, SH)
for step, value, *rest in SCRIPT:
    if step == "scene":
        mark("scene", value)
        for command in rest: run(*command)
        mark("ready"); watch(0.3)
    elif step == "wait": watch(value)
    elif step == "run": run(value, *rest)
    else:
        for c in value: os.write(fd, c.encode()); watch(0.09)
json.dump({"size": [W, H], "events": events, "end": time.time() - start}, open(sys.argv[1], "w"))
print(f"{time.time() - start:.0f} s")
