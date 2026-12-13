defmodule GrpcConnectionPool.Strategy.SchedulerAffinity do
  @moduledoc """
  Zero-write scheduler-affinity channel selection.

  Maps each BEAM scheduler deterministically to a channel slot via
  `rem(:erlang.system_info(:scheduler_id) - 1, channel_count)`.

  Performs **zero atomic writes** and **zero PRNG calls**, making it the
  lowest-overhead selection algorithm when `pool_size` is sized to a divisor or
  multiple of the node's scheduler count.
  """

  @behaviour GrpcConnectionPool.Strategy

  @impl true
  def init(_pool_name, _pool_size), do: :ok

  @impl true
  def select(_state, 1, _ets_table), do: {:ok, 0}

  def select(_state, channel_count, _ets_table) do
    {:ok, rem(:erlang.system_info(:scheduler_id) - 1, channel_count)}
  end
end
