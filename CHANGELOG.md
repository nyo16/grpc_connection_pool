# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.6.1] - 2027-01-01

### Security
- Updated `mint` from `1.12.0` to `1.12.2` to address `CVE-2026-155482` (unbounded `content-length` CPU exhaustion on HTTP/1 body fragments and HTTP/2 responses).

## [0.6.0] - 2026-12-13

### Added
- **Scoped lock-free execution (`with_channel/1,2,3`):** Tracks live in-flight streams and EWMA latency in cache-line-padded `:atomics` (zero GenServer calls), with per-channel `max_streams` admission control, passive outlier circuit breaking (`pool.circuit_breaker`), and automatic `UNAVAILABLE` retries (`retry: true | N`).
- **Graceful draining (`drain/1,2` & `GrpcConnectionPool.Drainer`):** Immediately rejects new checkouts with `{:error, :draining}` and waits for in-flight `with_channel` RPCs to finish before shutdown. `GrpcConnectionPool.Drainer` drops directly into an application supervision tree (after the pool) with `shutdown: timeout + 5_000`, supporting single or concurrent multi-pool draining.
- **5 new selection strategies:** `:sharded_round_robin` (per-scheduler 64-byte-padded `:atomics`), `:scheduler_affinity` (zero atomic writes), `:least_in_flight` (P2C over live active streams), `:peak_ewma` (Finagle/Linkerd `ewma_us * (in_flight + 1)`), and `:consistent_hash` (Jump Consistent Hash + `key:` routing option on `get_channel/2` and `with_channel/3`).
- **Opt-in zero-copy `:persistent_term` storage backend (`pool: [storage: :persistent_term]`):** Stores channels as a flat tuple in `:persistent_term` for zero-ETS-lookup, zero-copy reads (6.18M ips / 112 B/call in benchmarks).
- **Multi-adapter (`GRPC.Client.Adapters.Mint` & `Gun`) & direct adapter connections:** Workers connect directly via the configured adapter (`ref: nil`), eliminating redundant per-worker `GRPC.Client.Connection` GenServers and the `:sys.get_state/2` Gun introspection hack, and handling Mint HTTP/2 `GOAWAY` drain signals.
- **Proactive rotation, elastic autoscaling, multi-endpoint & gRPC health checks:** Added jittered `max_connection_age` make-before-break rotation, utilization-based `pool.autoscaling`, multi-endpoint `endpoint.endpoints`, and optional `grpc.health.v1.Health/Check` probing (`connection.health_check_service`).
- **Optional `GrpcConnectionPool.Strategy` callbacks:** `select_with_context/3`, `on_slot_added/2`, `on_slot_removed/2`, and `on_slot_moved/3`.

### Changed
- **Hot-path `:ets` optimization:** Strips `channel.cred` before storing channels (avoiding per-call deep copies of TLS CA bundles), uses integer keys + `:ets.lookup_element/4` + `:atomics` channel count + ETS `tid()`, and drops the unused 3rd timestamp tuple element (4.61M ips, >2x faster than v0.3.0).
- **Supervision tree upgraded to `:rest_for_one` with `PoolCoordinator`:** Guarantees clean recovery if `PoolState` or `Registry` restarts, clean reverse-order teardown on `Pool.stop/1`, and serialized scaling/resizing (preferring disconnected/idle workers on `scale_down/2`).
- **`await_ready/2`** now uses instant waiter notification in `PoolState` instead of 50ms polling.
- **Dependencies updated:** `cowlib` 2.22.0 → 2.23.0, `cowboy` 2.21.0 → 2.22.0, `ranch` 2.4.0 → 2.5.0, `mint` 1.11.0 → 1.12.0, `hpax` 1.1.0 → 1.1.1.

### Fixed
- **Connection, ETS, and `:persistent_term` leaks on `stop/1` and `scale_down/2`:** Added `Process.flag(:trap_exit, true)` in `Worker` and `PoolState` so `terminate/2` reliably disconnects sockets, unregisters slots, and erases `:persistent_term` keys; added worker PID monitors in `PoolState` for crash-safe slot cleanup.
- **Hole-free slot compaction:** `PoolState` now overwrites the freed slot before updating `:channel_count` and deleting the tail slot, eliminating spurious `{:error, :not_connected}` races.
- **`ping_interval: nil`** now actually disables periodic health checks instead of falling back to `25_000`.
- **`Config.default_production_ssl/0`** now ensures `:public_key` is loaded before checking `function_exported?/3`.
- **`%GrpcConnectionPool.Config{}`** struct defaults now include `telemetry_sample_rate: 1` and `storage: :ets`; invalid pool sizes (`size: 0`) and backoff/autoscaling ranges are rejected in `Config.new/1`.
- **`PowerOfTwo`** uniform pair-selection bias (`rem(i + 1, count)` was 2x more likely) fixed and counters padded to 64-byte cache lines with compaction/reconnect synchronization.
- **`TelemetryReporter`** now reads live `expected_size` from ETS instead of reporting the stale initial size after scaling.

## [0.5.5]

### Security
- **Transitive security floors are now declared**: `{:cowlib, ">= 2.21.0"}` (via gun;
  fixes CVE-2026-43969) and `{:protobuf, ">= 0.17.1"}` (via grpc_core; fixes
  CVE-2026-104635). Before, consumers that ran only `mix deps.update grpc_connection_pool`
  kept older locked versions. gun and grpc_core still set the upper bounds; these
  entries only raise the minimum. `jose` is not a runtime dependency of this library
  (only via the optional `goth`), so its floor belongs to consumers.

## [0.5.4] - 2026-10-31

Released as 0.5.3 (2026-10-06) and 0.5.4 (2026-10-31); the entries below cover both.

### Changed
- **Dependencies: `grpc`/`grpc_core` 1.0.3 → 1.0.5**; dev/test tooling `dialyxir` 1.4.8,
  `ex_doc` 0.40.4, `makeup` 1.2.3. grpc 1.0.5 registers the Gun adapter's connection
  process in the node-local `GRPC.Client.Registry` instead of `:global`. The key still
  includes the per-connect `ref`, so each pool worker keeps its own HTTP/2 connection.
  The `ConnectionProcess` state the worker reads to monitor the inner gun pid is
  unchanged.
- **Typespec:** `t:GrpcConnectionPool.Config.endpoint_config/0` now types `:credentials`
  as `%GRPC.Credential{}`. grpc_core 1.0.5 removed the `@type t` from `GRPC.Credential`,
  `GRPC.RPCError` and `GRPC.Status`. Only the spec's spelling changed; runtime behaviour
  is unchanged.
- **Dependencies: `cowlib` 2.19.0 → 2.20.0** (runtime, via gun), with test-only `cowboy`
  2.19.0 and `ranch` 2.3.0 (cowboy 2.19 requires cowlib ≥ 2.20). cowlib's HPACK encoder
  now inserts only an allowlist of well-known header names into the dynamic table; every
  other request header (`grpc-*`, custom metadata, `authorization`) is sent as a
  never-indexed literal. That keeps bearer tokens out of the shared compression state, at
  the cost of a few uncompressed header bytes per RPC. Numeric header parsing
  (`content-length`, ports, `age`) now rejects leading `+`/`-`. CVE-2026-43966 remains
  open upstream (`cow_http_struct_hd:escape_string/2` is unchanged); the gun ≥ 2.4
  mitigation described under 0.5.2 still applies. CVE-2026-43969 is fixed by cowlib 2.21.0
  (below).
- **Dependencies (test-only): `mint` 1.9.3 → 1.11.0, `hpax` 1.0.4 → 1.1.0, `finch` 0.23.0 →
  0.24.0.** These only reach this project through `goth` → `finch` in `:test`, so the
  published package is unaffected. The bump picks up mint's fixes for CVE-2026-82728,
  CVE-2026-82729, CVE-2026-82672, CVE-2026-91043, CVE-2026-92103 and CVE-2026-94194.
  finch has to move in the same step: with finch 0.23, mint 1.11 leaves a timed-out
  response on the pooled HTTP/1 connection, and the next request crashes with a
  `CaseClauseError` (fixed in finch 0.24, #397). If you use grpc's Mint adapter, or finch
  directly, upgrade both in your own lock.
- **Security: dependency bumps for open advisories.** These are lock-only changes. A
  published library does not ship its `mix.lock`, so downstream projects should bump these
  versions in their own locks.
  - `cowlib` 2.20.0 → 2.21.0 (runtime, via gun) fixes CVE-2026-43969 (Cookie header
    injection in `cow_cookie:cookie/1`). It also rejects all control characters in cookie
    names and values and caps cookie size and lifetime (RFC 6265bis). Test-only `cowboy`
    goes to 2.20.0 with it, because cowboy 2.20 requires cowlib ≥ 2.21.
  - `protobuf` 0.17.0 → 0.17.1 (runtime, via grpc_core) fixes CVE-2026-104635: unbounded
    recursion when `Protobuf.JSON` decodes self-referential messages. The patch only touches
    JSON decoding. Binary protobuf decoding, which is what gRPC uses, is unchanged.
  - `jose` 1.11.12 → 1.11.13 (test-only, via goth) fixes CVE-2026-65625 through
    CVE-2026-65632: AES-GCM tag forgery, the RSA PKCS1-v1_5 padding oracle, the JWE zip
    bomb, the `shared_secret` recursion, weak PBKDF2 export parameters, X25519 timing, RSA
    factoring DoS and ECDSA signature malleability.
  - Still open: CVE-2026-43966 (`cow_http_struct_hd:escape_string/2`). Neither cowlib nor
    gun has a fix yet. The GHSA record lists gun as "fixed in 2.16.0", but no such gun
    version exists. The gun ≥ 2.4 `invalid_request_headers` mitigation still applies.
    gun 2.7.0 and googleapis 0.2.0 remain blocked by grpc's `gun ~> 2.4.0` and
    grpc_core's `googleapis ~> 0.1.0`.

### Fixed
- **CI: the three `telemetry_test.exs` tests no longer flake on 2-vCPU runners.**
  Test-only change — nothing in `lib/` moved, so the published package is unaffected.
  Two causes, both fixed:
  - The pool-scaling tests pointed their pools at a *closed* port. Those tests only
    assert size bookkeeping, but a pool that cannot connect leaves every worker
    (up to 20, resized repeatedly) in a ~100ms reconnect loop, and pools from
    consecutive tests overlap while tearing down. The resulting background churn
    starved the telemetry tests' deadlines. They now run against a live
    `TestServer` listener, so workers connect once and go idle, and teardown stops
    the pool before the listener.
  - The telemetry deadlines were ceilings of 1–5s on events that land in single-digit
    milliseconds. On a shared runner an unlucky scheduling window blows them for no
    good reason, so they were widened; a generous ceiling costs a fast machine nothing.
    `Worker.status/1` is a `GenServer.call`, and its timeout *exited* and failed the
    test outright rather than reporting "not yet" — polling now treats a timed-out call
    as an unknown status and retries.

## [0.5.2] - 2026-08-06

### Security
- **`cowlib` 2.18.0 → 2.19.0 fixes CVE-2026-59248 (HIGH):** unbounded HPACK/QPACK
  prefixed-integer decoding allowed a memory-exhaustion DoS. This one is squarely in
  the pool's path — gRPC is HTTP/2, so gun decodes HPACK from whatever the *server*
  sends, and a malicious or compromised endpoint could exhaust client memory. Upgrading
  is recommended for all users.
- **`cowboy` 2.17.0 → 2.18.0 fixes CVE-2026-65624 (MEDIUM)** (`max_headers` bypass via
  duplicate header names). Test-only: cowboy backs the h2c test server and is not a
  runtime dependency.
- **Still open upstream, and why it is not actionable here:** cowlib carries two
  advisories with no fixed release — CVE-2026-43966 (MEDIUM, HTTP response splitting via
  non-VCHAR bytes in `cow_http_struct_hd:escape_string/2`) and CVE-2026-43969 (LOW, cookie
  request-header injection). Both are mitigated a layer up: gun ≥ 2.4.0 rejects CR/LF in
  header values by default (`invalid_request_headers`), and the lock has pinned gun 2.4.1
  since 0.5.1. Note that scanners reading the GitHub advisory will flag *any* gun release
  as vulnerable to CVE-2026-43966 — that record lists gun's patched version as "2.16.0",
  a cowboy version number, so no gun release can satisfy it. The ERLEF CNA record (the
  issuing CNA) is the accurate one: "applications using gun 2.4.0 or later are protected".

### Changed
- **`grpc` 1.0.2 → 1.0.3** (and `grpc_core` to match), plus `ranch` 2.2.0 → 2.2.1.
- **`gun` stays at 2.4.1**, which is the latest release the pool can use: grpc 1.0.3 still
  requires `gun ~> 2.4.0`, so gun 2.5.0 is out of range on grpc 1.x. Confirmed by
  resolution, not by inspection — `mix deps.update gun` leaves 2.4.1 in place.
- **Raised the `:gun` requirement from `~> 2.2` to `~> 2.4`** (also updated in the README
  install snippet). gun 2.4.0 is where `invalid_request_headers` landed — the validation
  that mitigates CVE-2026-43966, which has no cowlib-side fix — so the floor is a security
  boundary rather than housekeeping. Consumers on grpc 1.0 were already resolving to 2.4.x
  because grpc requires `gun ~> 2.4.0`; this makes the real floor explicit and stops a
  stale lock from silently sitting on 2.2.x.
- **Typespec:** grpc 1.0.3 removed the `@type t` from `GRPC.Channel`, leaving the bare
  struct with no named type to reference. `GrpcConnectionPool.Pool` now publishes its own
  `@type channel :: %GRPC.Channel{}`, and `Pool.get_channel/1` specs `{:ok, channel()}`.
  Runtime behaviour is unchanged; only the spec's spelling moved.
- **Dialyzer filters removed, as designed.** grpc 1.0.3 fixed the `finalize_connection/2`
  success-typing regression that 1.0.2 introduced, so both entries in
  `.dialyzer_ignore.exs` went unused and `list_unused_filters: true` failed the build —
  exactly the expiry the 0.5.1 notes described. The list is now empty and dialyzer is
  clean with no suppressions.

### Fixed
- **Test suite no longer depends on port 50051 being closed.** The two pool-scaling test
  files hardcoded `port: 50_051` for pools whose workers are never meant to connect. On
  any machine where that port is *blackholed* rather than closed — a Docker/OrbStack
  forward, VPN, or packet filter that drops the SYN instead of refusing it — every connect
  burned the full 3s timeout instead of failing in ~0ms, and the resulting backoff churn
  starved the 5s deadlines in `telemetry_test.exs`, failing three unrelated tests. Ports
  now come from a new `TestServer.dead_port/0`, which binds port 0 and closes it so the
  connect is genuinely refused. Full suite: 16.5s → 2.2s, green across seeds, and 78/78
  with `mix test --include emulator` against a live Pub/Sub emulator.

## [0.5.1] - 2026-07-26

### Fixed
- **Docs:** documented the one supervision-tree change grpc 1.0 requires — a leftover
  `{GRPC.Client.Supervisor, []}` child spec now crashes at boot, because grpc 1.0 removed
  that module and starts a `DynamicSupervisor` under the same name itself. Consumers were
  reading the crash as an unfixable version conflict and pinning grpc back to 0.11.x. See
  the install note and the Troubleshooting entry in the README, plus the 0.5.0 upgrade
  notes below.
- `mix docs` is warning-free again: qualified `GrpcConnectionPool.Config.production/1` and
  removed the autolink to the (deliberately) nonexistent `execute/1` in the 0.4.0 entries.

### Changed
- `CHANGELOG.md` is now shipped in the Hex package (it was already a docs extra).
- **Dialyzer filters** (`.dialyzer_ignore.exs`, wired up via `ignore_warnings` +
  `list_unused_filters`): grpc 1.0.2 extracted `finalize_connection/2` out of
  `GRPC.Client.Connection.connect/2`, and analyzed alone that function's success typing
  rejects the still-`nil` virtual channel `connect/2` passes it. Dialyzer concludes the
  call never returns, narrows `GRPC.Stub.connect/2` to `{:error, _}`, and then flags the
  pool's success branch and `monitor_connection/1` as dead code. Both warnings are false
  — the suite connects for real — so they are filtered with an explanation. A stale
  filter is a hard error, so the suppression expires when grpc fixes the typing.
- **Dependencies refreshed** (`mix deps.update --all`): `grpc` 1.0.1 → 1.0.2 and
  `gun` 2.2.0 → 2.4.1 — grpc 1.0.1 constrained gun to `~> 2.2.0`, and 1.0.2 relaxes it, so
  gun could finally move. Test/dev only: `cowboy` 2.14.2 → 2.17.0, `cowlib` 2.16.0 → 2.18.0,
  `finch` 0.20.0 → 0.23.0, `mint` 1.9.0 → 1.9.3, `hpax` 1.0.3 → 1.0.4, `jose` 1.11.10 →
  1.11.12, plus `erlex`, `earmark_parser`, and `makeup` patches. Full suite green on
  Elixir 1.20 / OTP 29, including the `:emulator` integration tests.

## [0.5.0] - 2026-06-26

### Changed
- **grpc 1.0 support.** Bumped `grpc` to `~> 1.0` (was `0.11.5`). grpc 1.0 is
  client-only (`GRPC.Server` was removed) and makes `:gun` optional, so `gun ~> 2.2`
  is now a direct dependency (the pool uses the default Gun adapter). `:public_key`
  and `:ssl` are declared in `extra_applications` (used by `Config`).
- **BREAKING (telemetry): the `[:grpc_connection_pool, :channel, :gun_down]` and
  `[:grpc_connection_pool, :channel, :gun_error]` events were removed.** Under
  grpc 1.0 the Gun adapter owns the socket in its own process, so those gun
  messages never reach the pool. A single adapter-agnostic
  `[:grpc_connection_pool, :channel, :connection_down]` event (metadata
  `pool_name`, `reason`) is emitted instead. `:disconnected` and
  `:reconnect_scheduled` are unchanged. Consumers handling `:gun_down`/`:gun_error`
  should switch to `:connection_down` (or `:disconnected`).
- **Disconnect detection reworked.** grpc 1.0's Gun adapter keeps the live
  connection inside its own `ConnectionProcess`, which lingers as a zombie after a
  drop, so the old `gun_down`/`gun_error` message handlers were dead code. The
  worker now monitors the inner gun process and pairs it with
  `adapter_opts: [retry: 0]` so gun fails fast on a drop and the pool's own
  `Backoff` governs reconnection. This also restores fast-fail connects (a dead
  endpoint now errors in ~0ms instead of stalling ~5s per attempt).

### Upgrade notes
- **Remove `{GRPC.Client.Supervisor, []}` from your supervision tree.** grpc 1.0 deleted
  that module; the name is now just the registered name of a `DynamicSupervisor` that
  grpc starts itself (in GRPC.Client.Application). Keeping the old child spec (which pre-1.0
  grpc's README recommended) crashes at boot with *"The module GRPC.Client.Supervisor was
  given as a child to a supervisor but it does not exist"*. Nothing replaces it — no
  manual start is needed in applications or in `test_helper.exs`. This is the only
  supervision-tree change required to move a `grpc_connection_pool` consumer from grpc
  0.11.x to 1.0.

### Fixed
- **License declaration** now correctly reports **Apache-2.0** (matching the committed
  `LICENSE` file) instead of MIT in `mix.exs` and README — resolves the Hex.pm
  mismatch (#6).

## [0.4.0] - 2026-06-01

### Changed
- **Security:** production configs now default to verifying TLS. `GrpcConnectionPool.Config.production/1`
  sets `verify: :verify_peer`, and a `:production` endpoint built without `ssl`/`credentials`
  no longer silently downgrades to plaintext h2c — it raises a clear configuration error.
- Narrowed several broad `rescue`/`catch` clauses (`Pool.scale_up/scale_down`,
  `Worker.send_ping`, `TelemetryReporter`) so unexpected errors surface instead of being
  swallowed; demoted expected reconnect/retry logs to `:debug`.

### Fixed
- Documentation: replaced README examples referencing a non-existent
  GrpcConnectionPool.execute/1 with the real `get_channel/1` + stub-call pattern;
  corrected the stale install snippet and the `:get_channel` telemetry/strategy docs.

## [0.3.5] - 2026-06-01

### Fixed
- **Slot-claim race in the hot path** — slot claim/release are now serialized through
  `PoolState` (`register_channel/3`, `unregister_channel/2`). Concurrent worker
  connects/disconnects could previously collide on a slot, leaving `:channel_count`
  higher than the populated channels so `get_channel/1` returned `:not_connected` on a
  healthy pool.
- `get_channel/1` now returns `{:error, :not_connected}` (instead of raising) when the
  pool is not started or `PoolState` is restarting.

### Changed
- **Hot-path performance:** collapsed the per-call ETS table-name rebuild + two
  `persistent_term` lookups into one combined term; `RoundRobin` uses unsigned atomics
  (no `abs/1`); `PowerOfTwo` now tracks load in lock-free `:atomics` counters
  (least-frequently-used) instead of writing a timestamp to ETS on every selection.
- Per-call `:get_channel` telemetry is configurable via `telemetry_sample_rate`
  (default `1` = emit every call; `0` disables; `N` samples ~1-in-N).
- The `pid => slot` map moved from ETS into `PoolState` state (slot claim is now O(1)).

## [0.3.0] - 2026-03-24

### Added
- **Zero GenServer.call hot path** — channels stored directly in ETS for O(1) indexed access, eliminating the GenServer.call bottleneck on every `get_channel` request
- **Pluggable connection strategies** via `GrpcConnectionPool.Strategy` behaviour:
  - `:round_robin` (default) — lock-free atomics-based round-robin
  - `:random` — random selection, good for avoiding hot-spotting
  - `:power_of_two` — power-of-two-choices with least-recently-used tiebreak
  - Custom strategies supported via behaviour implementation
- **`:persistent_term` for pool config** — zero-copy reads for configuration data
- **ETS with read/write concurrency** — optimized concurrent access flags
- **`PoolState` GenServer** — dedicated ETS table owner for crash resilience
- **`TelemetryReporter` GenServer** — replaced recursive `:timer.sleep` telemetry loop with a proper GenServer using `Process.send_after`
- **`await_ready/2`** — blocks until at least one channel is connected or timeout, useful for application startup
- **Stale scaling lock detection** — scaling locks older than 30 seconds are automatically released
- **`max_reconnect_attempts` config** — workers crash after N consecutive connection failures instead of the fragile `crash_after_reconnect_attempt` timer
- **Benchee benchmarks** — `bench/get_channel_bench.exs` for measuring hot path performance
- **Strategy tests** — comprehensive tests for all three built-in strategies
- **CI/CD pipeline** — GitHub Actions with compile, format, credo, test, dialyzer, and auto-publish to Hex on tag push

### Changed
- **4.3x–5.8x faster `get_channel`** — single-process throughput improved from ~470K ips to ~2M ips
- **O(n) scaling eliminated** — pool_size=25 was 38% slower than pool_size=5, now only 2% slower
- **44–58% lower latency under concurrency** — 100 concurrent callers: median 553μs → 312μs, p99 1035μs → 439μs
- **28–56% less memory per call** — memory now constant regardless of pool size (was O(n))
- **Pool.status 2.5x faster** — reads from ETS channel_count instead of Registry.lookup
- Pool supervision tree restructured: PoolState starts first, then Registry, DynamicSupervisor, workers, and TelemetryReporter

### Removed
- `crash_after_reconnect_attempt` message — replaced by `max_reconnect_attempts` config with clean `{:stop, reason, state}` on exhaustion

## [0.2.3] - 2026-01-29

### Added
- Enhanced telemetry events for better observability:
  - `[:grpc_connection_pool, :pool, :init]` - Pool initialization with size and endpoint
  - `[:grpc_connection_pool, :channel, :ping]` - Ping health check with duration and result
  - `[:grpc_connection_pool, :channel, :gun_down]` - Gun connection down events with reason and protocol
  - `[:grpc_connection_pool, :channel, :gun_error]` - Gun error events with reason
  - `[:grpc_connection_pool, :channel, :reconnect_scheduled]` - Reconnection scheduling with delay and attempt count
- Reconnect attempt tracking in worker state
- Comprehensive telemetry documentation in README
- Telemetry test suite

## [0.2.2] - 2026-01-29

### Added
- Support for gRPC client interceptors in endpoint configuration (thanks [@arctarus](https://github.com/arctarus))
- Comprehensive tests for interceptors feature
- CHANGELOG.md file

## [0.2.1] - 2025-11-22

### Fixed
- Handle GRPC v0.11.5 FunctionClauseError during disconnect

## [0.2.0] - 2025-11-22

### Added
- Dynamic pool scaling feature

## [0.1.6] - 2025-11-22

### Fixed
- Handle GenServer exit gracefully in connection cleanup

## [0.1.5] - 2025-11-21

### Changed
- Refactored to replace Poolex with DynamicSupervisor
- Added conn_grpc features
- Fixed documentation LICENSE reference warnings

## [0.1.4] - 2025-11-19

### Changed
- Updated dependencies: poolex to 1.4.2, grpc to 0.11.5
- Changed gRPC connection logs from info to debug level

### Added
- `suppress_connection_errors` config option for GCP endpoints

## [0.1.3] - 2025-11-18

### Added
- License file

## [0.1.2] - 2025-11-18

### Added
- Comprehensive README with complete configuration examples and architecture details

## [0.1.0] - 2025-11-18

### Added
- Initial release: Complete GrpcConnectionPool library
- Configuration module with support for production, local, and custom environments
- Connection pooling with DynamicSupervisor
- Automatic connection warming and health monitoring
- Retry logic with exponential backoff and jitter
- Telemetry integration for metrics
