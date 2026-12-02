<h1 align="center"><img src="src/zpeek-icon-v2.png" alt="" width="48"> zpeek</h1>

<p align="center"><strong>Your databases, one terminal.</strong></p>

<p align="center">
  A keyboard-driven database client in a single native binary.<br>
  <strong>PostgreSQL · MySQL/MariaDB · SQLite · ClickHouse</strong><br>
  <sub>Built in Zig · ~3.4 MiB idle TUI RAM · Zero runtime dependencies · Works over SSH</sub>
</p>

![zpeek: browse orders, filter with WHERE, follow customer_id with f, inspect schema with w, run and save SQL queries, and switch between dev and prod](examples/demo.gif)

<p align="center"><sub>Filter rows with <code>WHERE</code>, follow foreign keys with <code>f</code>, inspect table schema with <code>w</code>, save queries with <code>ctrl+s</code>, and switch dev/prod profiles.</sub></p>

## What it does

zpeek runs in the terminal you already have open, locally or over SSH, without keeping a heavy GUI client in the background.

- **Follow foreign keys without writing JOINs.** Put the cursor on a foreign-key cell and press `f` to inspect the referenced record right below the table.
- **Browse data from the keyboard.** Filter with `WHERE`, sort columns, toggle visibility with `c`, and open long cells to read the full value.
- **Write and inspect SQL.** Dialect- and schema-aware autocomplete, syntax highlighting, query plans (`/explain`), schema inspection (`/describe`, `/views`, `/triggers`), searchable history (`alt+r`), and saved queries (`ctrl+s` / `ctrl+r`).
- **Use the same tool in scripts.** Export results as CSV or JSON from the TUI, or run one-off queries from the shell (`zpeek prod -e '...' --format csv > out.csv`).
- **Keep environments distinct.** Named connections with color badges for dev and prod, passwords from environment variables (`password_env`), and per-profile access modes (`read_only`, `read_delete`, `full`).
- **No runtime or client libraries to install.** Drivers for all four databases are compiled into one static binary. Connections live in TOML and saved queries are plain `.sql` files.

## Performance and footprint

zpeek starts in a few milliseconds and stays small in memory. An idle TUI connected to PostgreSQL uses about 3.4 MiB RSS. For large queries, zpeek drains the full server response while capping retained row data at 16 MiB, so an accidental `SELECT *` on a large table does not run the client out of memory or stall an SSH session.

Measured in an isolated Debian 12 (`bookworm`) Docker container (2 vCPU, 2 GiB RAM) against local PostgreSQL 18.6 with `zpeek v0.0.24`:

| Workload | Median wall time | Client CPU | Peak RSS |
| --- | ---: | ---: | ---: |
| Idle TUI connected to PostgreSQL | — | — | **3.39 MiB** |
| Interactive TUI (15 rounds × 10,000 rows: query, browse, sort, `/clear`) | — | 0.29 s total | **8.61 MiB** |
| Primary-key lookup on 2M-row table (incl. startup & connect) | **5 ms** | < 10 ms | **1.82 MiB** |
| Page of 10,000 wide rows (`ORDER BY id LIMIT 10000`) | **10 ms** | < 10 ms | **7.86 MiB** |
| Full scan of 2M wide rows (~1 GB wire payload) | **0.58 s** | 0.16 s | **18.66 MiB** |
| Full scan of 20M IDs (incl. startup & connect) | **1.15 s** | 0.25 s | **35.39 MiB** |

After `/clear` at the end of round 15 in the TUI run, resident memory settled at **4.58 MiB**.

<details>
<summary>Benchmark details and how to measure your own server</summary>

- **Environment:** Debian 12 (`bookworm-slim`) arm64 container (`--cpus=2 --memory=2g`), local PostgreSQL 18.6 (`shared_buffers=256MB`), warm cache, `zpeek v0.0.24` static musl binary built with Zig 0.17.1 (`ReleaseSafe`).
- **Methodology:** CLI scenarios use 1 warm-up + 5 measured runs via GNU `/usr/bin/time` (`wall` and client `CPU` are medians; `Peak RSS` is the maximum across runs). Wall time includes process startup, connection, query execution, wire transfer, and formatting. Full-scan queries read the entire server response while retaining at most 16 MiB of row data; indexes, row descriptors, and allocator capacity account for the remaining RSS.
- **Note:** Local loopback runs exclude network latency; remote servers and different CPUs will produce different times.

To measure your own setup, run the [benchmark script](benchmarks/README.md). It downloads the latest release, creates a temporary test database, measures client CPU and memory across millions of rows, and drops the test database when finished.

</details>

## Quick start

### 1. Install

Download a binary from [GitHub Releases](https://github.com/alaleks/zpeek/releases), or install it from the terminal:

**macOS, Linux, WSL, Git Bash:**

```sh
curl -fsSL https://raw.githubusercontent.com/alaleks/zpeek/master/install.sh | bash
```

**Windows PowerShell:**

```powershell
irm https://raw.githubusercontent.com/alaleks/zpeek/master/install.ps1 | iex
```

<details>
<summary>Build from source (Zig 0.17.1)</summary>

```sh
zig build -Doptimize=ReleaseSafe --prefix ~/.local
```

</details>

### 2. Connect

Open a local SQLite file:

```sh
zpeek ./data.sqlite
```

Or connect to a database server:

```sh
zpeek 'postgres://user@host:5432/db'
zpeek 'mysql://user@host:3306/db'
zpeek 'clickhouse://user@host:8123/db'
```

Run a one-off query from a shell script:

```sh
zpeek prod -e 'select id, email from users limit 100' --format csv > users.csv
```

See [connections and TLS](docs/connections.md) for saved profiles, environment variables, and SSL options.

### 3. First 30 seconds

1. Type `/tables` and press `enter` to open a table.
2. Press `/` to filter rows with `WHERE`, `s` to sort, or `c` to hide and jump between columns.
3. Move to a foreign-key cell and press `f` to preview the related record.
4. Press `q` to return to the SQL prompt, or `/connect` to switch between [saved connections](docs/connections.md#saved-connections).

## Why I built zpeek

My editor didn't have a database client, and I was tired of switching windows to a GUI tool that sat in the background eating RAM just so I could check a few rows.

I wanted to inspect a table, follow a relationship, run a query, and get back to code from the terminal I already had open. I chose Zig because it had worked well for me before, and built zpeek around that workflow: one static binary with built-in drivers, usable locally or over SSH, with connections and saved SQL kept in plain files you can edit yourself.

## Documentation

| Guide | Contents |
| --- | --- |
| [Connections](docs/connections.md) | URLs, saved profiles, TLS, environment variables, supported databases |
| [Usage](docs/usage.md) | Commands, keybindings, table browsing, FK preview, saved queries, CSV/JSON export, query plans |
| [Configuration](docs/configuration.md) | TOML fields, color badges, `/config` commands, editor, autocomplete |
| [Security](docs/security.md) | Access modes, client-side SQL checks, deletion safeguards, server permissions |

> [!IMPORTANT]
> Client-side SQL checks **are not a security boundary**. Use database permissions for hard guarantees, and [read the limitations](docs/security.md#security-boundary) before relying on access modes.

Want to hack on zpeek? See [CONTRIBUTING.md](CONTRIBUTING.md). Licensed under [MIT](LICENSE).
