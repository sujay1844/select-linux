# Runs in the build VM: SQLite's shell for the guest, from Ubuntu's source archive.
set -euo pipefail
mkdir -p ~/out && cd ~/src/sqlite
[ -e sqlite3.c ] || { ./configure -q >/dev/null 2>&1 && make -s sqlite3.c shell.c >/dev/null; }
~/src/sysroot/bin/rvcc -Os -DSQLITE_THREADSAFE=0 -DSQLITE_OMIT_LOAD_EXTENSION -DSQLITE_OMIT_PROGRESS_CALLBACK -DSQLITE_DEFAULT_MEMSTATUS=0 -DSQLITE_OMIT_WAL \
  -DSQLITE_WITHOUT_ZONEMALLOC -DSQLITE_NOHAVE_SYSTEM sqlite3.c shell.c -o ~/out/sqlite3 -lm
riscv64-linux-gnu-strip ~/out/sqlite3
ls -l ~/out/sqlite3
