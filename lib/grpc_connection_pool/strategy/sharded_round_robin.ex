defmodule GrpcConnectionPool.Strategy.ShardedRoundRobin do
  @moduledoc """
  Per-scheduler cache-line-padded round-robin channel selection.

  Unlike `GrpcConnectionPool.Strategy.RoundRobin` (which shares a single atomic
  counter across all BEAM schedulers), this strategy allocates one 64-byte-padded
  `:atomics` slot per scheduler (`:erlang.system_info(:scheduler_id)`).

  Each CPU core increments its own private cache line, eliminating cross-core
  cache-line ping-ponging under heavy parallel load while still distributing
  requests evenly round-robin across all channels.
  """

  @behaviour GrpcConnectionPool.Strategy

  alias GrpcConnectionPool.Strategy

  @impl true
  def init(_pool_name, _pool_size) do
    schedulers = :erlang.system_info(:schedulers)
    ref = :atomics.new(schedulers * Strategy.cache_line_words(), signed: false)
    {ref, schedulers}
  end

  @impl true
  def select({ref, schedulers}, channel_count, _ets_table) do
    sched_idx = rem(:erlang.system_info(:scheduler_id) - 1, schedulers)
    pos = Strategy.padded_index(sched_idx)
    index = :atomics.add_get(ref, pos, 1)
    {:ok, rem(index, channel_count)}
  end
end
