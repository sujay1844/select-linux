

# SELECT linux

```sql
SELECT * FROM linux;
```

That query boots Linux. The kernel runs on a RISC-V computer whose CPU is one PL/pgSQL function and whose RAM is a table. There is no C extension, nothing to install on the server, and no superuser needed. It is one `.sql` file.

Download `linux.sql` from the [latest release](https://github.com/sujay1844/select-linux/releases/latest) and load it into a database you don't mind losing.

```
psql -f linux.sql                         # 2 seconds
psql -c "SELECT * FROM linux"             # boots, 2.3 seconds
```

https://github.com/user-attachments/assets/84826904-44de-4753-bd87-f7771c31cdbd

| | |
|---|---|
| ![SELECT * FROM linux prints a kernel log and a shell prompt](docs/boot.png) | ![rm -rf /bin /etc inside a transaction, then ROLLBACK, and the files are back](docs/rollback.png) |
| ![A process list from a SELECT, before and after a DELETE kills sleep](docs/processes.png) | ![top, running on Linux in PostgreSQL](docs/top.png) |

The kernel is unmodified Linux 6.12 with virtual memory, processes and a BusyBox userland. `vi` works. So does SQLite, so you can run a database on Linux on your database.

## Things a computer in a table can do

Delete everything, then change your mind.

```sql
BEGIN;
SELECT linux.sh('rm -rf /bin /etc; cat /etc/motd');   -- sh: cat: not found
ROLLBACK;
SELECT linux.sh('cat /etc/motd');                     -- it never happened
```

Forgot the `BEGIN`? Every command you run is a moment you can return to, even after `COMMIT`.

```sql
SELECT * FROM linux.history;
SELECT linux.undo();         -- before the last command
SELECT linux.rewind(12);     -- before moment 12
```

Copy a running computer, open programs and shell variables included. It takes about 20 ms. You can also copy it as it was in the past.

```sql
SELECT linux.clone('linux', 'twin');
SELECT linux.clone('linux', 'before', 12);
SELECT linux.sh('echo $x', 'twin');
```

Query its processes and files. The views follow the kernel's own structures through the RAM table, so they work while the machine is stopped, and on a read replica.

```sql
SELECT pid, state, memory, command FROM linux.processes;
DELETE FROM linux.processes WHERE command LIKE 'sleep%';       -- kill -9

SELECT path, size, modified FROM linux.files WHERE path LIKE '/etc/%';
UPDATE linux.files SET content = 'hello' WHERE path = '/tmp/note';
INSERT INTO linux.files (path, content) VALUES ('/tmp/new', 'made in SQL');
```

Type at it with `INSERT INTO linux VALUES ('uname -a') RETURNING *`, or sit down in front of it.

```
./terminal.py linux -d mydb               # needs psql and Python, Ctrl-] leaves
```

Add SQLite with `psql -f sqlite.sql`, also in the release, which is a single `INSERT` into `linux.files`.

## How it works

This is the short version. [The long one](docs/how-it-works.md) follows real machine code through the compiler, explains how page faults are caught, and lists what PL/pgSQL charges for everything.

**The machine** is a 32-bit RISC-V, RV32IMA with supervisor mode and Sv32 paging. A row in `linux.machine` holds the registers. `linux.ram` holds 4 KB pages, and missing pages are zeros. Time is the number of instructions executed, and the clock skips ahead when the machine is idle, so `sleep 60` does not take a minute.

**The interpreter** in [`src/cpu.py`](src/cpu.py) decodes one instruction at a time. In PL/pgSQL a statement costs about 330 host instructions before it does any work, and an operator inside it costs 20 to 50. So each kind of RISC-V instruction is one enormous expression.

**The compiler** in [`src/jit.sql`](src/jit.sql) is a JIT written in SQL. It takes the paths the interpreter runs most and translates each one from machine code to PL/pgSQL, then installs a new version of the CPU with them built in. This is a loop in BusyBox that looks for the end of a string, as the database runs it:

```sql
LOOP
  x14 := ((mem[(x15 >> 2)::int4 + ur[(x15 >> 12)::int4]] >> ((x15 & 3) << 3)::int4) & 255);
  x15 := ((x15 + 1) & 4294967295);
  IF x14 = 0::int8 THEN n := n + 3; t := 101; CONTINUE run; END IF;
  n := n + 3; EXIT WHEN n >= deadline;
END LOOP;
```

`SELECT * FROM linux.trace` shows all of them. The result is a PL/pgSQL function about 4 MB long. PostgreSQL does not seem to mind, provided the generated code is all on one line. Its parser counts line numbers from the top of the function at the end of every multi-line `IF`, which made the first call take 9 seconds. On one line it takes 0.15.

**Page faults** in compiled code cost nothing until they happen. `ur` maps pages to RAM and is `NULL` for a page that isn't mapped. The `NULL` spreads through the expression, and assigning it to a `NOT NULL` variable raises an exception that names the variable. That is enough to find the instruction and resume there.

## Speed

On an M4 Pro with PostgreSQL 17:

| | |
|---|---|
| Install, including compiling the kernel's hot paths | 2.0 s |
| Boot to a shell, 9.8 million instructions | 2.3 s |
| `echo hi` | 0.09 s |
| `ls -l /` | 0.22 s |
| `ps` | 0.40 s |
| A key press in `vi` | about 0.1 s |
| Memory for the session that boots | 540 MB |

The first boot I got took 20 seconds and 44 million instructions. The database now runs each instruction twice as fast, but the bigger win was finding out what Linux does while nobody is watching. It spent 7 million instructions testing its own hash function.

## Is it correct?

[`ref/emu.c`](ref/emu.c) is a second implementation of the same machine, in C, and it exists only to disagree. [`test/compare.py`](test/compare.py) runs both and compares every register along the way and all 32 MB of RAM at the end. It covers the boot and sessions with floating point, signals, pipes and random data. The same kernel and disk also boot in QEMU.

Every push builds the kernel from source, runs the comparison, and tests PostgreSQL 14 to 19 as an ordinary user. I have not tried it on a hosted service yet.

## Limits

One CPU, 32 MB of RAM, no network, and no disk apart from RAM. A session needs a few hundred megabytes of memory. It is roughly a thousand times slower than your computer. Please don't run this on the database that pays your salary.

## Building

On Ubuntu 24.04, this downloads the sources and builds the kernel, BusyBox, SQLite and then `dist/linux.sql`.

```
guest/build.sh packages sources kernel userland pack layout sqlite
python3 src/build.py
```

The guest comes out the same to the byte each time, and `guest/SHA256SUMS` says what it should be. It matters because the compiler's list of hot paths in `src/profile.tsv` is a list of addresses. If you change the guest, find them again with the last command here.

```
./pg.sh start                             # a throwaway PostgreSQL in /tmp
./pg.sh psql -f dist/linux.sql
./pg.sh psql -f test/smoke.sql            # everything above, once
test/version.sh /path/to/postgresql/bin   # the same on another version
test/replica.sh                           # look at the machine from a replica
test/compare.py 10000000 1000000 'ls\n'   # against the reference CPU
./pg.sh psql -f src/train.sql -c "CALL linux.train(4)"   # find the hot paths again
```

To release, push a tag such as `v0.2.0`. [The workflow](.github/workflows/build.yml) builds everything again from source and publishes it if every test passes.

## License

My code is MIT. `linux.sql` also contains Linux and BusyBox, which are GPLv2. Each release includes their complete, unmodified sources, and `guest/` has the configuration and scripts that build them.
