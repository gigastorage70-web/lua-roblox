# ForgeCore Architecture

## Data & Control Flow

```text
Client (DebugConsole / UI)
   │  RemoteEnvelope { action, payload, traceId }
   ▼
RemoteRouter (Server)
   ├─ 1. Strict envelope schema check (Validator: depth, keys, NaN/Inf, cycles)
   ├─ 2. Action allowlist lookup (rejects unknown actions)
   ├─ 3. Token-bucket RateLimiter (per userId:action)
   ├─ 4. RBAC rank gate (Config.ROLES)
   ├─ 5. Route payload schema validation
   └─ 6. Protected pcall execution + correlation traceId
         │
         ├──► StateManager (authoritative in-memory store, immutable snapshots, diffs)
         │         │
         │         └──► DataStoreAdapter (UpdateAsync, retry + backoff + jitter,
         │                                v1->v2 migration, session locking)
         │
         ├──► CommandRegistry (tokenizer, --dry-run, typed args, cooldowns, audit ring)
         │
         ├──► EventBus (namespaced pub/sub, wildcards, priority, middleware, pcall isolation)
         │
         └──► Logger (bounded ring buffer, trace IDs, JSONL export)
                   │
                   ▼
        tools/lua-cli/log_analyzer.lua  (LuaJIT / Lua 5.1+ offline CI & ops pipeline)
```

## Security & Reliability Invariants

1. **Zero client trust:** Clients never specify final balances, levels, roles, or raw DataStore keys. Every remote action passes through an explicit allowlist and schema validator.
2. **Numeric & structural hygiene:** `Validator` rejects `NaN`, `±math.huge`, non-integers where integers are required, sparse arrays, unexpected keys, deep nesting, and cyclic tables.
3. **Resilient persistence:** `DataStoreAdapter` runs writes through `UpdateAsync` with a session lock (`jobId` + timeout recovery), exponential backoff + jitter on transient failures, `v1 -> v2` schema migration, and flush + lock release on player leave and `BindToClose`.
4. **Leak-free lifecycle:** `Janitor` cleans up connections, remote bindings, subscriptions, and autosave loops in LIFO order.
5. **Auditability:** Every command and remote request carries a correlation `traceId`, records into bounded ring buffers, and exports to JSONL for offline inspection.
6. **Clean runtime boundary:** `src/` has no test or mock branches. `mocks/RobloxMock.luau` mounts the unmodified `src/` modules inside Lune using `@lune/luau` with a mocked DataModel environment.

## Trade-offs & Next Steps

- **Deterministic mocks vs live engine timing:** `RobloxMock` executes `task.spawn` inline for repeatable tests. A real Roblox server runs spawned threads cooperatively, so long-running handlers should be profiled in Studio under load.
- **Static type checking in CI:** CI currently runs `stylua`, `selene`, Lune tests, LuaJIT CLI checks, and `rojo build`. Adding `luau-analyze` with Roblox global `.d.luau` definitions is the natural next step for full cross-file strict typing in CI.
- **Cross-server session locks:** Current locks rely on `DataStore` timestamps with a configurable timeout (`lockTimeoutSec`). High-concurrency games can layer `MessagingService` lock-release hints on top to reduce handoff wait times during server hops.
