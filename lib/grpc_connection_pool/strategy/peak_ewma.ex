defmodule GrpcConnectionPool.Strategy.PeakEwma do
  @moduledoc """
  Peak EWMA (Exponentially Weighted Moving Average) channel selection.

  Inspired by Finagle and Linkerd's load balancer: picks two distinct random
  channels uniformly and selects the one with the lower load score:

      score = max(ewma_latency_us, 1) * (in_flight + 1)

  Both `ewma_latency_us` and `in_flight` are maintained lock-free in
  cache-line-padded `:atomics` arrays by `GrpcConnectionPool.with_channel/2,3`.
  This steers traffic away from slow or congested connections/backends without
  any GenServer overhead.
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

  def select_with_context(
        _state,
        channel_count,
        %{in_flight: in_flight, latency: latency, max_slots: max_slots}
      ) do
    {i, j} = Strategy.pick_two_distinct(channel_count)

    if i < max_slots and j < max_slots do
      pos_i = Strategy.padded_index(i)
      pos_j = Strategy.padded_index(j)

      score_i = max(:atomics.get(latency, pos_i), 1) * (:atomics.get(in_flight, pos_i) + 1)
      score_j = max(:atomics.get(latency, pos_j), 1) * (:atomics.get(in_flight, pos_j) + 1)

      {:ok, if(score_i <= score_j, do: i, else: j)}
    else
      {:ok, i}
    end
  end
end
