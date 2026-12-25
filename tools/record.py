"""Type a real psql session and save what the screen receives, with times: tools/record.py out.json psql-arguments"""
import fcntl, json, os, pty, select, struct, sys, termios, time

LINES = [
    "SELECT * FROM linux;", "BEGIN;", "SELECT linux.sh('rm -rf /bin /etc');", "SELECT linux.sh('cat /etc/motd');", "ROLLBACK;", "SELECT linux.sh('cat /etc/motd');",
    "SELECT pid, state, memory, command FROM linux.processes WHERE memory > 0;", r"\i dist/sqlite.sql",
    "SELECT linux.sh($$sqlite3 :memory: \"SELECT 'a database, on Linux, in a database'\"$$);",
]
pid, fd = pty.fork()
if pid == 0:
    os.environ.update(PAGER="", TERM="xterm", PSQL_PAGER="cat", LC_ALL="en_US.UTF-8")
    time.sleep(0.2)
    os.execvp("psql", ["psql", "-Xq", "-v", "PROMPT1=postgres=# ", "-P", "footer=off", "-P", "pager=off", *sys.argv[2:]])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 28, 100, 0, 0))
events, start = [], time.time()


def watch(seconds, stop=None):
    end, seen = time.time() + seconds, ""
    while (left := end - time.time()) > 0:
        if select.select([fd], [], [], left)[0]:
            text = os.read(fd, 65536).decode(errors="replace"); events.append((time.time() - start, text)); seen += text
            if stop and seen.endswith(stop): return


watch(5, "postgres=# ")
for line in LINES:
    watch(1.6)
    for c in line: os.write(fd, c.encode()); watch(0.035)
    watch(0.4); os.write(fd, b"\n"); watch(30, "=# ")
watch(3)
json.dump(events, open(sys.argv[1], "w"))
