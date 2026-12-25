# ForgeCore

[![CI](https://github.com/gigastorage70-web/lua-roblox/actions/workflows/ci.yml/badge.svg)](https://github.com/gigastorage70-web/lua-roblox/actions/workflows/ci.yml)
![Luau](https://img.shields.io/badge/Roblox-Luau%20--!strict-00A2FF)
![LuaJIT](https://img.shields.io/badge/CLI-LuaJIT%20%2F%20Lua%205.1%2B-2C2D72)
![License](https://img.shields.io/badge/license-MIT-green)

Modular **Roblox (Luau `--!strict`)** resource framework with offline Lune tests, fault-injection DataStore mocks, a role-gated debug console, and standalone **LuaJIT / Lua 5.1+** CLI tools for log analysis and static policy checks.

## What It Solves

- **Reliable player persistence:** `DataStoreAdapter` wraps `UpdateAsync` with exponential backoff + jitter retries, `v1 -> v2` schema migration, session locking with timeout recovery, dirty-flag autosave, and `BindToClose` flushing.
- **Safer networking:** `RemoteRouter` validates envelopes and payloads against strict schemas (`NaN`/`±inf`, unknown keys, sparse arrays, depth/cycle limits), enforces per-player token-bucket rate limits, and isolates handler errors.
- **Live debugging & ops:** `CommandRegistry` + `DebugConsole` provide role-gated admin commands, quoted argument parsing, `--dry-run` previews, cooldowns, correlation `traceId`s, and a bounded audit log.
- **Fast iteration outside Studio:** `mocks/RobloxMock.luau` mounts the unmodified `src/` tree inside Lune so unit and integration tests run in ~100ms in CI.
- **Cross-runtime CLI automation:** Structured JSONL logs exported by ForgeCore feed directly into zero-dependency LuaJIT/Lua CLI scripts (`log_analyzer.lua` and `config_checker.lua`).

## Sample Output

Running `lune run scripts/demo_session.luau` followed by `luajit tools/lua-cli/log_analyzer.lua logs/demo_session.jsonl`:

```text
-- 1) Veteran v1->v2 migration + retry result --
Loaded userId=1001 coins=750 level=5 schemaVersion=2

-- 2) Validated remote bonus claim + replay protection --
First claim: true coins= 800
Replay claim: false error= Bonus already claimed

-- 3) Exploit / malformed payload defense --
Extra field: false payload exceeds maxKeys (1)
Unauth reset: false Permission denied (requires rank 4, got 0)

-- 4) Admin Debug Console (dry-run -> apply -> health) --
[cli-0001] OK state.add [DRY-RUN] (0.00ms)
  after = 1300  before = 800  delta = 500  field = coins  simulated = true
[cli-0003] OK diag.health (0.00ms)
  datastore: failures=0 loads=2 migrations=1 retries=2
  state: activePlayers=2 dirtyPlayers=2 patchesApplied=2

=== ForgeCore Log Analyzer (LuaJIT/Lua CLI) ===
Entries analyzed:  15   Unique traces: 6   Parse errors: 0
Levels:            DEBUG=0 INFO=9 WARN=6 ERROR=0
DataStore retries: 2    Remote rejections: 3
```

## Project Layout

```text
.
├── .github/workflows/ci.yml   # Format, lint, Lune tests, LuaJIT CLI checks, Rojo build
├── default.project.json       # Rojo v7 mapping -> Roblox Studio DataModel
├── .luaurc / stylua.toml / selene.toml
├── src/
│   ├── Shared/                # Types, Config, Result, Signal, Janitor, Logger, RateLimiter, Validator, EventBus
│   ├── Server/                # DataStoreAdapter, StateManager, CommandRegistry, RemoteRouter, Bootstrap, init.server
│   └── Client/                # DebugConsole, init.client
├── mocks/
│   └── RobloxMock.luau        # Mocked Roblox DataModel & fault-injecting DataStore for Lune
├── tests/                     # Unit & integration specs (TestRunner + 3 spec suites)
├── scripts/
│   ├── run_tests.luau         # Offline Lune test runner
│   └── demo_session.luau      # Simulated session + JSONL log exporter
├── tools/lua-cli/             # Portable zero-dependency Lua 5.1 / LuaJIT / Lua 5.4 CLIs
│   ├── log_analyzer.lua       # JSONL telemetry summary & CI threshold gate
│   ├── config_checker.lua     # Static security/policy scanner for src/
│   └── test_cli.lua           # CLI smoke tests
└── docs/ARCHITECTURE.md       # Flow diagram, invariants, and trade-offs
```

## Running Locally

Requires [Lune](https://github.com/lune-org/lune), [Rojo](https://github.com/rojo-rbx/rojo), [StyLua](https://github.com/JohnnyMorganz/StyLua), [Selene](https://github.com/Kampfkarren/selene), and [LuaJIT](https://luajit.org/) (or Lua 5.1+/5.4) on `PATH` (or locally under `.tools/`).

```bash
# Tests & simulated server session (unmodified src/)
lune run scripts/run_tests.luau
lune run scripts/demo_session.luau

# Portable LuaJIT / Lua CLI automation
luajit tools/lua-cli/log_analyzer.lua logs/demo_session.jsonl
luajit tools/lua-cli/log_analyzer.lua logs/demo_session.jsonl --format json
luajit tools/lua-cli/config_checker.lua src
luajit tools/lua-cli/test_cli.lua

# Format, lint, and build Roblox place file
stylua --check src mocks tests scripts
selene src
rojo build default.project.json -o build/ForgeCore.rbxlx
```

On Windows, if you keep binaries inside `.tools/`, swap e.g. `lune` for `.\.tools\lune\lune.exe`.

## Built-in Debug Commands

| Command | Min Role | Purpose |
|---|---|---|
| `help [command]` | `player` | List accessible commands or inspect usage |
| `diag.health` | `tester` | Snapshot of state, EventBus, Logger, DataStore, and rate limiter |
| `state.get <userId>` | `moderator` | Inspect a loaded player's state snapshot |
| `diag.logs [minLevel] [limit]` | `moderator` | Query recent structured ring-buffer logs |
| `diag.audit [limit]` | `moderator` | Inspect command execution audit entries |
| `diag.ratelimit` | `moderator` | Check token-bucket rate limiter counters |
| `bus.stats` | `moderator` | Check EventBus per-topic delivery/error metrics |
| `state.set <userId> <field> <value> [--dry-run]` | `admin` | Validate & update player state |
| `state.add <userId> <field> <delta> [--dry-run]` | `admin` | Atomically increment `coins`, `level`, or `xp` |
| `state.reset <userId> [--dry-run]` | `owner` | Reset stats to defaults while preserving role |

## Runtime & Tooling Notes

- **`src/` uses pure Luau (`--!strict`)** because Roblox executes Luau natively (not LuaJIT or LuaRocks). Zero mock/test shims live inside `src/`.
- **`scripts/` runs on Lune** so modules can be exercised deterministically outside Roblox Studio.
- **`tools/lua-cli/` uses portable Lua 5.1 / LuaJIT / Lua 5.4** with zero external dependencies for CI, log inspection, and static checks.

## Architecture & Development Notes

See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the data/control flow diagram, security invariants, and known trade-offs.

AI assistance was used to accelerate scaffolding, mock wiring, and edge-case brainstorming; the architecture, validation rules, bug fixes (including a boolean `false` formatting bug caught while inspecting demo output), lint/format checks, and end-to-end verification were reviewed and tested locally.

## License

[MIT](LICENSE)
