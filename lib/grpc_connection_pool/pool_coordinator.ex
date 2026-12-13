defmodule GrpcConnectionPool.PoolCoordinator do
  @moduledoc """
  Serialized coordinator for pool worker lifecycle, scaling, draining, and
  optional elastic autoscaling.

  Placed after `DynamicSupervisor` under `Pool.Supervisor` (`:rest_for_one`):
  - On initial start (or supervisor recovery after a `PoolState`/`DynamicSupervisor`
    restart), reconciles running workers up to `expected_size`.
  - Serializes `scale_up/2`, `scale_down/2`, `resize/2`, and `drain/2` without
    racy ETS locks or TOCTOU bugs.
  - On `scale_down/2`, prefers terminating disconnected workers first, then
    connected workers with the lowest active in-flight stream count.
  - Optionally runs periodic elastic autoscaling when `pool.autoscaling` is
    configured.
  """

  use GenServer

  alias GrpcConnectionPool.{PoolState, Worker}

  # Public API

  @doc false
  def start_link(opts) do
    pool_name = Keyword.fetch!(opts, :pool_name)
    GenServer.start_link(__MODULE__, opts, name: process_name(pool_name))
  end

  @doc false
  def process_name(pool_name), do: :"#{pool_name}.Coordinator"

  @doc false
  @spec scale_up(atom(), pos_integer()) :: {:ok, non_neg_integer()} | {:error, term()}
  def scale_up(pool_name, count) when is_integer(count) and count > 0 do
    call_coordinator(pool_name, {:scale_up, count})
  end

  @doc false
  @spec scale_down(atom(), pos_integer()) :: {:ok, non_neg_integer()} | {:error, term()}
  def scale_down(pool_name, count) when is_integer(count) and count > 0 do
    call_coordinator(pool_name, {:scale_down, count})
  end

  @doc false
  @spec resize(atom(), pos_integer()) :: {:ok, non_neg_integer()} | {:error, term()}
  def resize(pool_name, target_size) when is_integer(target_size) and target_size > 0 do
    call_coordinator(pool_name, {:resize, target_size})
  end

  @doc false
  @spec drain(atom(), keyword()) ::
          :ok | {:error, {:timeout, non_neg_integer()}} | {:error, :pool_not_found}
  def drain(pool_name, opts \\ []) do
    timeout = Keyword.get(opts, :timeout)
    call_timeout = if is_integer(timeout), do: timeout + 5_000, else: :infinity
    call_coordinator(pool_name, {:drain, opts}, call_timeout)
  end

  # GenServer callbacks

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)

    pool_name = Keyword.fetch!(opts, :pool_name)
    config = Keyword.fetch!(opts, :config)
    registry_name = Keyword.fetch!(opts, :registry_name)
    dyn_sup_name = Keyword.fetch!(opts, :dyn_sup_name)

    state = %{
      pool_name: pool_name,
      config: config,
      registry_name: registry_name,
      dyn_sup_name: dyn_sup_name,
      next_worker_index: 0,
      last_autoscale_ms: nil
    }

    {:ok, state, {:continue, :reconcile_workers}}
  end

  @impl GenServer
  def handle_continue(:reconcile_workers, state) do
    expected = max(PoolState.get_pool_size(state.pool_name), state.config.pool.size)
    running = length(DynamicSupervisor.which_children(state.dyn_sup_name))
    deficit = max(expected - running, 0)

    state =
      if deficit > 0 do
        {_successes, new_state} = spawn_workers(state, deficit)
        new_state
      else
        state
      end

    schedule_autoscale(state.config.pool.autoscaling)
    {:noreply, state}
  end

  @impl GenServer
  def handle_call({:scale_up, count}, _from, state) do
    {reply, new_state} = do_scale_up(state, count)
    {:reply, reply, new_state}
  end

  def handle_call({:scale_down, count}, _from, state) do
    {reply, new_state} = do_scale_down(state, count)
    {:reply, reply, new_state}
  end

  def handle_call({:resize, target_size}, _from, state) do
    current_size = PoolState.get_pool_size(state.pool_name)

    {reply, new_state} =
      cond do
        target_size > current_size ->
          do_scale_up(state, target_size - current_size)

        target_size < current_size ->
          do_scale_down(state, current_size - target_size)

        true ->
          {{:ok, current_size}, state}
      end

    {:reply, reply, new_state}
  end

  def handle_call({:drain, opts}, _from, state) do
    timeout = Keyword.get(opts, :timeout, state.config.pool.drain_timeout)
    disconnect? = Keyword.get(opts, :disconnect, false)
    start_time = System.monotonic_time()

    :ok = PoolState.set_draining(state.pool_name, true)

    :telemetry.execute(
      [:grpc_connection_pool, :pool, :drain_start],
      %{in_flight: PoolState.total_in_flight(state.pool_name)},
      %{pool_name: state.pool_name}
    )

    deadline = System.monotonic_time(:millisecond) + timeout
    remaining = wait_for_in_flight_drain(state.pool_name, deadline)

    if disconnect? do
      terminate_all_workers(state.dyn_sup_name)
    end

    :telemetry.execute(
      [:grpc_connection_pool, :pool, :drain_complete],
      %{
        duration: System.monotonic_time() - start_time,
        remaining_in_flight: remaining
      },
      %{pool_name: state.pool_name}
    )

    reply =
      if remaining == 0 do
        :ok
      else
        {:error, {:timeout, remaining}}
      end

    {:reply, reply, state}
  end

  @impl GenServer
  def handle_info(:autoscale_check, state) do
    new_state = maybe_autoscale(state)
    schedule_autoscale(new_state.config.pool.autoscaling)
    {:noreply, new_state}
  end

  def handle_info(:pressure, state) do
    {:noreply, maybe_autoscale(state)}
  end

  def handle_info({:EXIT, _pid, _reason}, state) do
    {:noreply, state}
  end

  # Private helpers

  defp call_coordinator(pool_name, message, timeout \\ 30_000) do
    GenServer.call(process_name(pool_name), message, timeout)
  catch
    :exit, {:noproc, _} -> {:error, :pool_not_found}
    :exit, {:normal, _} -> {:error, :pool_not_found}
    :exit, {:shutdown, _} -> {:error, :pool_not_found}
    :exit, {{:shutdown, _}, _} -> {:error, :pool_not_found}
  end

  defp do_scale_up(state, count) do
    start_time = System.monotonic_time()
    {successes, new_state} = spawn_workers(state, count)
    failures = count - successes

    new_size =
      if successes > 0 do
        PoolState.update_pool_size(state.pool_name, successes)
      else
        PoolState.get_pool_size(state.pool_name)
      end

    :telemetry.execute(
      [:grpc_connection_pool, :pool, :scale_up],
      %{
        duration: System.monotonic_time() - start_time,
        requested: count,
        succeeded: successes,
        failed: failures,
        new_size: new_size
      },
      %{pool_name: state.pool_name}
    )

    reply =
      if failures > 0 do
        {:error, {:partial_failure, failures, new_size}}
      else
        {:ok, new_size}
      end

    {reply, new_state}
  end

  defp do_scale_down(state, count) do
    start_time = System.monotonic_time()
    expected_size = PoolState.get_pool_size(state.pool_name)

    if expected_size <= 1 or count >= expected_size do
      {{:error, :would_empty_pool}, state}
    else
      terminate_down_workers(state, count, expected_size, start_time)
    end
  end

  defp terminate_down_workers(state, count, expected_size, start_time) do
    children = DynamicSupervisor.which_children(state.dyn_sup_name)

    if length(children) < count do
      {{:error, {:insufficient_workers, length(children)}}, state}
    else
      workers_to_stop = select_workers_to_stop(state.pool_name, children, count)
      terminated = count_terminated(state.dyn_sup_name, workers_to_stop)

      new_size =
        if terminated > 0 do
          PoolState.update_pool_size(state.pool_name, -terminated)
        else
          expected_size
        end

      :telemetry.execute(
        [:grpc_connection_pool, :pool, :scale_down],
        %{
          duration: System.monotonic_time() - start_time,
          requested: count,
          terminated: terminated,
          new_size: new_size
        },
        %{pool_name: state.pool_name}
      )

      reply =
        if terminated == count do
          {:ok, new_size}
        else
          {:error, {:partial_termination, terminated, new_size}}
        end

      {reply, state}
    end
  end

  # Prefer terminating disconnected workers first, then least-loaded connected workers.
  defp select_workers_to_stop(pool_name, children, count) do
    registered = PoolState.registered_workers(pool_name)

    children
    |> Enum.sort_by(fn {_, pid, _, _} -> worker_stop_priority(registered, pid) end)
    |> Enum.take(count)
  end

  defp worker_stop_priority(registered, pid) do
    case Map.get(registered, pid) do
      nil -> {0, 0}
      %{in_flight: n} -> {1, n}
    end
  end

  defp spawn_workers(state, count) do
    Enum.reduce(1..count, {0, state}, fn _i, {ok_count, acc_state} ->
      worker_index = acc_state.next_worker_index

      worker_spec = %{
        id: Worker,
        start:
          {Worker, :start_link,
           [
             [
               config: acc_state.config,
               registry_name: acc_state.registry_name,
               pool_name: acc_state.pool_name,
               worker_index: worker_index
             ]
           ]},
        restart: :permanent,
        shutdown: 5_000
      }

      next_state = %{acc_state | next_worker_index: worker_index + 1}

      case DynamicSupervisor.start_child(acc_state.dyn_sup_name, worker_spec) do
        {:ok, _pid} -> {ok_count + 1, next_state}
        {:error, _} -> {ok_count, next_state}
      end
    end)
  end

  defp count_terminated(dyn_sup_name, workers) do
    Enum.reduce(workers, 0, fn {_, pid, _, _}, acc ->
      case DynamicSupervisor.terminate_child(dyn_sup_name, pid) do
        :ok -> acc + 1
        {:error, :not_found} -> acc
      end
    end)
  end

  defp terminate_all_workers(dyn_sup_name) do
    dyn_sup_name
    |> DynamicSupervisor.which_children()
    |> Enum.each(fn {_, pid, _, _} ->
      DynamicSupervisor.terminate_child(dyn_sup_name, pid)
    end)
  end

  defp wait_for_in_flight_drain(pool_name, deadline) do
    remaining = PoolState.total_in_flight(pool_name)

    cond do
      remaining == 0 ->
        0

      System.monotonic_time(:millisecond) >= deadline ->
        remaining

      true ->
        Process.sleep(10)
        wait_for_in_flight_drain(pool_name, deadline)
    end
  end

  defp schedule_autoscale(nil), do: :ok

  defp schedule_autoscale(%{check_interval_ms: interval}) do
    Process.send_after(self(), :autoscale_check, interval)
    :ok
  end

  defp maybe_autoscale(%{config: %{pool: %{autoscaling: nil}}} = state), do: state

  defp maybe_autoscale(%{config: %{pool: %{autoscaling: auto}}} = state) do
    now = System.monotonic_time(:millisecond)

    in_cooldown? =
      is_integer(state.last_autoscale_ms) and now - state.last_autoscale_ms < auto.cooldown_ms

    if PoolState.draining?(state.pool_name) or in_cooldown? do
      state
    else
      current_size = PoolState.get_pool_size(state.pool_name)
      in_flight = PoolState.total_in_flight(state.pool_name)
      capacity = max(current_size * auto.target_streams, 1)
      utilization = in_flight / capacity

      cond do
        utilization >= auto.scale_up_threshold and current_size < auto.max_size ->
          add = min(max(1, ceil(current_size * 0.25)), auto.max_size - current_size)
          {_reply, new_state} = do_scale_up(state, add)

          emit_autoscale(
            state.pool_name,
            :scale_up,
            current_size,
            current_size + add,
            utilization
          )

          %{new_state | last_autoscale_ms: now}

        utilization <= auto.scale_down_threshold and current_size > auto.min_size ->
          {_reply, new_state} = do_scale_down(state, 1)

          emit_autoscale(
            state.pool_name,
            :scale_down,
            current_size,
            current_size - 1,
            utilization
          )

          %{new_state | last_autoscale_ms: now}

        true ->
          state
      end
    end
  end

  defp emit_autoscale(pool_name, direction, old_size, new_size, utilization) do
    :telemetry.execute(
      [:grpc_connection_pool, :pool, :autoscale],
      %{old_size: old_size, new_size: new_size, utilization: utilization},
      %{pool_name: pool_name, direction: direction}
    )
  end
end
