defmodule GrpcConnectionPool.Strategy.ConsistentHash do
  @moduledoc """
  Jump Consistent Hash channel selection (Lamping & Veach, 2014).

  Routes requests with the same `:key` (passed via `get_channel(pool, key: k)`
  or `with_channel(pool, [key: k], fun)`) deterministically to the same channel
  slot in `O(ln N)` time with zero memory overhead and minimal remapping when
  the pool size changes.

  When no `:key` is supplied, hashes `self()` so each caller process maintains
  sticky affinity to a channel (improving HPACK header table locality).
  """

  @behaviour GrpcConnectionPool.Strategy

  import Bitwise

  @multiplier 2_862_933_555_777_941_757
  @mask64 0xFFFFFFFFFFFFFFFF
  @scale_factor 2_147_483_648.0

  @impl true
  def init(_pool_name, _pool_size), do: :ok

  @impl true
  def select(_state, 1, _ets_table), do: {:ok, 0}

  def select(_state, channel_count, _ets_table) do
    {:ok, jump_hash(:erlang.phash2(self(), 0xFFFFFFFF), channel_count)}
  end

  @impl true
  def select_with_context(_state, 1, _ctx), do: {:ok, 0}

  def select_with_context(_state, channel_count, %{key: key}) do
    hash_input = if is_nil(key), do: self(), else: key
    {:ok, jump_hash(key_to_uint64(hash_input), channel_count)}
  end

  @doc """
  Computes the Jump Consistent Hash bucket in `0..(num_buckets - 1)` for `key`.
  """
  @spec jump_hash(term(), pos_integer()) :: non_neg_integer()
  def jump_hash(_key, 1), do: 0

  def jump_hash(key, num_buckets) when is_integer(num_buckets) and num_buckets > 1 do
    k = key_to_uint64(key)
    do_jump(k, num_buckets, -1, 0)
  end

  defp do_jump(key, num_buckets, _b, j) when j < num_buckets do
    b = j
    next_key = key * @multiplier + 1 &&& @mask64
    denom = (next_key >>> 33) + 1
    next_j = trunc((b + 1) * (@scale_factor / denom))
    do_jump(next_key, num_buckets, b, next_j)
  end

  defp do_jump(_key, _num_buckets, b, _j), do: b

  defp key_to_uint64(key) when is_integer(key) and key >= 0, do: key &&& @mask64

  defp key_to_uint64(key) do
    # Combine two independent 32-bit hashes into a 64-bit unsigned key.
    hi = :erlang.phash2({:hi, key}, 0x100000000)
    lo = :erlang.phash2({:lo, key}, 0x100000000)
    hi <<< 32 ||| lo
  end
end
