defmodule GrpcConnectionPool.Worker do
  @moduledoc """
  GenServer-based gRPC connection worker with automatic reconnection,
  multi-adapter support (Gun & Mint), and proactive connection rotation.

  Each worker owns a single transport connection opened directly via the
  configured `GRPC.Client.Adapter` (`GRPC.Client.Adapters.Gun` or
  `GRPC.Client.Adapters.Mint`), avoiding redundant per-worker
  `GRPC.Client.Connection` orchestrators and ETS tables.

  ## Features

  - Traps exits (`Process.flag(:trap_exit, true)`) so supervisor shutdown and
    `Pool.scale_down/2` always run `terminate/2`, unregistering the slot and
    closing the underlying socket cleanly.
  - Monitors the adapter's `conn_pid` directly (no `:sys.get_state/2` probing).
  - Exponential backoff with jitter and flap-window detection.
  - Optional make-before-break `max_connection_age` rotation and Mint `GOAWAY`
    drain handling.
  - Optional periodic health checks (process liveness or gRPC Health Checking
    Protocol `grpc.health.v1.Health/Check`).
  """

  use GenServer
  require Logger

  alias GRPC.Health.V1.{Health, HealthCheckRequest}
  alias GrpcConnectionPool.{Backoff, Config, PoolState}

  @retire_poll_ms 50
  @default_retire_grace_ms 5_000

  defmodule State do
    @moduledoc false
    defstruct [
      :channel,
      :config,
      :ping_timer,
      :rotate_timer,
      :last_ping,
      :backoff_state,
      :registry_name,
      :pool_name,
      :worker_index,
      :connection_start,
      :connected_at_ms,
      :reconnect_attempt,
      :slot_index,
      :conn_monitor_ref,
      :conn_pid,
      registered_in_registry?: false,
      retiring_channels: []
    ]
  end

  # Public API

  @doc """
  Starts a connection worker.

  Options:
  - `:config` — `GrpcConnectionPool.Config` struct (required)
  - `:registry_name` — Registry name for self-registration (required)
  - `:pool_name` — Pool name for slot registration and telemetry (required)
  - `:worker_index` — Optional worker index for multi-endpoint distribution (default: `0`)
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc """
  Gets the current connection status.
  """
  @spec status(pid()) :: :connected | :disconnected
  def status(worker) do
    GenServer.call(worker, :status)
  end

  # GenServer callbacks

  @impl GenServer
  def init(opts) do
    # Required so supervisor shutdown (Pool.stop / Pool.scale_down) executes
    # terminate/2 to unregister ETS slots and disconnect sockets cleanly.
    Process.flag(:trap_exit, true)

    config = Keyword.fetch!(opts, :config)
    registry_name = Keyword.fetch!(opts, :registry_name)
    pool_name = Keyword.fetch!(opts, :pool_name)
    worker_index = Keyword.get(opts, :worker_index, 0)

    backoff_state =
      Backoff.new(
        min: config.connection.backoff_min,
        max: config.connection.backoff_max
      )

    send(self(), :connect)

    state = %State{
      channel: nil,
      config: config,
      ping_timer: nil,
      rotate_timer: nil,
      last_ping: nil,
      backoff_state: backoff_state,
      registry_name: registry_name,
      pool_name: pool_name,
      worker_index: worker_index,
      connection_start: nil,
      connected_at_ms: nil,
      reconnect_attempt: 0,
      slot_index: nil,
      conn_monitor_ref: nil,
      conn_pid: nil,
      registered_in_registry?: false,
      retiring_channels: []
    }

    {:ok, state}
  end

  @impl GenServer
  def handle_call(:status, _from, %State{channel: nil} = state) do
    {:reply, :disconnected, state}
  end

  def handle_call(:status, _from, state) do
    {:reply, :connected, state}
  end

  @impl GenServer
  def handle_info(:connect, %State{} = state) do
    start_time = System.monotonic_time()

    case create_connection(state.config, state.worker_index) do
      {:ok, channel} ->
        now = System.monotonic_time()
        now_ms = System.monotonic_time(:millisecond)

        Logger.debug("gRPC connection established for pool #{inspect(state.pool_name)}")

        {conn_pid, conn_monitor_ref} = monitor_connection(channel)
        registered_in_registry? = ensure_registry_registered(state)
        slot = register_with_pool_state(state.pool_name, channel)

        if is_nil(slot) do
          Process.send_after(self(), :retry_register, 100)
        end

        :telemetry.execute(
          [:grpc_connection_pool, :channel, :connected],
          %{duration: now - start_time},
          %{pool_name: state.pool_name}
        )

        # Keep existing backoff/attempt intact until the connection survives
        # flap_window; handle_disconnect/2 checks uptime before resetting.
        ping_timer = schedule_ping(state.config)
        rotate_timer = schedule_rotation(state.config)

        {:noreply,
         %State{
           state
           | channel: channel,
             ping_timer: ping_timer,
             rotate_timer: rotate_timer,
             connection_start: now,
             connected_at_ms: now_ms,
             slot_index: slot,
             conn_monitor_ref: conn_monitor_ref,
             conn_pid: conn_pid,
             registered_in_registry?: registered_in_registry?
         }}

      {:error, reason} ->
        now = System.monotonic_time()

        unless state.config.connection.suppress_connection_errors do
          Logger.error(
            "Failed to create gRPC connection for pool #{inspect(state.pool_name)}: #{inspect(reason)}"
          )
        end

        :telemetry.execute(
          [:grpc_connection_pool, :channel, :connection_failed],
          %{duration: now - start_time},
          %{pool_name: state.pool_name, error: reason}
        )

        schedule_or_stop_on_failure(state, reason)
    end
  end

  def handle_info(:retry_register, %State{channel: nil} = state) do
    {:noreply, state}
  end

  def handle_info(:retry_register, %State{slot_index: nil, channel: channel} = state) do
    case register_with_pool_state(state.pool_name, channel) do
      nil ->
        Process.send_after(self(), :retry_register, 200)
        {:noreply, state}

      slot ->
        {:noreply, %State{state | slot_index: slot}}
    end
  end

  def handle_info(:retry_register, state) do
    {:noreply, state}
  end

  # Periodic health check / ping
  def handle_info(:ping, %State{channel: nil} = state) do
    {:noreply, state}
  end

  def handle_info(:ping, %State{channel: channel} = state) do
    start_time = System.monotonic_time()
    result = check_health(channel, state.config)

    :telemetry.execute(
      [:grpc_connection_pool, :channel, :ping],
      %{duration: System.monotonic_time() - start_time},
      %{pool_name: state.pool_name, result: result}
    )

    case result do
      :ok ->
        timer = schedule_ping(state.config)

        {:noreply,
         %State{state | ping_timer: timer, last_ping: System.monotonic_time(:millisecond)}}

      :error ->
        Logger.warning("Ping failed for pool #{inspect(state.pool_name)}, triggering reconnect")
        handle_disconnect(state, :ping_failed)
    end
  end

  # Proactive make-before-break connection rotation (defeats L4/K8s HTTP/2 pinning)
  def handle_info(:rotate_connection, %State{channel: nil} = state) do
    {:noreply, %State{state | rotate_timer: nil}}
  end

  def handle_info(:rotate_connection, %State{} = state) do
    rotate_connection(state, :max_connection_age)
  end

  # Mint adapter GOAWAY drain notification — proactively open replacement channel.
  def handle_info({:elixir_grpc, :draining, pid}, %State{conn_pid: pid} = state) do
    Logger.debug("Received GOAWAY drain signal for pool #{inspect(state.pool_name)}, rotating")
    rotate_connection(state, :goaway)
  end

  def handle_info({:elixir_grpc, :draining, _other_pid}, state) do
    {:noreply, state}
  end

  # Mint adapter explicit connection_down notification.
  def handle_info({:elixir_grpc, :connection_down, pid}, %State{conn_pid: pid} = state) do
    flush_transport_signals(pid)
    emit_connection_down(state.pool_name, :connection_down, state.config)
    handle_disconnect(state, {:connection_down, :connection_down})
  end

  def handle_info({:elixir_grpc, :connection_down, _other_pid}, state) do
    {:noreply, state}
  end

  # Retiring an old rotated channel after grace period / drain.
  def handle_info({:retire_channel, old_channel, deadline}, %State{} = state) do
    in_flight = PoolState.worker_in_flight(state.pool_name, self())

    if in_flight == 0 or System.monotonic_time(:millisecond) >= deadline do
      disconnect_channel(old_channel)
      remaining = List.delete(state.retiring_channels, old_channel)
      {:noreply, %State{state | retiring_channels: remaining}}
    else
      Process.send_after(self(), {:retire_channel, old_channel, deadline}, @retire_poll_ms)
      {:noreply, state}
    end
  end

  # Active disconnect detection — monitored adapter ConnectionProcess died.
  def handle_info(
        {:DOWN, ref, :process, pid, reason},
        %State{conn_monitor_ref: ref} = state
      ) do
    flush_transport_signals(pid)
    emit_connection_down(state.pool_name, reason, state.config)
    handle_disconnect(state, {:connection_down, reason})
  end

  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state) do
    {:noreply, state}
  end

  # Linked transport exit (e.g. Mint.ConnectionProcess) when trapping exits.
  def handle_info({:EXIT, pid, reason}, %State{conn_pid: pid} = state) do
    flush_transport_signals(pid)
    emit_connection_down(state.pool_name, reason, state.config)
    handle_disconnect(state, {:connection_down, reason})
  end

  def handle_info({:EXIT, _pid, _reason}, state) do
    {:noreply, state}
  end

  @impl GenServer
  def terminate(_reason, state) do
    cancel_timer(state.ping_timer)
    cancel_timer(state.rotate_timer)
    demonitor_connection(state)
    remove_channel_from_ets(state)
    cleanup_connection(state)
    Enum.each(state.retiring_channels, &disconnect_channel/1)
    :ok
  end

  # Private functions

  defp create_connection(config, worker_index) do
    {adapter, base_channel, adapter_opts} = Config.build_channel_and_opts(config, worker_index)

    case adapter.connect(base_channel, adapter_opts) do
      {:ok, %GRPC.Channel{} = channel} -> {:ok, channel}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, e}
  catch
    :exit, reason -> {:error, reason}
  end

  defp rotate_connection(%State{channel: old_channel} = state, reason) do
    case create_connection(state.config, state.worker_index) do
      {:ok, new_channel} ->
        now = System.monotonic_time()
        now_ms = System.monotonic_time(:millisecond)

        demonitor_connection(state)
        {new_conn_pid, new_mon_ref} = monitor_connection(new_channel)
        slot = register_with_pool_state(state.pool_name, new_channel)

        # Schedule graceful retirement of the old connection so in-flight RPCs finish.
        retire_deadline = now_ms + @default_retire_grace_ms

        Process.send_after(
          self(),
          {:retire_channel, old_channel, retire_deadline},
          @retire_poll_ms
        )

        :telemetry.execute(
          [:grpc_connection_pool, :channel, :rotated],
          %{},
          %{pool_name: state.pool_name, reason: reason}
        )

        rotate_timer = schedule_rotation(state.config)

        {:noreply,
         %State{
           state
           | channel: new_channel,
             conn_pid: new_conn_pid,
             conn_monitor_ref: new_mon_ref,
             slot_index: slot || state.slot_index,
             connection_start: now,
             connected_at_ms: now_ms,
             rotate_timer: rotate_timer,
             retiring_channels: [old_channel | state.retiring_channels]
         }}

      {:error, connect_reason} ->
        Logger.warning(
          "Connection rotation (#{inspect(reason)}) failed for pool #{inspect(state.pool_name)}: #{inspect(connect_reason)}"
        )

        if reason == :goaway do
          # Server already asked to drain; tear down and let normal backoff reconnect.
          handle_disconnect(state, :goaway)
        else
          # Keep the existing healthy connection and retry rotation later.
          rotate_timer = schedule_rotation(state.config)
          {:noreply, %State{state | rotate_timer: rotate_timer}}
        end
    end
  end

  defp check_health(%GRPC.Channel{adapter_payload: %{conn_pid: conn_pid}} = channel, config)
       when is_pid(conn_pid) do
    if Process.alive?(conn_pid) do
      case Map.get(config.connection, :health_check_service) do
        nil ->
          :ok

        service when is_binary(service) ->
          run_grpc_health_check(channel, service)
      end
    else
      :error
    end
  end

  defp check_health(_channel, _config), do: :error

  defp run_grpc_health_check(channel, service) do
    if Code.ensure_loaded?(Health.Stub) do
      req = %HealthCheckRequest{service: service}

      case Health.Stub.check(channel, req, timeout: 2_000) do
        {:ok, %{status: :SERVING}} -> :ok
        _ -> :error
      end
    else
      :ok
    end
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  defp schedule_ping(config) do
    enabled? = Map.get(config.connection, :health_check, true) != false

    case {enabled?, config.connection.ping_interval} do
      {true, interval} when is_integer(interval) and interval > 0 ->
        Process.send_after(self(), :ping, interval)

      _ ->
        nil
    end
  end

  defp schedule_rotation(config) do
    case Map.get(config.connection, :max_connection_age) do
      age when is_integer(age) and age > 0 ->
        jitter_ratio = Map.get(config.connection, :max_connection_age_jitter, 0.2)
        jitter = (:rand.uniform() * 2.0 - 1.0) * jitter_ratio * age
        delay = max(round(age + jitter), 1)
        Process.send_after(self(), :rotate_connection, delay)

      _ ->
        nil
    end
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer)

  defp cleanup_connection(%State{channel: nil}), do: :ok

  defp cleanup_connection(%State{
         channel: channel,
         ping_timer: ping_timer,
         rotate_timer: rot_timer
       }) do
    cancel_timer(ping_timer)
    cancel_timer(rot_timer)
    disconnect_channel(channel)
  end

  defp disconnect_channel(%GRPC.Channel{adapter: adapter} = channel) when is_atom(adapter) do
    adapter.disconnect(channel)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp disconnect_channel(_channel), do: :ok

  defp ensure_registry_registered(%State{registered_in_registry?: true}), do: true

  defp ensure_registry_registered(%State{registry_name: registry_name}) do
    case Registry.register(registry_name, :channels, nil) do
      {:ok, _} -> true
      {:error, {:already_registered, _}} -> true
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp register_with_pool_state(pool_name, channel) do
    {:ok, slot} = PoolState.register_channel(pool_name, self(), channel)
    slot
  rescue
    ArgumentError -> nil
  catch
    :exit, _ -> nil
  end

  defp remove_channel_from_ets(%State{slot_index: nil, registered_in_registry?: false}), do: :ok

  defp remove_channel_from_ets(%State{pool_name: pool_name} = state) do
    if state.slot_index != nil do
      try do
        PoolState.unregister_channel(pool_name, self())
      rescue
        ArgumentError -> :ok
      catch
        :exit, _ -> :ok
      end
    end

    if state.registered_in_registry? do
      try do
        Registry.unregister(state.registry_name, :channels)
      rescue
        _ -> :ok
      end
    end

    :ok
  end

  defp emit_connection_down(pool_name, reason, config) do
    :telemetry.execute(
      [:grpc_connection_pool, :channel, :connection_down],
      %{},
      %{pool_name: pool_name, reason: reason}
    )

    unless config.connection.suppress_connection_errors do
      Logger.debug("gRPC connection down for pool #{inspect(pool_name)}: #{inspect(reason)}")
    end
  end

  # Unified disconnect handling with flap-window awareness.
  defp handle_disconnect(%State{} = state, reason) do
    now = System.monotonic_time()
    now_ms = System.monotonic_time(:millisecond)

    demonitor_connection(state)
    remove_channel_from_ets(state)

    duration = if state.connection_start, do: now - state.connection_start, else: 0

    :telemetry.execute(
      [:grpc_connection_pool, :channel, :disconnected],
      %{duration: duration},
      %{pool_name: state.pool_name, reason: reason}
    )

    cleanup_connection(state)

    # If the connection stayed up longer than flap_window, treat this as a fresh
    # failure (reset backoff & attempts). Otherwise keep escalating to avoid
    # rapid reconnect storms against a flapping server.
    flap_window = Map.get(state.config.connection, :flap_window, 10_000)

    stable? =
      is_integer(state.connected_at_ms) and now_ms - state.connected_at_ms >= flap_window

    base_state =
      if stable? do
        %State{
          state
          | backoff_state: Backoff.succeed(state.backoff_state),
            reconnect_attempt: 0
        }
      else
        state
      end

    cleared_state = %State{
      base_state
      | channel: nil,
        ping_timer: nil,
        rotate_timer: nil,
        connection_start: nil,
        connected_at_ms: nil,
        slot_index: nil,
        conn_monitor_ref: nil,
        conn_pid: nil,
        registered_in_registry?: false
    }

    schedule_or_stop_on_failure(cleared_state, reason, true)
  end

  defp schedule_or_stop_on_failure(%State{} = state, reason, emit_reconnect_telemetry? \\ false) do
    new_attempt = state.reconnect_attempt + 1
    max_attempts = state.config.connection.max_reconnect_attempts

    if new_attempt >= max_attempts do
      Logger.warning(
        "Max reconnect attempts (#{max_attempts}) reached for pool #{inspect(state.pool_name)}, crashing"
      )

      {:stop, {:max_reconnect_attempts, max_attempts}, state}
    else
      {delay, new_backoff} = Backoff.fail(state.backoff_state)

      if emit_reconnect_telemetry? do
        :telemetry.execute(
          [:grpc_connection_pool, :channel, :reconnect_scheduled],
          %{delay_ms: delay, attempt: new_attempt},
          %{pool_name: state.pool_name, reason: reason}
        )
      end

      Logger.debug(
        "Retrying connection for pool #{inspect(state.pool_name)} in #{delay}ms (attempt #{new_attempt}/#{max_attempts})..."
      )

      Process.send_after(self(), :connect, delay)

      {:noreply, %State{state | backoff_state: new_backoff, reconnect_attempt: new_attempt}}
    end
  end

  defp monitor_connection(%GRPC.Channel{adapter_payload: %{conn_pid: conn_pid}})
       when is_pid(conn_pid) do
    {conn_pid, Process.monitor(conn_pid)}
  end

  defp monitor_connection(_channel), do: {nil, nil}

  defp demonitor_connection(%State{conn_monitor_ref: nil}), do: :ok

  defp demonitor_connection(%State{conn_monitor_ref: ref}) do
    Process.demonitor(ref, [:flush])
    :ok
  end

  # Linked transports (Mint) can enqueue both :EXIT and :DOWN (and :connection_down)
  # for the same death; flush any sibling messages so we only handle it once.
  defp flush_transport_signals(pid) when is_pid(pid) do
    receive do
      {:DOWN, _ref, :process, ^pid, _} -> flush_transport_signals(pid)
    after
      0 ->
        receive do
          {:EXIT, ^pid, _} -> flush_transport_signals(pid)
        after
          0 ->
            receive do
              {:elixir_grpc, :connection_down, ^pid} -> flush_transport_signals(pid)
            after
              0 -> :ok
            end
        end
    end
  end

  defp flush_transport_signals(_), do: :ok
end
