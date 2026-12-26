Linux 6.12 in one SQL file, for PostgreSQL 14 or later. Tested on 14 to 19.

```
psql -f linux.sql
psql -c "SELECT * FROM linux"
```

- `linux.sql` is the computer. It creates a schema called `linux` and a view called `public.linux`, and replaces a `linux` schema if you already have one.
- `sqlite.sql` adds SQLite to the machine. Load it second.

`linux.sql` contains Linux 6.12.123 and BusyBox 1.37.0, both GPLv2, and is linked with musl 1.2.5. Their complete, unmodified sources are attached. The configuration and build scripts are in `guest/`.
