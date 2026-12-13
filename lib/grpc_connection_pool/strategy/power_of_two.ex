defmodule GrpcConnectionPool.Strategy.PowerOfTwo do
  @moduledoc """
  Power-of-two-choices with a cache-line-padded least-frequently-used tiebreak.

  Picks two distinct random channel indices uniformly and returns the one with
  the lower selection count, then increments that count.

  Load is tracked in a lock-free `:atomics` array padded to 64 bytes per slot
  (8 x 64-bit words) so concurrent increments on adjacent slots do not cause
  CPU cache-line false sharing.

  ## Lifecycle Synchronization

  Implements the optional `GrpcConnectionPool.Strategy` lifecycle callbacks so
  slot compaction moves the displaced slot's counter along with its channel and
  newly added/reconnected slots are seeded with the current minimum count
  instead of `0` (preventing a thundering herd onto a fresh worker).

  ## Sizing and Scaling

  The atomics array is fixed-size at creation (`max(pool_size, max_slots)` where
  `max_slots` defaults to `1024` and is configurable):

      config :grpc_connection_pool, power_of_two_max_slots: 2048

  If the pool scales beyond the array size, `select/3` falls back gracefully to
  pure random selection for out-of-range indices.
  """

  @behaviour GrpcConnectionPool.Strategy

  alias GrpcConnectionPool.Strategy

  @default_max_slots 1024

  @impl true
  def init(_pool_name, pool_size) do
    max_slots =
      Application.get_env(:grpc_connection_pool, :power_of_two_max_slots, @default_max_slots)

    size = max(pool_size, max_slots)
    ref = :atomics.new(size * Strategy.cache_line_words(), signed: false)
    {ref, size}
  end

  @impl true
  def select({_ref, _size}, 1, _ets_table), do: {:ok, 0}

  def select({ref, size}, channel_count, _ets_table) do
    {i, j} = Strategy.pick_two_distinct(channel_count)

    if i < size and j < size do
      pos_i = Strategy.padded_index(i)
      pos_j = Strategy.padded_index(j)
      ci = :atomics.get(ref, pos_i)
      cj = :atomics.get(ref, pos_j)

      if ci <= cj do
        :atomics.add(ref, pos_i, 1)
        {:ok, i}
      else
        :atomics.add(ref, pos_j, 1)
        {:ok, j}
      end
    else
      {:ok, i}
    end
  end

  @doc """
  Returns the current selection counter for `slot` (0-indexed).
  """
  @spec slot_count({:atomics.atomics_ref(), pos_integer()}, non_neg_integer()) ::
          non_neg_integer()
  def slot_count({ref, size}, slot) when slot >= 0 and slot < size do
    :atomics.get(ref, Strategy.padded_index(slot))
  end

  def slot_count(_state, _slot), do: 0

  @impl true
  def on_slot_added({ref, size}, slot) when slot >= 0 and slot < size do
    # Seed a newly added slot with the minimum counter among existing slots so
    # it doesn't absorb 100% of traffic while catching up from 0.
    baseline =
      if slot == 0 do
        0
      else
        0..(slot - 1)
        |> Enum.map(&:atomics.get(ref, Strategy.padded_index(&1)))
        |> Enum.min(fn -> 0 end)
      end

    :atomics.put(ref, Strategy.padded_index(slot), baseline)
    :ok
  end

  def on_slot_added(_state, _slot), do: :ok

  @impl true
  def on_slot_moved({ref, size}, from_slot, to_slot)
      when from_slot >= 0 and from_slot < size and to_slot >= 0 and to_slot < size do
    val = :atomics.get(ref, Strategy.padded_index(from_slot))
    :atomics.put(ref, Strategy.padded_index(to_slot), val)
    :atomics.put(ref, Strategy.padded_index(from_slot), 0)
    :ok
  end

  def on_slot_moved(_state, _from_slot, _to_slot), do: :ok

  @impl true
  def on_slot_removed({ref, size}, slot) when slot >= 0 and slot < size do
    :atomics.put(ref, Strategy.padded_index(slot), 0)
    :ok
  end

  def on_slot_removed(_state, _slot), do: :ok
end
