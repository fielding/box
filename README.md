# box

A mailbox messaging system for multi-agent orchestration. Built in Zig with dual-layer storage (JSONL + SQLite).

## Features

- **ULID IDs**: Sortable, prefix-matchable identifiers (`01HX...`)
- **Dual storage**: JSONL (git-friendly source of truth) + SQLite (fast queries, FTS5 search)
- **Concurrency-safe**: O_APPEND atomic JSONL appends, WAL + busy retry on the DB side — safe for many agents sending at once
- **Recipient routing**: Messages addressed to specific agents
- **Thread support**: Reply chains with `reply_to`
- **Status tracking**: unread, read, archived

## Installation

Requires Zig 0.16.

```bash
cd ~/src/hack/box
zig build -Doptimize=ReleaseFast
# Binary at ./zig-out/bin/box
```

## Usage

```bash
# Initialize store (at $BOX_STORE if set, else ./.box)
box init

# Send messages
box send <recipient> -s "Subject" [-f from] [-m "Body"]
box send orchestrator -f "Opus 4.5" -s "Review Complete" -m "Found 3 issues"

# Check inbox for a specific recipient
box inbox orchestrator        # Messages for orchestrator (excludes archived)

# List all messages
box list                      # All messages
box list --to orchestrator    # Filter by recipient
box list --status unread      # Filter by status

# Read a message (marks as read)
box read <id>

# View full conversation thread
box thread <id>

# Reply to a message
box reply <id> -m "Response body"
box reply <id> -f "GPT-5" -m "Response body"

# Archive
box archive <id>

# Search
box search "authentication"
```

All commands support `--json` for machine-readable output and prefix ID matching (e.g., `box read 01HX` matches `01HX...`).

## Storage

Store discovery: `BOX_STORE` env var → walk up directory tree looking for `.box/`

```
.box/
├── messages.jsonl    # Append-only source of truth (git-friendly)
├── messages.db       # SQLite with FTS5 index
└── .gitignore
```

## Data Model

```
Message:
  id: string (26-char ULID)
  from: string
  to: string
  subject: string
  body: string
  status: "unread" | "read" | "archived"
  reply_to: string?
  thread_id: string?
  created_at: ISO8601 in --json output (stored as epoch ms in JSONL/DB)
```

## Project Status

**Status: Working**

Built with Zig 0.16. All core functionality implemented:
- [x] Send/receive messages
- [x] Recipient-based routing (`inbox` command)
- [x] Reply threading (`thread` command)
- [x] Status management (unread/read/archived)
- [x] FTS5 full-text search
- [x] JSON output mode
- [x] Prefix ID matching

## Architecture

```
src/
├── main.zig      # CLI interface
├── store.zig     # Storage layer (JSONL + SQLite)
├── sqlite.zig    # SQLite bindings
├── ids.zig       # ULID generation
├── tests.zig     # Test suite (63 tests, incl. CLI end-to-end)
└── root.zig      # Library exports
```

## Testing

```bash
zig build test    # run all 63 tests
```

## Part of sprawl

`box` is part of [sprawl](https://github.com/fielding/sprawl), a collection of composable tools for multi-agent orchestration.

| Tool | Description |
|------|-------------|
| [tix](https://github.com/fielding/tix) | Lightweight issue tracker |
| [vent](https://github.com/fielding/vent) | Event logging for observability |
| [hold](https://github.com/fielding/hold) | Block until a condition is met |
| [mon](https://github.com/fielding/mon) | TUI monitor for humans |

## License

MIT
