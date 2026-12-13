defmodule GrpcConnectionPool.PoolState do
  @moduledoc """
  ETS table owner, lock-free metrics owner, and serialized slot registry.

  This GenServer owns the pool's ETS table and `:atomics` counters, and
  publishes a single compact hot-path tuple into `:persistent_term` so
  `Pool.get_channel/1,2` and `Pool.with_channel/2,3` execute with zero
  GenServer calls.

  ## Concurrency & Crash Safety

  - Traps exits (`Process.flag(:trap_exit, true)`) so `terminate/2` reliably
    erases `:persistent_term` entries on pool shutdown.
  - Monitors every registered worker PID so even a brutally killed worker
    (`:kill`) has its slot automatically unregistered and compacted.
  - Compacts slots **hole-free**: when removing a non-final slot, the highest
    slot is copied into the freed slot *before* decrementing the channel count
    and deleting the highest slot. Concurrent readers never see an empty hole.
  - Strips `channel.cred` (which in production embeds ~150+ DER CA certs)
    before storing channels in ETS or `:persistent_term`, avoiding massive
    per-call heap copying.
  - Manages instant `await_ready/2` waiter notifications (no 50ms polling).
  """

  use GenServer

  alias GrpcConnectionPool.Strategy

  @default_max_slots 1024

  # Public API

  @doc false
  def start_link(opts) do
    pool_name = Keyword.fetch!(opts, :pool_name)
    GenServer.start_link(__MODULE__, opts, name: process_name(pool_name))
  end

  @doc false
  def process_name(pool_name), do: :"#{pool_name}.PoolState"

  @doc """
  Registers (or refreshes in place) a worker's channel in a pool slot.

  Returns `{:ok, slot_index}`.
  """
  @spec register_channel(atom(), pid(), term()) :: {:ok, non_neg_integer()}
  def register_channel(pool_name, pid, channel) do
    GenServer.call(process_name(pool_name), {:register_channel, pid, channel})
  end

  @doc """
  Releases a worker's slot, compacts the slot array hole-free, and decrements
  the active channel count. No-op if the worker holds no slot.
  """
  @spec unregister_channel(atom(), pid()) :: :ok
  def unregister_channel(pool_name, pid) do
    GenServer.call(process_name(pool_name), {:unregister_channel, pid})
  end

  @doc """
  Blocks until at least one channel is registered in the pool, or `timeout` ms elapse.
  """
  @spec await_ready(atom(), pos_integer()) :: :ok | {:error, :timeout}
  def await_ready(pool_name, timeout \\ 10_000) do
    # Fast lock-free check before touching GenServer.
    case fetch_hot(pool_name) do
      {:ok, hot} ->
        meta = elem(hot, 2)

        if :atomics.get(meta, 1) > 0 do
          :ok
        else
          do_await_ready_call(pool_name, timeout)
        end

      :error ->
        do_await_ready_call(pool_name, timeout)
    end
  end

  @doc """
  Marks the pool as draining (`true`) or active (`false`).

  When draining, `get_channel/1,2` and `with_channel/2,3` immediately return
  `{:error, :draining}` while existing in-flight calls finish cleanly.
  """
  @spec set_draining(atom(), boolean()) :: :ok | {:error, :pool_not_found}
  def set_draining(pool_name, draining?) when is_boolean(draining?) do
    case fetch_hot(pool_name) do
      {:ok, hot} ->
        meta = elem(hot, 2)
        :atomics.put(meta, 2, if(draining?, do: 1, else: 0))
        :ok

      :error ->
        {:error, :pool_not_found}
    end
  end

  @doc """
  Returns `true` if the pool is currently draining.
  """
  @spec draining?(atom()) :: boolean()
  def draining?(pool_name) do
    case fetch_hot(pool_name) do
      {:ok, hot} -> :atomics.get(elem(hot, 2), 2) == 1
      :error -> false
    end
  end

  @doc """
  Marks a single worker's slot as draining so new selections avoid it while
  existing in-flight RPCs on that slot finish (used during connection rotation).
  """
  @spec mark_slot_draining(atom(), pid(), boolean()) :: :ok
  def mark_slot_draining(pool_name, pid, draining? \\ true) do
    GenServer.call(process_name(pool_name), {:mark_slot_draining, pid, draining?})
  catch
    :exit, _ -> :ok
  end

  @doc """
  Returns the current in-flight count for a specific worker's slot.
  """
  @spec worker_in_flight(atom(), pid()) :: non_neg_integer()
  def worker_in_flight(pool_name, pid) do
    GenServer.call(process_name(pool_name), {:worker_in_flight, pid})
  catch
    :exit, _ -> 0
  end

  @doc """
  Returns the sum of active in-flight `with_channel` RPCs across all slots.
  """
  @spec total_in_flight(atom()) :: non_neg_integer()
  def total_in_flight(pool_name) do
    case fetch_hot(pool_name) do
      {:ok, hot} -> sum_in_flight(elem(hot, 2), elem(hot, 3), elem(hot, 13))
      :error -> 0
    end
  end

  defp sum_in_flight(meta, in_flight, max_slots) do
    case min(:atomics.get(meta, 1), max_slots) do
      0 ->
        0

      count ->
        Enum.reduce(0..(count - 1), 0, fn slot, acc ->
          acc + :atomics.get(in_flight, Strategy.padded_index(slot))
        end)
    end
  end

  @doc """
  Returns a map of `%{pid => %{slot: slot, in_flight: n}}` for all currently
  registered workers. Used by `PoolCoordinator` to prefer terminating
  disconnected or idle workers during `scale_down`.
  """
  @spec registered_workers(atom()) :: %{
          pid() => %{slot: non_neg_integer(), in_flight: non_neg_integer()}
        }
  def registered_workers(pool_name) do
    GenServer.call(process_name(pool_name), :registered_workers)
  catch
    :exit, _ -> %{}
  end

  @doc false
  def fetch_hot(pool_name) do
    case :persistent_term.get({GrpcConnectionPool.Pool, pool_name, :hot}, :not_found) do
      :not_found -> :error
      hot -> {:ok, hot}
    end
  end

  @doc false
  def update_pool_size(pool_name, delta) do
    case fetch_hot(pool_name) do
      {:ok, hot} ->
        ets = elem(hot, 1)
        :ets.update_counter(ets, :pool_size, {2, delta}, {:pool_size, 0})

      :error ->
        0
    end
  end

  @doc false
  def get_pool_size(pool_name) do
    case fetch_hot(pool_name) do
      {:ok, hot} ->
        ets = elem(hot, 1)

        case :ets.lookup(ets, :pool_size) do
          [{:pool_size, size}] -> size
          [] -> 0
        end

      :error ->
        0
    end
  end

  # GenServer callbacks

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)

    pool_name = Keyword.fetch!(opts, :pool_name)
    config = Keyword.fetch!(opts, :config)
    pool_size = config.pool.size
    storage = Map.get(config.pool, :storage, :ets)
    sample_rate = Map.get(config.pool, :telemetry_sample_rate, 1)
    max_streams = Map.get(config.pool, :max_streams, nil)
    circuit_breaker = Map.get(config.pool, :circuit_breaker, nil)
    has_autoscaling? = not is_nil(Map.get(config.pool, :autoscaling, nil))

    max_slots =
      max(
        pool_size,
        Application.get_env(:grpc_connection_pool, :max_slots, @default_max_slots)
      )

    ets_table = :"#{pool_name}.ETS"

    table =
      :ets.new(ets_table, [
        :public,
        :named_table,
        :set,
        {:read_concurrency, true},
        {:write_concurrency, true}
      ])

    :ets.insert(table, {:channel_count, 0})
    :ets.insert(table, {:pool_size, pool_size})
    :ets.insert(table, {:config, config})

    padded_len = max_slots * Strategy.cache_line_words()

    # meta: [1] = channel_count, [2] = draining (0 or 1), [3] = last_pressure_ms
    meta = :atomics.new(3, signed: false)
    in_flight = :atomics.new(padded_len, signed: false)
    latency = :atomics.new(padded_len, signed: false)
    cb_errors = :atomics.new(padded_len, signed: false)
    cb_open_until = :atomics.new(padded_len, signed: false)
    slot_draining = :atomics.new(padded_len, signed: false)

    strategy_mod = Strategy.resolve(config.pool.strategy)
    strategy_state = strategy_mod.init(pool_name, pool_size)

    Code.ensure_loaded(strategy_mod)
    has_context_select? = function_exported?(strategy_mod, :select_with_context, 3)

    coord_name = GrpcConnectionPool.PoolCoordinator.process_name(pool_name)

    :persistent_term.put({GrpcConnectionPool.Pool, pool_name, :config}, config)

    if storage == :persistent_term do
      :persistent_term.put({GrpcConnectionPool.Pool, pool_name, :channels}, {})
    end

    # Single compact positional tuple read once on every hot-path call:
    # 0:  storage (:ets | :persistent_term)
    # 1:  ets_tid (ETS reference — skips name-table hash lookup)
    # 2:  meta (:atomics ref: [1]=channel_count, [2]=draining, [3]=last_pressure_ms)
    # 3:  in_flight (:atomics ref, cache-line padded)
    # 4:  latency (:atomics ref, EWMA microseconds, cache-line padded)
    # 5:  cb_errors (:atomics ref, consecutive errors, cache-line padded)
    # 6:  cb_open_until (:atomics ref, monotonic ms timestamp, cache-line padded)
    # 7:  slot_draining (:atomics ref, 0/1, cache-line padded)
    # 8:  strategy_mod
    # 9:  strategy_state
    # 10: has_context_select? (boolean)
    # 11: sample_rate (non_neg_integer)
    # 12: max_streams (pos_integer | nil)
    # 13: max_slots (pos_integer)
    # 14: circuit_breaker (map | nil)
    # 15: has_autoscaling? (boolean)
    # 16: coord_name (atom)
    hot = {
      storage,
      table,
      meta,
      in_flight,
      latency,
      cb_errors,
      cb_open_until,
      slot_draining,
      strategy_mod,
      strategy_state,
      has_context_select?,
      sample_rate,
      max_streams,
      max_slots,
      circuit_breaker,
      has_autoscaling?,
      coord_name
    }

    :persistent_term.put({GrpcConnectionPool.Pool, pool_name, :hot}, hot)

    state = %{
      pool_name: pool_name,
      storage: storage,
      ets_table: table,
      meta: meta,
      in_flight: in_flight,
      latency: latency,
      cb_errors: cb_errors,
      cb_open_until: cb_open_until,
      slot_draining: slot_draining,
      max_slots: max_slots,
      strategy_mod: strategy_mod,
      strategy_state: strategy_state,
      slots: %{},
      slot_to_pid: %{},
      monitors: %{},
      waiters: []
    }

    {:ok, state}
  end

  @impl GenServer
  def handle_call({:register_channel, pid, channel}, _from, state) do
    stripped = strip_credentials(channel)
    ets = state.ets_table

    case Map.get(state.slots, pid) do
      nil ->
        slot = map_size(state.slots)
        mon_ref = Process.monitor(pid)
        new_count = slot + 1

        # Insert channel into ETS BEFORE exposing the new count so readers
        # never observe a count higher than populated slots.
        :ets.insert(ets, {slot, stripped})
        reset_slot_atomics(state, slot)
        notify_strategy(state.strategy_mod, :on_slot_added, [state.strategy_state, slot])

        :atomics.put(state.meta, 1, new_count)
        :ets.insert(ets, {:channel_count, new_count})

        new_state = %{
          state
          | slots: Map.put(state.slots, pid, slot),
            slot_to_pid: Map.put(state.slot_to_pid, slot, pid),
            monitors: Map.put(state.monitors, pid, mon_ref)
        }

        maybe_sync_persistent_term_channels(new_state, new_count)
        new_state = reply_waiters(new_state, :ok)

        {:reply, {:ok, slot}, new_state}

      existing_slot ->
        # In-place refresh (e.g. reconnect or make-before-break rotation).
        :ets.insert(ets, {existing_slot, stripped})
        clear_slot_health_atomics(state, existing_slot)
        maybe_sync_persistent_term_channels(state, map_size(state.slots))
        {:reply, {:ok, existing_slot}, state}
    end
  end

  def handle_call({:unregister_channel, pid}, _from, state) do
    {:reply, :ok, do_unregister(pid, state)}
  end

  def handle_call(:await_ready, {caller_pid, _tag} = from, state) do
    if map_size(state.slots) > 0 do
      {:reply, :ok, state}
    else
      mon_ref = Process.monitor(caller_pid)
      {:noreply, %{state | waiters: [{from, mon_ref} | state.waiters]}}
    end
  end

  def handle_call({:mark_slot_draining, pid, draining?}, _from, state) do
    case Map.get(state.slots, pid) do
      slot when is_integer(slot) and slot < state.max_slots ->
        :atomics.put(
          state.slot_draining,
          Strategy.padded_index(slot),
          if(draining?, do: 1, else: 0)
        )

      _ ->
        :ok
    end

    {:reply, :ok, state}
  end

  def handle_call({:worker_in_flight, pid}, _from, state) do
    count =
      case Map.get(state.slots, pid) do
        slot when is_integer(slot) and slot < state.max_slots ->
          :atomics.get(state.in_flight, Strategy.padded_index(slot))

        _ ->
          0
      end

    {:reply, count, state}
  end

  def handle_call(:registered_workers, _from, state) do
    workers =
      Map.new(state.slots, fn {pid, slot} ->
        in_flight =
          if slot < state.max_slots do
            :atomics.get(state.in_flight, Strategy.padded_index(slot))
          else
            0
          end

        {pid, %{slot: slot, in_flight: in_flight}}
      end)

    {:reply, workers, state}
  end

  @impl GenServer
  def handle_info({:DOWN, mon_ref, :process, pid, _reason}, state) do
    case Map.get(state.monitors, pid) do
      ^mon_ref ->
        # A registered worker exited without calling unregister_channel (e.g. crash/:kill).
        {:noreply, do_unregister(pid, state)}

      _ ->
        # Possibly an await_ready waiter that died or timed out.
        waiters = Enum.reject(state.waiters, fn {_from, ref} -> ref == mon_ref end)
        {:noreply, %{state | waiters: waiters}}
    end
  end

  def handle_info({:EXIT, _pid, _reason}, state) do
    {:noreply, state}
  end

  @impl GenServer
  def terminate(_reason, state) do
    pool_name = state.pool_name

    # Unblock any waiters cleanly before disappearing.
    reply_waiters(state, {:error, :timeout})

    for key <- [:config, :hot, :channels] do
      :persistent_term.erase({GrpcConnectionPool.Pool, pool_name, key})
    end

    :ok
  end

  # Private helpers

  defp do_await_ready_call(pool_name, timeout) do
    GenServer.call(process_name(pool_name), :await_ready, timeout)
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, {:noproc, _} -> {:error, :timeout}
    :exit, {:normal, _} -> {:error, :timeout}
    :exit, {:shutdown, _} -> {:error, :timeout}
    :exit, {{:shutdown, _}, _} -> {:error, :timeout}
  end

  defp do_unregister(pid, state) do
    case Map.pop(state.slots, pid) do
      {nil, _} ->
        state

      {slot, slots_without} ->
        {mon_ref, monitors_without} = Map.pop(state.monitors, pid)
        if mon_ref, do: Process.demonitor(mon_ref, [:flush])

        new_count = map_size(slots_without)

        {new_slots, new_slot_to_pid} =
          if slot < new_count do
            compact_hole(state, slots_without, slot, new_count)
          else
            drop_tail_slot(state, slots_without, slot, new_count)
          end

        new_state = %{
          state
          | slots: new_slots,
            slot_to_pid: new_slot_to_pid,
            monitors: monitors_without
        }

        maybe_sync_persistent_term_channels(new_state, new_count)
        new_state
    end
  end

  defp compact_hole(state, slots_without, slot, new_count) do
    ets = state.ets_table
    highest_slot = new_count
    moved_pid = Map.fetch!(state.slot_to_pid, highest_slot)

    case :ets.lookup(ets, highest_slot) do
      [{^highest_slot, moved_channel}] -> :ets.insert(ets, {slot, moved_channel})
      [] -> :ok
    end

    move_slot_atomics(state, highest_slot, slot)

    notify_strategy(
      state.strategy_mod,
      :on_slot_moved,
      [state.strategy_state, highest_slot, slot]
    )

    :atomics.put(state.meta, 1, new_count)
    :ets.insert(ets, {:channel_count, new_count})
    :ets.delete(ets, highest_slot)

    updated_slots = Map.put(slots_without, moved_pid, slot)

    updated_slot_to_pid =
      state.slot_to_pid
      |> Map.delete(highest_slot)
      |> Map.put(slot, moved_pid)

    {updated_slots, updated_slot_to_pid}
  end

  defp drop_tail_slot(state, slots_without, slot, new_count) do
    ets = state.ets_table
    :atomics.put(state.meta, 1, new_count)
    :ets.insert(ets, {:channel_count, new_count})
    :ets.delete(ets, slot)
    reset_slot_atomics(state, slot)
    notify_strategy(state.strategy_mod, :on_slot_removed, [state.strategy_state, slot])

    {slots_without, Map.delete(state.slot_to_pid, slot)}
  end

  defp maybe_sync_persistent_term_channels(%{storage: :persistent_term} = state, 0) do
    :persistent_term.put({GrpcConnectionPool.Pool, state.pool_name, :channels}, {})
  end

  defp maybe_sync_persistent_term_channels(%{storage: :persistent_term} = state, count) do
    ets = state.ets_table

    channels =
      0..(count - 1)
      |> Enum.map(fn idx -> :ets.lookup_element(ets, idx, 2) end)
      |> List.to_tuple()

    :persistent_term.put({GrpcConnectionPool.Pool, state.pool_name, :channels}, channels)
  end

  defp maybe_sync_persistent_term_channels(_state, _count), do: :ok

  defp reply_waiters(%{waiters: []} = state, _reply), do: state

  defp reply_waiters(%{waiters: waiters} = state, reply) do
    Enum.each(waiters, fn {from, mon_ref} ->
      Process.demonitor(mon_ref, [:flush])
      GenServer.reply(from, reply)
    end)

    %{state | waiters: []}
  end

  # Strip TLS credentials (which hold ~150+ DER CA certs in production) before
  # placing the channel into ETS/persistent_term. grpc only reads `channel.cred`
  # during connect, never during RPC execution.
  defp strip_credentials(%GRPC.Channel{} = channel), do: %{channel | cred: nil}
  defp strip_credentials(other), do: other

  defp reset_slot_atomics(state, slot) when slot < state.max_slots do
    pos = Strategy.padded_index(slot)
    :atomics.put(state.in_flight, pos, 0)
    :atomics.put(state.latency, pos, 0)
    :atomics.put(state.cb_errors, pos, 0)
    :atomics.put(state.cb_open_until, pos, 0)
    :atomics.put(state.slot_draining, pos, 0)
    :ok
  end

  defp reset_slot_atomics(_state, _slot), do: :ok

  defp clear_slot_health_atomics(state, slot) when slot < state.max_slots do
    pos = Strategy.padded_index(slot)
    :atomics.put(state.cb_errors, pos, 0)
    :atomics.put(state.cb_open_until, pos, 0)
    :atomics.put(state.slot_draining, pos, 0)
    :ok
  end

  defp clear_slot_health_atomics(_state, _slot), do: :ok

  defp move_slot_atomics(state, from_slot, to_slot)
       when from_slot < state.max_slots and to_slot < state.max_slots do
    from_pos = Strategy.padded_index(from_slot)
    to_pos = Strategy.padded_index(to_slot)

    for ref <- [
          state.in_flight,
          state.latency,
          state.cb_errors,
          state.cb_open_until,
          state.slot_draining
        ] do
      val = :atomics.get(ref, from_pos)
      :atomics.put(ref, to_pos, val)
      :atomics.put(ref, from_pos, 0)
    end

    :ok
  end

  defp move_slot_atomics(_state, _from_slot, _to_slot), do: :ok

  defp notify_strategy(mod, fun, args) do
    if function_exported?(mod, fun, length(args)) do
      apply(mod, fun, args)
    end

    :ok
  end
end
