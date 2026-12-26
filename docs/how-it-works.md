# How it works

This is the long version, for people who want to know how a database runs an operating system in two seconds. You need to know roughly what a register, a page table and a compiler are. You don't need to know RISC-V or PL/pgSQL.

- [The computer](#the-computer)
- [What PL/pgSQL charges for](#what-plpgsql-charges-for)
- [Memory](#memory)
- [The interpreter](#the-interpreter)
- [The compiler](#the-compiler)
- [Page faults for free](#page-faults-for-free)
- [Installing 4 MB of generated code](#installing-4-mb-of-generated-code)
- [Interrupts, idling and time](#interrupts-idling-and-time)
- [The firmware](#the-firmware)
- [What being in a database gives you](#what-being-in-a-database-gives-you)
- [Reading the kernel's mind](#reading-the-kernels-mind)
- [Making Linux do less](#making-linux-do-less)
- [How I know it's right](#how-i-know-its-right)
- [Where to look in the code](#where-to-look-in-the-code)

## The computer

Linux needs surprisingly little from a computer. The smallest one I could give it is a 32-bit RISC-V with:

- the base integer instructions, multiply and divide, and atomics (RV32IMA)
- two privilege levels, one for the kernel and one for programs
- virtual memory with two-level page tables (Sv32)
- a timer, and a way to print a character

There is no floating point, so the compiler that built the programs does that in software. There is no disk either. The root filesystem is an archive that the kernel unpacks into RAM.

All of the computer's state is in ordinary tables. `linux.machine` has one row per computer with its registers, and `linux.ram` has one row per 4 KB page, with the page as an array of 1024 words. A page that isn't there is all zeros. After a boot there are about 1,600 rows, which PostgreSQL compresses to under 4 MB.

One function runs it:

```sql
linux.cpu(machine, budget, until, echo, idle_limit, profiling)
```

It loads the row, runs up to `budget` instructions, writes back whatever changed, and returns what was printed. `linux.sh('ls')` puts `ls` and a newline in the machine's input, calls the CPU until it sees the next prompt, and tidies up the text.

## What PL/pgSQL charges for

PL/pgSQL is an interpreter that hands every expression to PostgreSQL's executor. I counted instructions on the real CPU to see what things cost:

| | Host instructions |
|---|---|
| Any statement, before it does anything | about 330 |
| One operator inside an expression | 20 to 50 |
| A function call | too many, and it would copy the arguments |

That table decided the whole design. A statement costs as much as ten operators, so the aim is always to do more per statement, even when that means doing redundant arithmetic. And the CPU can't be split into functions, because RAM would have to be passed to them. So `linux.cpu` is a single enormous function, and a Python script, [`src/cpu.py`](../src/cpu.py), writes it. The script plays the part of a macro processor and does nothing at run time.

Registers are `int8` even though they hold 32-bit values. PostgreSQL has no unsigned types, and in `int4` an addition that overflows is an error. In `int8` it is a normal number that you cut back to size with `& 4294967295`. Signed comparison becomes `(a # 2147483648) < (b # 2147483648)`, because flipping the top bit turns signed order into unsigned order. `#` is XOR.

## Memory

While the CPU runs, RAM is one PL/pgSQL variable, an `int8[]` with 8 million elements, which takes about 72 MB. Assigning to one element of an array variable is fast because PostgreSQL keeps it in an "expanded" form and changes it in place.

Pages are loaded from the table the first time something touches them. An element that hasn't been loaded is `NULL`. Each page written to goes on a list, and only those are saved at the end.

Every load, store and instruction fetch has to be translated from a virtual address to a physical one. A real CPU has a translation cache for that, and so does this one. It is a set of arrays indexed by virtual page:

| Array | For |
|---|---|
| `kr`, `kw` | the kernel's reads and writes |
| `ur`, `uw` | a program's reads and writes |
| `xr` | instruction fetches |

An entry holds the distance from the virtual word to the physical word, so a load is one expression:

```sql
v := mem[(va >> 2)::int4 + ur[(va >> 12)::int4]];
```

If the translation is unknown, `ur[...]` is `NULL`. Then the sum is `NULL`, and `mem[NULL]` is `NULL`. The load reports its own failure, and nothing had to check. Three things get handled this way at once: an unmapped page, a page the program isn't allowed to read, and a page that hasn't been looked at yet. On `NULL` the CPU leaves the fast loop, walks the page tables properly, and either fills in the entry or raises a page fault for Linux to deal with.

Keeping reads and writes apart matters because Linux relies on faults. After a `fork`, parent and child share pages marked read-only, and the first write to one has to fault so that the kernel can copy it. The first write also has to set the dirty bit in the page table. The write arrays are only filled in by a write, so both happen.

When Linux switches to another process it replaces the page table, and the arrays have to be emptied. Clearing a million entries would be slow, so the CPU keeps a list of the ones it filled. The kernel's own window onto RAM never moves, so those entries stay.

## The interpreter

The slow way to run an instruction is to look at its bits. The usual design is a loop that fetches, decodes into fields, picks an operation, and writes the result. At 330 host instructions per statement that is hopeless, so here each kind of instruction is one statement. This is all of the immediate arithmetic, with the register expressions shortened:

```sql
x[rd] := CASE (ir >> 12) & 7
  WHEN 0 THEN (x[rs1] + imm) & 4294967295
  WHEN 7 THEN x[rs1] & (imm & 4294967295)
  WHEN 1 THEN (x[rs1] << shift) & 4294967295
  ...
```

In the real source `rd`, `rs1` and `imm` are the shifts and masks that extract them from `ir`, written out each time. Decoding the same field twice is cheaper than storing it in a variable once.

Register 0 always reads as zero in RISC-V, and programs write to it to throw a result away. An `IF` for that would be another statement, so writes to register 0 go to a 33rd register that nobody reads.

Even the instruction counter would be one statement too many. Between jumps, the number of instructions run is just the distance the program counter has moved, so it is only added up at jumps.

## The compiler

The interpreter alone is far too slow for a pleasant boot. So [`src/jit.sql`](../src/jit.sql) is a compiler that reads machine code and writes PL/pgSQL. It is itself written in PL/pgSQL.

### Finding the hot paths

With profiling on, the CPU counts how often the interpreter arrives at each address after a jump. `linux.train()` boots a machine, runs a set of everyday commands, compiles what was hot, and repeats, because code that is now compiled reveals what is still left. The counts are in [`src/profile.tsv`](../src/profile.tsv) and ship inside `linux.sql`. That is why the first boot is already fast. The compiling itself happens when you install, on your server.

### Traces

The unit of compilation is a trace, which is one path through the code rather than a function or a basic block. Starting at a hot address, the compiler follows the program. At a branch it goes the way that was more common in the profile, and the other way becomes an exit. It follows calls into the function, and remembers where they return to. It stops after 96 instructions, or when the path gets too unlikely, or when it is back at the start, in which case the trace is a loop.

The current build has 3,150 traces covering 86,582 instructions, 27 on average. 171 of them are loops.

Here is a small one, from the BusyBox function that finds a name in a list of names. These three instructions skip to the end of a string:

```asm
10f6c:  lbu   a4, 0(a5)
10f70:  addi  a5, a5, 1
10f74:  bnez  a4, 10f6c
```

And this is what they turn into. `a4` is `x14` and `a5` is `x15`:

```sql
LOOP
  x14 := ((mem[(x15 >> 2)::int4 + ur[(x15 >> 12)::int4]] >> ((x15 & 3) << 3)::int4) & 255); --69484
  x15 := ((x15 + 1) & 4294967295);
  IF x14 = 0::int8 THEN n := n + 3; t := 32; CONTINUE run; END IF;
  n := n + 3; EXIT WHEN n >= deadline;
END LOOP; t := 33;
```

Registers are now 31 plain variables instead of an array, and nothing gets decoded. `t` is the number of the trace to run next.

### Folding

One statement per instruction would still waste most of the 330. So the compiler holds results back as text and pastes them into whatever uses them. This is from the kernel function that maps memory at boot:

```asm
c01e8da0:  srli  s0, s0, 12
c01e8da4:  slli  s0, s0, 10
c01e8da8:  or    a4, s0, s3
c01e8dac:  sw    a4, 0(s2)
```

```sql
x14 := ((((x8 >> 12) << 10) & 4294967295) | x19);
x8 := (((x8 >> 12) << 10) & 4294967295);
b1 := (x18 >> 2)::int4 + kw[(x18 >> 12)::int4];
mem[b1] := x14;
```

The first shift has disappeared into the second. The value of `s0` is computed twice, which looks silly until you remember that an operator is ten times cheaper than a statement.

This is where most of the compiler's work is. To hold a value back it has to know that nothing it was built from changes before it is used, and that includes registers, and memory if it came from a load. It tracks how many bits each value can occupy, so it can skip the `& 4294967295` until something needs exact bits. It keeps track of constants, so an address assembled from two instructions becomes one number. If a comparison is only used by a branch, the condition goes straight into the `IF`.

### Sharing address lookups

A function that returns restores half a dozen registers from the stack, and each load would look up the same page. The compiler sees several loads from the same base register coming, looks the page up once, and indexes from there:

```sql
b2 := CASE WHEN ((x2 + 4) # (x2 + 28)) < 4096 OR kr[((x2 + 4) >> 12)::int4] = kr[((x2 + 28) >> 12)::int4]
           THEN ((x2 + 4) >> 2)::int4 + kr[((x2 + 4) >> 12)::int4] END;
x1 := mem[b2 + 6];
x8 := mem[b2 + 5];
x9 := mem[b2 + 4];
```

The `CASE` checks that the first and last address are in the same page, or in pages that are neighbours in RAM. If they aren't, the result is `NULL` and it counts as a fault, which the interpreter sorts out. For programs I only share within 16 bytes. Stack frames that straddled a page kept causing faults that weren't real, and each one costs far more than the lookups saved.

### Dispatch

All the traces are in one function, so something has to pick the right one. PL/pgSQL has no jump table, and a `CASE` statement tries its branches in order. Traces are numbered from the busiest down, and the code is a binary tree of `IF t <= 40 THEN ...`, split by how often each side runs instead of down the middle. A busy trace is reached in a few comparisons and a rare one in more.

The best dispatch is none. If one trace nearly always leads to another, the second one's code is pasted into the first one's exit. The source calls it grafting, and it goes up to six levels deep.

The interpreter is in the same tree, as one more trace. Anything that hasn't been compiled goes there, runs until the next jump, and then looks for a compiled trace again.

## Page faults for free

Compiled code reads memory with the same expression as the interpreter, which is `NULL` when the translation is unknown. Checking for that after each load would be a statement per load. Instead, the variables are declared `NOT NULL`:

```sql
x14 int8 NOT NULL := 0;
```

Assigning `NULL` to one raises an exception. So the check is something PL/pgSQL does anyway, and it costs nothing until it fails. The question is how to recover, because an exception handler doesn't know where in the 4 MB it came from. It does know this:

```
null value cannot be assigned to variable "x14" declared NOT NULL
```

The compiler makes sure that within a trace, no two statements that can fault assign the same variable. The trace number and the variable name then identify the statement, and the table `linux.site` says which instruction it was. That is the `--69484` at the end of the line in the example: address `0x10f6c`, with the number of instructions already completed in the upper 32 bits. There are about 18,000 such places.

The handler puts the program counter there and the interpreter runs that instruction again, finds the translation missing, and takes the normal slow path. For this to be safe, everything before the faulting instruction must have been stored, and nothing after it. If an operand was folded into the load, then the instructions that computed it get run again too. The compiler only allows that when their own inputs are still intact.

PL/pgSQL variables keep their values when an exception is caught, which this depends on. A block with an `EXCEPTION` clause does cost something to enter, because it starts a subtransaction, but it is entered once per slow event and not once per trace.

### When code changes

A compiled trace is only right as long as memory still holds the code it was made from. The kernel's code doesn't change, but a program's page could hold any program. The first time a program runs code from a page, the CPU compares the whole page with the copy the compiler saw, and only enables that page's traces if they are equal. If something later writes to that page, the check is thrown away. So you can run a program that the compiler has never seen, like SQLite, and it is interpreted.

## Installing 4 MB of generated code

`linux.compile()` fills the traces into the CPU's source and runs `CREATE OR REPLACE FUNCTION` on 4.6 MB of text. PostgreSQL has no trouble with that, apart from two surprises.

**Line numbers.** The first call took 9 seconds. PL/pgSQL records the line number of each statement by counting newlines from the last place it counted, and at the end of a multi-line `IF` that meant starting again from the top of the function. With tens of thousands of `IF`s that is quadratic. The generated code is now all on one line, and the first call takes 0.15 seconds.

**Plans.** The first time a session runs an expression, PostgreSQL plans it and keeps the plan. That is slow and uses memory, and most traces run a handful of times. So each session counts how often it arrives at a trace, and interprets it for the first 60 times. The number is a trade between speed and memory. A boot takes 820 MB if it is 10, 540 MB at 60, and 400 MB at 150. A session remembers which traces it has warmed up in a setting called `linux.ready`, so the next command doesn't start over.

## Interrupts, idling and time

The clock is the instruction count. One instruction is one tick of a 10 MHz timer. That makes a run repeatable, since the same input at the same instruction gives the same result every time.

Linux wants a timer interrupt 100 times a second. Checking for one after every instruction would be another statement, so the CPU works out in advance at which instruction the next one is due, and compares the counter to that `deadline` between traces and in loops. An interrupt can be a little late, because a trace always finishes first. Real ones are too.

When there is nothing to do, Linux runs the "wait for interrupt" instruction. The CPU adds the remaining time to the clock and carries on, so `sleep 60` returns immediately and the machine still believes a minute went by. If no timer is due, or the prompt is back and there is no more input, the call is over. Your computer isn't doing anything while the machine waits for you, because the machine is a row in a table.

## The firmware

On a RISC-V machine, Linux asks a lower layer for the things only hardware can do, through an interface called SBI. Normally that is a program running at a third privilege level. Here the CPU recognises the call and does the work in SQL: set the timer, write to the console, read from the console, and power off. With `linux.boot()`, printed lines are also sent to your client as they appear, with `RAISE INFO`.

## What being in a database gives you

Some features took hardly any work, because the state is in tables.

- **Transactions.** `ROLLBACK` undoes everything the computer did. I wrote no code for this.
- **Locking.** The CPU reads its row with `FOR UPDATE`, so a second session that types at the same machine waits its turn.
- **Replication.** The machine is on your replicas and in your backups. You can query its processes on a read replica, as they were after the last command.
- **Cloning.** Copying a running computer is `INSERT INTO ... SELECT`, and takes 10 to 20 ms.

Undoing something after `COMMIT` did need code. Before each command, `linux.moment` gets a copy of the registers. Triggers on `linux.ram` then save the old version of each page the first time it changes after that. `echo hi` changes 68 pages, which is 272 KB before compression. Going back to a moment means taking the oldest saved version of each page since then. It keeps the last 100 commands.

## Reading the kernel's mind

`linux.processes` and `linux.files` don't run anything inside the machine. They read the kernel's data structures out of the RAM table, the way a debugger would.

For processes, the view starts at `init_task` and follows the linked list through every `task_struct`. The command line is in the process's own memory, so the query has to walk that process's page tables to read it. For files, it starts at the root mount, walks the tree of `dentry` structures, and finds the contents in the page cache, which is a radix tree of physical pages. Since the disk is in RAM, the page cache is the only place where the contents are.

The offsets come from the compiler. [`guest/layout.c`](../guest/layout.c) is built with the kernel's headers and prints where each field is, and the result ships as the table `linux.layout`.

Changing things goes through the shell where it can, so that the kernel stays in charge. `DELETE FROM linux.processes` types `kill -9`. Writing a file has a shortcut. The shell makes a file of the right size with `dd`, and then the contents are written straight into the page cache behind the kernel's back. That is how a 1 MB SQLite arrives with one `INSERT`.

## Making Linux do less

My first complete boot took 44 million instructions and 20 seconds. It now takes 9.8 million and 2.3 seconds. Making the CPU faster per instruction gave a factor of two. The rest came from profiling the kernel and asking what it was doing.

| Change | Instructions to boot, in millions |
|---|---|
| | 43.8 |
| Put random bytes in the device tree, so the kernel doesn't have to make randomness by timing itself | 33.1 |
| Stop the kernel from testing its own hash function | 26.5 |
| Leave out sysfs | 20.2 |
| Leave out virtual consoles and 256 old-style terminals | 9.3 |
| Set the clock, which I wanted back | 9.7 |

The kernel source is unmodified. All of this is configuration. [`guest/kernel.config`](../guest/kernel.config) starts from the smallest possible kernel and adds only what a shell, `vi` and `top` need.

## How I know it's right

A CPU bug rarely looks like one. Linux boots, and then `sort` crashes a minute later because a comparison went wrong long before. So I wrote the machine again in C, in [`ref/emu.c`](../ref/emu.c), as plainly as I could.

[`test/compare.py`](../test/compare.py) runs the SQL machine in slices and records when each timer interrupt was taken. It then runs the C one with the interrupts at the same instructions, and compares the program counter, the control registers and all 31 registers after every slice, and all 32 MB of RAM at the end. If something differs, it clones the last good machine and searches for the first instruction that went wrong. Cloning made that search easy, which I enjoyed.

Two machines written by the same person can share a misunderstanding, so the same kernel and disk also boot in QEMU.

All of it runs on GitHub for every push. The kernel is built from source there and has to come out identical to the byte, because the profile is a list of addresses in that exact kernel.

## Where to look in the code

| | |
|---|---|
| [`src/schema.sql`](../src/schema.sql) | The tables. Start here |
| [`src/cpu.py`](../src/cpu.py) | The interpreter, page table walk, interrupts and firmware |
| [`src/jit.sql`](../src/jit.sql) | The compiler. `translate` turns one path into SQL, `compile` picks the paths |
| [`src/api.sql`](../src/api.sql) | `boot`, `sh`, `type`, `clone` |
| [`src/history.sql`](../src/history.sql) | `undo` and `rewind` |
| [`src/inspect.sql`](../src/inspect.sql) | The process and file views |
| [`src/front.sql`](../src/front.sql) | `SELECT * FROM linux` |
| [`ref/emu.c`](../ref/emu.c) | The same machine in C, much easier to read |

To see what the compiler made, install it and ask:

```sql
SELECT key, len, weight, body FROM linux.trace ORDER BY weight DESC LIMIT 10;
SELECT prosrc FROM pg_proc WHERE proname = 'cpu';   -- all 4.6 MB, on very few lines
```
