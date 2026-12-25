#!/usr/bin/env python3
"""A terminal for the computer in your database: ./terminal.py [machine] [psql arguments]. Ctrl-] leaves."""
import base64, os, re, select, subprocess, sys, termios, tty

name, args = (sys.argv[1], sys.argv[2:]) if len(sys.argv) > 1 and not sys.argv[1].startswith("-") else ("linux", sys.argv[1:])
psql = subprocess.Popen(["psql", "-XqAt", "-v", "ON_ERROR_STOP=1", *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE)


def ask(query):
    """Run a query that returns one text value, which travels as base64 so that it stays on one line."""
    psql.stdin.write(f"SELECT replace(encode(convert_to(({query}), 'UTF8'), 'base64'), E'\\n', '');\n".encode())
    psql.stdin.flush()
    line = psql.stdout.readline()
    if not line: sys.exit(psql.wait() or 1)
    return base64.b64decode(line).decode()


def quote(text):
    return "E'" + "".join(f"\\u{ord(c):04x}" if ord(c) < 32 or c in "'\\\x7f" else c for c in text) + "'"


def show(text):
    sys.stdout.write(text.replace("\r\n", "\n").replace("\n", "\r\n"))
    sys.stdout.flush()
    return text


if ask(f"SELECT count(*)::text FROM linux.machine WHERE name = {quote(name)}") == "0":
    print("Booting...", flush=True)
    ask(f"linux.boot({quote(name)}, true)")
size = os.get_terminal_size()
ask(f"linux.type({quote(f'stty rows {size.lines} cols {size.columns}; clear' + chr(10))}, {quote(name)})")
before = termios.tcgetattr(0)
tty.setraw(0)
try:
    text = show(ask(f"linux.type(E'\\n', {quote(name)})")).strip("\r\n")
    while ask(f"SELECT status FROM linux.machine WHERE name = {quote(name)}") == "on":
        # At the prompt nothing happens until a key is pressed. Otherwise a program is running, so keep time moving.
        if text.endswith("# ") or select.select([0], [], [], 1)[0]:
            keys = os.read(0, 4096).decode(errors="ignore")
            if "\x1d" in keys: break
        else: keys = ""
        # Programs tell the Escape key from an arrow key by the pause after it, so it goes by itself.
        for part in re.split(r"(?<=\x1b)(?![\[O]|$)", keys):
            text = show(ask(f"linux.type({quote(part)}, {quote(name)}, 1)")) or text
finally:
    termios.tcsetattr(0, termios.TCSADRAIN, before)
    print()
