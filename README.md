<h1 align="center"><img src="src/zpeek-icon-v2.png" alt="" width="48"> zpeek</h1>

<p align="center"><strong>A fast, keyboard-driven terminal database client.</strong></p>

<p align="center">
  Browse tables, write SQL, follow foreign keys, and inspect your database from one native binary.<br>
  <strong>PostgreSQL · MySQL/MariaDB · SQLite · ClickHouse</strong>
</p>

<p align="center">
  <a href="https://github.com/alaleks/zpeek/releases"><img src="https://img.shields.io/github/v/release/alaleks/zpeek?display_name=tag&sort=semver" alt="Latest release"></a>
  <a href="https://github.com/alaleks/zpeek/actions/workflows/release.yml"><img src="https://github.com/alaleks/zpeek/actions/workflows/release.yml/badge.svg" alt="Build status"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/alaleks/zpeek" alt="MIT license"></a>
</p>

![zpeek terminal database client showing horizontal scrolling, column hiding, row filtering, foreign-key navigation, schema inspection, view browsing, SQL autocomplete, and color-coded connections](examples/demo.gif)

zpeek is a terminal user interface (TUI) and command-line SQL client for developers who want to work with databases without leaving the terminal. It runs locally or over SSH, starts in milliseconds, and has no runtime dependencies.

## Why zpeek

- **Browse data from the keyboard.** Open tables, filter with `WHERE`, sort columns, hide columns, and read long cell values.
- **Follow relationships quickly.** Put the cursor on a foreign-key cell and press `f` to preview the referenced record without writing a `JOIN`.
- **Write SQL with context.** Get dialect- and schema-aware autocomplete, syntax highlighting, query plans, searchable history, and saved `.sql` queries.
- **Run your own SQL.** Execute queries and multi-statement scripts in the interactive editor or from the command line with `-e`.
- **Export results to CSV or JSON.** Use `/export` in the editor or `--stream` in the CLI for large exports.
- **Set access per connection.** Choose `read_only`, `read_delete` (read and delete with `WHERE`), or `full` for each saved profile.
- **Keep environments separate.** Use named profiles, color badges, and passwords from environment variables.
- **Stay lightweight.** Drivers are compiled into one native binary. There is no GUI, runtime, or client library to install.

## Supported databases

| Database | Connection examples |
| --- | --- |
| PostgreSQL | `postgres://`, `postgresql://` |
| MySQL and MariaDB | `mysql://`, `mariadb://` |
| SQLite | Local `.sqlite` files or `sqlite://` |
| ClickHouse | `clickhouse://` |

CockroachDB and YugabyteDB can work through the PostgreSQL protocol. TiDB can work through the MySQL protocol. See [connections and TLS](docs/connections.md) for details and limitations.

## Quick start

### Install

Download a binary from [GitHub Releases](https://github.com/alaleks/zpeek/releases), or use an installer.

**macOS, Linux, WSL, and Git Bash**

```sh
curl -fsSL https://raw.githubusercontent.com/alaleks/zpeek/master/install.sh | bash
```

**Windows PowerShell**

```powershell
irm https://raw.githubusercontent.com/alaleks/zpeek/master/install.ps1 | iex
```

<details>
<summary>Build from source</summary>

Requires [Zig 0.17.1](https://ziglang.org/download/).

```sh
zig build -Doptimize=ReleaseSafe --prefix ~/.local
```

</details>

### Connect

Open a local SQLite database:

```sh
zpeek ./data.sqlite
```

Connect to a database server:

```sh
zpeek 'postgres://user@host:5432/db'
zpeek 'mysql://user@host:3306/db'
zpeek 'clickhouse://user@host:8123/db'
```

Run a query from a shell script and export CSV:

```sh
zpeek prod -e 'select id, email from users limit 100' --format csv > users.csv
# Or stream large results directly with constant memory and immediate first rows:
zpeek prod -e 'select id, email from users' --format csv --stream > users.csv
```

## Useful commands and keys

| Input | What it does |
| --- | --- |
| `/tables` | Choose a table to browse |
| `/describe <table>` | Inspect columns, indexes, and constraints |
| `/views`, `/functions`, `/triggers` | Browse database object definitions |
| `/export <csv\|json> [path]` | Export the last retained result to a file |
| `/explain [SQL]` | Show the query plan for the supplied SQL or the last query |
| `/connect <name>` | Switch to a saved connection |
| `ctrl+s` | Save the current draft or the last query |
| `ctrl+r` | Search saved queries |
| `alt+r` | Search SQL history |
| `f` while browsing a table | Preview the row referenced by the selected foreign-key cell |
| `w` while browsing a table | Inspect the table schema |

See the [usage guide](docs/usage.md) for all commands and keybindings.

## Memory usage

The TUI used **5.63 MiB** at idle and peaked at **9.81 MiB** when reading 100,000 rows. Exporting the same rows to CSV peaked at **6.14 MiB** with `--stream` and **22.38 MiB** without it.

Median RSS across five runs with local SQLite on macOS ARM64 (ReleaseSafe, 120×40 terminal).

## Documentation

- [Connections](docs/connections.md) — URLs, saved profiles, TLS, environment variables, and supported databases
- [Usage](docs/usage.md) — commands, keybindings, table browsing, foreign-key preview, saved queries, and exports
- [Configuration](docs/configuration.md) — TOML fields, profiles, colors, editor, and autocomplete
- [Security](docs/security.md) — access modes, SQL checks, deletion safeguards, and database permissions

> [!IMPORTANT]
> Client-side SQL checks are not a security boundary. Use database permissions for hard guarantees, and read the [security limitations](docs/security.md#security-boundary) before relying on access modes.

## Design goals

zpeek was built for a simple workflow: inspect a table, follow a relationship, run a query, and return to the code editor without switching to a heavy GUI. Connections and saved SQL stay in plain files, so the tool works well on a laptop, a server, or an SSH session.

## Contributing

Issues, documentation improvements, and pull requests are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md) or browse the [good first issues](docs/good-first-issues.md).

Licensed under [MIT](LICENSE).
