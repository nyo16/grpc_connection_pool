# GrpcConnectionPool

[![Hex.pm](https://img.shields.io/hexpm/v/grpc_connection_pool.svg)](https://hex.pm/packages/grpc_connection_pool)
[![Documentation](https://img.shields.io/badge/docs-hexdocs-purple.svg)](https://hexdocs.pm/grpc_connection_pool/)
[![License](https://img.shields.io/hexpm/l/grpc_connection_pool.svg)](LICENSE)

A high-performance gRPC connection pooling library for Elixir with a zero-GenServer-call hot path, pluggable selection strategies, lock-free in-flight stream tracking, graceful shutdown draining, and multi-adapter support (`Gun` and `Mint`).

## Overview

`GrpcConnectionPool` was extracted from a production Pub/Sub gRPC client and engineered for maximum multi-core BEAM throughput. Both `get_channel/1,2` (checkout-free) and `with_channel/2,3` (scoped with lock-free in-flight tracking) perform **zero GenServer calls**.

### Key Features

- **Zero GenServer.call hot path** — Direct `:ets.lookup_element/4` (with TLS credentials stripped) or opt-in zero-copy `:persistent_term` channel reads
- **8 built-in selection strategies** — `:round_robin`, `:sharded_round_robin`, `:scheduler_affinity`, `:random`, `:power_of_two`, `:least_in_flight`, `:peak_ewma`, `:consistent_hash`, plus custom `GrpcConnectionPool.Strategy` modules
- **Scoped lock-free execution (`with_channel/2,3`)** — Live in-flight stream tracking via cache-line-padded `:atomics`, per-channel `max_streams` admission control, passive circuit breaking, and automatic `UNAVAILABLE` retries
- **Graceful draining** — `GrpcConnectionPool.drain/1,2` and `GrpcConnectionPool.Drainer` child spec for zero-drop rolling deployments in OTP supervision trees
- **Multi-adapter (`Gun` & `Mint`)** — Opens adapter connections directly (no redundant per-worker `GRPC.Client.Connection` orchestrators) and handles Mint HTTP/2 `GOAWAY` drain signals
- **Proactive connection rotation** — Jittered `max_connection_age` make-before-break rotation to defeat L4 / Kubernetes HTTP/2 pod pinning
- **Dynamic & elastic scaling** — Serialized `scale_up/2`, `scale_down/2`, `resize/2`, plus optional utilization-based autoscaling
- **Crash-safe OTP supervision** — `:rest_for_one` recovery, `trap_exit` teardown, worker monitors, and instant `await_ready/2` waiter wakeups
- **Rich telemetry** — Comprehensive pool and channel events with configurable hot-path sampling

## Architecture

```
Pool.Supervisor (:rest_for_one)
├── Registry (connected worker tracking)
├── PoolState (GenServer — owns ETS, padded :atomics, :persistent_term, await_ready waiters, monitors workers)
├── DynamicSupervisor ──▶ Workers (direct Gun or Mint connections, trap_exit teardown)
├── PoolCoordinator (GenServer — initial workers, serialized scaling, draining, autoscaling)
└── TelemetryReporter (GenServer — periodic live status metrics)
```

### Hot Path

- **`:ets` storage (default):**
  ```
  :persistent_term.get(:hot) -> :atomics.get(channel_count) -> Strategy.select -> :ets.lookup_element(tid, idx, 2)
  ```
- **`:persistent_term` storage (zero-copy for stable pools):**
  ```
  :persistent_term.get(:hot) -> :persistent_term.get(:channels) -> Strategy.select -> elem(channels, idx)
  ```

## Installation

Add `grpc_connection_pool` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:grpc_connection_pool, "~> 0.6"},
    {:grpc, "~> 1.1"},  # Required peer dependency
    {:gun, "~> 2.7"}    # Default adapter (or use {:mint, "~> 1.12"} for Mint)
  ]
end
```

> **Do not start `GRPC.Client.Supervisor` yourself.** In `grpc >= 1.0`, `GRPC.Client.Supervisor`
> is started automatically by grpc's application callback. Leaving a pre-1.0 `{GRPC.Client.Supervisor, []}`
> child spec in your supervision tree fails at boot; see
> [Troubleshooting](#boot-crash-stale-grpc-client-supervisor-child-spec).

## Quick Start

### 1. Start a Pool (with Graceful Draining)

```elixir
defmodule MyApp.Application do
  use Application

  @impl true
  def start(_type, _args) do
    {:ok, config} =
      GrpcConnectionPool.Config.production(
        host: "api.example.com",
        port: 443,
        pool_name: MyApp.GrpcPool,
        pool_size: 10,
        strategy: :sharded_round_robin
      )

    children = [
      {GrpcConnectionPool, config},
      # Placed AFTER the pool so OTP drains in-flight RPCs BEFORE stopping the pool:
      {GrpcConnectionPool.Drainer, pool: MyApp.GrpcPool, timeout: 15_000}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: MyApp.Supervisor)
  end
end
```

### 2. Execute RPCs

#### Scoped Execution with `with_channel/2,3` (Recommended)

`with_channel/2,3` is completely lock-free (zero GenServer calls) and tracks active in-flight streams in `:atomics`, enabling `:least_in_flight`, `:peak_ewma`, `max_streams`, passive circuit breaking, automatic retries, and exact graceful draining:

```elixir
case GrpcConnectionPool.with_channel(MyApp.GrpcPool, [retry: true], fn channel ->
       MyService.Stub.get_user(channel, %MyService.GetUserRequest{user_id: "123"})
     end) do
  {:ok, user} ->
    handle_user(user)

  {:error, :not_connected} ->
    {:error, :unavailable}

  {:error, :draining} ->
    {:error, :shutting_down}

  {:error, :max_streams_reached} ->
    {:error, :overloaded}

  {:error, %GRPC.RPCError{} = err} ->
    handle_grpc_error(err)
end
```

#### Direct Checkout-Free Execution with `get_channel/1,2`

```elixir
case GrpcConnectionPool.get_channel(MyApp.GrpcPool) do
  {:ok, channel} ->
    MyService.Stub.list(channel, %MyService.ListRequest{})

  {:error, reason} ->
    {:error, reason}
end

# Consistent-hash routing by partition key (works with any strategy):
{:ok, channel} = GrpcConnectionPool.get_channel(MyApp.GrpcPool, key: tenant_id)
```

## Graceful Draining

During rolling deploys or `SIGTERM` shutdown, stopping a pool abruptly terminates live HTTP/2 connections while RPCs may still be in flight. `GrpcConnectionPool` provides both a **function** (`GrpcConnectionPool.drain/1,2`) and a **supervision-tree child** (`GrpcConnectionPool.Drainer`).

### Option 1: `GrpcConnectionPool.Drainer` in Your Application Supervision Tree (Recommended)

OTP supervisors terminate children in **reverse start order**. Place `{GrpcConnectionPool.Drainer, ...}` **after** your pool(s) (and after any workers/endpoints that call the pool, or right after the pool depending on whether you want HTTP traffic to stop first):

```elixir
defmodule MyApp.Application do
  use Application

  @impl true
  def start(_type, _args) do
    {:ok, users_cfg} =
      GrpcConnectionPool.Config.production(
        host: "users.internal",
        port: 443,
        pool_name: MyApp.UsersPool,
        pool_size: 8
      )

    {:ok, payments_cfg} =
      GrpcConnectionPool.Config.production(
        host: "payments.internal",
        port: 443,
        pool_name: MyApp.PaymentsPool,
        pool_size: 8
      )

    children = [
      # 1. Start gRPC pools first
      {GrpcConnectionPool, users_cfg},
      {GrpcConnectionPool, payments_cfg},

      # 2. Place Drainer AFTER the pools.
      #    On shutdown, OTP stops children in reverse order:
      #    Endpoint stops -> Drainer drains both pools concurrently -> Pools stop & close sockets.
      {GrpcConnectionPool.Drainer,
       pools: [MyApp.UsersPool, MyApp.PaymentsPool],
       timeout: 15_000},

      # 3. Processes that send gRPC requests (e.g. Phoenix Endpoint / Broadway / Oban)
      MyAppWeb.Endpoint
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: MyApp.Supervisor)
  end
end
```

`Drainer` automatically traps exits and sets its child spec `shutdown: timeout + 5_000` so the parent supervisor gives draining enough time to finish before continuing shutdown.

### Option 2: Calling `GrpcConnectionPool.drain/2` in `c:Application.prep_stop/1`

If you prefer orchestrating shutdown inside your `Application` callback (which runs **before** the supervision tree begins terminating):

```elixir
defmodule MyApp.Application do
  use Application

  @impl true
  def start(_type, _args) do
    {:ok, config} =
      GrpcConnectionPool.Config.production(
        host: "api.example.com",
        pool_name: MyApp.GrpcPool
      )

    children = [{GrpcConnectionPool, config}]
    Supervisor.start_link(children, strategy: :one_for_one, name: MyApp.Supervisor)
  end

  @impl true
  def prep_stop(state) do
    # Reject new checkouts with {:error, :draining} and wait up to 15s for active
    # with_channel/2,3 RPCs to finish before OTP tears down the supervision tree.
    GrpcConnectionPool.drain(MyApp.GrpcPool, timeout: 15_000)
    state
  end
end
```

### What `drain/2` Does

1. Flips a lock-free atomic draining flag — new `get_channel/1,2` and `with_channel/2,3` calls immediately return `{:error, :draining}`, and `status/1` reports `status: :draining`.
2. Emits `[:grpc_connection_pool, :pool, :drain_start]`.
3. Waits until all active `with_channel/2,3` RPCs finish (or `:timeout` elapses).
4. Emits `[:grpc_connection_pool, :pool, :drain_complete]` with `duration` and `remaining_in_flight`.
5. Returns `:ok` when fully drained, or `{:error, {:timeout, remaining}}` if calls remained open past `:timeout`. Pass `disconnect: true` if you also want `drain/2` to immediately terminate workers.

## Configuration

### Full Configuration Reference

```elixir
{:ok, config} =
  GrpcConnectionPool.Config.new(
    endpoint: [
      type: :production,                    # :production, :local, or custom atom
      host: "api.example.com",              # Required (unless :endpoints is set)
      port: 443,                            # Required (unless :endpoints is set)
      # endpoints: [{"n1.internal", 443}, {"n2.internal", 443}],  # Optional multi-endpoint
      ssl: GrpcConnectionPool.Config.default_production_ssl(),
      credentials: nil,                     # Optional GRPC.Credential (overrides :ssl)
      adapter: GRPC.Client.Adapters.Gun,    # or GRPC.Client.Adapters.Mint
      adapter_opts: [],                     # Extra adapter options (retry: 0 is enforced)
      interceptors: nil                     # List of client interceptors
    ],
    pool: [
      size: 10,                             # Initial pool size (>= 1)
      name: MyApp.GrpcPool,                 # Unique pool name
      strategy: :sharded_round_robin,       # See "Connection Strategies" below
      storage: :ets,                        # :ets (default) or :persistent_term (zero-copy)
      max_streams: 100,                     # Optional per-channel concurrent stream cap
      drain_timeout: 30_000,                # Default drain/2 timeout in ms
      telemetry_interval: 5_000,            # Periodic :status event interval in ms
      telemetry_sample_rate: 0,             # 0 = off (fastest), 1 = every call, N = 1-in-N
      circuit_breaker: [                    # Optional passive outlier ejection (with_channel)
        error_threshold: 5,
        cooldown_ms: 10_000
      ],
      autoscaling: [                        # Optional elastic scaling (with_channel)
        min_size: 2,
        max_size: 20,
        target_streams: 80,
        scale_up_threshold: 0.75,
        scale_down_threshold: 0.20,
        check_interval_ms: 5_000,
        cooldown_ms: 15_000
      ]
    ],
    connection: [
      keepalive: 30_000,                    # HTTP/2 keepalive interval in ms (or nil)
      ping_interval: 25_000,                # Health check interval in ms (nil to disable)
      health_check: true,                   # Enable periodic health checks
      health_check_service: nil,            # Optional gRPC Health v1 service name (e.g. "")
      max_connection_age: 300_000,          # Optional make-before-break rotation (ms)
      max_connection_age_jitter: 0.2,       # ±20% jitter on rotation age
      connect_timeout: 5_000,               # Per-attempt connect timeout in ms
      backoff_min: 1_000,
      backoff_max: 30_000,
      max_reconnect_attempts: 5,
      flap_window: 10_000,                  # Quick disconnects keep backoff escalating
      suppress_connection_errors: false
    ]
  )
```

### Storage Backends (`:ets` vs `:persistent_term`)

- **`:ets` (default):** Uses `:ets.lookup_element/4` on integer keys with `channel.cred` stripped (avoiding copying TLS CA certificate bundles on every call) and `:atomics` for channel counts. Safe under any connection churn rate.
- **`:persistent_term`:** Stores channels as a flat tuple in `:persistent_term` for **zero-copy, zero-ETS-lookup** reads (`elem(channels, idx)`). Best for stable long-lived production pools where disconnects are rare (avoid if connections flap frequently, since `:persistent_term.put/2` triggers a global GC of processes referencing the previous tuple).

### Using the Mint Adapter

`GrpcConnectionPool` supports both `GRPC.Client.Adapters.Gun` (default) and `GRPC.Client.Adapters.Mint` (add `{:mint, "~> 1.12"}` to your deps):

```elixir
{:ok, config} =
  GrpcConnectionPool.Config.new(
    endpoint: [
      type: :production,
      host: "api.example.com",
      port: 443,
      ssl: GrpcConnectionPool.Config.default_production_ssl(),
      adapter: GRPC.Client.Adapters.Mint
    ],
    connection: [
      keepalive: 30_000,
      keepalive_tolerance: 3
    ]
  )
```

When Mint receives an HTTP/2 `GOAWAY` frame, the worker automatically performs a **make-before-break rotation** to replace the draining connection without dropping in-flight RPCs.

### Configuration from Application Environment

```elixir
# config/config.exs
config :my_app, GrpcConnectionPool,
  endpoint: [
    type: :production,
    host: "api.example.com",
    port: 443,
    ssl: []
  ],
  pool: [size: 10, name: MyApp.GrpcPool, strategy: :sharded_round_robin]

# Load at runtime:
{:ok, config} = GrpcConnectionPool.Config.from_env(:my_app)
```

## Connection Strategies

| Strategy | Config | Mechanism | Best For |
|----------|--------|-----------|----------|
| **Round Robin** | `:round_robin` | Single global `:atomics` counter (default) | Strict sequential distribution |
| **Sharded Round Robin** | `:sharded_round_robin` | Per-scheduler 64-byte-padded `:atomics` counters | High-concurrency multi-core nodes |
| **Scheduler Affinity** | `:scheduler_affinity` | `rem(scheduler_id - 1, count)` — zero atomic writes | Lowest overhead when `pool_size` aligns with schedulers |
| **Random** | `:random` | Uniform `:rand.uniform/1` | Breaking correlated caller patterns |
| **Power of Two** | `:power_of_two` | Uniform P2C with cache-line-padded LFU counters & compaction sync | Uneven checkout-free workloads |
| **Least In-Flight** | `:least_in_flight` | P2C over live active streams (`with_channel/2,3`) | Mixed fast unary + slow/streaming RPCs |
| **Peak EWMA** | `:peak_ewma` | P2C weighted by `ewma_latency_us * (in_flight + 1)` | Avoiding slow/degraded backends |
| **Consistent Hash** | `:consistent_hash` | Jump Consistent Hash (`key:` option or `self()`) | Partition/tenant affinity, HPACK locality |

### Custom Strategies

Implement `GrpcConnectionPool.Strategy` (with optional `select_with_context/3` and slot lifecycle hooks `on_slot_added/2`, `on_slot_removed/2`, `on_slot_moved/3`):

```elixir
defmodule MyApp.CustomStrategy do
  @behaviour GrpcConnectionPool.Strategy

  @impl true
  def init(_pool_name, _pool_size), do: :ok

  @impl true
  def select(_state, channel_count, _ets_table) do
    {:ok, :rand.uniform(channel_count) - 1}
  end
end
```

## Pool Operations & Monitoring

```elixir
# Wait for at least one connection (instant waiter wakeup — no polling)
:ok = GrpcConnectionPool.await_ready(MyApp.GrpcPool, 5_000)

# Inspect live status
GrpcConnectionPool.status(MyApp.GrpcPool)
# => %{
#   pool_name: MyApp.GrpcPool,
#   expected_size: 10,
#   current_size: 10,
#   in_flight: 3,
#   status: :healthy   # :healthy | :degraded | :down | :draining
# }

# Dynamic scaling (serialized; scale_down prefers disconnected / idle workers)
{:ok, 15} = GrpcConnectionPool.scale_up(MyApp.GrpcPool, 5)
{:ok, 12} = GrpcConnectionPool.scale_down(MyApp.GrpcPool, 3)
{:ok, 10} = GrpcConnectionPool.resize(MyApp.GrpcPool, 10)

# Graceful drain + stop
:ok = GrpcConnectionPool.drain(MyApp.GrpcPool, timeout: 15_000)
:ok = GrpcConnectionPool.stop(MyApp.GrpcPool)
```

## Telemetry Events

### Pool Events

| Event | Measurements | Metadata |
|-------|--------------|----------|
| `[:grpc_connection_pool, :pool, :init]` | `pool_size` | `pool_name`, `endpoint` |
| `[:grpc_connection_pool, :pool, :get_channel]` | _(none)_ | `pool_name`, `available_channels` (gated by `telemetry_sample_rate`) |
| `[:grpc_connection_pool, :pool, :scale_up]` | `duration`, `requested`, `succeeded`, `failed`, `new_size` | `pool_name` |
| `[:grpc_connection_pool, :pool, :scale_down]` | `duration`, `requested`, `terminated`, `new_size` | `pool_name` |
| `[:grpc_connection_pool, :pool, :autoscale]` | `old_size`, `new_size`, `utilization` | `pool_name`, `direction` (`:scale_up` \| `:scale_down`) |
| `[:grpc_connection_pool, :pool, :drain_start]` | `in_flight` | `pool_name` |
| `[:grpc_connection_pool, :pool, :drain_complete]` | `duration`, `remaining_in_flight` | `pool_name` |
| `[:grpc_connection_pool, :pool, :status]` | `expected_size`, `current_size`, `in_flight` | `pool_name` |

### Channel Events

| Event | Measurements | Metadata |
|-------|--------------|----------|
| `[:grpc_connection_pool, :channel, :connected]` | `duration` | `pool_name` |
| `[:grpc_connection_pool, :channel, :connection_failed]` | `duration` | `pool_name`, `error` |
| `[:grpc_connection_pool, :channel, :disconnected]` | `duration` | `pool_name`, `reason` |
| `[:grpc_connection_pool, :channel, :ping]` | `duration` | `pool_name`, `result` (`:ok` \| `:error`) |
| `[:grpc_connection_pool, :channel, :connection_down]` | _(none)_ | `pool_name`, `reason` |
| `[:grpc_connection_pool, :channel, :reconnect_scheduled]` | `delay_ms`, `attempt` | `pool_name`, `reason` |
| `[:grpc_connection_pool, :channel, :rotated]` | _(none)_ | `pool_name`, `reason` (`:max_connection_age` \| `:goaway`) |
| `[:grpc_connection_pool, :channel, :circuit_open]` | `cooldown_ms` | `pool_name`, `slot` |

## Testing & Benchmarks

```bash
# Unit & real-socket tests (Cowboy h2c listener, no external services needed)
mix test

# Integration tests against Google Pub/Sub emulator
docker-compose up -d
mix test --only emulator

# Hot-path & multi-core contention benchmarks
mix run bench/get_channel_bench.exs
```

## Troubleshooting

### Connection Error Messages with GCP Services

GCP gRPC endpoints periodically close idle or long-lived connections. Enable `max_connection_age` (proactive rotation before server deadlines) and/or suppress expected disconnect logs:

```elixir
config :my_app, GrpcConnectionPool,
  endpoint: [
    type: :production,
    host: "pubsub.googleapis.com",
    port: 443,
    ssl: GrpcConnectionPool.Config.default_production_ssl()
  ],
  connection: [
    max_connection_age: 1_800_000,
    suppress_connection_errors: true
  ]
```

### Boot crash: stale grpc client supervisor child spec

After upgrading to `grpc >= 1.0`, an application with a leftover `{GRPC.Client.Supervisor, []}` child spec will fail to start with:

```
** (RuntimeError) The module GRPC.Client.Supervisor was given as a child to a
   supervisor but it does not exist
```

Delete the manual `{GRPC.Client.Supervisor, []}` entry from your supervision tree — `grpc` starts its own supervisor automatically.

## License

This project is licensed under the Apache License 2.0 — see [LICENSE](LICENSE) for details.
