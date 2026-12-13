defmodule GrpcConnectionPool.Strategy do
  @moduledoc """
  Behaviour for connection selection strategies.

  A strategy determines which channel index (`0..channel_count-1`) to select
  when `get_channel/1,2` or `with_channel/2,3` is called.

  ## Built-in Strategies

  - `:round_robin` — Lock-free global atomics round-robin (default)
  - `:sharded_round_robin` — Per-scheduler cache-line-padded round-robin (best multi-core scaling)
  - `:random` — Uniform random selection
  - `:power_of_two` — Power-of-two-choices with cache-line-padded LFU tiebreak
  - `:least_in_flight` — Power-of-two-choices over live active RPC count (pairs with `with_channel/3`)
  - `:peak_ewma` — Power-of-two-choices weighted by EWMA latency * (in_flight + 1)
  - `:scheduler_affinity` — Zero-write scheduler-pinned selection
  - `:consistent_hash` — Jump Consistent Hash (use with `key:` option)

  ## Custom Strategies

  Implement this behaviour to create a custom strategy:

      defmodule MyApp.WeightedStrategy do
        @behaviour GrpcConnectionPool.Strategy

        @impl true
        def init(_pool_name, _pool_size), do: %{}

        @impl true
        def select(_state, channel_count, _ets_table) do
          {:ok, :rand.uniform(channel_count) - 1}
        end
      end

  Strategies that need live pool metrics (`in_flight` or `latency` atomics,
  or a routing `key`) may also implement the optional `select_with_context/3`
  callback, and stateful strategies may implement `on_slot_added/2`,
  `on_slot_removed/2`, and `on_slot_moved/3` to stay synchronized across
  reconnects and slot compaction.
  """

  @type state :: term()

  @typedoc """
  Runtime context passed to `select_with_context/3`.
  """
  @type context :: %{
          ets_table: :ets.tid() | atom(),
          in_flight: :atomics.atomics_ref(),
          latency: :atomics.atomics_ref(),
          max_slots: pos_integer(),
          key: term()
        }

  @doc """
  Initialize strategy state for a pool.

  Called once during pool startup. The returned state is stored in
  `:persistent_term` and passed to `select/3` on each call.
  """
  @callback init(pool_name :: atom(), pool_size :: pos_integer()) :: state()

  @doc """
  Select a channel index from the pool.

  Must return an index in the range `0..channel_count-1`.
  Called on every `get_channel` invocation — must be fast.
  """
  @callback select(state(), channel_count :: pos_integer(), ets_table :: :ets.tid() | atom()) ::
              {:ok, non_neg_integer()}

  @doc """
  Optional context-aware selection callback.

  When implemented, `Pool` calls this instead of `select/3`, providing live
  lock-free metrics (`in_flight`, `latency`, `max_slots`) and any caller `key`.
  """
  @callback select_with_context(state(), channel_count :: pos_integer(), context()) ::
              {:ok, non_neg_integer()}

  @doc """
  Optional lifecycle hook called by `PoolState` when a new slot is populated.
  """
  @callback on_slot_added(state(), slot :: non_neg_integer()) :: :ok

  @doc """
  Optional lifecycle hook called by `PoolState` when a slot is freed.
  """
  @callback on_slot_removed(state(), slot :: non_neg_integer()) :: :ok

  @doc """
  Optional lifecycle hook called by `PoolState` when a slot is moved during compaction.
  """
  @callback on_slot_moved(state(), from_slot :: non_neg_integer(), to_slot :: non_neg_integer()) ::
              :ok

  @optional_callbacks select_with_context: 3,
                      on_slot_added: 2,
                      on_slot_removed: 2,
                      on_slot_moved: 3

  # 8 x 64-bit words = 64 bytes (one CPU cache line) to prevent false sharing
  # between adjacent atomic counters on multi-core BEAM nodes.
  @cache_line_words 8

  @doc false
  @spec cache_line_words() :: pos_integer()
  def cache_line_words, do: @cache_line_words

  @doc false
  @spec padded_index(non_neg_integer()) :: pos_integer()
  def padded_index(slot) when is_integer(slot) and slot >= 0 do
    slot * @cache_line_words + 1
  end

  @doc false
  @spec pick_two_distinct(pos_integer()) :: {non_neg_integer(), non_neg_integer()}
  def pick_two_distinct(count) when is_integer(count) and count >= 2 do
    i = :rand.uniform(count) - 1
    r = :rand.uniform(count - 1) - 1
    j = if r >= i, do: r + 1, else: r
    {i, j}
  end

  @doc false
  def resolve(:round_robin), do: GrpcConnectionPool.Strategy.RoundRobin
  def resolve(:sharded_round_robin), do: GrpcConnectionPool.Strategy.ShardedRoundRobin
  def resolve(:random), do: GrpcConnectionPool.Strategy.Random
  def resolve(:power_of_two), do: GrpcConnectionPool.Strategy.PowerOfTwo
  def resolve(:least_in_flight), do: GrpcConnectionPool.Strategy.LeastInFlight
  def resolve(:peak_ewma), do: GrpcConnectionPool.Strategy.PeakEwma
  def resolve(:scheduler_affinity), do: GrpcConnectionPool.Strategy.SchedulerAffinity
  def resolve(:consistent_hash), do: GrpcConnectionPool.Strategy.ConsistentHash
  def resolve(module) when is_atom(module), do: module
end
