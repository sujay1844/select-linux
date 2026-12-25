"""Writes dist/linux.sql: the whole computer in one file that psql can load into a stock PostgreSQL."""
import base64, struct
from pathlib import Path

import cpu

here = Path(__file__).parent
guest = here.parent / "guest" / "out"
RAM = cpu.RAM_PAGES * 4096


def pages(blob, at):
    for off in range(0, len(blob), 4096):
        chunk = blob[off:off + 4096].ljust(4096, b"\0")
        if any(chunk):
            yield (at + off) // 4096, struct.unpack("<1024I", chunk)


def program(initrd):
    """Pages of code, as they will be mapped, of the one program on the disk."""
    at = initrd.index(b"\x7fELF")
    table, count = struct.unpack("<I", initrd[at + 28:at + 32])[0], struct.unpack("<H", initrd[at + 44:at + 46])[0]
    for i in range(count):
        kind, offset, address, _, size, _, flags, _ = struct.unpack("<8I", initrd[at + table + 32 * i:][:32])
        if kind == 1 and flags & 1:
            yield from pages(initrd[at + offset:at + offset + (size + 4095 & ~4095)], address)


images = [("kernel", 0), ("initrd", RAM // 2), ("machine.dtb", RAM - 65536)]
out = [(here / "schema.sql").read_text()]
for name, body in zip(("cpu", "interpreter"), cpu.cpu()):
    out.append(f"INSERT INTO linux.source VALUES ('{name}', $source${body}$source$);")
out.append("COPY linux.firmware (page, data) FROM stdin;")
for name, at in images:
    for page, words in pages((guest / name).read_bytes(), at):
        out.append(f"{page}\t{{{','.join(map(str, words))}}}")
out.append("\\.\n")
profile = here / "profile.tsv"
if profile.exists():
    lines = profile.read_text().splitlines()
    out += ["COPY linux.heat (key, hits, entries, hot) FROM stdin;"] + lines + ["\\.\n"]
    used = {int(l.split("\t")[0]) >> 10 for l in lines}
    out += ["COPY linux.code FROM stdin;"] + [f"{p}\t{{{','.join(map(str, w))}}}" for p, w in program((guest / "initrd").read_bytes()) if p in used] + ["\\.\n"]
out += ["COPY linux.layout FROM stdin;", (guest / "layout").read_text().replace(" ", "\t") + "\\.\n"]
out += [(here / "jit.sql").read_text(), (here / "api.sql").read_text(), (here / "history.sql").read_text(), (here / "inspect.sql").read_text(), (here / "front.sql").read_text(), "RESET search_path;\n"]
dist = here.parent / "dist"
dist.mkdir(exist_ok=True)
(dist / "linux.sql").write_text("\n".join(out))
sqlite = guest / "sqlite3"
if sqlite.exists():
    (dist / "sqlite.sql").write_text(f"""-- SQLite, for the Linux in your PostgreSQL. Boots the machine first if there isn't one.
DO $$ BEGIN IF NOT EXISTS (SELECT FROM linux.machine WHERE name = 'linux') THEN PERFORM linux.boot(quiet => true); END IF; END $$;
INSERT INTO linux.files (path, permissions, content) VALUES ('/bin/sqlite3', '755', decode('{base64.b64encode(sqlite.read_bytes()).decode()}', 'base64'));
""")
print(f"dist/linux.sql {(dist / 'linux.sql').stat().st_size / 1e6:.1f} MB")
