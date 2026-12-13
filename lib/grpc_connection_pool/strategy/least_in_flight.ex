defmodule GrpcConnectionPool.Strategy.LeastInFlight do
  @moduledoc """
  Power-of-two-choices over live in-flight RPC counts.

  Picks two distinct random channels uniformly and chooses the one with fewer
  active concurrent streams tracked via `GrpcConnectionPool.with_channel/2,3`.

  Unlike lifetime selection counters (`:power_of_two`), this strategy adapts
  immediately to mixed fast/slow RPCs, long-lived streams, and newly connected
  workers. When used with plain `get_channel/1` (where in-flight counts remain
  `0`), it degrades cleanly to uniform random selection.
  """

  @behaviour GrpcConnectionPool.Strategy

  alias GrpcConnectionPool.Strategy

  @impl true
  def init(_pool_name, _pool_size), do: :ok

  @impl true
  def select(_state, 1, _ets_table), do: {:ok, 0}

  def select(_state, channel_count, _ets_table) do
    {:ok, :rand.uniform(channel_count) - 1}
  end

  @impl true
  def select_with_context(_state, 1, _ctx), do: {:ok, 0}

  def select_with_context(_state, channel_count, %{in_flight: in_flight, max_slots: max_slots}) do
    {i, j} = Strategy.pick_two_distinct(channel_count)

    if i < max_slots and j < max_slots do
      ci = :atomics.get(in_flight, Strategy.padded_index(i))
      cj = :atomics.get(in_flight, Strategy.padded_index(j))
      {:ok, if(ci <= cj, do: i, else: j)}
    else
      {:ok, i}
    end
  end
end
