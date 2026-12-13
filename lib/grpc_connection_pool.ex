defmodule GrpcConnectionPool do
  @moduledoc """
  A flexible, high-performance gRPC connection pooling library for Elixir.

  This library provides lock-free connection pooling for gRPC clients with
  pluggable selection strategies, scoped in-flight stream tracking, graceful
  draining, multi-adapter support (Gun & Mint), exponential backoff with
  jitter, and rich telemetry.

  ## Features

  - **Zero GenServer.call hot path**: Direct ETS (`:ets.lookup_element/4`) or
    zero-copy `:persistent_term` channel reads
  - **Pluggable strategies**: `:round_robin`, `:sharded_round_robin`, `:random`,
    `:power_of_two`, `:least_in_flight`, `:peak_ewma`, `:scheduler_affinity`,
    `:consistent_hash`, or custom `GrpcConnectionPool.Strategy` modules
  - **Scoped execution (`with_channel/2,3`)**: Lock-free in-flight tracking,
    `max_streams` admission control, passive circuit breaking, and automatic
    transport retries
  - **Graceful draining**: `drain/1,2` and `GrpcConnectionPool.Drainer` for
    zero-drop rolling deployments in OTP supervision trees
  - **Multi-adapter**: Works with both `GRPC.Client.Adapters.Gun` and
    `GRPC.Client.Adapters.Mint` (including `GOAWAY` draining)
  - **Proactive rotation & elastic scaling**: `max_connection_age` make-before-break
    rotation and optional utilization-based autoscaling
  - **Rich telemetry**: Comprehensive pool and channel observability events

  ## Quick Start

  ### 1. Add to dependencies

      def deps do
        [
          {:grpc_connection_pool, "~> 0.6"},
          {:grpc, "~> 1.1"},
          {:gun, "~> 2.7"}
        ]
      end

  ### 2. Start a pool (with optional graceful drainer)

      {:ok, config} = GrpcConnectionPool.Config.production(
        host: "api.example.com",
        port: 443,
        pool_name: MyApp.GrpcPool,
        pool_size: 10
      )

      children = [
        {GrpcConnectionPool, config},
        # Placed AFTER the pool so OTP drains in-flight RPCs BEFORE stopping the pool:
        {GrpcConnectionPool.Drainer, pool: MyApp.GrpcPool, timeout: 15_000}
      ]

      Supervisor.start_link(children, strategy: :one_for_one)

  ### 3. Execute RPCs

      # Scoped (tracks in-flight streams, supports max_streams, draining, retry):
      GrpcConnectionPool.with_channel(MyApp.GrpcPool, fn channel ->
        MyService.Stub.list(channel, %MyService.ListRequest{})
      end)

      # Direct (checkout-free):
      case GrpcConnectionPool.get_channel(MyApp.GrpcPool) do
        {:ok, channel} ->
          MyService.Stub.list(channel, %MyService.ListRequest{})
        {:error, reason} ->
          {:error, reason}
      end
  """

  alias GrpcConnectionPool.Pool

  @doc """
  Starts a connection pool with the given configuration.
  """
  defdelegate start_link(config, opts \\ []), to: Pool

  @doc """
  Returns a child specification for supervision trees.
  """
  defdelegate child_spec(config), to: Pool

  @doc """
  Gets a gRPC channel directly from the pool without checkout/checkin.

  Supports optional `:key` option for Jump Consistent Hash routing.
  """
  defdelegate get_channel(pool_name \\ Pool, opts \\ []), to: Pool

  @doc """
  Executes `fun` with a channel from the default pool while tracking live
  in-flight streams lock-free.
  """
  defdelegate with_channel(fun), to: Pool

  @doc """
  Executes `fun` with a channel from `pool_name` (or default pool with `opts`).
  """
  defdelegate with_channel(pool_name_or_opts, fun), to: Pool

  @doc """
  Executes `fun` with a channel from `pool_name` with options (`:key`, `:retry`).
  """
  defdelegate with_channel(pool_name, opts, fun), to: Pool

  @doc """
  Gracefully drains a connection pool before shutdown.

  Stops accepting new checkouts (`{:error, :draining}`) and waits for active
  `with_channel/2,3` RPCs to complete up to `:timeout` ms.

  See `GrpcConnectionPool.Drainer` for wiring graceful draining directly into
  your application's supervision tree.
  """
  defdelegate drain(pool_name \\ Pool, opts \\ []), to: Pool

  @doc """
  Gets pool status and statistics.
  """
  defdelegate status(pool_name \\ Pool), to: Pool

  @doc """
  Stops a connection pool.
  """
  defdelegate stop(pool_name \\ Pool), to: Pool

  @doc """
  Dynamically add workers to the pool.
  """
  defdelegate scale_up(pool_name \\ Pool, count), to: Pool

  @doc """
  Dynamically remove workers from the pool.
  """
  defdelegate scale_down(pool_name \\ Pool, count), to: Pool

  @doc """
  Resize pool to exact size.
  """
  defdelegate resize(pool_name \\ Pool, target_size), to: Pool

  @doc """
  Blocks until at least one channel is connected or timeout is reached.
  """
  defdelegate await_ready(pool_name \\ Pool, timeout \\ 10_000), to: Pool
end
