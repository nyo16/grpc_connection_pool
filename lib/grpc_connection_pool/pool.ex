defmodule GrpcConnectionPool.Pool do
  @moduledoc """
  High-performance gRPC connection pool with pluggable selection strategies,
  lock-free in-flight tracking, graceful draining, and optional autoscaling.

  ## Architecture

  ```
  Pool.Supervisor (rest_for_one)
  ├── Registry (health tracking)
  ├── PoolState (GenServer — owns ETS, atomics, persistent_term, waiters)
  ├── DynamicSupervisor (manages Workers)
  ├── PoolCoordinator (GenServer — initial workers, scaling, draining, autoscaling)
  └── TelemetryReporter (GenServer — periodic status)
  ```

  ## Hot Path

  Both `get_channel/1,2` and `with_channel/1,2,3` do **zero GenServer calls**:

  - **ETS backend (default):** `:persistent_term.get` → `:atomics.get(channel_count)`
    → `Strategy.select` → `:ets.lookup_element(tid, index, 2, :not_found)`
  - **`:persistent_term` backend:** `:persistent_term.get` → `tuple_size(channels)`
    → `Strategy.select` → `elem(channels, index)` (zero-copy!)
  """

  use Supervisor

  alias GrpcConnectionPool.{Config, PoolCoordinator, PoolState, Strategy}
  alias GrpcConnectionPool.Strategy.ConsistentHash

  @default_pool_name __MODULE__
  # gRPC status codes treated as transport/channel errors for retry & circuit breaking.
  @grpc_deadline_exceeded 4
  @grpc_unavailable 14
  @pressure_throttle_ms 500

  @typedoc """
  A connected gRPC channel, as handed to a generated stub.

  Aliased here because grpc 1.0.3 dropped `@type t` from `GRPC.Channel`, leaving the
  bare struct with no named type to reference.
  """
  @type channel :: %GRPC.Channel{}

  # Child specification for supervision trees

  @doc """
  Returns the child specification for supervision trees.
  """
  def child_spec(config_or_opts) when is_list(config_or_opts) do
    case Config.new(config_or_opts) do
      {:ok, config} ->
        pool_name = get_pool_name(config, config_or_opts)

        %{
          id: pool_name,
          start: {__MODULE__, :start_link, [config, [name: pool_name]]},
          type: :supervisor
        }

      {:error, reason} ->
        raise ArgumentError, "Invalid pool configuration: #{reason}"
    end
  end

  def child_spec(%Config{} = config) do
    pool_name = config.pool.name || @default_pool_name

    %{
      id: pool_name,
      start: {__MODULE__, :start_link, [config, [name: pool_name]]},
      type: :supervisor
    }
  end

  @doc """
  Starts a new connection pool.

  ## Options
  - `:name` — Pool name (overrides config name)
  """
  @spec start_link(Config.t() | keyword(), keyword()) :: Supervisor.on_start()
  def start_link(config_or_opts, opts \\ [])

  def start_link(%Config{} = config, opts) do
    pool_name = opts[:name] || config.pool.name || @default_pool_name
    Supervisor.start_link(__MODULE__, {config, pool_name}, name: :"#{pool_name}.Supervisor")
  end

  def start_link(config_opts, opts) when is_list(config_opts) do
    case Config.new(config_opts) do
      {:ok, config} ->
        pool_name = opts[:name] || get_pool_name(config, config_opts)
        Supervisor.start_link(__MODULE__, {config, pool_name}, name: :"#{pool_name}.Supervisor")

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Gets a gRPC channel from the pool.

  Zero GenServer calls — reads directly from ETS (via `:ets.lookup_element/4`
  with credentials stripped) or zero-copy `:persistent_term`.

  ## Options

  - `:key` — Optional partition key for Jump Consistent Hash routing.

  ## Returns

  - `{:ok, channel}` — Successfully retrieved a connected channel
  - `{:error, :not_connected}` — No healthy connections available
  - `{:error, :draining}` — Pool is draining for shutdown
  """
  @spec get_channel(atom(), keyword()) ::
          {:ok, channel()} | {:error, :not_connected | :draining}
  def get_channel(pool_name \\ @default_pool_name, opts \\ []) do
    hot = :persistent_term.get({__MODULE__, pool_name, :hot})
    meta = elem(hot, 2)

    if :atomics.get(meta, 2) == 1 do
      {:error, :draining}
    else
      do_get_channel(pool_name, hot, opts, 2)
    end
  rescue
    ArgumentError -> {:error, :not_connected}
  end

  @doc """
  Executes `fun` with a channel from the pool while tracking live in-flight
  streams lock-free in `:atomics`.

  Enables:
  - True concurrent load tracking for `:least_in_flight` and `:peak_ewma`
  - Per-channel `max_streams` admission control
  - Passive outlier circuit breaking (`pool.circuit_breaker`)
  - Exact graceful draining via `drain/2` and `GrpcConnectionPool.Drainer`
  - Optional automatic transport-error retry (`retry: true` or `retry: 2`)

  ## Examples

      GrpcConnectionPool.Pool.with_channel(MyApp.GrpcPool, fn channel ->
        MyService.Stub.get_user(channel, request)
      end)

      GrpcConnectionPool.Pool.with_channel(
        MyApp.GrpcPool,
        [key: user_id, retry: true],
        fn channel -> MyService.Stub.get_user(channel, request) end
      )
  """
  @spec with_channel((channel() -> result)) ::
          result | {:error, :not_connected | :draining | :max_streams_reached}
        when result: term()
  def with_channel(fun) when is_function(fun, 1) do
    with_channel(@default_pool_name, [], fun)
  end

  @spec with_channel(atom() | keyword(), (channel() -> result)) ::
          result | {:error, :not_connected | :draining | :max_streams_reached}
        when result: term()
  def with_channel(pool_name, fun) when is_atom(pool_name) and is_function(fun, 1) do
    with_channel(pool_name, [], fun)
  end

  def with_channel(opts, fun) when is_list(opts) and is_function(fun, 1) do
    with_channel(@default_pool_name, opts, fun)
  end

  @spec with_channel(atom(), keyword(), (channel() -> result)) ::
          result | {:error, :not_connected | :draining | :max_streams_reached}
        when result: term()
  def with_channel(pool_name, opts, fun)
      when is_atom(pool_name) and is_list(opts) and is_function(fun, 1) do
    hot = :persistent_term.get({__MODULE__, pool_name, :hot})
    meta = elem(hot, 2)

    if :atomics.get(meta, 2) == 1 do
      {:error, :draining}
    else
      retries = normalize_retries(Keyword.get(opts, :retry, false))
      execute_with_channel(pool_name, hot, opts, fun, retries, nil)
    end
  rescue
    ArgumentError -> {:error, :not_connected}
  end

  @doc """
  Gracefully drains the pool before shutdown.

  1. Marks the pool as draining so new `get_channel/1,2` and `with_channel/2,3`
     calls immediately return `{:error, :draining}`.
  2. Waits until all active `with_channel/2,3` RPCs finish, or until `:timeout`
     ms elapse (default: `config.pool.drain_timeout`, 30_000ms).

  ## Options

  - `:timeout` — Max wait in ms for in-flight RPCs to finish (default: pool's `:drain_timeout`)
  - `:disconnect` — If `true`, terminates workers after drain completes (default: `false`)

  ## Returns

  - `:ok` — All in-flight calls drained cleanly
  - `{:error, {:timeout, remaining}}` — Timed out with `remaining` in-flight calls
  - `{:error, :pool_not_found}` — Pool is not running
  """
  @spec drain(atom(), keyword()) ::
          :ok | {:error, {:timeout, non_neg_integer()}} | {:error, :pool_not_found}
  def drain(pool_name \\ @default_pool_name, opts \\ []) do
    PoolCoordinator.drain(pool_name, opts)
  end

  @doc """
  Gets all worker PIDs currently registered as connected in the pool.
  """
  @spec get_all_pids(atom()) :: [pid()]
  def get_all_pids(pool_name \\ @default_pool_name) do
    registry_name = registry_name(pool_name)

    registry_name
    |> Registry.lookup(:channels)
    |> Enum.map(fn {pid, _} -> pid end)
  end

  @doc """
  Gets pool status and statistics.
  """
  @spec status(atom()) :: map()
  def status(pool_name \\ @default_pool_name) do
    case PoolState.fetch_hot(pool_name) do
      {:ok, hot} ->
        ets_tid = elem(hot, 1)
        meta = elem(hot, 2)
        channel_count = :atomics.get(meta, 1)
        draining? = :atomics.get(meta, 2) == 1
        expected_size = :ets.lookup_element(ets_tid, :pool_size, 2, 0)
        in_flight = PoolState.total_in_flight(pool_name)

        pool_status =
          cond do
            draining? -> :draining
            channel_count == 0 -> :down
            channel_count < expected_size -> :degraded
            true -> :healthy
          end

        %{
          pool_name: pool_name,
          expected_size: expected_size,
          current_size: channel_count,
          in_flight: in_flight,
          status: pool_status
        }

      :error ->
        %{error: :pool_not_found}
    end
  rescue
    _ -> %{error: :pool_not_found}
  end

  @doc """
  Stops a connection pool.
  """
  @spec stop(atom()) :: :ok
  def stop(pool_name \\ @default_pool_name) do
    supervisor_name = :"#{pool_name}.Supervisor"

    try do
      case Process.whereis(supervisor_name) do
        nil ->
          :ok

        pid ->
          ref = Process.monitor(pid)
          Supervisor.stop(supervisor_name, :normal, 5_000)

          receive do
            {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
          after
            5_000 -> :ok
          end
      end
    catch
      :exit, {:noproc, _} -> :ok
      :exit, {:normal, _} -> :ok
      :exit, {:shutdown, _} -> :ok
    end

    :ok
  end

  @doc """
  Dynamically add workers to the pool.
  """
  @spec scale_up(atom(), pos_integer()) :: {:ok, non_neg_integer()} | {:error, term()}
  def scale_up(pool_name \\ @default_pool_name, count) when is_integer(count) and count > 0 do
    PoolCoordinator.scale_up(pool_name, count)
  end

  @doc """
  Dynamically remove workers from the pool.
  """
  @spec scale_down(atom(), pos_integer()) :: {:ok, non_neg_integer()} | {:error, term()}
  def scale_down(pool_name \\ @default_pool_name, count) when is_integer(count) and count > 0 do
    PoolCoordinator.scale_down(pool_name, count)
  end

  @doc """
  Resize pool to exact size.
  """
  @spec resize(atom(), pos_integer()) :: {:ok, non_neg_integer()} | {:error, term()}
  def resize(pool_name \\ @default_pool_name, target_size)
      when is_integer(target_size) and target_size > 0 do
    PoolCoordinator.resize(pool_name, target_size)
  end

  @doc """
  Blocks until at least one channel is connected or timeout is reached.

  Uses instant waiter notification in `PoolState` (no polling loop).
  """
  @spec await_ready(atom(), pos_integer()) :: :ok | {:error, :timeout}
  def await_ready(pool_name \\ @default_pool_name, timeout \\ 10_000) do
    PoolState.await_ready(pool_name, timeout)
  end

  # Supervisor callbacks

  @impl Supervisor
  def init({config, pool_name}) do
    pool_size = config.pool.size
    telemetry_interval = config.pool.telemetry_interval
    registry_name = registry_name(pool_name)
    dyn_sup_name = :"#{pool_name}.DynamicSupervisor"

    # :rest_for_one ordering ensures:
    # - Startup: Registry -> PoolState -> DynamicSupervisor -> PoolCoordinator -> TelemetryReporter
    # - Shutdown (reverse): Workers stop & unregister while PoolState + Registry are still alive,
    #   then PoolState cleans up :persistent_term.
    # - Crash recovery: If PoolState crashes, DynamicSupervisor & PoolCoordinator restart cleanly
    #   and workers re-register into the fresh ETS table.
    children = [
      {Registry, name: registry_name, keys: :duplicate},
      {PoolState, pool_name: pool_name, config: config},
      {DynamicSupervisor, name: dyn_sup_name, strategy: :one_for_one},
      {PoolCoordinator,
       pool_name: pool_name,
       config: config,
       registry_name: registry_name,
       dyn_sup_name: dyn_sup_name},
      {GrpcConnectionPool.Pool.TelemetryReporter,
       pool_name: pool_name, interval: telemetry_interval}
    ]

    {host, port, _opts} = Config.get_endpoint(config)

    :telemetry.execute(
      [:grpc_connection_pool, :pool, :init],
      %{pool_size: pool_size},
      %{pool_name: pool_name, endpoint: "#{host}:#{port}"}
    )

    Supervisor.init(children, strategy: :rest_for_one)
  end

  @doc false
  def registry_name(pool_name) do
    :"#{pool_name}.Registry"
  end

  @doc false
  def ets_table_name(pool_name) do
    :"#{pool_name}.ETS"
  end

  # Private hot-path helpers

  defp do_get_channel(_pool_name, _hot, _opts, 0), do: {:error, :not_connected}

  defp do_get_channel(pool_name, hot, opts, attempts) do
    case elem(hot, 0) do
      :persistent_term -> get_channel_persistent_term(pool_name, hot, opts)
      :ets -> get_channel_ets(pool_name, hot, opts, attempts)
    end
  end

  defp get_channel_persistent_term(pool_name, hot, opts) do
    channels = :persistent_term.get({__MODULE__, pool_name, :channels})
    count = tuple_size(channels)

    if count == 0 do
      {:error, :not_connected}
    else
      index = pick_healthy_slot(hot, count, opts, nil)
      maybe_emit_get_channel(pool_name, count, elem(hot, 11))
      {:ok, elem(channels, index)}
    end
  end

  defp get_channel_ets(pool_name, hot, opts, attempts) do
    count = :atomics.get(elem(hot, 2), 1)

    if count == 0 do
      {:error, :not_connected}
    else
      index = pick_healthy_slot(hot, count, opts, nil)
      lookup_channel_ets(pool_name, hot, opts, index, count, attempts)
    end
  end

  defp lookup_channel_ets(pool_name, hot, opts, index, count, attempts) do
    case :ets.lookup_element(elem(hot, 1), index, 2, :not_found) do
      :not_found ->
        do_get_channel(pool_name, hot, opts, attempts - 1)

      channel ->
        maybe_emit_get_channel(pool_name, count, elem(hot, 11))
        {:ok, channel}
    end
  end

  defp execute_with_channel(pool_name, hot, opts, fun, retries_left, excluded_slot) do
    case acquire_slot_and_channel(pool_name, hot, opts, excluded_slot) do
      {:ok, slot, channel, count} ->
        sample_rate = elem(hot, 11)
        maybe_emit_get_channel(pool_name, count, sample_rate)

        t0 = System.monotonic_time(:microsecond)

        result =
          try do
            fun.(channel)
          after
            elapsed_us = max(System.monotonic_time(:microsecond) - t0, 1)
            release_slot(hot, slot, elapsed_us)
          end

        record_circuit_breaker(pool_name, hot, slot, result)

        if retries_left > 0 and retryable_error?(result) and count > 1 do
          execute_with_channel(pool_name, hot, opts, fun, retries_left - 1, slot)
        else
          result
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp acquire_slot_and_channel(pool_name, hot, opts, excluded_slot) do
    case elem(hot, 0) do
      :persistent_term -> acquire_persistent_term(pool_name, hot, opts, excluded_slot)
      :ets -> acquire_ets(hot, opts, excluded_slot, 2)
    end
  end

  defp acquire_persistent_term(pool_name, hot, opts, excluded_slot) do
    channels = :persistent_term.get({__MODULE__, pool_name, :channels})
    count = tuple_size(channels)

    if count == 0 do
      {:error, :not_connected}
    else
      with {:ok, slot} <- claim_stream_slot(hot, count, opts, excluded_slot) do
        {:ok, slot, elem(channels, slot), count}
      end
    end
  end

  defp acquire_ets(_hot, _opts, _excluded_slot, 0), do: {:error, :not_connected}

  defp acquire_ets(hot, opts, excluded_slot, attempts) do
    count = :atomics.get(elem(hot, 2), 1)

    if count == 0 do
      {:error, :not_connected}
    else
      with {:ok, slot} <- claim_stream_slot(hot, count, opts, excluded_slot) do
        fetch_claimed_ets(hot, opts, slot, count, attempts)
      end
    end
  end

  defp fetch_claimed_ets(hot, opts, slot, count, attempts) do
    case :ets.lookup_element(elem(hot, 1), slot, 2, :not_found) do
      :not_found ->
        decrement_in_flight(hot, slot)
        acquire_ets(hot, opts, nil, attempts - 1)

      channel ->
        {:ok, slot, channel, count}
    end
  end

  defp claim_stream_slot(hot, count, opts, excluded_slot) do
    in_flight = elem(hot, 3)
    max_streams = elem(hot, 12)
    max_slots = elem(hot, 13)
    first_slot = pick_healthy_slot(hot, count, opts, excluded_slot)

    case max_streams do
      nil ->
        if first_slot < max_slots do
          :atomics.add(in_flight, Strategy.padded_index(first_slot), 1)
        end

        {:ok, first_slot}

      limit ->
        probes = min(count, 4)
        try_claim_under_limit(hot, first_slot, count, limit, probes, excluded_slot)
    end
  end

  defp try_claim_under_limit(hot, _slot, _count, _limit, 0, _excluded) do
    maybe_signal_pressure(hot)
    {:error, :max_streams_reached}
  end

  defp try_claim_under_limit(hot, slot, count, limit, probes_left, excluded) do
    if slot >= elem(hot, 13) do
      {:ok, slot}
    else
      claim_or_advance(hot, slot, count, limit, probes_left, excluded)
    end
  end

  defp claim_or_advance(hot, slot, count, limit, probes_left, excluded) do
    in_flight = elem(hot, 3)
    pos = Strategy.padded_index(slot)

    if :atomics.add_get(in_flight, pos, 1) <= limit do
      {:ok, slot}
    else
      :atomics.sub(in_flight, pos, 1)
      next_slot = advance_slot(slot, count, excluded)
      try_claim_under_limit(hot, next_slot, count, limit, probes_left - 1, excluded)
    end
  end

  defp advance_slot(slot, count, excluded) do
    next_slot = rem(slot + 1, count)
    if next_slot == excluded and count > 1, do: rem(next_slot + 1, count), else: next_slot
  end

  defp release_slot(hot, slot, elapsed_us) do
    max_slots = elem(hot, 13)

    if slot < max_slots do
      in_flight = elem(hot, 3)
      latency = elem(hot, 4)
      pos = Strategy.padded_index(slot)

      :atomics.sub(in_flight, pos, 1)

      # Lock-free EWMA update (alpha = 1/8).
      old = :atomics.get(latency, pos)
      ewma = if old == 0, do: elapsed_us, else: div(old * 7 + elapsed_us, 8)
      :atomics.put(latency, pos, ewma)
    end

    :ok
  end

  defp decrement_in_flight(hot, slot) do
    max_slots = elem(hot, 13)

    if slot < max_slots do
      :atomics.sub(elem(hot, 3), Strategy.padded_index(slot), 1)
    end

    :ok
  end

  defp pick_healthy_slot(_hot, 1, _opts, _excluded), do: 0

  defp pick_healthy_slot(hot, count, opts, excluded) do
    candidate = select_raw_slot(hot, count, opts)

    candidate =
      if candidate == excluded do
        rem(candidate + 1, count)
      else
        candidate
      end

    # Fast check: if circuit breaker is disabled and slot is not draining, return immediately.
    if slot_usable?(hot, candidate) do
      candidate
    else
      probe_healthy_slot(hot, rem(candidate + 1, count), count, min(count - 1, 4), candidate)
    end
  end

  defp probe_healthy_slot(_hot, _idx, _count, 0, fallback), do: fallback

  defp probe_healthy_slot(hot, idx, count, remaining, fallback) do
    if slot_usable?(hot, idx) do
      idx
    else
      probe_healthy_slot(hot, rem(idx + 1, count), count, remaining - 1, fallback)
    end
  end

  defp slot_usable?(hot, slot) do
    if slot >= elem(hot, 13) do
      true
    else
      pos = Strategy.padded_index(slot)
      :atomics.get(elem(hot, 7), pos) == 0 and circuit_closed?(hot, pos)
    end
  end

  defp circuit_closed?(hot, _pos) when elem(hot, 14) == nil, do: true

  defp circuit_closed?(hot, pos) do
    open_until = :atomics.get(elem(hot, 6), pos)
    open_until == 0 or uptime_ms() >= open_until
  end

  defp select_raw_slot(hot, count, opts) do
    case Keyword.get(opts, :key) do
      nil ->
        strategy_mod = elem(hot, 8)
        strategy_state = elem(hot, 9)
        has_ctx? = elem(hot, 10)
        ets_tid = elem(hot, 1)

        if has_ctx? do
          ctx = %{
            ets_table: ets_tid,
            in_flight: elem(hot, 3),
            latency: elem(hot, 4),
            max_slots: elem(hot, 13),
            key: nil
          }

          {:ok, idx} = strategy_mod.select_with_context(strategy_state, count, ctx)
          idx
        else
          {:ok, idx} = strategy_mod.select(strategy_state, count, ets_tid)
          idx
        end

      key ->
        ConsistentHash.jump_hash(key, count)
    end
  end

  defp record_circuit_breaker(_pool_name, hot, _slot, _result) when elem(hot, 14) == nil, do: :ok

  defp record_circuit_breaker(pool_name, hot, slot, result) do
    if slot < elem(hot, 13) do
      pos = Strategy.padded_index(slot)

      if transport_error?(result) do
        record_cb_failure(pool_name, hot, slot, pos)
      else
        reset_cb_slot(hot, pos)
      end
    end

    :ok
  end

  defp record_cb_failure(pool_name, hot, slot, pos) do
    cb_errors = elem(hot, 5)
    cb_open_until = elem(hot, 6)
    %{error_threshold: threshold, cooldown_ms: cooldown_ms} = elem(hot, 14)

    if :atomics.add_get(cb_errors, pos, 1) >= threshold do
      :atomics.put(cb_open_until, pos, uptime_ms() + cooldown_ms)
      :atomics.put(cb_errors, pos, 0)

      :telemetry.execute(
        [:grpc_connection_pool, :channel, :circuit_open],
        %{cooldown_ms: cooldown_ms},
        %{pool_name: pool_name, slot: slot}
      )
    end
  end

  defp reset_cb_slot(hot, pos) do
    cb_errors = elem(hot, 5)
    cb_open_until = elem(hot, 6)
    if :atomics.get(cb_errors, pos) > 0, do: :atomics.put(cb_errors, pos, 0)
    if :atomics.get(cb_open_until, pos) > 0, do: :atomics.put(cb_open_until, pos, 0)
  end

  defp transport_error?({:error, %GRPC.RPCError{status: status}})
       when status in [@grpc_deadline_exceeded, @grpc_unavailable],
       do: true

  defp transport_error?({:error, :unavailable}), do: true
  defp transport_error?(_), do: false

  defp retryable_error?({:error, %GRPC.RPCError{status: @grpc_unavailable}}), do: true
  defp retryable_error?({:error, :unavailable}), do: true
  defp retryable_error?(_), do: false

  defp normalize_retries(true), do: 1
  defp normalize_retries(n) when is_integer(n) and n > 0, do: n
  defp normalize_retries(_), do: 0

  defp maybe_signal_pressure(hot) when elem(hot, 15) == false, do: :ok

  defp maybe_signal_pressure(hot) do
    meta = elem(hot, 2)
    now = uptime_ms()
    last = :atomics.get(meta, 3)

    if now - last >= @pressure_throttle_ms and
         :atomics.compare_exchange(meta, 3, last, now) == :ok do
      send_pressure(elem(hot, 16))
    end

    :ok
  end

  defp send_pressure(coord_name) do
    if pid = Process.whereis(coord_name), do: send(pid, :pressure)
  end

  # Strictly positive monotonic milliseconds since VM boot (>= 1), safe to store
  # in unsigned `:atomics` where `0` serves as the "unset" sentinel.
  defp uptime_ms do
    System.convert_time_unit(
      System.monotonic_time() - :erlang.system_info(:start_time),
      :native,
      :millisecond
    ) + 1
  end

  defp get_pool_name(config, opts) do
    opts[:name] ||
      Keyword.get(opts, :pool, [])[:name] ||
      config.pool.name ||
      @default_pool_name
  end

  # Per-call telemetry, gated by the configured sample rate so the metadata
  # map isn't allocated when sampled out. 0 = off, 1 = every call, N = ~1-in-N.
  defp emit_get_channel_telemetry(pool_name, count) do
    :telemetry.execute(
      [:grpc_connection_pool, :pool, :get_channel],
      %{},
      %{pool_name: pool_name, available_channels: count}
    )
  end

  defp maybe_emit_get_channel(_pool_name, _count, 0), do: :ok

  defp maybe_emit_get_channel(pool_name, count, 1),
    do: emit_get_channel_telemetry(pool_name, count)

  defp maybe_emit_get_channel(pool_name, count, rate) do
    if :rand.uniform(rate) == 1, do: emit_get_channel_telemetry(pool_name, count), else: :ok
  end
end

defmodule GrpcConnectionPool.Pool.TelemetryReporter do
  @moduledoc false
  use GenServer
  require Logger

  alias GrpcConnectionPool.PoolState

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @impl GenServer
  def init(opts) do
    pool_name = Keyword.fetch!(opts, :pool_name)
    interval = Keyword.fetch!(opts, :interval)

    schedule(interval)

    {:ok, %{pool_name: pool_name, interval: interval}}
  end

  @impl GenServer
  def handle_info(:report, state) do
    case PoolState.fetch_hot(state.pool_name) do
      {:ok, hot} ->
        ets_tid = elem(hot, 1)
        meta = elem(hot, 2)
        current_size = :atomics.get(meta, 1)
        expected_size = :ets.lookup_element(ets_tid, :pool_size, 2, 0)
        in_flight = PoolState.total_in_flight(state.pool_name)

        :telemetry.execute(
          [:grpc_connection_pool, :pool, :status],
          %{
            expected_size: expected_size,
            current_size: current_size,
            in_flight: in_flight
          },
          %{pool_name: state.pool_name}
        )

      :error ->
        :ok
    end

    schedule(state.interval)
    {:noreply, state}
  rescue
    e ->
      Logger.warning(
        "TelemetryReporter status tick failed for pool #{inspect(state.pool_name)}: #{inspect(e)}"
      )

      schedule(state.interval)
      {:noreply, state}
  end

  defp schedule(interval) do
    Process.send_after(self(), :report, interval)
  end
end
